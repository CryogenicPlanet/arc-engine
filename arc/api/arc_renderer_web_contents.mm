// Copyright 2026 ArcMod. Browser-side renderer transport for ArcWebContents.
#import "arc/api/arc_internal.h"

#include <limits>
#include <map>
#include <string>
#include <utility>
#include <vector>

#include "arc/common/ad_block_browser.h"
#include "arc/common/effects_browser.h"
#include "arc/common/renderer.mojom.h"
#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "base/feature_list.h"
#include "base/functional/bind.h"
#include "base/memory/weak_ptr.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/browser_web_contents_delegate/browser_web_contents_delegate.h"
#include "chrome/browser/ui/browser_window.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/tabs/public/tab_interface.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/page_navigator.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/web_contents_user_data.h"
#include "mojo/public/cpp/bindings/associated_remote.h"
#include "mojo/public/cpp/bindings/associated_receiver_set.h"
#include "base/strings/sys_string_conversions.h"
#include "net/base/net_errors.h"
#include "net/base/registry_controlled_domains/registry_controlled_domain.h"
#include "third_party/blink/public/common/associated_interfaces/associated_interface_provider.h"
#include "ui/base/page_transition_types.h"
#include "ui/base/window_open_disposition.h"
#include "url/gurl.h"
#include "url/origin.h"

@interface ArcWebContents (RendererCountAccessors)
@property(nonatomic) int blockedResourceCount;
@end

@interface ArcWebContents (RendererFieldStateAccessors)
@property(nonatomic) BOOL undoableFieldActive;
@property(nonatomic) BOOL freeformTextFieldActive;
@property(nonatomic) BOOL passwordTextFieldActive;
@property(nonatomic) BOOL hasDirtyTextField;
@property(nonatomic) BOOL hadFormOrUserEdits;
@property(nonatomic, strong) NSString* inputEvent;
@end

namespace arc {
// The native WebContents owns the bridge. No wrapper or frame is kept alive.
class RendererBridge : public content::WebContentsObserver,
                       public content::WebContentsUserData<RendererBridge>,
                       public mojom::RendererHost {
 public:
  static RendererBridge* For(content::WebContents* contents) {
    if (!contents) {
      return nullptr;
    }
    InitializeRendererProcessBridge();
    CreateForWebContents(contents);
    return FromWebContents(contents);
  }

  mojom::RenderFrameAgent* Agent() {
    auto* connection = ConnectionFor(web_contents()->GetPrimaryMainFrame());
    return connection ? connection->agent.get() : nullptr;
  }

  void RenderFrameCreated(content::RenderFrameHost* frame) override {
    ConnectionFor(frame);
  }

  void ReadyToCommitNavigation(content::NavigationHandle* navigation) override {
    // A restored page already has its document. Nested frames never run Boosts.
    if (!navigation->IsInOutermostMainFrame() || navigation->IsPageActivation() ||
        navigation->IsSameDocument()) {
      return;
    }
    if (auto* connection = ConnectionFor(navigation->GetRenderFrameHost())) {
      // Arc matches the final HTTP(S) host, including sandboxed pages.
      // This associated message precedes the commit, including a reset on a miss.
      const GURL& url = navigation->GetURL();
      connection->effects_host =
          navigation->GetNetErrorCode() == net::OK && url.SchemeIsHTTPOrHTTPS()
              ? std::string(url.host())
              : std::string();
      SendEffects(*connection);
    }
  }

  void DidFinishNavigation(content::NavigationHandle* navigation) override {
    // replaceState can give an opener-written popup its first committed HTTP
    // URL. Same-document navigations don't pass through ReadyToCommit.
    if (navigation->HasCommitted() && navigation->IsSameDocument() &&
        navigation->IsInOutermostMainFrame()) {
      ConnectCommittedFrame(navigation->GetRenderFrameHost());
    }
  }

  void RenderFrameDeleted(content::RenderFrameHost* frame) override {
    const auto it = agents_.find(frame->GetGlobalId());
    if (it != agents_.end()) {
      hosts_.Remove(it->second.host_receiver);
      agents_.erase(it);
    }
  }

  // The message came from an active frame of this web contents.
  bool CurrentFrameBelongsHere() {
    auto* frame = content::RenderFrameHost::FromID(hosts_.current_context());
    return frame && frame->IsActive() && content::WebContents::FromRenderFrameHost(frame) == web_contents();
  }

  void ReportDisallowedLoad() override {
    if (!CurrentFrameBelongsHere()) {
      return;
    }
    if (blocked_resource_count_ < std::numeric_limits<int>::max()) {
      ++blocked_resource_count_;
      ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:web_contents()];
      // Setter dispatch preserves Arc's observable KVO property contract.
      wrapper.blockedResourceCount = blocked_resource_count_;
    }
  }

