// Copyright 2026 ArcMod. Shared internal declarations for the ArcCore layer. See arc/ARCHITECTURE.md.

#ifndef ARC_API_ARC_INTERNAL_H_
#define ARC_API_ARC_INTERNAL_H_

#import <AppKit/AppKit.h>

#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "base/auto_reset.h"
#include "base/memory/weak_ptr.h"
#include "base/strings/sys_string_conversions.h"
#include "base/time/time.h"
#include "content/public/common/arc_host_scheme.h"
#include "third_party/skia/include/core/SkColor.h"
#include "url/gurl.h"

#define ARC_EXPORT __attribute__((visibility("default")))

class Profile;
namespace content {
class RenderFrameHost;
class WebContents;
}
namespace arcmod {
struct AppBrowser;
}

// ---- Conversions --------------------------------------------------------------------------------

inline NSString* ArcNSString(std::string_view s) {
  return base::SysUTF8ToNSString(std::string(s));
}
inline NSString* ArcNSString(std::u16string_view s) {
  return base::SysUTF16ToNSString(std::u16string(s));
}
inline std::string ArcUTF8(NSString* s) {
  return s ? base::SysNSStringToUTF8(s) : std::string();
}
inline std::u16string ArcUTF16(NSString* s) {
  return s ? base::SysNSStringToUTF16(s) : std::u16string();
}
// URLs cross the boundary as NSString or NSURL depending on the method; check the type encoding/metadata.
inline NSURL* ArcNSURL(const GURL& url) {
  return url.is_valid() ? [NSURL URLWithString:ArcNSString(url.spec())] : nil;
}
// A page's address as the app shows it: arc://settings for chrome://settings. Arc's engine does this to the
// URL of a page's web contents (0x44972d0). The engine itself only ever holds chrome:.
inline NSURL* ArcPageNSURL(const GURL& url) {
  return url.SchemeIs(content::kChromeUIScheme)
      ? ArcNSURL(GURL("arc" + url.spec().substr(url.scheme().size()))) : ArcNSURL(url);
}
// The app's URLs, with arc: turned back into chrome:. It passes a page's own address back for its favicon,
// permissions, cookies and as a link's initiator, and opens built-in pages by arc: itself.
inline GURL ArcGURL(id url) {
  if ([url isKindOfClass:[NSURL class]]) {
    return content::ArcHostURLToChromeURL(GURL(ArcUTF8([url absoluteString])));
  }
  return [url isKindOfClass:[NSString class]] ? content::ArcHostURLToChromeURL(GURL(ArcUTF8(url))) : GURL();
}
inline NSDate* ArcNSDate(base::Time t) {
  return t.is_null() ? nil : [NSDate dateWithTimeIntervalSince1970:t.InSecondsFSinceUnixEpoch()];
}
inline base::Time ArcTime(NSDate* d) {
  return d ? base::Time::FromSecondsSinceUnixEpoch(d.timeIntervalSince1970) : base::Time();
}

// ---- ArcColor (arc_browser_context.mm) ------------------------------------------------------------

ARC_EXPORT @interface ArcColor : NSObject
- (instancetype)initWithR:(uint8_t)r g:(uint8_t)g b:(uint8_t)b a:(uint8_t)a;
+ (instancetype)colorWithSkColor:(SkColor)color;
- (SkColor)skColor;
@end

// ---- Profiles (arc_browser_context.mm) ------------------------------------------------------------

ARC_EXPORT @interface ArcBrowserContextID : NSObject
- (instancetype)initWithDirectoryBasename:(NSString*)basename isIncognito:(BOOL)isIncognito;
@property(nonatomic, readonly, copy) NSString* directoryBasename;
@property(nonatomic, readonly) BOOL isIncognito;
@end

@class ArcWebContents;
ARC_EXPORT @interface ArcBrowserContext : NSObject
// The one wrapper for |profile| (created on first use, owned by the profile's user data).
+ (instancetype)wrapperForProfile:(Profile*)profile;
// nullptr once the profile is gone.
- (Profile*)profile;
// The profile to open a window in. An incognito context whose profile went away with its last window gets a new one.
- (Profile*)profileForNewBrowser;
// Pages without a window, closed when the profile goes away.
- (void)trackOwnedContents:(ArcWebContents*)contents;
// Those of them that belong in a window look for one again. For when a new one is ready.
- (void)returnOwnedContentsToBrowsers __attribute__((objc_direct));
- (void)closeLater:(std::unique_ptr<content::WebContents>)contents;
@property(nonatomic, readonly) ArcBrowserContextID* id;
// Per-profile service wrapper of |className| (preferences, history, ...), created once.
- (id)serviceNamed:(NSString*)className;
@end

