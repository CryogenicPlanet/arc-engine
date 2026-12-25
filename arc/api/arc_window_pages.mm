// Copyright 2026 ArcMod. What a person would lose if a window and its pages closed now.
//
// ArcMod's own addition, for One Little Arc: a link may take a Little Arc's place only when this says 0. Reads only.
// Every reason counts for the whole page, frames of other sites included.
#import "arc/api/arc_internal.h"

#include <set>

#include "chrome/browser/media/webrtc/media_capture_devices_dispatcher.h"
#include "chrome/browser/media/webrtc/media_stream_capture_indicator.h"
#include "chrome/browser/ui/browser_window.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/download/public/common/download_item.h"
#include "components/performance_manager/public/graph/page_node.h"
#include "components/performance_manager/public/performance_manager.h"
#include "content/public/browser/browser_context.h"
#include "content/public/browser/document_user_data.h"
#include "content/public/browser/download_item_utils.h"
#include "content/public/browser/download_manager.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_capability_type.h"
#include "third_party/blink/public/mojom/frame/sudden_termination_disabler_type.mojom.h"

namespace {

// On each document where someone changed a form, so it goes when the document does and comes back with it.
class ChangedForm : public content::DocumentUserData<ChangedForm> {
 private:
  explicit ChangedForm(content::RenderFrameHost* frame) : DocumentUserData(frame) {}
  friend content::DocumentUserData<ChangedForm>;
  DOCUMENT_USER_DATA_KEY_DECL();
};
DOCUMENT_USER_DATA_KEY_IMPL(ChangedForm);

// ArcMod reads any bit as "keep the window"; the bits say why in tests and logs.
enum ReasonToKeep : unsigned {
  kEdited = 1 << 0,       // text typed or a form changed since the page loaded. Chromium counts text only, so our
                          // renderer agent adds boxes, lists, dates, colors and files
  kCall = 1 << 1,         // camera, microphone or a WebRTC connection, so a call that only listens too
  kSharing = 1 << 2,      // the page shares a tab, a window or the screen
  kBeingShared = 1 << 3,  // the page itself is shared or cast
  kDownloading = 1 << 4,  // a download it started is running or paused
  kAsksToStay = 1 << 5,   // a frame has a beforeunload handler, whether it would ask now or not
  kPlaying = 1 << 6,      // sound, also in a muted tab, or picture in picture; a silent video isn't one
  kOpener = 1 << 7,       // a page it opened can report back, like a sign-in pop-up, here or in another window
  kDevice = 1 << 8,       // connected to a USB, HID, serial or Bluetooth device
  kNotShownYet = 1 << 9,  // still loading, with nothing drawn: nobody has seen it
};

struct WindowPages {
  std::set<content::WebContents*> pages;
  std::set<content::WebContents*> openers;  // of any page, in any window
  bool shows_one = false;
};

// Also pages the window doesn't show: a link that opens a new page in Little Arc leaves the old one behind it.
WindowPages PagesIn(NSWindow* window) {
  WindowPages found;
  GlobalBrowserCollection::GetInstance()->ForEach([&](BrowserWindowInterface* browser) {
    const bool drawn_there = browser->GetWindow() &&
        browser->GetWindow()->GetNativeWindow().GetNativeNSWindow() == window;
    TabStripModel* tabs = browser->GetTabStripModel();
    for (int i = 0; i < tabs->count(); ++i) {
      content::WebContents* page = tabs->GetWebContentsAt(i);
      const bool shown = page->GetNativeView().GetNativeNSView().window == window;
      if (drawn_there || shown) { found.pages.insert(page); }
      if (content::RenderFrameHost* opener = page->GetOpener()) {
        found.openers.insert(content::WebContents::FromRenderFrameHost(opener));
      }
      found.shows_one = found.shows_one || shown;
    }
    return true;
  });
  return found;
}

// This keeps every PDF: its viewer always has a handler. It has to, because closing asks about ink and notes in a PDF, but
// not about a form filled in, and nothing here can tell.
bool AsksToStay(content::WebContents* page) {
  bool asks = false;
  page->GetPrimaryMainFrame()->ForEachRenderFrameHost([&](content::RenderFrameHost* frame) {
    asks = asks || (frame->IsRenderFrameLive() &&
        frame->GetSuddenTerminationDisablerState(blink::mojom::SuddenTerminationDisablerType::kBeforeUnloadHandler));
  });
  return asks;
}

bool HasChangedForm(content::WebContents* page) {
  bool changed = false;
  page->GetPrimaryMainFrame()->ForEachRenderFrameHost([&](content::RenderFrameHost* frame) {
    changed = changed || ChangedForm::GetForCurrentDocument(frame);
  });
  return changed;
}

bool HasDevice(content::WebContents* page) {
  using Type = content::WebContentsCapabilityType;
  return page->IsCapabilityActive(Type::kUSB) || page->IsCapabilityActive(Type::kHID) ||
      page->IsCapabilityActive(Type::kSerial) || page->IsCapabilityActive(Type::kBluetoothConnected);
}

bool IsDownloading(content::WebContents* page) {
  download::SimpleDownloadManager::DownloadVector items;
  page->GetBrowserContext()->GetDownloadManager()->GetAllDownloads(&items);
  for (const auto& item : items) {
    if (item->GetState() == download::DownloadItem::IN_PROGRESS &&
        content::DownloadItemUtils::GetOriginalWebContents(item.get()) == page) {
      return true;
    }
  }
  return false;
}

}  // namespace

namespace arc {
void MarkFormChanged(content::RenderFrameHost* frame) {
  ChangedForm::CreateForCurrentDocument(frame);
}
}  // namespace arc

@implementation ArcWebContents (WindowPages)

// Nil when it can't tell: no page of a Browser is on screen in the window, or Chromium keeps no record of one.
+ (NSNumber*)arcmodReasonsToKeepPagesInWindow:(NSWindow*)window {
  if (!window || !performance_manager::PerformanceManager::IsAvailable()) { return nil; }
  const WindowPages found = PagesIn(window);
  if (!found.shows_one) { return nil; }
  const auto capture = MediaCaptureDevicesDispatcher::GetInstance()->GetMediaStreamCaptureIndicator();
  unsigned reasons = 0;
  for (content::WebContents* page : found.pages) {
    const auto node = performance_manager::PerformanceManager::GetPrimaryPageNodeForWebContents(page);
    if (!node) { return nil; }
    if (node->HadUserEdits() || node->HadFormInteraction() || HasChangedForm(page)) { reasons |= kEdited; }
    if (node->UsesWebRTC() || capture->IsCapturingUserMedia(page)) { reasons |= kCall; }
    if (capture->IsCapturingTab(page) || capture->IsCapturingWindow(page) || capture->IsCapturingDisplay(page)) {
      reasons |= kSharing;
    }
    if (capture->IsBeingMirrored(page)) { reasons |= kBeingShared; }
    if (IsDownloading(page)) { reasons |= kDownloading; }
    if (AsksToStay(page)) { reasons |= kAsksToStay; }
    if (page->IsCurrentlyAudible() || page->HasPictureInPictureVideo() || page->HasPictureInPictureDocument()) {
      reasons |= kPlaying;
    }
    if (found.openers.contains(page)) { reasons |= kOpener; }
    if (HasDevice(page)) { reasons |= kDevice; }
    if (page->IsLoading() && !page->CompletedFirstVisuallyNonEmptyPaint()) { reasons |= kNotShownYet; }
  }
  return @(reasons);
}

@end
