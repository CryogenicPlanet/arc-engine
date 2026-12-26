// Copyright 2026 ArcMod. Which agent's app is behind a debugging connection. Names and paths say nothing (anyone can
// call a program "claude"), so this only trusts the signature of the code that's running, which the kernel checks.
#include "arc/browser/arc_agent_identity.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <arpa/inet.h>
#include <errno.h>
#include <libproc.h>
#include <mach/mach.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <optional>
#include <string>
#include <vector>

#include "base/apple/bridging.h"
#include "base/apple/foundation_util.h"
#include "base/apple/scoped_cftyperef.h"
#include "base/command_line.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "base/numerics/byte_conversions.h"
#include "base/strings/strcat.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/sys_string_conversions.h"
#include "base/threading/platform_thread.h"
#include "base/threading/scoped_blocking_call.h"
#include "base/time/time.h"
#include "base/types/expected.h"
#include "components/os_crypt/common/os_crypt_switches.h"
#include "crypto/hash.h"
#include "net/base/ip_endpoint.h"

namespace arc {
namespace {

// Apple's certificate for apps outside the App Store, and the team it was issued to.
#define ARC_DEVELOPER_ID(identifier, team)                                                                   \
  "anchor apple generic and identifier \"" identifier "\" and certificate 1[field.1.2.840.113635.100.6.2.6]" \
  " and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"" team "\""

// Read from the signatures of the official releases (codesign -d -r-). "codex" is the command line program, which also
// starts the tools in the ChatGPT app; that app itself isn't in the list. `arcmod` is in ArcMod.app itself (IsArcMod). The
// last one is for ArcMod's own tests: anyone can sign a program that way, so it only counts in the test app.
constexpr auto kApps = std::to_array<AgentApp>({
    {"claude-code", "Claude Code", ARC_DEVELOPER_ID("com.anthropic.claude-code", "Q6L2SF6YDW")},
    {"codex", "Codex", ARC_DEVELOPER_ID("codex", "2DC432GLL2")},
    {"arcmod", "arcmod", ""},
    {"test-agent", "Test Agent", "identifier \"company.thebrowser.Browser.mod.test-agent\""},
});
constexpr int kMostParents = 64;

struct Process {
  pid_t parent;
  uid_t user;
};
std::optional<Process> ReadProcess(pid_t pid) {
  std::array<int, 4> name = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  kinfo_proc info = {};
  size_t size = sizeof(info);
  if (sysctl(name.data(), name.size(), &info, &size, nullptr, 0) != 0 || size != sizeof(info) ||
      info.kp_proc.p_pid != pid || info.kp_proc.p_stat == SZOMB) {
    return std::nullopt;
  }
  return Process{info.kp_eproc.e_ppid, info.kp_eproc.e_ucred.cr_uid};
}

// Names one run of one program: a process ID can be used again, this can't, and it changes when the process turns into
// another program.
std::optional<audit_token_t> TokenOf(pid_t pid) {
  mach_port_t task = MACH_PORT_NULL;
  if (task_name_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS) {
    return std::nullopt;
  }
  audit_token_t token = {};
  mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
  const kern_return_t result = task_info(task, TASK_AUDIT_TOKEN, reinterpret_cast<task_info_t>(&token), &count);
  mach_port_deallocate(mach_task_self(), task);
  if (result != KERN_SUCCESS || static_cast<pid_t>(token.val[5]) != pid) {
    return std::nullopt;
  }
  return token;
}
bool SameToken(const audit_token_t& one, const audit_token_t& other) {
  return std::ranges::equal(one.val, other.val);
}

base::apple::ScopedCFTypeRef<SecCodeRef> CodeOf(const audit_token_t& token) {
  NSData* data = [NSData dataWithBytes:&token length:sizeof(token)];
  NSDictionary* attributes = @{base::apple::CFToNSPtrCast(kSecGuestAttributeAudit) : data};
  base::apple::ScopedCFTypeRef<SecCodeRef> code;
  SecCodeCopyGuestWithAttributes(nullptr, base::apple::NSToCFPtrCast(attributes), kSecCSDefaultFlags,
                                 code.InitializeInto());
  return code;
}

// Whether the program that's running has this signature. Empty if macOS can't say, such as after an update replaced or
// deleted its file: it may be that program or any other.
std::optional<bool> HasSignature(SecCodeRef code, std::string_view text) {
  base::apple::ScopedCFTypeRef<SecRequirementRef> requirement;
  if (!code || SecRequirementCreateWithString(base::apple::NSToCFPtrCast(base::SysUTF8ToNSString(text)),
                                              kSecCSDefaultFlags, requirement.InitializeInto()) != errSecSuccess) {
    return std::nullopt;
  }
  switch (SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement.get())) {
    case errSecSuccess:
      return true;
    case errSecCSReqFailed:
    case errSecCSUnsigned:
      return false;
    default:
      return std::nullopt;
  }
}

// The requirement for the `arcmod` in this app: its hash, from this app's own signature. Not from the file, which any
// program of this user can replace. The kernel knows this process's hash, that covers the seal (CodeResources), and the seal
// has the hash of arcmod. Empty if any of it doesn't match.
std::string ReadArcModRequirement() {
  base::apple::ScopedCFTypeRef<SecCodeRef> self;
  base::apple::ScopedCFTypeRef<SecStaticCodeRef> app;
  base::apple::ScopedCFTypeRef<CFDictionaryRef> info;
  base::apple::ScopedCFTypeRef<CFURLRef> url;
  if (SecCodeCopySelf(kSecCSDefaultFlags, self.InitializeInto()) != errSecSuccess ||
      SecCodeCheckValidity(self.get(), kSecCSDefaultFlags, nullptr) != errSecSuccess ||
      SecCodeCopyStaticCode(self.get(), kSecCSDefaultFlags, app.InitializeInto()) != errSecSuccess ||
      SecCodeCopySigningInformation(app.get(), kSecCSInternalInformation, info.InitializeInto()) != errSecSuccess) {
    return std::string();
  }
  // Apple's CodeDirectory (cs_blobs.h). The hashes of the parts beside the code are in front of the code's own.
  NSData* directory = base::apple::ObjCCast<NSData>(base::apple::CFToNSPtrCast(info.get())[@"CodeDirectory"]);
  const base::span<const uint8_t> bytes = base::apple::NSDataToSpan(directory);
  constexpr size_t kSeal = 3;
  constexpr uint8_t kSha256 = 2;
  if (bytes.size() < 44) {
    return std::string();
  }
  const size_t code_hashes = base::U32FromBigEndian(bytes.subspan<16, 4>());
  const size_t parts = base::U32FromBigEndian(bytes.subspan<24, 4>());
  if (parts < kSeal || bytes[36] != crypto::hash::kSha256Size || bytes[37] != kSha256 ||
      code_hashes < kSeal * crypto::hash::kSha256Size || code_hashes > bytes.size()) {
    return std::string();
  }
  NSData* seal = [NSData
      dataWithContentsOfFile:[NSBundle.mainBundle.bundlePath
                                 stringByAppendingPathComponent:@"Contents/_CodeSignature/CodeResources"]];
  if (!std::ranges::equal(crypto::hash::Sha256(base::apple::NSDataToSpan(seal)),
                          bytes.subspan(code_hashes - kSeal * crypto::hash::kSha256Size, crypto::hash::kSha256Size))) {
    return std::string();
  }
  NSDictionary* files = base::apple::ObjCCast<NSDictionary>(
      base::apple::ObjCCast<NSDictionary>([NSPropertyListSerialization propertyListWithData:seal
                                                                                    options:0
                                                                                     format:nil
                                                                                      error:nil])[@"files2"]);
  NSData* hash = base::apple::ObjCCast<NSData>(
      base::apple::ObjCCast<NSDictionary>(files[@"Helpers/arcmod"])[@"cdhash"]);
  return hash.length == 0 ? std::string()
                          : base::StrCat({"cdhash H\"", base::HexEncode(base::apple::NSDataToSpan(hash)), "\""});
}
const std::string& ArcModRequirement() {
  static const base::NoDestructor<std::string> requirement(ReadArcModRequirement());
  return *requirement;
}

// Whether everything that this process can run comes from its own file or from macOS. The hardened runtime should already
// keep other libraries out, but not on a Mac where System Integrity Protection is partly off.
bool RunsOnlyItsOwnCode(pid_t pid) {
  std::array<char, PROC_PIDPATHINFO_MAXSIZE> own = {};
  if (proc_pidpath(pid, own.data(), own.size()) <= 0) {
    return false;
  }
  bool any = false;
  proc_regionwithpathinfo region = {};
  for (uint64_t address = 0;
       proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, sizeof(region)) == sizeof(region);
       address = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size) {
    if ((region.prp_prinfo.pri_protection & VM_PROT_EXECUTE) == 0) {
      continue;
    }
    const std::string_view path(region.prp_vip.vip_path);
    if (path != own.data() && !path.starts_with("/usr/lib/") && !path.starts_with("/System/")) {
      return false;
    }
    any = true;
  }
  return any;
}