// Services returned by -serviceNamed: that implement -initWithArcBrowserContext:(ArcBrowserContext*) are created
// with it (the wrapper is held weakly by convention; the context owns the service).

// Profile of an ArcBrowserContext argument, or nullptr.
inline Profile* ArcProfileFrom(id context) {
  return [context isKindOfClass:[ArcBrowserContext class]] ? [(ArcBrowserContext*)context profile] : nullptr;
}

// ---- core (arc_browser.mm) -----------------------------------------------------------------------

class BrowserWindowInterface;
class SessionID;
ARC_EXPORT @interface ArcSessionID : NSObject
- (instancetype)initWithID:(NSInteger)identifier;
- (instancetype)initWithSessionId:(const SessionID*)identifier;
@property(nonatomic, readonly) NSInteger identifier;
@end

ARC_EXPORT @interface ArcBrowser : NSObject
+ (instancetype)wrapperForBrowser:(BrowserWindowInterface*)browser;
- (BrowserWindowInterface*)browser;
- (void)setDelegate:(id)delegate;
- (void)setWindow:(NSWindow*)window;
@property(nonatomic, copy) NSString* windowIdentifier;
// In an incognito window: whether the app opens new tabs here, and not in the window's browser for another profile.
@property(nonatomic) BOOL takesNewTabs;
// The app opened the window for an agent.
@property(nonatomic) BOOL openedForAgent;
// Adds or moves a page to this browser, or keeps it until that's possible.
- (void)takePage:(ArcWebContents*)page active:(BOOL)active __attribute__((objc_direct));
// Whether it still is going to add |page|.
- (BOOL)isKeeping:(ArcWebContents*)page __attribute__((objc_direct));
// Adds a page later than the app asked for it.
- (void)takeLatePage:(ArcWebContents*)page __attribute__((objc_direct));
// The browser of the window that shows a page, or |intended| if there is none.
+ (ArcBrowser*)browserForWindow:(NSWindow*)window profile:(Profile*)profile intended:(ArcBrowser*)intended __attribute__((objc_direct));
@end

// ---- Internal events between packages (lead-owned) ---------------------------------------------------
// Posted on the main thread to [NSNotificationCenter defaultCenter] by the owning package; any package may
// observe. Packages add events here through the lead, never by editing another package's files.

// core: an ArcBrowser got its app delegate (-setDelegate:, non-nil). object: the ArcBrowser.
inline NSString* const kArcBrowserDidSetDelegateNotification = @"ArcBrowserDidSetDelegate";
// core: a browser's tab strip changed (insert, remove, replace, move, activate) or a tab's URL/title/loading
// state changed. object: the ArcBrowser. userInfo: @"webContents" (ArcWebContents, if one tab), @"change"
// (NSString: "inserted", "removed", "replaced", "moved", "activated", "updated").
inline NSString* const kArcBrowserTabsChangedNotification = @"ArcBrowserTabsChanged";
// core: an ArcBrowser is about to close (its Browser is going away). object: the ArcBrowser.
inline NSString* const kArcBrowserWillCloseNotification = @"ArcBrowserWillClose";

// ---- Cross-package entry points (lead-owned declarations) ---------------------------------------
// Called by core; defined by the named package. Packages that can be absent get a weak no-op default in
// the caller's file so the framework always links.

// sessions: an ArcBrowser was created (end of core's initializer).
void ArcSessionsBrowserCreated(ArcBrowser* browser);
// sessions: core is about to report a newly inserted tab; YES means sessions already reported it as a
// restore (browser:didRestoreWebContents:...) and core must not send didCreateNewWebContents.
BOOL ArcSessionsDidInsertWebContents(ArcBrowser* browser, content::WebContents* contents);