  void PrimaryPageChanged(content::Page&) override {
    ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:web_contents()];
    if (blocked_resource_count_ != 0) {
      blocked_resource_count_ = 0;
      wrapper.blockedResourceCount = 0;
    }
    // A new page starts without edits or a focused field (order as in Arc's engine).
    if (wrapper.hadFormOrUserEdits) wrapper.hadFormOrUserEdits = NO;
    if (wrapper.hasDirtyTextField) wrapper.hasDirtyTextField = NO;
    if (wrapper.undoableFieldActive) wrapper.undoableFieldActive = NO;
    if (wrapper.freeformTextFieldActive) wrapper.freeformTextFieldActive = NO;
    if (wrapper.passwordTextFieldActive) wrapper.passwordTextFieldActive = NO;
  }

  // Field state setters change only on a change, like Arc's engine (the app observes them with KVO).
  void FocusedFieldChanged(bool editable, bool password) override {
    if (!CurrentFrameBelongsHere()) {
      return;
    }
    ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:web_contents()];
    if (wrapper.undoableFieldActive != editable) wrapper.undoableFieldActive = editable;
    if (wrapper.freeformTextFieldActive != editable) wrapper.freeformTextFieldActive = editable;
    if (wrapper.passwordTextFieldActive != password) wrapper.passwordTextFieldActive = password;
  }

  void ReportUserInput(int32_t node_id, bool text_edit) override {
    if (!CurrentFrameBelongsHere()) {
      return;
    }
    ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:web_contents()];
    if (text_edit) {
      if (!wrapper.hasDirtyTextField) wrapper.hasDirtyTextField = YES;
      if (!wrapper.hadFormOrUserEdits) wrapper.hadFormOrUserEdits = YES;
    }
    // ADK.WebInputEvent requires a string even when the app only needs the edit.
    wrapper.inputEvent = text_edit
        ? [NSString stringWithFormat:@"{\"input\":{\"id\":%d,\"value\":\"\"}}", node_id]
        : [NSString stringWithFormat:@"{\"click\":{\"id\":%d}}", node_id];
  }

  void FormChangedByUser() override {
    if (auto* frame = content::RenderFrameHost::FromID(hosts_.current_context())) {
      MarkFormChanged(frame);
    }
  }
  void ChangedFormSent() override {
    if (auto* frame = content::RenderFrameHost::FromID(hosts_.current_context())) {
      MarkChangedFormSent(frame);
    }
  }

  // ArcMod's app side (mods/local/SafariStreaming.m) can play the page in Safari's engine instead. An embed from another
  // site says nothing about the page around it.
  void PostProtectedMedia(NSString* name, const std::string& key_system, bool gave_up) {
    auto* frame = content::RenderFrameHost::FromID(hosts_.current_context());
    if (!CurrentFrameBelongsHere() ||
        !net::registry_controlled_domains::SameDomainOrHost(
            frame->GetLastCommittedOrigin(), web_contents()->GetPrimaryMainFrame()->GetLastCommittedOrigin(),
            net::registry_controlled_domains::INCLUDE_PRIVATE_REGISTRIES)) {
      return;
    }
    [NSNotificationCenter.defaultCenter
        postNotificationName:name
                      object:[ArcWebContents wrapperForWebContents:web_contents()]
                    userInfo:@{@"keySystem" : base::SysUTF8ToNSString(key_system) ?: @"", @"gaveUp" : @(gave_up)}];
  }
  void ProtectedMediaPlayed(const std::string& key_system) override {
    PostProtectedMedia(@"ArcModProtectedMediaPlayed", key_system, false);
  }
  void ProtectedMediaFailed(const std::string& key_system, bool gave_up) override {
    PostProtectedMedia(@"ArcModProtectedMediaFailed", key_system, gave_up);
  }

 private:
  friend class content::WebContentsUserData<RendererBridge>;
  explicit RendererBridge(content::WebContents* contents)
      : content::WebContentsObserver(contents),
        content::WebContentsUserData<RendererBridge>(*contents) {
    effects_subscription_ = ObserveEffectsChanges(
        Profile::FromBrowserContext(contents->GetBrowserContext()),
        base::BindRepeating(&RendererBridge::EffectsChanged, weak_ptr_factory_.GetWeakPtr()));
    // Also initialize already-live frames when a caller attaches late.
    contents->ForEachRenderFrameHost([this](content::RenderFrameHost* frame) {
      ConnectCommittedFrame(frame);
    });
  }

  void ConnectCommittedFrame(content::RenderFrameHost* frame) {
    auto* connection = ConnectionFor(frame);
    if (!connection || frame->GetParentOrOuterDocument()) {
      return;
    }
    // A failed load can still have an HTTP URL.
    const GURL& url = frame->GetLastCommittedURL();
    if (frame->IsErrorDocument()) {
      return;
    }
    if (url.SchemeIsHTTPOrHTTPS() && connection->effects_host != url.host()) {
      connection->effects_host = url.host();
      SendEffects(*connection);
    } else if (url.is_empty() && frame->IsInPrimaryMainFrame()) {
      // document.open() leaves a new popup's committed URL empty. Only a
      // local top-level opener can pass on its selection. Use the popup's
      // browser-assigned inherited origin, never the opener's current URL.
      auto* opener = web_contents()->GetOpener();
      if (opener && !opener->GetParentOrOuterDocument() &&
          opener->GetProcess() == frame->GetProcess()) {
        const GURL inherited = frame->GetLastCommittedOrigin().GetURL();
        if (inherited.SchemeIsHTTPOrHTTPS()) {
          connection->effects_host = inherited.host();
          // An edit may already be on its way to the opener when the popup
          // copies the old rule. Reconcile it even if the new rule is null.
          SendEffects(*connection);
        }
      }
    }
  }

  struct FrameConnection {
    mojo::AssociatedRemote<mojom::RenderFrameAgent> agent;
    mojo::ReceiverId host_receiver = 0;
    // Keep the host even on a miss, so adding the first Boost also works.
    // At ReadyToCommit the frame's last committed URL can still be the old one.
    std::string effects_host;
  };

  void EffectsChanged(const std::string& host) {
    if (host.empty()) {
      return;
    }
    // Cached and prerendered pages have their own connections. Never notify
    // child frames or pages for other hosts, even with an empty message.
    for (auto& [id, connection] : agents_) {
      if (connection.effects_host != host || !connection.agent.is_connected()) {
        continue;
      }
      auto* frame = content::RenderFrameHost::FromID(id);
      if (frame && frame->IsRenderFrameLive()) {
        SendEffects(connection);
      }
    }
  }

  void SendEffects(FrameConnection& connection) {
    auto* profile = Profile::FromBrowserContext(web_contents()->GetBrowserContext());
    mojom::HostEffectsConfigurationPtr selected;
    if (const auto* rule = GetEffectsForHost(profile, connection.effects_host)) {
      selected = mojom::HostEffectsConfiguration::New();
      selected->host = connection.effects_host;
      for (const auto& source : rule->stylesheets) {
        selected->stylesheets.push_back(mojom::EffectSource::New(source.identifier, source.source));
      }
      for (const auto& source : rule->scripts) {
        selected->scripts.push_back(mojom::EffectSource::New(source.identifier, source.source));
      }
    }
    connection.agent->ConfigureEffects(std::move(selected));
  }

  FrameConnection* ConnectionFor(content::RenderFrameHost* frame) {
    if (!frame || !frame->IsRenderFrameLive()) {
      return nullptr;
    }
    auto& connection = agents_[frame->GetGlobalId()];
    if (!connection.agent.is_bound() || !connection.agent.is_connected()) {
      connection.agent.reset();
      frame->GetRemoteAssociatedInterfaces()->GetInterface(&connection.agent);
      ConfigureRendererHost(frame, connection);
    }
    return &connection;
  }

  void ConfigureRendererHost(content::RenderFrameHost* frame, FrameConnection& connection) {
    if (connection.host_receiver) {
      hosts_.Remove(connection.host_receiver);
    }
    mojo::PendingAssociatedRemote<mojom::RendererHost> host;
    connection.host_receiver = hosts_.Add(
        this, host.InitWithNewEndpointAndPassReceiver(), frame->GetGlobalId());
    connection.agent->SetRendererHost(std::move(host), base::BindOnce(
        [](content::GlobalRenderFrameHostId id) {
          auto* frame = content::RenderFrameHost::FromID(id);
          if (frame && frame->IsRenderFrameLive()) {
            RendererProcessFrameReady(frame->GetProcess());
          }
        }, frame->GetGlobalId()));
  }

  std::map<content::GlobalRenderFrameHostId, FrameConnection> agents_;
  mojo::AssociatedReceiverSet<mojom::RendererHost, content::GlobalRenderFrameHostId> hosts_;
  base::CallbackListSubscription effects_subscription_;
  int blocked_resource_count_ = 0;
  base::WeakPtrFactory<RendererBridge> weak_ptr_factory_{this};
  WEB_CONTENTS_USER_DATA_KEY_DECL();
};
WEB_CONTENTS_USER_DATA_KEY_IMPL(RendererBridge);

