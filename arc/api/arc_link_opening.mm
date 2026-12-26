// Copyright 2026 ArcMod. Links and pop-ups that open a new page (arc/browser/link_opening.h).
//
// Recorded on Arc's engine (2026-12-16, Arc 1.168.0): for every link that opens a page, the engine first asks the
// source's navigation delegate, with the disposition Chromium chose. It uses the answer, inserts the page in the
// source's browser, and gives it to the source's UI delegate in the same call. A sized window.open() is asked as a
// pop-up and answered "foreground tab"; a Shift-click is answered 0, because the app opened its own window.
// The page menu's items are asked the same way: new window and incognito window are answered 0, Little Arc (10) too,
// and split view (9) is answered 9.
#include "arc/browser/link_opening.h"

#import "arc/api/arc_internal.h"
#import "arc/browser/arc_navigation.h"

#include <optional>
#include <set>
#include <utility>

#include "base/auto_reset.h"
#include "base/functional/bind.h"
#include "base/functional/callback_helpers.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/browser_window.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface_iterator.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/sessions/core/session_id.h"
#include "content/public/browser/browser_task_traits.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/page_navigator.h"
#include "content/public/browser/web_contents.h"
#include "url/gurl.h"

@interface ArcWebContents (LinkOpening)
- (id)navigationDelegate __attribute__((objc_direct));
- (id)uiDelegate;
@end

// Arc's app delegate.
@protocol ArcIncognitoOpening <NSObject>
@optional
- (void)createNewIncognitoWindow;
@end

@protocol ArcLinkOpeningDelegate <NSObject>
@optional
- (NSInteger)webContents:(ArcWebContents*)contents decidePolicyForNavigationAction:(ArcNavigationAction*)action;
- (void)webContents:(ArcWebContents*)contents
    didCreateNewWebContent:(ArcWebContents*)created
                 targetURL:(NSURL*)url
               disposition:(NSInteger)disposition;
@end

namespace arc {
bool HasCoreWebContentsData(content::WebContents* contents);  // arc_web_contents.mm
Profile* LiveIncognitoProfile(Profile* original);             // arc_browser_context.mm
}

namespace {
using Disposition = ui::mojom::WindowOpenDisposition;

// Places Chromium has no word for: the app puts the new page there itself when it receives the number back.
constexpr NSInteger kArcSplitView = 9;
constexpr NSInteger kArcLittleWindow = 10;

// Arc's numbering leaves out Chromium's "singleton tab". These were seen in recordings.
NSInteger ToArc(Disposition disposition) {
  switch (disposition) {
    case Disposition::kCurrentTab: return 1;
    case Disposition::kNewForegroundTab: return 2;
    case Disposition::kNewBackgroundTab: return 3;
    case Disposition::kNewWindow: return 5;
    case Disposition::kNewPopup: return 6;
    case Disposition::kOffTheRecord: return 8;
    default: return 0;
  }
}

std::optional<Disposition> FromArc(NSInteger disposition) {
  switch (disposition) {
    case 0: return Disposition::kIgnoreAction;
    case 1: return Disposition::kCurrentTab;
    case 2: return Disposition::kNewForegroundTab;
    case 3: return Disposition::kNewBackgroundTab;
    case 5: return Disposition::kNewWindow;
    case 6: return Disposition::kNewPopup;
    case kArcSplitView:
    case kArcLittleWindow: return Disposition::kNewForegroundTab;
    default: return std::nullopt;
  }
}

class LinkOpener final : public arcmod::LinkOpenHost {
 public:
  static LinkOpener& Get() {
    static base::NoDestructor<LinkOpener> opener;
    return *opener;
  }