// extensions: bind the regular-profile observer hook before Chrome initializes
// profiles. Binding itself needs no initialized Chrome globals or UI task runner.
namespace arc {
// Where a copy of a page goes, kept while it waits for its browser.
struct CopyPlace {
  base::WeakPtr<content::WebContents> source;
  base::WeakPtr<content::WebContents> opener;
};
void InstallExtensionProfileInitializationHook();
// Tells the app about browsing data that was deleted just before it quit last time. Does nothing if there is none.
void TellOfUnfinishedClearingSoon(Profile* profile);
// Whether a browser is closing: it's gone, closes its pages, or asks them whether it may close. Asking can take a while,
// and can still be cancelled.
bool IsClosing(BrowserWindowInterface* browser);
// Someone changed a form or text in the frame's document, or sends the one form they changed there (arc_window_pages.mm).
void MarkFormChanged(content::RenderFrameHost* frame);
void MarkChangedFormSent(content::RenderFrameHost* frame);
// Makes |browser| answer again for a page in its tab strip, if no browser or another one does. Returns whether it did.
bool RestoreBrowserDelegate(content::WebContents* contents, BrowserWindowInterface* browser);
// The app's browsers and their windows' IDs. The window in front first, and in each window the browser whose page it shows,
// or else the one for new tabs.
std::vector<std::pair<BrowserWindowInterface*, std::string>> BrowsersInOrder();
// The same with what else an agent hears about them.
std::vector<arcmod::AppBrowser> BrowsersForAgents();
// Needed for that, from the start.
void RememberLastKeyWindow();
// Held while the app opens a window that must not take the keyboard, or cover the one in front.
base::AutoReset<bool> KeyboardStaysPut();
// Held while the app itself selects a tab, so that it isn't asked to show the tab it just chose.
base::AutoReset<bool> AppSelectsTab();
// Lets the app decide where links open. Only for a browser hosted by the app.
void InstallLinkOpening();
// Lets the app decide about navigations, and marks the tabs that agents make. Before any page exists: an agent can make
// the first one.
void InstallNavigationPolicy();
}

// The app's ArcBrowserApplicationDelegate (ADKApplication), weak; nil before -[ArcBrowserApplication init:].
id ArcBrowserApplicationDelegateObject();

// ---- app package: import source profiles (implemented in arc/api/arc_app_imports.mm) -----------

// A new ArcImportSourceProfile with |profile|'s values. ArcCore passes a fresh one to each import delegate
// callback. Anything that isn't an ArcImportSourceProfile is returned as is.
id ArcImportSourceProfileCopy(id profile);

// ---- app package: URL loading (implemented in arc/api/arc_app_*.mm) ------------------------------

@class ArcURLLoadConfiguration;
@class ArcURLLoadCancellationToken;
// Starts a URL load like -[ArcBrowserApplication loadUrl:withDelegate:], using |profile|'s network context
// (nullptr: the system network context, as the application-level loader does). Delegate callbacks follow
// ArcURLLoadDelegate. Returns the cancellation token the API returns.
ArcURLLoadCancellationToken* ArcStartURLLoad(Profile* profile, ArcURLLoadConfiguration* configuration, id delegate);
// Cancels a load started by ArcStartURLLoad, like -[ArcBrowserApplication cancelUrlLoad:]. No-op for nil or
// finished loads.
void ArcCancelURLLoad(ArcURLLoadCancellationToken* token);

ARC_EXPORT @interface ArcWebContents : NSObject
+ (instancetype)wrapperForWebContents:(content::WebContents*)contents;
+ (instancetype)createWithProfile:(Profile*)profile configuration:(id)configuration;
// Closes the page if no window has taken it.
- (void)closeIfOwned;
- (content::WebContents*)webContents;
- (std::unique_ptr<content::WebContents>)takeOwnedWebContents;
- (BOOL)foregroundForInsertion;
// The browser the app gave this page to last. A page without one (a preview) is the app's own, and stays without.
- (void)setIntendedBrowser:(ArcBrowser*)browser __attribute__((objc_direct));
- (ArcBrowser*)intendedBrowser __attribute__((objc_direct));
// Set for a copy until a browser has it.
- (void)setCopyPlace:(std::optional<arc::CopyPlace>)place __attribute__((objc_direct));
- (std::optional<arc::CopyPlace>)copyPlace __attribute__((objc_direct));
// The app selected or focused the page before a browser had it.
- (void)setWantsToBeActive:(BOOL)wants __attribute__((objc_direct));
- (BOOL)wantsToBeActive __attribute__((objc_direct));
// Whether the app gave the page to a browser that doesn't have it.
- (BOOL)needsBrowser __attribute__((objc_direct));
- (BOOL)isOnScreen __attribute__((objc_direct));
- (void)fitPageToView __attribute__((objc_direct));
// Gives a page that belongs in a browser but has none back to one.
- (void)returnToBrowser __attribute__((objc_direct));
- (void)returnToBrowserSoon __attribute__((objc_direct));
@end

#endif  // ARC_API_ARC_INTERNAL_H_
