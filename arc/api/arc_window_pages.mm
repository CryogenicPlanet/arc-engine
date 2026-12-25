// Copyright 2026 ArcMod. What a person would lose if a window and its pages closed now.
//
// ArcMod's own addition, for One Little Arc: a link may take a Little Arc's place only when this says 0. Reads only.
// Every reason counts for the whole page, frames of other sites included.
#import "arc/api/arc_internal.h"

#include <map>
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
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_capability_type.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/web_contents_user_data.h"
#include "net/http/http_response_headers.h"
#include "third_party/blink/public/mojom/frame/sudden_termination_disabler_type.mojom.h"

namespace {

// Numbers a document where someone changed a form or typed.
class ChangedDocument : public content::DocumentUserData<ChangedDocument> {
 public:
  const int number;

 private:
  ChangedDocument(content::RenderFrameHost* frame, int its_number) : DocumentUserData(frame), number(its_number) {}
  friend content::DocumentUserData<ChangedDocument>;
  DOCUMENT_USER_DATA_KEY_DECL();
};
DOCUMENT_USER_DATA_KEY_IMPL(ChangedDocument);

// The documents of a page and of those before it that someone changed. They stay on this list when the page moves on,
// because Back brings the text back, and without telling anyone. Only sending the form takes one off, once the answer
// shows that it was taken: the text is in the new address, or the server led on to another page. A server that answers a
// POST itself, or leads back to where the form was, often shows the form again with the text in it. A page that sends with
// a script of its own doesn't count as sending, so it keeps its window.
class Changes : public content::WebContentsObserver, public content::WebContentsUserData<Changes> {
 public:
  bool any() const { return !unsent_.empty(); }

  void Changed(content::RenderFrameHost* frame) {
    if (!ChangedDocument::GetForCurrentDocument(frame)) {
      ChangedDocument::CreateForCurrentDocument(frame, ++last_number_);
    }
    unsent_.insert(ChangedDocument::GetForCurrentDocument(frame)->number);
    sending_.erase(frame->GetFrameTreeNodeId());  // changed again since it was sent
  }
  void Sends(content::RenderFrameHost* frame) {
    if (const auto* document = ChangedDocument::GetForCurrentDocument(frame)) {
      sending_[frame->GetFrameTreeNodeId()] = {document->number, 0, frame->GetLastCommittedURL().GetWithoutRef()};
    }
  }

  void DidStartNavigation(content::NavigationHandle* navigation) override {
    const auto sent = sending_.find(navigation->GetFrameTreeNodeId());
    if (sent == sending_.end() || sent->second.navigation != 0 || navigation->IsSameDocument()) { return; }
    // The form that was sent is the first to go. If anything else does, or the page has moved on, it never left.
    content::RenderFrameHost* frame = web_contents()->UnsafeFindFrameByFrameTreeNodeId(navigation->GetFrameTreeNodeId());
    const auto* document = frame ? ChangedDocument::GetForCurrentDocument(frame) : nullptr;
    if (!navigation->IsFormSubmission() || !document || document->number != sent->second.document) {
      sending_.erase(sent);
      return;
    }
    sent->second.navigation = navigation->GetNavigationId();
    sent->second.posted = navigation->IsPost();
  }
  void DidFinishNavigation(content::NavigationHandle* navigation) override {
    const auto sent = sending_.find(navigation->GetFrameTreeNodeId());
    if (sent == sending_.end() || sent->second.navigation != navigation->GetNavigationId()) { return; }
    const net::HttpResponseHeaders* answer = navigation->GetResponseHeaders();
    if (navigation->HasCommitted() && !navigation->IsErrorPage() && (!answer || answer->response_code() < 400) &&
        !navigation->IsPost() && LedOn(navigation, sent->second)) {
      unsent_.erase(sent->second.document);
    }
    sending_.erase(sent);
  }

 private:
  explicit Changes(content::WebContents* page) : WebContentsObserver(page), WebContentsUserData(*page) {}
  friend content::WebContentsUserData<Changes>;
  WEB_CONTENTS_USER_DATA_KEY_DECL();
  struct Sending {
    int document;
    int64_t navigation;  // 0 until it starts
    GURL from;
    bool posted = false;
  };
  // After a redirect the text isn't in the address any more, and the form often comes back with a note there, such as
  // ?error=1. Then only another page counts.
  static bool LedOn(content::NavigationHandle* navigation, const Sending& sent) {
    const GURL to = navigation->GetURL().GetWithoutRef();
    return sent.posted || navigation->GetRedirectChain().size() > 1
        ? to.GetWithEmptyPath() != sent.from.GetWithEmptyPath() || to.path() != sent.from.path() : to != sent.from;
  }
  int last_number_ = 0;
  std::set<int> unsent_;
  std::map<content::FrameTreeNodeId, Sending> sending_;
};
WEB_CONTENTS_USER_DATA_KEY_IMPL(Changes);

// ArcMod reads any bit as "keep the window"; the bits say why in tests and logs.
enum ReasonToKeep : unsigned {
  kEdited = 1 << 0,       // text typed or a form changed, here or on a page one can go back to. Chromium counts text on
                          // the current page only, so our renderer agent reports every kind of change (Changes)
  kCall = 1 << 1,         // camera, microphone or a WebRTC connection, so a call that only listens too
  kSharing = 1 << 2,      // the page shares a tab, a window or the screen
  kBeingShared = 1 << 3,  // the page itself is shared or cast
  kDownloading = 1 << 4,  // a download it started is running or paused
  kAsksToStay = 1 << 5,   // a frame has a beforeunload handler, whether it would ask now or not
  kPlaying = 1 << 6,      // sound, also in a muted tab, or picture in picture; a silent video isn't one
  kOpener = 1 << 7,       // a page it opened can report back, like a sign-in pop-up, here or in another window
  kDevice = 1 << 8,       // connected to a USB, HID, serial or Bluetooth device
  kNotShownYet = 1 << 9,  // still loading, with nothing drawn: nobody has seen it
  kWaiting = 1 << 10,     // asked for something that hasn't answered yet, which may turn out to be a download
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
  auto* page = content::WebContents::FromRenderFrameHost(frame);
  Changes::CreateForWebContents(page);
  Changes::FromWebContents(page)->Changed(frame);
}
void MarkChangedFormSent(content::RenderFrameHost* frame) {
  if (auto* changes = Changes::FromWebContents(content::WebContents::FromRenderFrameHost(frame))) {
    changes->Sends(frame);
  }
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
    const Changes* changes = Changes::FromWebContents(page);
    if (node->HadUserEdits() || node->HadFormInteraction() || (changes && changes->any())) { reasons |= kEdited; }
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
    if (page->IsWaitingForResponse()) { reasons |= kWaiting; }
  }
  return @(reasons);
}

@end
