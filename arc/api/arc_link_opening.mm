// Copyright 2026 ArcMod. Links and pop-ups that open a new page (arc/browser/link_opening.h).
//
// Recorded on Arc's engine (2026-12-16, Arc 1.168.0): for every link that opens a page, the engine first asks the
// source's navigation delegate, with the disposition Chromium chose. It uses the answer, inserts the page in the
// source's browser, and gives it to the source's UI delegate in the same call. A sized window.open() is asked as a
// pop-up and answered "foreground tab"; a Shift-click is answered 0, because the app opened its own window.
#include "arc/browser/link_opening.h"

#import "arc/api/arc_internal.h"
#import "arc/browser/arc_navigation.h"

#include <optional>
#include <utility>

#include "base/auto_reset.h"
#include "base/functional/bind.h"
#include "base/functional/callback_helpers.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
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

@protocol ArcLinkOpeningDelegate <NSObject>
@optional
- (NSInteger)webContents:(ArcWebContents*)contents decidePolicyForNavigationAction:(ArcNavigationAction*)action;
- (void)webContents:(ArcWebContents*)contents
    didCreateNewWebContent:(ArcWebContents*)created
                 targetURL:(NSURL*)url
               disposition:(NSInteger)disposition;
@end

namespace {
using Disposition = ui::mojom::WindowOpenDisposition;

// Places Chromium has no word for: the app puts the new page there itself when it receives the number back.
constexpr NSInteger kArcSplitView = 9;
constexpr NSInteger kArcLittleWindow = 10;

// Arc's numbering leaves out Chromium's "singleton tab". These five were seen in recordings.
NSInteger ToArc(Disposition disposition) {
  switch (disposition) {
    case Disposition::kCurrentTab: return 1;
    case Disposition::kNewForegroundTab: return 2;
    case Disposition::kNewBackgroundTab: return 3;
    case Disposition::kNewWindow: return 5;
    case Disposition::kNewPopup: return 6;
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

  Disposition DecideLink(content::WebContents* source, const GURL& url, Disposition disposition,
                         bool from_window_open) override {
    if (decided_) { return *decided_; }
    // Chromium's own split view (Cmd-Option-click) doesn't exist in Arc; the app has one and reads the keys itself.
    if (disposition == Disposition::kNewSplitView) { disposition = Disposition::kNewBackgroundTab; }
    answer_ = 0;
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:source];
    id<ArcLinkOpeningDelegate> delegate = [owner navigationDelegate];
    if (![delegate respondsToSelector:@selector(webContents:decidePolicyForNavigationAction:)]) { return disposition; }
    const NSInteger answer = [delegate webContents:owner
        decidePolicyForNavigationAction:arc::CreateNavigationAction(url, source->GetLastCommittedURL(),
                                                                    ToArc(disposition), from_window_open ? 4 : 0)];
    const auto chosen = FromArc(answer);
    LOG_IF(ERROR, !chosen) << "Arc: unknown link destination " << answer;
    if (chosen) { answer_ = answer; }
    return chosen.value_or(disposition);
  }

  base::ScopedClosureRunner WillOpenLink() override {
    ++opening_;
    return base::ScopedClosureRunner(base::BindOnce([](int* opening) { --*opening; }, base::Unretained(&opening_)));
  }

  void DidOpenLink(content::WebContents* source, content::WebContents* opened, const GURL& url,
                   Disposition disposition) override {
    const NSInteger answer = std::exchange(answer_, 0);
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:source];
    ArcWebContents* created = [ArcWebContents wrapperForWebContents:opened];
    id<ArcLinkOpeningDelegate> delegate = [owner uiDelegate];
    if ([delegate respondsToSelector:@selector(webContents:didCreateNewWebContent:targetURL:disposition:)]) {
      [delegate webContents:owner didCreateNewWebContent:created targetURL:ArcNSURL(url)
                disposition:answer ? answer : ToArc(disposition)];
    } else {
      arc::ReportPageFromUnmanagedSource(opened);
    }
  }

  bool opening() const { return opening_ > 0; }

  void Open(content::WebContents* source, const content::OpenURLParams& params, NSInteger answer) {
    base::AutoReset<std::optional<Disposition>> decided(&decided_, params.disposition);
    answer_ = answer;
    source->OpenURL(params, {});
  }

 private:
  int opening_ = 0;
  std::optional<Disposition> decided_;
  // What the app last answered, in its own numbers, until it receives the page.
  NSInteger answer_ = 0;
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
