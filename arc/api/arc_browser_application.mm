// Copyright 2026 ArcMod. ArcBrowserApplicationConfiguration and ArcBrowserApplication: the engine's
// entry point for Arc's app. Bootstraps Chrome's browser process inside the app's own NSApplication
// (initialize:) and runs its main loop (run). Methods not implemented here fall back to the logging
// stubs in arc_api_stubs.mm.

#import <AppKit/AppKit.h>

#import "arc/api/arc_internal.h"

#include <errno.h>
#include <sys/stat.h>

#include <string>
#include <vector>

#include "base/check.h"
#include "base/command_line.h"
#include "base/files/file_path.h"
#include "base/files/file_util.h"
#include "base/functional/bind.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_util.h"
#include "base/strings/sys_string_conversions.h"
#include "base/task/sequenced_task_runner.h"
#include "chrome/app/chrome_main.h"
#include "chrome/browser/lifetime/application_lifetime.h"
#include "chrome/common/chrome_switches.h"
#include "components/keep_alive_registry/keep_alive_types.h"
#include "components/keep_alive_registry/scoped_keep_alive.h"
#include "components/os_crypt/common/os_crypt_switches.h"
#include "components/ui_devtools/switches.h"
#include "components/version_info/version_info.h"
#include "content/public/common/content_switches.h"

#define ARC_EXPORT __attribute__((visibility("default")))

@protocol ArcBrowserApplicationDelegate <NSObject>
- (void)didInitializeBrowserProcess;
- (void)didConnectToNetworkProcess;
- (void)didReceiveGPUInfoUpdate:(BOOL)available;
- (void)didQuitRunLoop;
@end

ARC_EXPORT @interface ArcBrowserApplicationConfiguration : NSObject
@end

@implementation ArcBrowserApplicationConfiguration {
  int _argc;
  NSArray<NSString*>* _argv;
  NSString* _profilePath;
  NSUInteger _applicationID;
  BOOL _isProduction;
  NSUInteger _sessionRestorationPolicy;
  BOOL _shouldLoadAllProfilesAtStartup;
  BOOL _quitRunLoopOnTermination;
  NSString* _userDefaultsSuiteName;
}

- (instancetype)init:(int)argc
                                argv:(NSArray<NSString*>*)argv
                         profilePath:(NSString*)profilePath
                       applicationID:(NSUInteger)applicationID
                        isProduction:(BOOL)isProduction
            sessionRestorationPolicy:(NSUInteger)sessionRestorationPolicy
      shouldLoadAllProfilesAtStartup:(BOOL)shouldLoadAllProfilesAtStartup
            quitRunLoopOnTermination:(BOOL)quitRunLoopOnTermination
               userDefaultsSuiteName:(NSString*)userDefaultsSuiteName {
  if ((self = [super init])) {
    _argc = argc;
    _argv = [argv copy];
    _profilePath = [profilePath copy];
    _applicationID = applicationID;
    _isProduction = isProduction;
    _sessionRestorationPolicy = sessionRestorationPolicy;
    _shouldLoadAllProfilesAtStartup = shouldLoadAllProfilesAtStartup;
    _quitRunLoopOnTermination = quitRunLoopOnTermination;
    _userDefaultsSuiteName = [userDefaultsSuiteName copy];
  }
  return self;
}

- (int)argc {
  return _argc;
}
- (NSArray<NSString*>*)argv {
  return _argv;
}
- (NSString*)profilePath {
  return _profilePath;
}
- (NSUInteger)applicationID {
  return _applicationID;
}
- (BOOL)isProduction {
  return _isProduction;
}
- (NSUInteger)sessionRestorationPolicy {
  return _sessionRestorationPolicy;
}
- (BOOL)shouldLoadAllProfilesAtStartup {
  return _shouldLoadAllProfilesAtStartup;
}
- (BOOL)quitRunLoopOnTermination {
  return _quitRunLoopOnTermination;
}
- (NSString*)userDefaultsSuiteName {
  return _userDefaultsSuiteName;
}

@end

// The extensions package can be omitted from a focused build. Its strong
// definition replaces this no-op whenever that package is linked.
namespace arc {
__attribute__((weak)) void InstallExtensionProfileInitializationHook() {}
}