  Decision DecideLink(content::WebContents* source, const GURL& url, Disposition disposition,
                      bool from_window_open) override {
    if (decided_) { return *std::exchange(decided_, std::nullopt); }
    // Before the question: the app shows its alert, or opens the other app, while it answers.
    if (arc::AgentMayNotOpen(source, url)) { return {Disposition::kIgnoreAction}; }
    // Chromium's own split view (Cmd-Option-click) doesn't exist in Arc; the app has one and reads the keys itself.
    // Arc's engine asked those as background tabs (3), so the swap comes before the question.
    if (disposition == Disposition::kNewSplitView) { disposition = Disposition::kNewBackgroundTab; }
    const NSInteger asked = std::exchange(place_, std::nullopt).value_or(ToArc(disposition));
    const bool incognito = disposition == Disposition::kOffTheRecord;
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:source];
    id<ArcLinkOpeningDelegate> delegate = [owner navigationDelegate];
    if (![delegate respondsToSelector:@selector(webContents:decidePolicyForNavigationAction:)]) {
      return {incognito ? Disposition::kIgnoreAction : disposition};
    }
    const NSInteger answer = [delegate webContents:owner
        decidePolicyForNavigationAction:arc::CreateNavigationAction(url, source->GetLastCommittedURL(),
                                                                    asked, from_window_open ? 4 : 0)];
    // Arc opens its own incognito window and answers 0. Any other answer would put the link in a normal window or in
    // a Chrome one, so it opens nothing.
    if (incognito) {
      LOG_IF(ERROR, answer) << "Arc: no incognito window for a link, answer " << answer;
      return {Disposition::kIgnoreAction};
    }
    const auto chosen = FromArc(answer);
    LOG_IF(ERROR, !chosen) << "Arc: unknown link destination " << answer;
    return {chosen.value_or(disposition), chosen ? answer : 0};
  }

  base::ScopedClosureRunner WillOpenLink() override {
    ++opening_;
    return base::ScopedClosureRunner(base::BindOnce([](int* opening) { --*opening; }, base::Unretained(&opening_)));
  }