// Whether this is the `arcmod` in this app, running with nothing added to it. A copy of it elsewhere has the same hash and
// is the same program, so it counts. Empty if it's that program but may no longer do what it was written to do.
std::optional<bool> IsArcMod(SecCodeRef code, pid_t pid) {
  if (ArcModRequirement().empty()) {
    return false;
  }
  const std::optional<bool> same = HasSignature(code, ArcModRequirement());
  if (!same || !*same) {
    return same;
  }
  base::apple::ScopedCFTypeRef<CFDictionaryRef> info;
  if (SecCodeCopySigningInformation(code, kSecCSSigningInformation | kSecCSDynamicInformation,
                                    info.InitializeInto()) != errSecSuccess) {
    return std::nullopt;
  }
  // The kernel's flags for this process (cs_blobs.h). It keeps "debugged" after the debugger is gone.
  constexpr uint32_t kGetTaskAllow = 0x4;
  constexpr uint32_t kWanted = uint32_t{kSecCodeStatusValid} | uint32_t{kSecCodeSignatureRuntime};
  constexpr uint32_t kUnwanted = uint32_t{kSecCodeStatusDebugged} | kGetTaskAllow;
  NSDictionary* signing = base::apple::CFToNSPtrCast(info.get());
  const uint32_t status =
      base::apple::ObjCCast<NSNumber>(signing[base::apple::CFToNSPtrCast(kSecCodeInfoStatus)]).unsignedIntValue;
  // Entitlements can turn parts of the hardened runtime off. arcmod needs none.
  const NSDictionary* entitlements =
      base::apple::ObjCCast<NSDictionary>(signing[base::apple::CFToNSPtrCast(kSecCodeInfoEntitlementsDict)]);
  if ((status & (kWanted | kUnwanted)) != kWanted || entitlements.count != 0 || !RunsOnlyItsOwnCode(pid)) {
    return std::nullopt;
  }
  return true;
}