namespace {

// The app's ArcBrowserApplicationDelegate (ADKApplication), held weakly like Arc's engine does.
__weak id<ArcBrowserApplicationDelegate> g_delegate;

// argv for Chrome. CommandLine copies it, but the process title code keeps the pointers.
std::vector<std::string>& ArgvStorage() {
  static base::NoDestructor<std::vector<std::string>> storage;
  return *storage;
}

// Keeps the browser running while Arc's app owns the process, as Chrome's AppController does on the Mac
// (which host mode skips). Released by -quit.
std::unique_ptr<ScopedKeepAlive>& AppKeepAlive() {
  static base::NoDestructor<std::unique_ptr<ScopedKeepAlive>> keep_alive;
  return *keep_alive;
}

// Chromium's own reader decides what's a switch: it also takes one dash and spaces.
bool HasSwitch(const std::vector<std::string>& args, const std::string& name) {
  return base::CommandLine(args).HasSwitch(name);
}
bool IsSwitch(const std::string& arg, const std::string& name) {
  return HasSwitch({std::string(), arg}, name);
}

// Adds |feature| to --<switch_name>=... Given twice, only the last one counts for Chromium, so there's one afterwards.
// It drops a list with a character outside ASCII, and a feature named twice is as its first mention says.
void AppendFeatures(std::vector<std::string>& args, const std::string& switch_name, const std::string& feature) {
  const std::string given = base::CommandLine(args).GetSwitchValueASCII(switch_name);
  std::erase_if(args, [&](const std::string& arg) { return IsSwitch(arg, switch_name); });
  args.push_back("--" + switch_name + "=" + feature + (given.empty() ? "" : "," + given));
}

// Whether `given` is the app's own folder, also through a link, "..", another case of letters or
// /System/Volumes/Data. True as well if that can't be told.
bool IsOwnFolder(const base::FilePath& given, const base::FilePath& own) {
  // Chromium does so in a moment. If both name the same new folder, now both exist.
  base::CreateDirectory(given);
  struct stat a, b;
  if (stat(given.value().c_str(), &a) != 0) {
    return true;
  }
  if (stat(own.value().c_str(), &b) != 0) {
    return errno != ENOENT;
  }
  return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

// With the debugging port or pipe, any program that starts the app could use every signed-in session, and nobody is
// asked. Chrome refuses them on its default folder too. --enable-ui-devtools can click in Chromium's dialogs, also in
// the one that asks about a connection, so it goes for every folder. With the test Keychain's key, the person's logins
// can't be read.
void RemoveDebuggingSwitches(std::vector<std::string>& args, bool own_folder) {
  if (HasSwitch(args, os_crypt::switches::kUseMockKeychain)) {
    return;
  }
  const size_t removed = std::erase_if(args, [own_folder](const std::string& arg) {
    return IsSwitch(arg, ui_devtools::switches::kEnableUiDevTools) ||
           (own_folder &&
            (IsSwitch(arg, switches::kRemoteDebuggingPort) || IsSwitch(arg, switches::kRemoteDebuggingPipe)));
  });
  if (removed) {
    LOG(ERROR) << "Ignored --remote-debugging-port, --remote-debugging-pipe or --enable-ui-devtools: any program could "
                  "use your logins without asking. Turn on chrome://inspect/#remote-debugging instead, which asks you.";
  }
}

}  // namespace

id ArcBrowserApplicationDelegateObject() {
  return g_delegate;
}

ARC_EXPORT @interface ArcBrowserApplication : NSObject
@end

@implementation ArcBrowserApplication

- (instancetype)init {
  return [self init:nil];
}

- (instancetype)init:(id<ArcBrowserApplicationDelegate>)delegate {
  if ((self = [super init])) {
    if (delegate) {
      g_delegate = delegate;
    }
  }
  return self;
}

// Starts Chrome's browser process inside the app's NSApplication: command line, content and browser
// initialization (profiles included), but not the main loop. Returns 0 on success.
- (NSInteger)initialize:(ArcBrowserApplicationConfiguration*)config {
  std::vector<std::string>& args = ArgvStorage();
  args.clear();
  for (NSString* arg in config.argv) {
    const std::string text = base::SysNSStringToUTF8(arg);
    // Chromium reads no switch after this, so also none of those below.
    if (base::TrimWhitespaceASCII(text, base::TRIM_ALL) == "--") {
      break;
    }
    args.push_back(text);
  }
  if (args.empty()) {
    args.push_back(base::SysNSStringToUTF8(NSBundle.mainBundle.executablePath));
  }
  // Arc's app owns windows, menus and the app delegate; Chrome must not open its own.
  args.push_back("--arcmod-host-app");
  args.push_back("--no-startup-window");
  args.push_back("--no-first-run");
  // Without this, Chromium deletes cookies without an expiry date at a normal quit, which signs people out.
  args.push_back("--arcmod-session-restoration-policy=" + base::NumberToString(config.sessionRestorationPolicy));
  // Otherwise Chromium loads only the profile used last and those with a window at the last quit, and the app stops when
  // its sidebar uses another one.
  if (config.shouldLoadAllProfilesAtStartup) {
    args.push_back("--arcmod-load-all-profiles");
  }
  // Non-Chrome-branded builds apply testing/variations/fieldtrial_testing_config.json by default,
  // enabling hundreds of unshipped Chrome bot experiments (including PreemptiveSodaDownload, which
  // downloads ~455 MB of SODA speech models on launch and pegs the main thread in component-updater
  // observer callbacks). Match official Chrome / stock Arc by disabling the test-only config unless
  // explicitly requested.
  if (!HasSwitch(args, "enable-field-trial-config")) {
    args.push_back("--disable-field-trial-config");
  }
  // Arc's app sets GOOGLE_DEFAULT_CLIENT_ID/SECRET, which makes Chromium manage Google accounts as Chrome does: at
  // launch it logs out every Google account on the web that has no browser sign-in, and Arc offers no such sign-in.
  // Extensions' chrome.identity.getAuthToken then reports that browser sign-in isn't allowed.
  if (!HasSwitch(args, "allow-browser-signin")) {
    args.push_back("--allow-browser-signin=false");
  }
  // Chrome's code-sign clone protects Chrome's own updater; Arc's app has none.
  AppendFeatures(args, "disable-features", "MacAppCodeSignClone,MacAppCodeSignCloneRenameAsBundle");
  // Arc's engine doesn't expose FedCM (web-features golden), and its account chooser is a views dialog
  // that needs a BrowserView, which Arc's windows don't have.
  AppendFeatures(args, "disable-features", "FedCm");
  // The "use HTTP?" dialog is a views dialog for Chrome's window. Without it, Chromium asks the same question on a
  // full page, as it did in earlier versions.
  AppendFeatures(args, "disable-features", "HttpsFirstDialogUi");
  // The new tab page's footer lives in a BrowserView, and the page CHECKs for it.
  AppendFeatures(args, "disable-features", "NtpFooter");
  // The app keeps running with no windows and opens the next one in the same profile (getBrowserContext:type:), so
  // Chromium mustn't unload a profile when its last window closes; the app crashes if it's gone.
  AppendFeatures(args, "disable-features", "DestroyProfileOnBrowserClose");
  // To save memory, Chromium unloads tabs in the background. By default on a Mac it swaps in a new page object, and the
  // app's wrapper is left with a dead one: the tab stays blank and can't reload. This keeps the same object.
  AppendFeatures(args, "enable-features", "WebContentsDiscard");
  // Free the antialiasing and depth buffers of WebGL pages in hidden tabs, workers' canvases included; a tab gets them
  // back when it's shown. Three hidden 2048x1536 pages held 290 MB of GPU memory instead of 510. Chromium still has
  // these off, in a trial. The costs: buffers are allocated again on return, which can lose the context when memory is
  // short, and a worker that keeps drawing in a hidden tab took 8-10 ms a frame instead of 8. The trial's third feature,
  // WebGLDiscardBackBuffer, stays off: it saved only 20 MB more and can change what pages read back from a canvas.
  AppendFeatures(args, "enable-features", "WebGLDeleteBuffersInBackground,OffscreenCanvasPropagateVisibility");
  // Match Arc's own ArcCore FieldTrialTestingConfig disables (plus unused page-content extraction):
  // stops LiveCaption/SODA component observer churn on launch, Chrome-only UI features (Glic/Lens/
  // ContextualCueing/PageInfo), and background Google service probes that Arc never uses.
  AppendFeatures(args, "disable-features",
                 "LiveCaption,AutofillServerCommunication,"
                 "ContextualCueingV2,ContextualTasks,Glic,Indigo,LensOverlay,BrowsingTopics,"
                 "MerchantTrust,PageInfoAboutThisSite,"
                 "PageInfoAboutThisSiteMoreLangs,TailoredSecurityIntegration,"
                 "AnnotatedPageContentExtraction");
  // A built-in extension, "Gemini in Chrome", with which Google's sites ask whether that feature is there and open it.
  // It loads even with Glic off, and Arc's engine doesn't have it.
  AppendFeatures(args, "disable-features", "ApiGlicPrivate");
  if (config.profilePath.length) {
    // The app passes its Application Support folder; like Arc's engine, keep Chromium's data in "User Data" there.
    const base::FilePath own(
        base::SysNSStringToUTF8([config.profilePath stringByAppendingPathComponent:@"User Data"]));
    const base::FilePath given = base::CommandLine(args).GetSwitchValuePath(switches::kUserDataDir);
    if (given.empty()) {
      args.push_back("--user-data-dir=" + own.value());
    }
    const bool own_folder = given.empty() || IsOwnFolder(given, own);
    if (own_folder) {
      // Chromium reads no existing ("v10") logins or protected settings in a data folder other than its built-in
      // default, so that nobody can start it on a copied profile. The app's own folder is this engine's default, and it
      // holds data that Arc's engine wrote. Others stay protected.
      // The "*" leaves the other feature on, which gets the key.
      AppendFeatures(args, "disable-features", "KeychainKeyProviderUserDataDirProtection,*UseKeychainKeyProvider");
    }
    RemoveDebuggingSwitches(args, own_folder);
  }

  static base::NoDestructor<std::vector<const char*>> argv;
  argv->clear();
  for (const std::string& arg : args) {
    argv->push_back(arg.c_str());
  }
  arc::InstallExtensionProfileInitializationHook();
  arc::InstallLinkOpening();
  arc::InstallNavigationPolicy();
  int exit_code = ChromeMainInitializeHostedBrowser(static_cast<int>(argv->size()), argv->data());
  if (exit_code != 0) {
    LOG(ERROR) << "ArcCore: browser initialization stopped with exit code " << exit_code;
    return exit_code;
  }
  // The app expects these once the main loop runs.
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE, base::BindOnce(^{
                                                             [g_delegate didInitializeBrowserProcess];
                                                             [g_delegate didConnectToNetworkProcess];
                                                           }));
  return 0;
}