  void DidOpenLink(content::WebContents* source, content::WebContents* opened, const GURL& url,
                   const Decision& decision) override {
    arc::MarkOpenedFrom(source, opened);
    // Chromium moves some pages to another profile, such as settings from an incognito window. The source must not
    // get those.
    if (opened->GetBrowserContext() != source->GetBrowserContext()) {
      arc::ReportPageFromUnmanagedSource(opened);
      return;
    }
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:source];
    ArcWebContents* created = [ArcWebContents wrapperForWebContents:opened];
    id<ArcLinkOpeningDelegate> delegate = [owner uiDelegate];
    if ([delegate respondsToSelector:@selector(webContents:didCreateNewWebContent:targetURL:disposition:)]) {
      [delegate webContents:owner didCreateNewWebContent:created targetURL:ArcNSURL(url)
                disposition:decision.answer ? decision.answer : ToArc(decision.disposition)];
    } else {
      arc::ReportPageFromUnmanagedSource(opened);
    }
  }

  void OpenIn(Place place, content::WebContents* source, const content::OpenURLParams& params) override {
    place_ = place == Place::kSplitView ? kArcSplitView : kArcLittleWindow;
    source->OpenURL(params, {});
    place_.reset();
  }

  Profile* GetIncognitoProfile(Profile* profile) override {
    return arc::LiveIncognitoProfile(profile->GetOriginalProfile());
  }

  // The app opens the window, its sidebar and the page before it answers (recorded 2026-12-16), so the new browser is
  // there when the call returns. It has to be asked by a page it knows, as for a link, and by the one in front:
  // another page gets no window.
  BrowserWindowInterface* OpenWindow(Profile* profile, const GURL& url) override {
    const bool incognito = profile->IsOffTheRecord();
    content::WebContents* source = nullptr;
    std::set<SessionID> before;
    ForEachCurrentBrowserWindowInterfaceOrderedByActivation([&](BrowserWindowInterface* browser) {
      before.insert(browser->GetSessionID());
      const bool usable = browser->GetProfile() == profile ||
                          (incognito && browser->GetProfile()->GetOriginalProfile() == profile->GetOriginalProfile());
      if (source || !usable || browser->IsDeleteScheduled()) { return true; }
      content::WebContents* page = browser->GetTabStripModel()->GetActiveWebContents();
      if (arc::HasCoreWebContentsData(page) && [[ArcWebContents wrapperForWebContents:page] navigationDelegate]) {
        source = page;
      }
      return true;
    });
    if (!source) { return nullptr; }
    const auto weak_profile = profile->GetWeakPtr();
    DecideLink(source, url, incognito ? Disposition::kOffTheRecord : Disposition::kNewWindow, false);
    BrowserWindowInterface* opened = nullptr;
    ForEachCurrentBrowserWindowInterfaceOrderedByActivation([&](BrowserWindowInterface* browser) {
      if (!before.contains(browser->GetSessionID()) && weak_profile && browser->GetProfile() == profile) {
        opened = browser;
      }
      return !opened;
    });
    LOG_IF(ERROR, !opened) << "Arc: the app opened no window for an extension";
    return opened;
  }

  // As File > New Incognito Window. The window and its browsers are there when the app's method returns.
  BrowserWindowInterface* OpenIncognitoWindowForAgent() override {
    id<ArcIncognitoOpening> app = (id<ArcIncognitoOpening>)NSApp.delegate;
    if (![app respondsToSelector:@selector(createNewIncognitoWindow)]) { return nullptr; }
    std::set<SessionID> before;
    for (const auto& [browser, window] : arc::BrowsersInOrder()) { before.insert(browser->GetSessionID()); }
    {
      const base::AutoReset<bool> keyboard = arc::KeyboardStaysPut();
      [app createNewIncognitoWindow];
    }
    BrowserWindowInterface* opened = nullptr;
    for (const auto& [browser, window] : arc::BrowsersInOrder()) {
      if (before.contains(browser->GetSessionID()) || !browser->GetProfile()->IsOffTheRecord()) { continue; }
      [ArcBrowser wrapperForBrowser:browser].openedForAgent = YES;
      opened = opened ? opened : browser;
    }
    return opened;
  }

  // If the app first hears about it from the closing pages, it opens a new page in the closing window.
  bool CloseWindow(BrowserWindowInterface* browser) override {
    auto* drawn_by = browser ? static_cast<BrowserWindow*>(browser->GetWindow()) : nullptr;
    if (!drawn_by || drawn_by->AsBrowserView()) { return false; }
    NSWindow* window = drawn_by->GetNativeWindow().GetNativeNSWindow();
    if (!window) { return false; }
    // In a new task: the app closes the pages, and the caller may be one of them.
    content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(^{ [window performClose:nil]; }));
    return true;
  }

  bool opening() const { return opening_ > 0; }

  void Open(content::WebContents* source, const content::OpenURLParams& params, NSInteger answer) {
    decided_ = Decision{params.disposition, answer};
    source->OpenURL(params, {});
    decided_.reset();
  }

 private:
  int opening_ = 0;
  // The answer to a navigation the app was already asked about.
  std::optional<Decision> decided_;
  // The place in Arc's numbers, when its page menu asked for one.
  std::optional<NSInteger> place_;
};
}  // namespace

namespace arc {
bool IsOpeningLink() { return LinkOpener::Get().opening(); }

bool OpenNavigationElsewhere(content::NavigationHandle* handle, int64_t arc_disposition) {
  const auto disposition = FromArc(arc_disposition);
  if (!disposition || *disposition == Disposition::kCurrentTab) {
    LOG_IF(ERROR, !disposition) << "Arc: unknown link destination " << arc_disposition;
    return false;
  }
  if (*disposition == Disposition::kIgnoreAction) { return true; }
  content::OpenURLParams params = content::OpenURLParams::FromNavigationHandle(handle);
  params.disposition = *disposition;
  // It names the source's frame, which the new page doesn't have.
  params.frame_tree_node_id = content::FrameTreeNodeId();
  // The app chose to open it, so the pop-up blocker has no say.
  params.user_gesture = true;
  // A navigation can't start another one while its throttles run.
  content::GetUIThreadTaskRunner({})->PostTask(
      FROM_HERE, base::BindOnce(
                     [](base::WeakPtr<content::WebContents> source, const content::OpenURLParams& params,
                        int64_t answer) {
                       if (source) { LinkOpener::Get().Open(source.get(), params, answer); }
                     },
                     handle->GetWebContents()->GetWeakPtr(), params, arc_disposition));
  return true;
}

void InstallLinkOpening() {
  arcmod::GetLinkOpenHost() = &LinkOpener::Get();
}
}  // namespace arc