bool IsConnection(const socket_fdinfo& socket, const net::IPEndPoint& peer, const net::IPEndPoint& server) {
  if (socket.psi.soi_kind != SOCKINFO_TCP) {
    return false;
  }
  const in_sockinfo& ends = socket.psi.soi_proto.pri_tcp.tcpsi_ini;
  const in_addr_t loopback = htonl(INADDR_LOOPBACK);
  return (ends.insi_vflag & INI_IPV4) != 0 && ends.insi_laddr.ina_46.i46a_addr4.s_addr == loopback &&
         ends.insi_faddr.ina_46.i46a_addr4.s_addr == loopback &&
         ntohs(static_cast<uint16_t>(ends.insi_lport)) == peer.port() &&
         ntohs(static_cast<uint16_t>(ends.insi_fport)) == server.port();
}

// What a look-up found, or why it can't tell.
template <typename T>
using Found = base::expected<T, std::string>;
base::unexpected<std::string> Doubt(std::string_view reason, pid_t pid = 0) {
  return base::unexpected(pid ? base::StrCat({reason, ", process ", base::NumberToString(pid)}) : std::string(reason));
}

struct Owner {
  pid_t pid;
  // The socket closes when the process turns into another program. One that was opened before the process turned into this
  // program doesn't, or it would be gone.
  bool closes_on_exec;
  // It has the connection more than once, as a shell does.
  bool has_copies;
  bool operator==(const Owner&) const = default;
};