void InitializeRendererBridge(content::WebContents* contents) {
  InitializeRendererProcessBridge();
  RendererBridge::For(contents);
}

void SetRendererSkipUserActivationForPiP(content::WebContents* contents, bool enabled) {
  auto* bridge = RendererBridge::For(contents);
  if (auto* agent = bridge ? bridge->Agent() : nullptr) {
    agent->SetSkipUserActivationForPiP(enabled);
  }
}

void SetRendererIgnoreDisablePiPAttribute(content::WebContents* contents, bool enabled) {
  auto* bridge = RendererBridge::For(contents);
  if (auto* agent = bridge ? bridge->Agent() : nullptr) {
    agent->SetIgnoreDisablePiPAttribute(enabled);
  }
}

}  // namespace arc

@implementation ArcWebContents (RendererStylesheets)
// ArcMod's own addition: the profile the page belongs to.
- (ArcBrowserContext*)arcmodBrowserContext {
  content::WebContents* contents = [self webContents];
  return contents ? [ArcBrowserContext wrapperForProfile:Profile::FromBrowserContext(contents->GetBrowserContext())] : nil;
}
// Where the page stands with its Browser, for ArcMod's problem recorder and live checks. Reads only; no addresses or names.
// A page on screen without a Browser looks fine, but its links, menu, shortcuts and full screen do nothing.
- (NSDictionary<NSString*, NSNumber*>*)arcmodBrowserState {
  content::WebContents* contents = [self webContents];
  if (!contents) { return nil; }
  tabs::TabInterface* tab = tabs::TabInterface::MaybeGetFromContents(contents);
  BrowserWindowInterface* browser = tab ? tab->GetBrowserWindowInterface() : nullptr;
  TabStripModel* strip = browser ? browser->GetTabStripModel() : nullptr;
  content::WebContentsDelegate* delegate = browser ? BrowserWebContentsDelegate::From(browser) : nullptr;
  return @{
    @"hasBrowser" : @(browser != nullptr),
    @"delegateIsBrowser" : @(delegate != nullptr && contents->GetDelegate() == delegate),
    @"tabIndex" : @(strip ? strip->GetIndexOfWebContents(contents) : TabStripModel::kNoTab),
    @"tabCount" : @(strip ? strip->count() : 0),
    @"active" : @(strip != nullptr && strip->GetActiveWebContents() == contents),
    @"closing" : @(browser != nullptr && arc::IsClosing(browser)),
    @"windowNumber" : @(browser ? browser->GetWindow()->GetNativeWindow().GetNativeNSWindow().windowNumber : 0),
  };
}
// Differs between two incognito sessions, which can share one ArcBrowserContext.
- (NSString*)arcmodProfileInstance {
  content::WebContents* contents = [self webContents];
  return contents ? base::SysUTF8ToNSString(contents->GetBrowserContext()->UniqueId()) : nil;
}
// As if the page had a link to the address that opens in a new tab, so in the same window and profile.
// Whether pages at the address play FairPlay in the tab itself, so ArcMod's app doesn't put Safari's engine over them.
+ (BOOL)arcmodPlaysFairPlay:(NSURL*)value {
  return base::FeatureList::GetInstance() && compass::webkit::IsFairPlayEnabled() &&
      compass::webkit::IsSafariSite(ArcGURL(value));
}
// The services that can, by domain. The engine's list: the app can't add to it.
+ (NSArray<NSString*>*)arcmodFairPlayServices {
  NSMutableArray<NSString*>* services = [NSMutableArray array];
  if (base::FeatureList::GetInstance()) {
    for (const std::string& service : compass::webkit::SafariServices()) {
      [services addObject:base::SysUTF8ToNSString(service)];
    }
  }
  return services;
}
// These play another way, so their pages see Chrome from the next load on. Replaces the ones named before.
+ (void)arcmodSetFairPlayOff:(NSArray<NSString*>*)services {
  std::vector<std::string> off;
  for (NSString* service in services) {
    off.push_back(base::SysNSStringToUTF8(service));
  }
  compass::webkit::SetSafariServicesOff(std::move(off));
}
- (void)arcmodOpenInNewTab:(NSURL*)value {
  content::WebContents* contents = [self webContents];
  const GURL url = ArcGURL(value);
  if (contents && url.SchemeIsHTTPOrHTTPS()) {
    content::OpenURLParams params(url, content::Referrer(), WindowOpenDisposition::kNewForegroundTab,
                                  ui::PAGE_TRANSITION_LINK, /*is_renderer_initiated=*/false);
    // The app is asked where a page's links go (Peek, Little Arc) when they come from the page or its menu.
    params.started_from_context_menu = true;
    contents->OpenURL(params, /*navigation_handle_callback=*/{});
  }
}
- (void)insertStylesheet:(NSString*)identifier stylesheet:(NSString*)stylesheet {
  auto* bridge = arc::RendererBridge::For([self webContents]);
  auto* agent = bridge ? bridge->Agent() : nullptr;
  if (agent) {
    agent->InsertStylesheet(ArcUTF8(identifier), ArcUTF8(stylesheet));
  }
}
- (void)removeStylesheet:(NSString*)identifier {
  auto* bridge = arc::RendererBridge::For([self webContents]);
  auto* agent = bridge ? bridge->Agent() : nullptr;
  if (agent) {
    agent->RemoveStylesheet(ArcUTF8(identifier));
  }
}
@end