// Runs the browser's main loop until quit, then shuts the browser down.
- (NSInteger)run {
  // Created here rather than in -initialize: so it lands after the app's observers are registered, as in
  // Arc's engine (its keep-alive crash key is reported from inside -run).
  AppKeepAlive() =
      std::make_unique<ScopedKeepAlive>(KeepAliveOrigin::APP_CONTROLLER, KeepAliveRestartOption::DISABLED);
  int exit_code = ChromeMainRunHostedBrowser();
  [g_delegate didQuitRunLoop];
  return exit_code;
}

// Releases Arc's application keep-alive; Chromium ends -run once its remaining
// keep-alives permit shutdown.
- (void)quit {
  AppKeepAlive().reset();
}

- (NSString*)version {
  return base::SysUTF8ToNSString(std::string(version_info::GetVersionNumber()));
}

// Chromium 156 only reports encryption availability asynchronously (OSCryptAsync's Encryptor), but the
// app asks synchronously right after initialize:. On NO it says that the logins couldn't be loaded, and only lets the
// person quit. Those who always refuse the Keychain's question could then never use ArcMod, so this stays YES, and
// ArcMod shows an alert of its own when it hears "ArcModKeyUnavailable" (keychain_key_provider.mm).
- (BOOL)isEncryptionAvailable {
  return YES;
}

@end