// The one process of this user that has the connection's other end open. A doubt if there's another one, also when the
// socket is only on its way to it (SCM_RIGHTS) and the owner has no copy of its own, or if a process doesn't let us see what
// it has open. One that has quit meanwhile doesn't count.
Found<Owner> OnlyOwner(const net::IPEndPoint& peer, const net::IPEndPoint& server) {
  const uint32_t user = geteuid();
  const int size = proc_listpids(PROC_UID_ONLY, user, nullptr, 0);
  if (size <= 0) {
    return Doubt("no list of processes");
  }
  // Room for the ones that start meanwhile.
  std::vector<pid_t> pids(static_cast<size_t>(size) / sizeof(pid_t) + 64);
  const int filled = proc_listpids(PROC_UID_ONLY, user, pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
  if (filled <= 0) {
    return Doubt("no list of processes");
  }
  pids.resize(static_cast<size_t>(filled) / sizeof(pid_t));

  std::optional<Owner> owner;
  bool shared = false;
  int waits = 0;
  for (const pid_t pid : pids) {
    if (pid <= 0 || pid == getpid()) {
      continue;
    }
    // Both calls give 0 for an error, but reading also does for a process with nothing open.
    std::vector<proc_fdinfo> files;
    int read = 0;
    while (true) {
      errno = 0;
      const int needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nullptr, 0);
      files.resize(static_cast<size_t>(std::max(needed, 0)) / sizeof(proc_fdinfo) + 32);
      read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, files.data(), static_cast<int>(files.size() * sizeof(proc_fdinfo)));
      const int error = errno;
      if (read > 0 || error == 0 || !ReadProcess(pid)) {
        break;
      }
      // One that's quitting can't be read, but is still in the list for a moment. All of them together get 0.2 seconds.
      if (error != ESRCH || ++waits > 20) {
        return Doubt(base::StrCat({"can't see what's open, error ", base::NumberToString(error)}), pid);
      }
      base::PlatformThread::Sleep(base::Milliseconds(10));
    }
    if (read <= 0) {
      continue;
    }
    files.resize(static_cast<size_t>(read) / sizeof(proc_fdinfo));
    for (const proc_fdinfo& file : files) {
      socket_fdinfo socket = {};
      if (file.proc_fdtype != PROX_FDTYPE_SOCKET ||
          proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) != sizeof(socket) ||
          !IsConnection(socket, peer, server)) {
        continue;
      }
      if (owner && owner->pid != pid) {
        return Doubt(base::StrCat({"shared with ", base::NumberToString(owner->pid)}), pid);
      }
      shared = shared || (socket.pfi.fi_status & PROC_FP_SHARED) != 0;
      owner = Owner{pid, (socket.pfi.fi_status & PROC_FP_CLEXEC) != 0, owner.has_value()};
    }
  }
  if (!owner) {
    return Doubt("nobody has the connection");
  }
  if (shared && !owner->has_copies) {
    return Doubt("on its way to another process", owner->pid);
  }
  return *owner;
}

}  // namespace

bool IsValidationBuild() {
  static const bool validation =
      [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"company.thebrowser.Browser.mod.validation"] &&
      base::CommandLine::ForCurrentProcess()->HasSwitch(os_crypt::switches::kUseMockKeychain);
  return validation;
}

base::span<const AgentApp> KnownAgentApps() {
  const base::span<const AgentApp> all(kApps);
  return IsValidationBuild() ? all : all.first(all.size() - 1);
}

