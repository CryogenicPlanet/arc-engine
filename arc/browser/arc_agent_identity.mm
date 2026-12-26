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
#include "base/apple/scoped_cftyperef.h"
#include "base/command_line.h"
#include "base/logging.h"
#include "base/strings/strcat.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/sys_string_conversions.h"
#include "base/threading/platform_thread.h"
#include "base/threading/scoped_blocking_call.h"
#include "base/time/time.h"
#include "base/types/expected.h"
#include "components/os_crypt/common/os_crypt_switches.h"
#include "net/base/ip_endpoint.h"

namespace arc {
namespace {

// Apple's certificate for apps outside the App Store, and the team it was issued to.
#define ARC_DEVELOPER_ID(identifier, team)                                                                   \
  "anchor apple generic and identifier \"" identifier "\" and certificate 1[field.1.2.840.113635.100.6.2.6]" \
  " and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"" team "\""

// Read from the signatures of the official releases (codesign -d -r-). "codex" is the command line program, which also
// starts the tools in the ChatGPT app; that app itself isn't in the list. The last one is for ArcMod's own tests: anyone can
// sign a program that way, so it only counts in the test app.
constexpr auto kApps = std::to_array<AgentApp>({
    {"claude-code", "Claude Code", ARC_DEVELOPER_ID("com.anthropic.claude-code", "Q6L2SF6YDW")},
    {"codex", "Codex", ARC_DEVELOPER_ID("codex", "2DC432GLL2")},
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

// Whether the program that's running has this app's signature. Empty if macOS can't say, such as after an update replaced
// or deleted its file: it may be that app or any other.
std::optional<bool> HasSignature(const audit_token_t& token, const AgentApp& app) {
  NSData* data = [NSData dataWithBytes:&token length:sizeof(token)];
  NSDictionary* attributes = @{base::apple::CFToNSPtrCast(kSecGuestAttributeAudit) : data};
  base::apple::ScopedCFTypeRef<SecCodeRef> code;
  base::apple::ScopedCFTypeRef<SecRequirementRef> requirement;
  if (SecCodeCopyGuestWithAttributes(nullptr, base::apple::NSToCFPtrCast(attributes), kSecCSDefaultFlags,
                                     code.InitializeInto()) != errSecSuccess ||
      SecRequirementCreateWithString(base::apple::NSToCFPtrCast(base::SysUTF8ToNSString(app.requirement)),
                                     kSecCSDefaultFlags, requirement.InitializeInto()) != errSecSuccess) {
    return std::nullopt;
  }
  switch (SecCodeCheckValidity(code.get(), kSecCSDefaultFlags, requirement.get())) {
    case errSecSuccess:
      return true;
    case errSecCSReqFailed:
    case errSecCSUnsigned:
      return false;
    default:
      return std::nullopt;
  }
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

// The one process of this user that has the connection's other end open. A doubt if there are more, or if a process doesn't
// let us see what it has open. One that has quit meanwhile doesn't count.
Found<pid_t> OnlyOwner(const net::IPEndPoint& peer, const net::IPEndPoint& server) {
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

  std::optional<pid_t> owner;
  for (const pid_t pid : pids) {
    if (pid <= 0 || pid == getpid()) {
      continue;
    }
    // Both calls give 0 for an error, but reading also does for a process with nothing open.
    errno = 0;
    const int needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nullptr, 0);
    std::vector<proc_fdinfo> files(static_cast<size_t>(std::max(needed, 0)) / sizeof(proc_fdinfo) + 32);
    const int read =
        proc_pidinfo(pid, PROC_PIDLISTFDS, 0, files.data(), static_cast<int>(files.size() * sizeof(proc_fdinfo)));
    if (read <= 0) {
      if (const int error = errno; error != 0 && ReadProcess(pid)) {
        return Doubt(base::StrCat({"can't see what's open, error ", base::NumberToString(error)}), pid);
      }
      continue;
    }
    files.resize(static_cast<size_t>(read) / sizeof(proc_fdinfo));
    const bool has_it = std::ranges::any_of(files, [&](const proc_fdinfo& file) {
      socket_fdinfo socket = {};
      return file.proc_fdtype == PROX_FDTYPE_SOCKET &&
             proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) == sizeof(socket) &&
             IsConnection(socket, peer, server);
    });
    if (!has_it) {
      continue;
    }
    if (owner) {
      return Doubt(base::StrCat({"shared with ", base::NumberToString(*owner)}), pid);  // no telling who uses it
    }
    owner = pid;
  }
  if (!owner) {
    return Doubt("nobody has the connection");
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
  const Found<pid_t> owner = OnlyOwner(peer, server);
  if (!owner.has_value()) {
    return base::unexpected(owner.error());
  }
  pid_t pid = *owner;
  std::optional<Process> process = ReadProcess(pid);
  std::optional<audit_token_t> token = TokenOf(pid);
  // The nearest one counts: with an agent that another one started, it's the agent that's asking.
  const AgentApp* found = nullptr;
  for (int parents = 0; !found; ++parents) {
    if (!process || !token || parents > kMostParents) {
      return Doubt(parents > kMostParents ? "too many parents" : "can't read the process", pid);
    }
    for (const AgentApp& app : KnownAgentApps()) {
      const std::optional<bool> is_app = HasSignature(*token, app);
      if (!is_app) {
        return Doubt("macOS can't check the signature", pid);  // its parents could be the wrong one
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
  // The connection didn't change hands meanwhile.
  if (found) {
    const Found<pid_t> now = OnlyOwner(peer, server);
    if (!now.has_value()) {
      return base::unexpected(now.error());
    }
    if (*now != *owner) {
      return Doubt("changed hands", *now);
    }
  }
  return found;
}
}  // namespace

const AgentApp* FindAgentApp(const net::IPEndPoint& peer, const net::IPEndPoint& server) {
  // Some doubts pass by themselves. A program that starts another one shares its connections with it for a moment, and one
  // that's quitting can't be read. Each try checks everything again.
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

}  // namespace arc