namespace {
// Null if it is certain that no known app has the connection.
Found<const AgentApp*> LookUp(const net::IPEndPoint& peer, const net::IPEndPoint& server) {
  const net::IPAddress loopback = net::IPAddress::IPv4Localhost();
  if (peer.address() != loopback || server.address() != loopback) {
    return nullptr;
  }
  const Found<Owner> owner = OnlyOwner(peer, server);
  if (!owner.has_value()) {
    return base::unexpected(owner.error());
  }
  pid_t pid = owner->pid;
  std::optional<Process> process = ReadProcess(pid);
  std::optional<audit_token_t> token = TokenOf(pid);
  const std::optional<audit_token_t> owner_token = token;
  // The nearest one counts: with an agent that another one started, it's the agent that's asking.
  const AgentApp* found = nullptr;
  for (int parents = 0; !found; ++parents) {
    if (!process || !token || parents > kMostParents) {
      return Doubt(parents > kMostParents ? "too many parents" : "can't read the process", pid);
    }
    const base::apple::ScopedCFTypeRef<SecCodeRef> code = CodeOf(*token);
    for (const AgentApp& app : KnownAgentApps()) {
      if (app.is_arcmod() && parents > 0) {
        continue;  // what arcmod starts isn't arcmod
      }
      const std::optional<bool> is_app =
          app.is_arcmod() ? IsArcMod(code.get(), pid) : HasSignature(code.get(), app.requirement);
      // With a doubt, going on to its parents could name the wrong one. And a connection that arcmod was started with
      // may have somebody else's commands in it already.
      if (!is_app) {
        return Doubt("macOS can't check the program, or something was added to it", pid);
      }
      if (*is_app && app.is_arcmod() && (!owner->closes_on_exec || owner->has_copies)) {
        return Doubt("arcmod was started with the connection, or has a copy", pid);
      }
      if (*is_app) {
        found = &app;
      }
    }
    if (found || process->parent <= 1) {
      break;
    }
    const std::optional<Process> parent = ReadProcess(process->parent);
    if (!parent) {
      return Doubt("can't read the parent", process->parent);
    }
    if (parent->user != geteuid()) {
      break;  // such as a terminal's login, which runs as root; agents run as the user
    }
    const std::optional<audit_token_t> parent_token = TokenOf(process->parent);
    // Still the same child with the same parent? Then the token read in between belongs to that parent.
    const std::optional<Process> again = ReadProcess(pid);
    const std::optional<audit_token_t> token_again = TokenOf(pid);
    if (!again || again->parent != process->parent || !token_again || !SameToken(*token, *token_again)) {
      return Doubt("became another program", pid);
    }
    pid = process->parent;
    process = parent;
    token = parent_token;
  }
  // The connection didn't change hands meanwhile, and the process that has it is still the same program.
  if (found) {
    const Found<Owner> now = OnlyOwner(peer, server);
    if (!now.has_value()) {
      return base::unexpected(now.error());
    }
    if (*now != *owner) {
      return Doubt("changed hands", now->pid);
    }
    const std::optional<audit_token_t> token_after = TokenOf(owner->pid);
    if (!token_after || !SameToken(*owner_token, *token_after)) {
      return Doubt("became another program", owner->pid);
    }
  }
  return found;
}
}  // namespace

const AgentApp* FindAgentApp(const net::IPEndPoint& peer, const net::IPEndPoint& server) {
  // Some doubts pass by themselves: a program that starts another one shares its connections with it for a moment. Each try
  // checks everything again.
  constexpr int kTries = 5;
  const base::ScopedBlockingCall waits(FROM_HERE, base::BlockingType::WILL_BLOCK);
  for (int i = 1;; ++i) {
    const Found<const AgentApp*> found = LookUp(peer, server);
    if (found.has_value()) {
      return *found;
    }
    LOG_IF(ERROR, IsValidationBuild()) << "Arc: can't tell who connects, try " << i << ": " << found.error();
    if (i == kTries) {
      return nullptr;
    }
    base::PlatformThread::Sleep(base::Milliseconds(200));
  }
}

void ReadOwnArcMod() {
  ArcModRequirement();
}

}  // namespace arc
