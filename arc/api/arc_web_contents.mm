// Copyright 2026 ArcMod. Native WebContents identity, observable state and pane hosting.

#import "arc/api/arc_internal.h"
#import "arc/browser/arc_navigation.h"
#import "arc/browser/link_opening.h"
#import "arc/browser/core_render_state.h"

#include "arc/browser/arc_browser_window.h"
#include "arc/browser/ui_hooks.h"
#include "base/numerics/safe_conversions.h"
#include "base/memory/weak_ptr.h"
#include <bit>
#include <cstdint>
#include <cmath>
#include <limits>
#include <optional>
#include <utility>
#include <vector>
#include "base/check.h"
#include "base/logging.h"
#include "base/time/time.h"
#include "chrome/browser/picture_in_picture/picture_in_picture_window_manager.h"
#include "chrome/browser/lifetime/browser_shutdown.h"
#include "base/functional/bind.h"
#include "content/public/browser/browser_task_traits.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/javascript_dialog_manager.h"
#include "chrome/browser/custom_handlers/protocol_handler_registry_factory.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/profiles/profile_io_data.h"
#include "chrome/browser/content_settings/page_specific_content_settings_delegate.h"
#include "chrome/browser/favicon/favicon_utils.h"
#include "chrome/browser/history/history_tab_helper.h"
#include "chrome/browser/password_manager/chrome_password_manager_client.h"
#include "chrome/browser/sessions/session_tab_helper_factory.h"
#include "chrome/browser/translate/chrome_translate_client.h"
#include "chrome/browser/ui/autofill/autofill_client_provider.h"
#include "chrome/browser/ui/autofill/autofill_client_provider_factory.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/tab_contents/core_tab_helper.h"
#include "chrome/browser/ui/tabs/alert/tab_alert_controller.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "chrome/browser/ssl/chrome_security_state_util.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "base/process/kill.h"
#include "base/scoped_multi_source_observation.h"
#include "base/scoped_observation.h"
#include "components/blocked_content/popup_blocker_tab_helper.h"
#include "components/blocked_content/url_list_manager.h"
#include "components/content_settings/browser/page_specific_content_settings.h"
#include "components/custom_handlers/protocol_handler_registry.h"
#include "components/find_in_page/find_tab_helper.h"
#include "components/infobars/content/content_infobar_manager.h"
#include "components/input/native_web_keyboard_event.h"
#include "components/permissions/permission_request_manager.h"
#include "arc/common/ad_block_browser.h"
#import <Carbon/Carbon.h>
#include "arc/third_party/compass/media/webkit/browser/present_as_user_agent.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_factory_impl.h"
#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#import <objc/message.h>
#include "content/public/browser/render_frame_host.h"
#include "ui/gfx/geometry/rect.h"
#include "components/sessions/content/session_tab_helper.h"
#include "components/tabs/public/tab_alert.h"
#include "components/tabs/public/tab_interface.h"
#include "components/zoom/zoom_controller.h"
#include "components/zoom/zoom_observer.h"
#include "third_party/blink/public/common/frame/user_activation_state.h"
#include "third_party/blink/public/common/input/web_input_event.h"
#include "third_party/blink/public/common/page/page_zoom.h"
#include "content/public/browser/navigation_controller.h"
#include "content/public/browser/navigation_entry.h"
#include "content/public/browser/navigation_details.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/favicon_status.h"
#include "content/public/browser/host_app_hooks.h"
#include "content/public/browser/reload_type.h"
#include "content/public/browser/navigation_throttle.h"
#include "content/public/browser/render_view_host.h"
#include "content/public/browser/render_widget_host.h"
#include "content/public/browser/render_widget_host_view.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/web_contents_user_data.h"
#include "content/public/browser/visibility.h"
#include "ui/base/page_transition_types.h"
#include "components/url_formatter/elide_url.h"
#include "ui/gfx/font_list.h"

ARC_EXPORT @interface ArcWebContentsConfiguration : NSObject
@property(nonatomic) BOOL foreground;
@property(nonatomic) BOOL untracked;
@property(nonatomic) BOOL forceDisplayPDFInline;
@property(nonatomic) BOOL disallowDownloads;
@property(nonatomic) BOOL disallowAutoplay;
@property(nonatomic) BOOL forceAllowAutoplay;
@property(nonatomic) BOOL disallowContextMenus;
@property(nonatomic) BOOL transparentBackground;
@property(nonatomic) BOOL initiallyHidden;
@property(nonatomic) BOOL initiallyMuted;
@property(nonatomic) CGSize forcedViewSize;
@end

namespace {
// Chromium 158 retired TabHelpers::AttachTabHelpers in favor of TabFeatures::Init (run on tab-strip
// adoption). Attach the idempotent WebContentsUserData helpers up front for standalone WebContents
// created before tab-strip insertion (or cloned).
void AttachStandaloneTabHelpers(content::WebContents* contents) {
  if (!contents) {
    return;
  }
  Profile* profile = Profile::FromBrowserContext(contents->GetBrowserContext());
  CreateSessionServiceTabHelper(contents);
  zoom::ZoomController::CreateForWebContents(contents);
  infobars::ContentInfoBarManager::CreateForWebContents(contents);
  if (profile) {
    auto& autofill_provider =
        autofill::AutofillClientProviderFactory::GetForProfile(profile);
    autofill_provider.CreateClientForWebContents(contents);
    if (!autofill_provider.uses_platform_autofill()) {
      ChromePasswordManagerClient::CreateForWebContents(contents);
    }
  }
  ChromeTranslateClient::CreateForWebContents(contents);
  if (!content_settings::PageSpecificContentSettings::GetDelegateForWebContents(
          contents)) {
    content_settings::PageSpecificContentSettings::CreateForWebContents(
        contents, std::make_unique<PageSpecificContentSettingsDelegate>(contents));
  }
  favicon::CreateContentFaviconDriverForWebContents(contents);
  if (profile && !profile->IsOffTheRecord()) {
    HistoryTabHelper::GetOrCreateForWebContents(contents);
  }
  permissions::PermissionRequestManager::CreateForWebContents(contents);
  find_in_page::FindTabHelper::CreateForWebContents(contents);
}

struct CoreConfigurationSize {
  int width;
  int height;
};
struct CoreWebContentsConfiguration {
  bool foreground = false;
  bool untracked = false;
  bool force_display_pdf_inline = false;
  bool setup_for_dark_mode = false;
  bool transparent_background = false;
  bool disallow_downloads = false;
  bool disallow_autoplay = false;
  bool force_allow_autoplay = false;
  bool disallow_context_menus = false;
  bool initially_muted = false;
  bool initially_hidden = true;
  std::optional<CoreConfigurationSize> forced_view_size;
};
static_assert(sizeof(CoreWebContentsConfiguration) == 24);
}  // namespace

@implementation ArcWebContentsConfiguration {
  CoreWebContentsConfiguration _configuration;
}
- (BOOL)foreground { return _configuration.foreground; }
- (void)setForeground:(BOOL)value { _configuration.foreground = value; }
- (BOOL)untracked { return _configuration.untracked; }
- (void)setUntracked:(BOOL)value { _configuration.untracked = value; }
- (BOOL)forceDisplayPDFInline { return _configuration.force_display_pdf_inline; }
- (void)setForceDisplayPDFInline:(BOOL)value { _configuration.force_display_pdf_inline = value; }
- (BOOL)disallowDownloads { return _configuration.disallow_downloads; }
- (void)setDisallowDownloads:(BOOL)value { _configuration.disallow_downloads = value; }
- (BOOL)disallowAutoplay { return _configuration.disallow_autoplay; }
- (void)setDisallowAutoplay:(BOOL)value { _configuration.disallow_autoplay = value; }
- (BOOL)forceAllowAutoplay { return _configuration.force_allow_autoplay; }
- (void)setForceAllowAutoplay:(BOOL)value { _configuration.force_allow_autoplay = value; }
- (BOOL)disallowContextMenus { return _configuration.disallow_context_menus; }
- (void)setDisallowContextMenus:(BOOL)value { _configuration.disallow_context_menus = value; }
- (BOOL)transparentBackground { return _configuration.transparent_background; }
- (void)setTransparentBackground:(BOOL)value { _configuration.transparent_background = value; }
- (BOOL)initiallyHidden { return _configuration.initially_hidden; }
- (void)setInitiallyHidden:(BOOL)value { _configuration.initially_hidden = value; }
- (BOOL)initiallyMuted { return _configuration.initially_muted; }
- (void)setInitiallyMuted:(BOOL)value { _configuration.initially_muted = value; }
- (CGSize)forcedViewSize {
  const auto& size = _configuration.forced_view_size;
  return size ? CGSizeMake(size->width, size->height) : CGSizeZero;
}
- (void)setForcedViewSize:(CGSize)size {
  constexpr double minimum = static_cast<double>(0.1f);
  if (size.width <= minimum || size.height <= minimum) {
    _configuration.forced_view_size.reset();
    return;
  }
  _configuration.forced_view_size = CoreConfigurationSize{
      base::saturated_cast<int>(size.width), base::saturated_cast<int>(size.height)};
}
@end

@class CoreUIDelegateBridge;
@class ArcColor4f;
@class ArcWebContentsPDFController;
@protocol ArcWebContentsUserActivityDelegate;

@interface ArcWebContents ()
- (void)detachFromPaneHostView:(NSView*)host;
@end

@interface WebContentsPaneHostView : NSView
@property(nonatomic, weak) ArcWebContents* hostedContents;
@end
@implementation WebContentsPaneHostView
@synthesize hostedContents = _hostedContents;
@end

// The view Arc's app puts in its windows, as in Arc's engine: it takes the keyboard for the page. Without it the app
// never focuses a page it shows (Chromium's own view turns focus down), so the tab doesn't become the active one and
// Chromium refuses it full screen, which needs a focused page in the active tab.
ARC_EXPORT @interface WebContentsHostView : NSView
- (instancetype)initWithContents:(ArcWebContents*)contents;
- (void)hostPageView:(NSView*)view;
- (void)fitPage;
- (void)showToolbox:(NSView*)view;
- (void)placePageInToolbox:(CGRect)place;
@end

@interface ArcWebContents ()
- (instancetype)initWithWebContents:(const void*)contents;
- (NSView*)renderWidgetHostView;
- (WebContentsHostView*)hostView;
- (void)focusPage;
- (void)refreshNativeState __attribute__((objc_direct));
- (void)invalidateNativeStateRefresh __attribute__((objc_direct));
- (void)nativeNavigationStateChanged:(content::InvalidateTypes)flags fromContents:(content::WebContents*)contents __attribute__((objc_direct));
- (void)nativeTargetURLChanged:(const GURL&)url fromContents:(content::WebContents*)contents __attribute__((objc_direct));
- (CoreUIDelegateBridge*)coreUIDelegateBridge __attribute__((objc_direct));
- (id)coreUIDelegate __attribute__((objc_direct));
- (void)nativeContentsDestroyed __attribute__((objc_direct));
- (void)nativePageMovedAway __attribute__((objc_direct));
- (void)coreDidShowJavaScriptPopup __attribute__((objc_direct));
- (id)serviceNamed:(NSString*)className __attribute__((objc_direct));
- (ArcWebContentsNavigationController*)navigationController;
- (ArcWebContentsNavigationController*)coreNavigationController __attribute__((objc_direct));
- (id)navigationDelegate __attribute__((objc_direct));
- (id)uiDelegate;
- (void)nativeContentsClosing __attribute__((objc_direct));
- (void)nativeContentsClosingWithRestorationID:(ArcSessionID*)identifier __attribute__((objc_direct));
- (NSNumber*)coreDiagnosticID __attribute__((objc_direct));
@property(nonatomic, copy) NSString* title;
@property(nonatomic, strong) NSURL* url;
@property(nonatomic, copy) NSString* selectedText;
@property(nonatomic, strong) NSImage* favicon;
@property(nonatomic) BOOL isLoading;
@property(nonatomic) double loadProgress;
@property(nonatomic) BOOL isReadyToDisplay;
@property(nonatomic) int navigationID;
@property(nonatomic) int blockedResourceCount;
@property(nonatomic) BOOL canGoBack;
@property(nonatomic) BOOL canGoForward;
@property(nonatomic) BOOL undoableFieldActive;
@property(nonatomic) BOOL freeformTextFieldActive;
@property(nonatomic) BOOL passwordTextFieldActive;
@property(nonatomic) BOOL hadFormOrUserEdits;
@property(nonatomic) BOOL hasDirtyTextField;
@property(nonatomic) BOOL hasFocus;
@property(nonatomic, strong) NSString* inputEvent;
@property(nonatomic, strong) NSMutableIndexSet* tabTraits;
@property(nonatomic) NSInteger state;
@property(nonatomic) NSInteger visibility;
@property(nonatomic) float zoomLevel;
@property(nonatomic, strong) ArcColor* themeColor;
@property(nonatomic, strong) ArcColor4f* rootBackgroundColor;
@property(nonatomic) CGSize pendingRenderFrameViewportSize;
@property(nonatomic, strong) ArcBackForwardList* backForwardList;
@property(nonatomic, strong) ArcWebContentsPDFController* pdfController;
@property(nonatomic, weak) id<ArcWebContentsUserActivityDelegate> userActivityDelegate;
@end

ARC_EXPORT @interface ArcSecureContext : NSObject
- (instancetype)initWithSecureContext:(const void*)contents;
@property(nonatomic, readonly) NSUInteger state;
@end

namespace {
struct CoreSecuritySnapshot {
  NSUInteger state = 0;
};
}  // namespace

@implementation ArcSecureContext {
  NSUInteger _state;
}
- (instancetype)initWithSecureContext:(const void*)snapshot {
  if ((self = [super init]) && snapshot) {
    _state = static_cast<const CoreSecuritySnapshot*>(snapshot)->state;
  }
  return self;
}
- (NSUInteger)state { return _state; }
@end

@protocol CoreContentsDelegate <NSObject>
- (NSInteger)webContents:(ArcWebContents*)contents decidePolicyForNavigationAction:(ArcNavigationAction*)action;
- (void)webContentsClosingImminent:(ArcWebContents*)contents withSessionID:(ArcSessionID*)identifier;
- (void)webContents:(ArcWebContents*)contents didCloseWithSessionID:(ArcSessionID*)identifier;
- (void)webContents:(ArcWebContents*)contents didChangeStatusText:(NSString*)text;
- (void)webContents:(ArcWebContents*)contents didChangeVisibleSecurityState:(ArcSecureContext*)context;
- (void)webContentsRenderViewReady:(ArcWebContents*)contents;
- (void)webContentsProcessGone:(ArcWebContents*)contents;
- (void)webContents:(ArcWebContents*)contents didChangeAudibleState:(BOOL)audible;
- (void)webContents:(ArcWebContents*)contents didChangeMuteState:(BOOL)muted;
- (void)webContents:(ArcWebContents*)contents hasBlockedPopupWindowsChanged:(BOOL)blocked;
// 0 is back, 1 is forward.
- (BOOL)webContents:(ArcWebContents*)contents canExternallyNavigate:(NSUInteger)direction;
- (void)webContents:(ArcWebContents*)contents willExternallyNavigate:(NSUInteger)direction;
- (void)webContents:(ArcWebContents*)contents didConsumeKey:(int)key withModifierFlags:(int)flags
    underlyingEventType:(NSUInteger)type;
- (void)webContents:(ArcWebContents*)contents onCopyLinkToContextMenu:(NSString*)link;
@end

// The stored bridge survives nil unregister. Every nonnil delegate assignment
// replaces it, so an old queued weak bridge expires even for the same delegate.
@interface CoreUIDelegateBridge : NSObject
@property(nonatomic, weak) id<CoreContentsDelegate> delegate;
@end
@implementation CoreUIDelegateBridge
@synthesize delegate = _delegate;
@end

namespace {
void PostCoreUI(void (^callback)()) {
  content::GetUIThreadTaskRunner({})->PostTask(
      FROM_HERE, base::BindOnce([](void (^work)()) { work(); }, callback));
}

// Arc's engine doesn't ask about form submissions, GET or POST (navigation-forms golden).
bool NeedsNavigationPolicy(content::NavigationHandle* handle) {
  return handle->IsInPrimaryMainFrame() && handle->IsRendererInitiated() &&
      !handle->IsSameDocument() && handle->GetReloadType() == content::ReloadType::NONE &&
      (handle->GetPageTransition() & ui::PAGE_TRANSITION_FORWARD_BACK) == 0 &&
      !ui::PageTransitionCoreTypeIs(handle->GetPageTransition(), ui::PAGE_TRANSITION_FORM_SUBMIT);
}

// A tab an agent made over the debugging connection, or a page opened from one. It can't open other apps, except
// right after the person's own click or key press in it.
class AgentPage final : public content::WebContentsObserver, public content::WebContentsUserData<AgentPage> {
 public:
  static bool Blocks(content::WebContents* source, const GURL& url) {
    AgentPage* page = FromWebContents(source);
    if (!page || base::TimeTicks::Now() - page->person_acted_ <= blink::kActivationLifespan ||
        ProfileIOData::IsHandledURL(url)) {
      return false;
    }
    // A site can handle mailto: and the like too, which opens no app.
    auto* sites = ProtocolHandlerRegistryFactory::GetForBrowserContext(source->GetBrowserContext());
    return !sites || !sites->IsHandledProtocol(url.scheme());
  }
  static bool Blocks(content::NavigationHandle* handle) {
    // A new page's first address is the opener's doing, and can come before DidOpenRequestedURL.
    if (const auto& token = handle->GetInitiatorFrameToken()) {
      auto* source = content::WebContents::FromRenderFrameHost(content::RenderFrameHost::FromFrameToken(
          content::GlobalRenderFrameHostToken(handle->GetInitiatorProcessId(), *token)));
      if (source && FromWebContents(source)) { return Blocks(source, handle->GetURL()); }
    }
    return Blocks(handle->GetWebContents(), handle->GetURL());
  }

  static void MarkCreated(content::WebContents* contents, bool in_background) {
    CreateForWebContents(contents);
    FromWebContents(contents)->in_background_ = in_background;
    // Chromium shows a browser's first tab.
    if (in_background) { contents->WasHidden(); }
    // Chromium gives it the size of the page that's shown. In a window that shows none, a click would hit nothing.
    auto* tab = tabs::TabInterface::MaybeGetFromContents(contents);
    if (tab && contents->GetSize().IsEmpty()) {
      contents->Resize(gfx::Rect(tab->GetBrowserWindowInterface()->GetWindow()->GetBounds().size()));
    }
  }
  static bool IsNewInBackground(content::WebContents* contents) {
    AgentPage* page = FromWebContents(contents);
    return page && page->in_background_;
  }

  // Only a new page: a link can also end up in a tab the person already had. The person's own click counts in the new
  // page too, because a meeting link often opens a tab that starts the app.
  static void MarkOpened(content::WebContents* source, content::WebContents* opened) {
    AgentPage* page = FromWebContents(source);
    if (!page || source == opened || !opened->GetController().IsInitialNavigation()) { return; }
    CreateForWebContents(opened);
    FromWebContents(opened)->person_acted_ = page->person_acted_;
  }

 private:
  friend content::WebContentsUserData<AgentPage>;
  explicit AgentPage(content::WebContents* contents)
      : content::WebContentsObserver(contents), content::WebContentsUserData<AgentPage>(*contents) {}
  void DidGetUserInteraction(const blink::WebInputEvent& event) override {
    if (event.GetType() != blink::WebInputEvent::Type::kGestureScrollBegin &&
        !(event.GetModifiers() & blink::WebInputEvent::kFromDebugger)) {
      person_acted_ = base::TimeTicks::Now();
    }
  }
  void DidOpenRequestedURL(content::WebContents* opened, content::RenderFrameHost*, const GURL&,
                           const content::Referrer&, WindowOpenDisposition, ui::PageTransition, bool, bool) override {
    MarkOpened(web_contents(), opened);
  }
  base::TimeTicks person_acted_;
  bool in_background_ = false;
  WEB_CONTENTS_USER_DATA_KEY_DECL();
};
WEB_CONTENTS_USER_DATA_KEY_IMPL(AgentPage);

class CoreNavigationPolicyThrottle final : public content::NavigationThrottle {
 public:
  explicit CoreNavigationPolicyThrottle(content::NavigationThrottleRegistry& registry)
      : content::NavigationThrottle(registry) {}
  const char* GetNameForLogging() override { return "ArcNavigationPolicy"; }
  ThrottleCheckResult WillStartRequest() override {
    auto* handle = navigation_handle();
    if (AgentPage::Blocks(handle)) { return CANCEL_AND_IGNORE; }
    if (!NeedsNavigationPolicy(handle)) {
      return PROCEED;
    }
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:handle->GetWebContents()];
    id<CoreContentsDelegate> delegate = [owner navigationDelegate];
    if (![delegate respondsToSelector:@selector(webContents:decidePolicyForNavigationAction:)]) {
      return PROCEED;
    }
    const NSInteger policy = [delegate webContents:owner
        decidePolicyForNavigationAction:arc::CreateNavigationAction(handle, 1)];
    // The delegate returns the destination disposition; current-tab navigation
    // continues here. Any other page is opened by us, as Arc's engine does: a
    // pinned tab's link to another site, which Arc then shows in Peek.
    if (policy == 1) { return PROCEED; }
    return arc::OpenNavigationElsewhere(handle, policy) ? CANCEL_AND_IGNORE : PROCEED;
  }
  ThrottleCheckResult WillRedirectRequest() override {
    return AgentPage::Blocks(navigation_handle()) ? CANCEL_AND_IGNORE : PROCEED;
  }
};

class ArcContentsObserver : public content::WebContentsObserver,
                            public blocked_content::UrlListManager::Observer,
                            public content::RenderWidgetHost::InputEventObserver,
                            public zoom::ZoomObserver {
 public:
  ArcContentsObserver(content::WebContents* contents, ArcWebContents* wrapper)
      : content::WebContentsObserver(contents), wrapper_(wrapper),
        history_model_(arc::CreateCoreHistoryModel(contents)) {
    ObserveZoom();
    ObserveKeys();
  }
  // A page that already had a wrapper (an extension moved it to another window) won't report these again.
  void FillFromLivePage() {
    if (auto* entry = web_contents()->GetController().GetLastCommittedEntry();
        entry && entry->GetFavicon().valid && !entry->GetFavicon().image.IsEmpty()) {
      wrapper_.favicon = entry->GetFavicon().image.AsNSImage();
    }
    NSMutableIndexSet* traits = [NSMutableIndexSet indexSet];
    for (uint32_t trait : ActiveTraits(web_contents())) { [traits addIndex:trait]; }
    if (traits.count) { wrapper_.tabTraits = traits; }
    if (const auto color = web_contents()->GetThemeColor()) {
      wrapper_.themeColor = [ArcColor colorWithSkColor:*color];
    }
    // Not from a text field: only the page itself says whether it's a password.
    if (auto* view = web_contents()->GetRenderWidgetHostView(); view && !web_contents()->IsFocusedElementEditable()) {
      selected_text_ = view->GetSelectedText();
      wrapper_.selectedText = selected_text_.empty() ? nil : ArcNSString(selected_text_);
    }
  }
  void ObserveZoom() {
    auto* controller = web_contents() ? zoom::ZoomController::FromWebContents(web_contents()) : nullptr;
    if (controller && !zoom_observation_.IsObserving()) { zoom_observation_.Observe(controller); }
  }
  // The level also changes from the menu, an extension, or another tab of the same site.
  void OnZoomChanged(const zoom::ZoomController::ZoomChangedEventData& data) override {
    const float factor = blink::ZoomLevelToZoomFactor(data.new_zoom_level);
    __weak ArcWebContents* weak_owner = wrapper_;
    PostCoreUI(^{
      ArcWebContents* owner = weak_owner;
      if (owner && owner.zoomLevel != factor) { owner.zoomLevel = factor; }
    });
  }
  void OnZoomControllerDestroyed(zoom::ZoomController*) override { zoom_observation_.Reset(); }
  // An unloaded page loads again when it's next shown. One that is on screen already (the other half of a split view,
  // unloaded by an extension) would stay blank.
  void WasDiscarded() override {
    content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
        [](base::WeakPtr<content::WebContents> page) {
          if (page && page->WasDiscarded() && page->GetVisibility() == content::Visibility::VISIBLE) {
            page->GetController().LoadIfNecessary();
          }
        }, web_contents()->GetWeakPtr()));
  }
  void DidStartNavigation(content::NavigationHandle* handle) override {
    if (!handle->IsInPrimaryMainFrame()) { return; }
    ArcWebContents* wrapper = wrapper_;
    ++navigation_generation_;
    [wrapper invalidateNativeStateRefresh];
    // The controller posts the observer call at receipt, like native 436bbc0.
    // Synchronous throttle policy naturally precedes delivery on this UI stack;
    // no barrier is imposed across an asynchronous beforeunload or nested loop.
    [[wrapper coreNavigationController] didStartNavigation:handle];
  }
  void DidRedirectNavigation(content::NavigationHandle* handle) override {
    ArcWebContents* wrapper = wrapper_;
    [[wrapper coreNavigationController] didRedirectNavigation:handle];
  }
  void DidFinishNavigation(content::NavigationHandle* handle) override {
    if (!handle->IsInPrimaryMainFrame()) { return; }
    ArcWebContents* wrapper = wrapper_;
    const bool committed = handle->HasCommitted();
    const bool in_page = handle->IsSameDocument();
    if (committed && !in_page) {
      SetHasBlockedPopups(false);
      SelectText({});
      ObserveKeys();
    }
    // Chrome attaches this helper when the page joins a browser.
    if (auto* popups = blocked_content::PopupBlockerTabHelper::FromWebContents(web_contents());
        popups && !popups_observation_.IsObserving()) {
      popups_observation_.Observe(popups->manager());
    }
    ObserveZoom();
    const bool restored = handle->IsServedFromBackForwardCache();
    const int error = handle->GetNetErrorCode();
    const uint64_t generation = ++navigation_generation_;
    auto native = web_contents()->GetWeakPtr();
    ArcNavigation* navigation = [ArcNavigation snapshotForNavigationHandle:handle];
    if (committed) { [wrapper refreshNativeState]; }
    // Zoom still calls out synchronously. A close or superseding navigation in
    // that setter must not let this older finish overwrite controller state.
    // This protects event receipt; queued deliveries have no generation filter.
    if (!native || generation != navigation_generation_) { return; }
    [[wrapper coreNavigationController] didFinishNavigationSnapshot:navigation inPage:in_page
        committed:committed error:error restored:restored];
  }
  void DidFinishLoad(content::RenderFrameHost* frame, const GURL&) override {
    if (web_contents() && frame == web_contents()->GetPrimaryMainFrame()) {
      [[wrapper_ coreNavigationController] didFinishDocumentLoad];
    }
  }
  void NativeNavigationStateChanged(content::InvalidateTypes flags) {
    if (!web_contents()) { return; }
    const NativeNavigationState state = CaptureState(flags);
    __weak ArcWebContents* weak_owner = wrapper_;
    // Native 4385538 posts each branch separately in this order. Capture and
    // counter advancement happen now; delivery is not tied to a navigation
    // generation, NavigationHandle, observer lifetime, or native WC lifetime.
    if (flags & content::INVALIDATE_TYPE_URL) {
      PostCoreUI(^{
        ArcWebContents* owner = weak_owner;
        if (!owner) { return; }
        owner.url = state.url;
        owner.navigationID = state.identifier;
      });
    }
    if (flags & content::INVALIDATE_TYPE_TITLE) {
      PostCoreUI(^{
        ArcWebContents* owner = weak_owner;
        if (owner) { owner.title = state.title; }
      });
    }
    if (flags & content::INVALIDATE_TYPE_LOAD) {
      PostCoreUI(^{
        ArcWebContents* owner = weak_owner;
        if (!owner) { return; }
        owner.isLoading = state.loading;
        // Native 44130fc queries history after loading, then again after the
        // back setter. Reacquire the current native pointer after each callout.
        auto* native = [owner webContents];
        const bool back = native && native->GetController().CanGoBack();
        owner.canGoBack = back;
        native = [owner webContents];
        const bool forward = native && native->GetController().CanGoForward();
        owner.canGoForward = forward;
      });
      __weak CoreUIDelegateBridge* weak_bridge = [wrapper_ coreUIDelegateBridge];
      PostCoreUI(^{
        ArcWebContents* owner = weak_owner;
        CoreUIDelegateBridge* bridge = weak_bridge;
        id<CoreContentsDelegate> delegate = bridge.delegate;
        if (owner && [delegate respondsToSelector:@selector(webContents:didChangeStatusText:)]) {
          [delegate webContents:owner didChangeStatusText:state.status];
        }
      });
    }
    if (flags & content::INVALIDATE_TYPE_TAB) {
      PostCoreUI(^{
        ArcWebContents* owner = weak_owner;
        if (owner) { owner.favicon = state.favicon.IsEmpty() ? nil : state.favicon.AsNSImage(); }
      });
    }
    // Native TAB falls through to traits; TAB|AUDIO still posts once.
    if (flags & (content::INVALIDATE_TYPE_TAB | content::INVALIDATE_TYPE_AUDIO)) {
      PostCoreUI(^{
        // Read on delivery: Chromium sends this notification before it updates the tab's alerts.
        ArcWebContents* owner = weak_owner;
        auto* native = [owner webContents];
        if (!native) { return; }
        NSMutableIndexSet* traits = [NSMutableIndexSet indexSet];
        for (uint32_t trait : ActiveTraits(native)) { [traits addIndex:trait]; }
        owner.tabTraits = traits;
      });
    }
  }
  void NativeTargetURLChanged(const GURL& url) {
    ArcWebContents* wrapper __attribute__((objc_precise_lifetime)) = wrapper_;
    NSString* text = url.is_empty() ? @"" : ArcNSString(
        url_formatter::ElideUrl(url, gfx::FontList(), 400));
    // Native 4388630 uses InvokeSync, after forwarding to Chrome. The normal
    // renderer and ClearTargetURL sites both reach the hook. Nondefault native
    // width/font selection remains unaudited; 400/default is the proven fallback.
    CoreUIDelegateBridge* bridge = [wrapper coreUIDelegateBridge];
    id<CoreContentsDelegate> delegate = bridge.delegate;
    if ([delegate respondsToSelector:@selector(webContents:didChangeStatusText:)]) {
      [delegate webContents:wrapper didChangeStatusText:text];
    }
  }
  void NavigationEntryCommitted(const content::LoadCommittedDetails&) override {
    UpdateHistory();
  }
  void NavigationListPruned(const content::PrunedDetails&) override { UpdateHistory(); }
  void NavigationEntriesDeleted() override { UpdateHistory(); }
  void NavigationEntryChanged(const content::EntryChangedDetails& details) override {
    if (arc::UpdateCoreHistoryEntry(history_model_, details.changed_entry,
                                    details.index)) {
      PostHistory();
    }
  }
  void LoadProgressChanged(double progress) override {
    __weak ArcWebContents* weak_owner = wrapper_;
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      if (owner) { owner.loadProgress = progress; }
    });
  }
  void OnVisibilityChanged(content::Visibility visibility) override {
    const NSInteger value = static_cast<NSInteger>(visibility);
    __weak ArcWebContents* weak_owner = wrapper_;
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      if (owner) { owner.visibility = value; }
    });
    if (visibility == content::Visibility::VISIBLE) { [wrapper_ returnToBrowserSoon]; }
    // Another Space in the same window can belong to another profile, and so to another browser.
    content::GetUIThreadTaskRunner({})->PostTask(
        FROM_HERE, base::BindOnce(&arc::ArcBrowserWindow::PageVisibilityChanged, web_contents()->GetWeakPtr()));
  }
  void DidChangeVisibleSecurityState() override {
    if (!web_contents()) { return; }
    const auto level = chrome_security_state::GetSecurityLevel(web_contents());
    const CoreSecuritySnapshot snapshot{
        level == security_state::NONE ? 0u : level == security_state::SECURE ? 1u : 2u};
    __weak ArcWebContents* weak_owner = wrapper_;
    __weak CoreUIDelegateBridge* weak_bridge = [wrapper_ coreUIDelegateBridge];
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      CoreUIDelegateBridge* bridge __attribute__((objc_precise_lifetime)) = weak_bridge;
      id<CoreContentsDelegate> delegate = bridge.delegate;
      if (owner && [delegate respondsToSelector:@selector(webContents:didChangeVisibleSecurityState:)]) {
        ArcSecureContext* context = [[ArcSecureContext alloc] initWithSecureContext:&snapshot];
        [delegate webContents:owner didChangeVisibleSecurityState:context];
      }
    });
  }
  // Arc draws its own crashed-page screen from this; -errorStatus has the reason.
  void PrimaryMainFrameRenderProcessGone(base::TerminationStatus status) override {
    switch (status) {
      case base::TERMINATION_STATUS_NORMAL_TERMINATION:
      case base::TERMINATION_STATUS_STILL_RUNNING:
        return;
      default:
        break;
    }
    SelectText({});
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      // Arc's crash screen is see-through, and would show the dead page's colour. The next page's first frame sets it.
      owner.rootBackgroundColor = nil;
      if ([delegate respondsToSelector:@selector(webContentsProcessGone:)]) { [delegate webContentsProcessGone:owner]; }
    });
  }
  // The page has a live process again: Arc takes its crashed-page screen away.
  void RenderViewReady() override {
    ObserveKeys();
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      if ([delegate respondsToSelector:@selector(webContentsRenderViewReady:)]) {
        [delegate webContentsRenderViewReady:owner];
      }
    });
  }
  void RenderViewDeleted(content::RenderViewHost* view) override {
    if (keys_observation_.IsObservingSource(view->GetWidget())) { keys_observation_.RemoveObservation(view->GetWidget()); }
  }
  // The page used a key, so Arc's shortcut for it didn't run: Arc offers to run it when it's pressed again, and leaves
  // Escape to a page that uses it. As in Arc's engine, not for keys pressed in a frame that has a process of its own.
  void OnInputEventAck(const content::RenderWidgetHost&, blink::mojom::InputEventResultSource,
                       blink::mojom::InputEventResultState state, const blink::WebInputEvent& event) override {
    if (state != blink::mojom::InputEventResultState::kConsumed ||
        !blink::WebInputEvent::IsKeyboardEventType(event.GetType()) ||
        (event.GetModifiers() & blink::WebInputEvent::kFromDebugger) || !web_contents() ||
        web_contents()->GetVisibility() == content::Visibility::HIDDEN) {
      return;
    }
    NSEvent* key = static_cast<const input::NativeWebKeyboardEvent&>(event).os_event.Get();
    if (!key || !IsShortcut(key)) { return; }
    NSUInteger type = 0;
    switch (event.GetType()) {
      case blink::WebInputEvent::Type::kKeyDown: type = 1; break;
      case blink::WebInputEvent::Type::kKeyUp: type = 2; break;
      case blink::WebInputEvent::Type::kChar: type = 3; break;
      default: break;
    }
    const int code = key.keyCode;
    const int flags = static_cast<int>(key.modifierFlags);
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      if ([delegate respondsToSelector:@selector(webContents:didConsumeKey:withModifierFlags:underlyingEventType:)]) {
        [delegate webContents:owner didConsumeKey:code withModifierFlags:flags underlyingEventType:type];
      }
    });
  }
  void OnAudioStateChanged(bool audible) override {
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      if ([delegate respondsToSelector:@selector(webContents:didChangeAudibleState:)]) {
        [delegate webContents:owner didChangeAudibleState:audible];
      }
    });
  }
  void DidUpdateAudioMutingState(bool muted) override {
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      if ([delegate respondsToSelector:@selector(webContents:didChangeMuteState:)]) {
        [delegate webContents:owner didChangeMuteState:muted];
      }
    });
  }
  // blocked_content::UrlListManager::Observer: a pop-up was blocked on this page.
  void BlockedUrlAdded(int32_t, const GURL&) override { SetHasBlockedPopups(true); }
  void OnUrlListManagerDestroying(blocked_content::UrlListManager*) override { popups_observation_.Reset(); }
  void SetHasBlockedPopups(bool blocked) {
    if (has_blocked_popups_ == blocked) { return; }
    has_blocked_popups_ = blocked;
    PostUI(^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
      if ([delegate respondsToSelector:@selector(webContents:hasBlockedPopupWindowsChanged:)]) {
        [delegate webContents:owner hasBlockedPopupWindowsChanged:blocked];
      }
    });
  }
  void DidChangeThemeColor() override {
    if (!web_contents()) { return; }
    const auto color = web_contents()->GetThemeColor();
    __weak ArcWebContents* weak_owner = wrapper_;
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      if (owner) { owner.themeColor = color ? [ArcColor colorWithSkColor:*color] : nil; }
    });
  }
  // From any frame of the page, and empty for a password. Copy URL as Quote and Use Selection to Find need it.
  void OnTextSelectionChanged(content::RenderFrameHost* frame, std::u16string_view text) override {
    if (frame->IsActive()) { SelectText(text); }
  }
  void OnWebContentsFocused(content::RenderWidgetHost*) override {
    if (!web_contents()) { return; }
    auto native = web_contents()->GetWeakPtr();
    __weak ArcWebContents* weak_owner = wrapper_;
    // Gained focus first hops through a weak native task. Only a surviving
    // native peer produces the second, weak-owner property publication.
    PostCoreUI(^{
      if (native) { PostFocus(weak_owner, true); }
    });
    [wrapper_ returnToBrowserSoon];
    // The app shows tabs by itself, so the focused page is what tells Chromium which tab is the active one.
    content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(&ActivateTab, native));
  }
  void OnWebContentsLostFocus(content::RenderWidgetHost*) override {
    PostFocus(wrapper_, false);
  }
  void WebContentsDestroyed() override {
    ArcWebContents* wrapper = wrapper_;
    Observe(nullptr);
    [wrapper nativeContentsDestroyed];
  }
 private:
  struct NativeNavigationState {
    int32_t identifier = 0;
    bool loading = false;
    NSURL* __strong url = nil;
    NSString* __strong title = nil;
    NSString* __strong status = nil;
    gfx::Image favicon;
  };
  // What the tab is using, in Arc's numbers (ADKModels.TabTrait). 1 shows the recording dot in the sidebar.
  static std::vector<uint32_t> ActiveTraits(content::WebContents* contents) {
    std::vector<uint32_t> traits;
    tabs::TabInterface* tab = tabs::TabInterface::MaybeGetFromContents(contents);
    auto* alerts = tab ? tabs::TabAlertController::From(tab) : nullptr;
    if (!alerts) { return traits; }
    for (tabs::TabAlert alert : alerts->GetAllActiveAlerts()) {
      switch (alert) {
        case tabs::TabAlert::kMediaRecording:
        case tabs::TabAlert::kAudioRecording:
        case tabs::TabAlert::kVideoRecording: traits.push_back(1); break;
        case tabs::TabAlert::kTabCapturing: traits.push_back(2); break;
        case tabs::TabAlert::kAudioPlaying: traits.push_back(3); break;
        case tabs::TabAlert::kAudioMuting: traits.push_back(4); break;
        case tabs::TabAlert::kBluetoothConnected: traits.push_back(5); break;
        case tabs::TabAlert::kBluetoothScanActive: traits.push_back(6); break;
        case tabs::TabAlert::kUsbConnected: traits.push_back(7); break;
        case tabs::TabAlert::kHidConnected: traits.push_back(8); break;
        case tabs::TabAlert::kSerialConnected: traits.push_back(9); break;
        case tabs::TabAlert::kPipPlaying: traits.push_back(10); break;
        case tabs::TabAlert::kDesktopCapturing: traits.push_back(11); break;
        case tabs::TabAlert::kVrPresentingInHeadset: traits.push_back(12); break;
        default: break;
      }
    }
    return traits;
  }
  NativeNavigationState CaptureState(content::InvalidateTypes flags) {
    NativeNavigationState state;
    auto* native = web_contents();
    if (flags & content::INVALIDATE_TYPE_URL) {
      auto* committed = native->GetController().GetLastCommittedEntry();
      const GURL& url = committed ? committed->GetVirtualURL() : native->GetVisibleURL();
      state.url = ArcPageNSURL(url.is_empty() ? native->GetVisibleURL() : url);
      // Native 4385614 captures the old signed32 value and advances immediately,
      // even if its queued delivery is subsequently canceled by wrapper death.
      state.identifier = std::bit_cast<int32_t>(next_navigation_id_++);
    }
    if (flags & content::INVALIDATE_TYPE_TITLE) {
      state.title = native->GetTitle().empty() ? nil : ArcNSString(native->GetTitle());
    }
    if (flags & content::INVALIDATE_TYPE_LOAD) {
      state.loading = native->ShouldShowLoadingUI();
      auto* helper = CoreTabHelper::FromWebContents(native);
      // GetStatusText delegates to the exact static native status helper.
      state.status = helper ? ArcNSString(helper->GetStatusText()) : @"";
    }
    if (flags & content::INVALIDATE_TYPE_TAB) {
      auto* entry = native->GetController().GetLastCommittedEntry();
      if (entry && entry->GetFavicon().valid) { state.favicon = entry->GetFavicon().image; }
    }
    return state;
  }
  // Like Arc's engine, tells the app later, and nil when nothing is selected. Dragging changes the selection many times a
  // second, so what's still on its way takes the newest text along.
  void SelectText(std::u16string_view text) {
    if (selected_text_ == text) { return; }
    selected_text_ = text;
    if (selection_on_its_way_) { return; }
    selection_on_its_way_ = true;
    content::GetUIThreadTaskRunner({})->PostTask(
        FROM_HERE, base::BindOnce(&ArcContentsObserver::SendSelectedText, weak_factory_.GetWeakPtr()));
  }
  void SendSelectedText() {
    selection_on_its_way_ = false;
    // The app can close the page while it's told, and this observer with it.
    ArcWebContents* owner __attribute__((objc_precise_lifetime)) = wrapper_;
    owner.selectedText = selected_text_.empty() ? nil : ArcNSString(selected_text_);
  }
  // Delivers to the UI delegate that is current when the task runs.
  void PostUI(void (^deliver)(ArcWebContents*, id<CoreContentsDelegate>)) {
    __weak ArcWebContents* weak_owner = wrapper_;
    __weak CoreUIDelegateBridge* weak_bridge = [wrapper_ coreUIDelegateBridge];
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      CoreUIDelegateBridge* bridge __attribute__((objc_precise_lifetime)) = weak_bridge;
      if (owner && bridge.delegate) { deliver(owner, bridge.delegate); }
    });
  }
  // The keys of the page itself. A page gets another widget when it moves to another process.
  void ObserveKeys() {
    content::RenderViewHost* view = web_contents() ? web_contents()->GetPrimaryMainFrame()->GetRenderViewHost() : nullptr;
    if (view && !keys_observation_.IsObservingSource(view->GetWidget())) { keys_observation_.AddObservation(view->GetWidget()); }
  }
  // Arc's engine reports every key a page uses, also typed text. The app acts only on Escape and on keys with a modifier,
  // so what the user types stays here. That includes characters typed with Option, such as @ on a German keyboard: a page
  // can take text without a text field, for example a terminal. A password field is left alone.
  bool IsShortcut(NSEvent* key) {
    if (wrapper_.passwordTextFieldActive) { return false; }
    if (key.keyCode == kVK_Escape || (key.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
      return true;
    }
    if (!(key.modifierFlags & NSEventModifierFlagOption) || web_contents()->IsFocusedElementEditable()) { return false; }
    // Only presses of keys have characters: asking the press of Option itself for them throws. A dead key has none yet.
    NSString* typed = key.type == NSEventTypeKeyDown || key.type == NSEventTypeKeyUp ? key.characters : nil;
    if (typed.length == 0) { return false; }
    const unichar first = [typed characterAtIndex:0];
    return first < ' ' || first == NSDeleteCharacter || (first >= NSUpArrowFunctionKey && first <= NSModeSwitchFunctionKey);
  }
  static void ActivateTab(base::WeakPtr<content::WebContents> contents) {
    auto* tab = contents ? tabs::TabInterface::MaybeGetFromContents(contents.get()) : nullptr;
    BrowserWindowInterface* browser = tab ? tab->GetBrowserWindowInterface() : nullptr;
    TabStripModel* tabs = browser ? browser->GetTabStripModel() : nullptr;
    const int index = tabs ? tabs->GetIndexOfWebContents(contents.get()) : TabStripModel::kNoTab;
    if (index != TabStripModel::kNoTab && index != tabs->active_index()) {
      const auto selecting = arc::AppSelectsTab();
      tabs->ActivateTabAt(index);
    }
  }
  static void PostFocus(ArcWebContents* wrapper, bool focused) {
    __weak ArcWebContents* weak_owner = wrapper;
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      if (owner) { owner.hasFocus = focused; }
    });
  }
  void UpdateHistory() {
    if (!web_contents()) { return; }
    arc::RefreshCoreHistoryModel(history_model_, web_contents());
    PostHistory();
  }
  void PostHistory() {
    const auto model = history_model_;
    __weak ArcWebContents* weak_owner = wrapper_;
    PostCoreUI(^{
      ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
      if (owner) { owner.backForwardList = arc::CreateCoreBackForwardList(model); }
    });
  }
  __weak ArcWebContents* wrapper_;
  uint64_t navigation_generation_ = 0;
  bool has_blocked_popups_ = false;
  base::ScopedObservation<blocked_content::UrlListManager, blocked_content::UrlListManager::Observer>
      popups_observation_{this};
  base::ScopedObservation<zoom::ZoomController, zoom::ZoomObserver> zoom_observation_{this};
  base::ScopedMultiSourceObservation<content::RenderWidgetHost, content::RenderWidgetHost::InputEventObserver>
      keys_observation_{this};
  uint32_t next_navigation_id_ = 0;
  std::shared_ptr<arc::CoreHistoryModel> history_model_;
  std::u16string selected_text_;
  bool selection_on_its_way_ = false;
  base::WeakPtrFactory<ArcContentsObserver> weak_factory_{this};
};

class ArcContentsData : public content::WebContentsUserData<ArcContentsData> {
 public:
  // The native tab retains its wrapper; an unattached, wrapper-owned contents instead uses weak_wrapper.
  ArcWebContents* __strong wrapper;
  ArcWebContents* __weak weak_wrapper;
 private:
  explicit ArcContentsData(content::WebContents* contents) : content::WebContentsUserData<ArcContentsData>(*contents) {}
  friend content::WebContentsUserData<ArcContentsData>;
  WEB_CONTENTS_USER_DATA_KEY_DECL();
};
WEB_CONTENTS_USER_DATA_KEY_IMPL(ArcContentsData);

void ForwardNavigationState(content::WebContents* contents, content::InvalidateTypes flags) {
  auto* data = ArcContentsData::FromWebContents(contents);
  ArcWebContents* wrapper __attribute__((objc_precise_lifetime)) =
      data ? (data->wrapper ?: data->weak_wrapper) : nil;
  [wrapper nativeNavigationStateChanged:flags fromContents:contents];
}
void ForwardTargetURL(content::WebContents* contents, const GURL& url) {
  auto* data = ArcContentsData::FromWebContents(contents);
  ArcWebContents* wrapper __attribute__((objc_precise_lifetime)) =
      data ? (data->wrapper ?: data->weak_wrapper) : nil;
  [wrapper nativeTargetURLChanged:url fromContents:contents];
}


uint64_t NextDiagnosticID() {
  static constinit uint64_t next = 0;
  return ++next;
}
// The page's wrapper, if it has one: a native event never creates it.
ArcWebContents* ExistingWrapper(content::WebContents* contents) {
  auto* data = contents ? ArcContentsData::FromWebContents(contents) : nullptr;
  return data ? (data->wrapper ?: data->weak_wrapper) : nil;
}

// Tells the page's UI delegate later, if the app still has both then.
void PostToUIDelegate(content::WebContents* contents, void (^deliver)(ArcWebContents*, id<CoreContentsDelegate>)) {
  __weak ArcWebContents* weak_owner = ExistingWrapper(contents);
  __weak CoreUIDelegateBridge* weak_bridge = [weak_owner coreUIDelegateBridge];
  PostCoreUI(^{
    ArcWebContents* owner __attribute__((objc_precise_lifetime)) = weak_owner;
    CoreUIDelegateBridge* bridge __attribute__((objc_precise_lifetime)) = weak_bridge;
    if (owner && bridge.delegate) { deliver(owner, bridge.delegate); }
  });
}

// DevTools' toolbox page, kept with the page it belongs to. Chromium creates it once, and a page that an extension moves
// to another window gets a new wrapper there, with a new view.
constinit char kDevToolsToolboxKey = 0;
struct DevToolsToolbox final : public base::SupportsUserData::Data {
  base::WeakPtr<content::WebContents> page;
  gfx::Rect place;
};
DevToolsToolbox* ToolboxOf(content::WebContents* contents) {
  auto* toolbox = contents ? static_cast<DevToolsToolbox*>(contents->GetUserData(&kDevToolsToolboxKey)) : nullptr;
  return toolbox && toolbox->page ? toolbox : nullptr;
}
}  // namespace

namespace arc {
// Asked while the fingers move, so the answer can't wait for a task. Arc says yes for back in a tab opened from another.
bool CanSwipeOutOfPage(content::WebContents* contents, bool forward) {
  ArcWebContents* owner __attribute__((objc_precise_lifetime)) = ExistingWrapper(contents);
  id<CoreContentsDelegate> delegate = [owner uiDelegate];
  return [delegate respondsToSelector:@selector(webContents:canExternallyNavigate:)] &&
      [delegate webContents:owner canExternallyNavigate:forward ? 1 : 0];
}

// Arc closes the tab here, which must not happen inside the swipe's own event.
void SwipeOutOfPage(content::WebContents* contents, bool forward) {
  PostToUIDelegate(contents, ^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
    if ([delegate respondsToSelector:@selector(webContents:willExternallyNavigate:)]) {
      [delegate webContents:owner willExternallyNavigate:forward ? 1 : 0];
    }
  });
}

// Arc then offers its own kind of link to the text, a quote.
void DidCopyLinkToHighlight(content::WebContents* contents, const std::string& link) {
  NSString* text = base::SysUTF8ToNSString(link);
  PostToUIDelegate(contents, ^(ArcWebContents* owner, id<CoreContentsDelegate> delegate) {
    if ([delegate respondsToSelector:@selector(webContents:onCopyLinkToContextMenu:)]) {
      [delegate webContents:owner onCopyLinkToContextMenu:text];
    }
  });
}

// DevTools' toolbox page, under the inspected page for as long as it exists. As in Arc's engine, the app doesn't hear
// about it: both are in the view it shows for the page (seen live 2026-12-22).
void ShowDevToolsToolbox(content::WebContents* contents, content::WebContents* toolbox) {
  auto shown = std::make_unique<DevToolsToolbox>();
  shown->page = toolbox->GetWeakPtr();
  contents->SetUserData(&kDevToolsToolboxKey, std::move(shown));
  [[ExistingWrapper(contents) hostView] showToolbox:toolbox->GetNativeView().GetNativeNSView()];
}

// Where the inspected page goes on the toolbox page: all of it, or the screen of the device it emulates.
void PlacePageInDevToolsToolbox(content::WebContents* contents, const gfx::Rect& bounds) {
  if (auto* shown = ToolboxOf(contents)) { shown->place = bounds; }
  [[ExistingWrapper(contents) hostView] placePageInToolbox:bounds.ToCGRect()];
}
}  // namespace arc

@implementation WebContentsHostView {
  __weak ArcWebContents* _hostedPage;
  __weak NSView* _pageView;
  // DevTools' toolbox page, while there is one, and the page's place in it from its top left. Null when that's all of it.
  __weak NSView* _toolbox;
  CGRect _placeInToolbox;
}
- (instancetype)initWithContents:(ArcWebContents*)contents {
  if ((self = [super initWithFrame:NSZeroRect])) {
    _hostedPage = contents;
    _placeInToolbox = CGRectNull;
  }
  return self;
}
- (void)hostPageView:(NSView*)view {
  if (view && view.superview != self) {
    _pageView = view;
    [self fitPage];
    [self addSubview:view];
  }
}
- (void)fitPage {
  const BOOL fills = !_toolbox || CGRectIsNull(_placeInToolbox);
  const CGRect place = _placeInToolbox;
  _pageView.autoresizingMask = fills ? NSViewWidthSizable | NSViewHeightSizable : NSViewNotSizable;
  _pageView.frame = fills ? self.bounds
                          : NSMakeRect(place.origin.x, NSHeight(self.bounds) - CGRectGetMaxY(place), place.size.width,
                                       place.size.height);
}
- (void)showToolbox:(NSView*)view {
  _placeInToolbox = CGRectNull;
  _toolbox = view;
  // As in nativeView: Chromium hides the view of a page that was created hidden.
  view.hidden = NO;
  view.frame = self.bounds;
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [self addSubview:view positioned:NSWindowBelow relativeTo:nil];
  [self fitPage];
}
- (void)placePageInToolbox:(CGRect)place {
  // A page that fills the toolbox keeps filling it while the window changes size, and doesn't wait for DevTools to follow.
  const BOOL fills = CGRectIsEmpty(place) || (CGPointEqualToPoint(place.origin, CGPointZero) &&
      fabs(place.size.width - NSWidth(self.bounds)) < 1 && fabs(place.size.height - NSHeight(self.bounds)) < 1);
  _placeInToolbox = fills ? CGRectNull : place;
  [self fitPage];
}
// Chromium takes a page's view out when the page is destroyed, so the toolbox leaves by itself when DevTools closes.
// After that, or once another host has the page, this one must not place it any more.
- (void)willRemoveSubview:(NSView*)view {
  [super willRemoveSubview:view];
  if (view == _pageView) { _pageView = nil; }
  if (view == _toolbox) {
    _toolbox = nil;
    [self fitPage];
  }
}
- (void)setFrameSize:(NSSize)size {
  [super setFrameSize:size];
  _toolbox.frame = self.bounds;
  [self fitPage];
}
- (BOOL)acceptsFirstResponder {
  return [_hostedPage renderWidgetHostView].acceptsFirstResponder;
}
- (BOOL)becomeFirstResponder {
  // The window is still changing its first responder, so the page takes over afterwards, unless something else did.
  __weak WebContentsHostView* weak_self = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    WebContentsHostView* view = weak_self;
    if (view && view.window.firstResponder == view) {
      [view passFocusToPage];
    }
  });
  return YES;
}
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (self.window) { [_hostedPage returnToBrowserSoon]; }
}
// The three-finger swipe between pages. Not passed on, also when there's nowhere to go or it's up or down: Arc's window
// takes the ones it gets for a change of Space.
- (void)swipeWithEvent:(NSEvent*)event {
  const CGFloat delta = event.deltaX;
  content::WebContents* contents = [_hostedPage webContents];
  if (delta == 0 || !contents) { return; }
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](base::WeakPtr<content::WebContents> page, bool back) {
        if (!page || !tabs::TabInterface::MaybeGetFromContents(page.get())) { return; }
        // Not chrome::GoBack: without history it can close the tab to return to the one that opened it, past the app.
        content::NavigationController& history = page->GetController();
        if (back && history.CanGoBack()) {
          history.GoBack();
        } else if (!back && history.CanGoForward()) {
          history.GoForward();
        }
      }, contents->GetWeakPtr(), delta > 0));
}
- (void)passFocusToPage {
  ArcWebContents* contents __attribute__((objc_precise_lifetime)) = _hostedPage;
  NSView* page = [contents renderWidgetHostView];
  if (page.window && page.window == self.window) {
    [self.window makeFirstResponder:page];
  }
  [contents focusPage];
}
@end

@implementation ArcWebContents {
  base::WeakPtr<content::WebContents> _contents;
  std::unique_ptr<content::WebContents> _ownedContents;
  std::unique_ptr<ArcContentsObserver> _observer;
  std::unique_ptr<arc::CoreRenderState> _renderStateObserver;
  NSMutableDictionary<NSString*, id>* _services;
  NSNumber* _diagnosticId;
  ArcWebContentsNavigationController* _navigationController;
  __weak id _navigationDelegate;
  __weak id _uiDelegate;
  CoreUIDelegateBridge* _uiDelegateBridge;
  __weak CoreUIDelegateBridge* _activeUIDelegateBridge;
  __weak id _actionsDelegate;
  __weak id _topBandColorDelegate;
  uint64_t _refreshGeneration;
  BOOL _foreground;
  BOOL _disallowDownloads;
  BOOL _isBlockingJavascriptPopups;
  uint32_t _javascriptPopupsDisplayedCount;
  BOOL _closing;
  int32_t _sessionIdentifier;
  ArcSessionID* _restorationSessionID;
  WebContentsHostView* _hostView;
  __weak ArcBrowser* _intendedBrowser;
  BOOL _belongsInBrowser;
  BOOL _isReturningToBrowser;
  BOOL _reportedNoBrowser;
  std::optional<arc::CopyPlace> _copyPlace;
  BOOL _wantsToBeActive;
}
@synthesize title = _title, url = _url, selectedText = _selectedText, favicon = _favicon;
@synthesize isLoading = _isLoading, loadProgress = _loadProgress, isReadyToDisplay = _isReadyToDisplay;
@synthesize navigationID = _navigationID, blockedResourceCount = _blockedResourceCount;
@synthesize canGoBack = _canGoBack, canGoForward = _canGoForward;
@synthesize undoableFieldActive = _undoableFieldActive, freeformTextFieldActive = _freeformTextFieldActive;
@synthesize passwordTextFieldActive = _passwordTextFieldActive, hadFormOrUserEdits = _hadFormOrUserEdits;
@synthesize hasDirtyTextField = _hasDirtyTextField, hasFocus = _hasFocus, inputEvent = _inputEvent;
@synthesize tabTraits = _tabTraits, state = _state, visibility = _visibility, zoomLevel = _zoomLevel;
@synthesize themeColor = _themeColor, rootBackgroundColor = _rootBackgroundColor;
@synthesize pendingRenderFrameViewportSize = _pendingRenderFrameViewportSize;
@synthesize backForwardList = _backForwardList, pdfController = _pdfController;
@synthesize userActivityDelegate = _userActivityDelegate;

+ (instancetype)wrapperForWebContents:(content::WebContents*)contents {
  if (!contents) {
    return nil;
  }
  auto* data = ArcContentsData::GetOrCreateForWebContents(contents);
  ArcWebContents* wrapper = data->wrapper ?: data->weak_wrapper;
  if (!wrapper) {
    wrapper = [[self alloc] initWithWebContents:contents];
    data->wrapper = wrapper;
    data->weak_wrapper = wrapper;
    // Renderer package: per-frame config (ad blocking, effects) before the first navigation.
    arc::InitializeRendererBridge(contents);
    ArcUIWebContentsCreated(contents);
  }
  return wrapper;
}
+ (instancetype)createWithProfile:(Profile*)profile configuration:(ArcWebContentsConfiguration*)configuration {
  if (!profile) {
    return nil;
  }
  ArcWebContentsConfiguration* config = configuration ?: [[ArcWebContentsConfiguration alloc] init];
  content::WebContents::CreateParams params(profile);
  params.initially_hidden = config.initiallyHidden;
  auto contents = content::WebContents::Create(params);
  AttachStandaloneTabHelpers(contents.get());
  if (config.transparentBackground) {
    contents->SetPageBaseBackgroundColor(SK_ColorTRANSPARENT);
  }
  const CGSize size = config.forcedViewSize;
  if (size.width > 0 && size.height > 0) {
    contents->Resize(gfx::Rect(static_cast<int>(size.width), static_cast<int>(size.height)));
  }
  ArcWebContents* wrapper = [self wrapperForWebContents:contents.get()];
  wrapper->_ownedContents = std::move(contents);
  wrapper->_foreground = config.foreground;
  wrapper->_disallowDownloads = config.disallowDownloads;
  auto* data = ArcContentsData::FromWebContents(wrapper->_ownedContents.get());
  data->wrapper = nil;
  wrapper->_ownedContents->SetAudioMuted(config.initiallyMuted);
  [[ArcBrowserContext wrapperForProfile:profile] trackOwnedContents:wrapper];
  return wrapper;
}
// A new tab with this tab's navigation history (Chrome's duplicate tab), in this tab's browser. The app makes one for a
// favorite whose page moves into a split view, for example, and doesn't give it to a browser itself.
- (ArcWebContents*)clone {
  [self returnToBrowser];
  content::WebContents* native = [self webContents];
  if (!native) {
    return nil;
  }
  std::unique_ptr<content::WebContents> copy = native->Clone();
  AttachStandaloneTabHelpers(copy.get());
  ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:copy.get()];
  wrapper->_ownedContents = std::move(copy);
  ArcContentsData::FromWebContents(wrapper->_ownedContents.get())->wrapper = nil;
  [[ArcBrowserContext wrapperForProfile:Profile::FromBrowserContext(native->GetBrowserContext())]
      trackOwnedContents:wrapper];
  // Arc's engine (recorded 2026-12-22): a copy goes right after its page, in the same browser and tab group. It isn't
  // active, the active tab becomes its opener, it keeps the page's size, and the app isn't told about a new tab: it asked
  // for the copy, and gives it to no browser itself. All of that still holds if the browser, or the page, has to wait.
  auto* tab = tabs::TabInterface::MaybeGetFromContents(native);
  ArcBrowser* browser = tab ? [ArcBrowser wrapperForBrowser:tab->GetBrowserWindowInterface()]
                            : _belongsInBrowser ? _intendedBrowser : nil;
  if (browser || (!tab && _belongsInBrowser)) {
    BrowserWindowInterface* window = [browser browser];
    content::WebContents* active = window ? window->GetTabStripModel()->GetActiveWebContents() : nullptr;
    wrapper->_copyPlace = arc::CopyPlace{native->GetWeakPtr(), active ? active->GetWeakPtr() : nullptr};
    wrapper->_ownedContents->Resize(gfx::Rect(native->GetSize()));
    [wrapper setIntendedBrowser:browser];
    [browser takePage:wrapper active:NO];
  }
  return wrapper;
}
- (void)setIntendedBrowser:(ArcBrowser*)browser {
  _intendedBrowser = browser;
  _belongsInBrowser = YES;
}
- (ArcBrowser*)intendedBrowser { return _intendedBrowser; }
- (void)setCopyPlace:(std::optional<arc::CopyPlace>)place { _copyPlace = std::move(place); }
- (std::optional<arc::CopyPlace>)copyPlace { return _copyPlace; }
- (void)setWantsToBeActive:(BOOL)wants { _wantsToBeActive = wants; }
- (BOOL)wantsToBeActive { return _wantsToBeActive || _hasFocus; }
- (BOOL)needsBrowser {
  if (!_belongsInBrowser || !_contents || _closing || _contents->IsBeingDestroyed()) { return NO; }
  if (_ownedContents) { return YES; }
  // The app moved it, but it's still in the browser it was in.
  auto* tab = tabs::TabInterface::MaybeGetFromContents(_contents.get());
  return tab && tab->GetBrowserWindowInterface() != [_intendedBrowser browser];
}
- (BOOL)isOnScreen {
  NSView* view = _contents ? _contents->GetNativeView().GetNativeNSView() : nil;
  return view.window.visible && !view.hiddenOrHasHiddenAncestor &&
         _contents->GetVisibility() == content::Visibility::VISIBLE;
}
// A tab strip gives a page it adds the size of its active tab.
- (void)fitPageToView {
  NSView* view = _contents ? _contents->GetNativeView().GetNativeNSView() : nil;
  NSView* host = view.superview;
  if (!host) { return; }
  if (host == _hostView) { [_hostView fitPage]; }
  if ([host isMemberOfClass:[WebContentsPaneHostView class]]) { view.frame = host.bounds; }
}
// A page on screen without a browser looks fine, but its links, shortcuts and full screen do nothing. However it got
// there, this gives it back. It doesn't focus or reload the page, and the app isn't told about a new tab.
- (void)returnToBrowser {
  content::WebContents* native = _contents.get();
  if (!native || _closing || native->IsBeingDestroyed() || browser_shutdown::IsTryingToQuit()) { return; }
  if (auto* tab = tabs::TabInterface::MaybeGetFromContents(native)) {
    BrowserWindowInterface* browser = tab->GetBrowserWindowInterface();
    if (browser && arc::RestoreBrowserDelegate(native, browser)) {
      LOG(ERROR) << "Arc: a page's window didn't answer for it; fixed";
    }
    return;
  }
  if (!_ownedContents) { return; }  // Someone else's, such as an extension's pop-up.
  if ([_intendedBrowser isKeeping:self]) { return; }
  if (!_belongsInBrowser) {
    // The app's own, such as a preview. As in Arc's engine it stays without a browser, but if someone uses it as a tab,
    // this line says why its links do nothing.
    if (_hasFocus && !_reportedNoBrowser) {
      _reportedNoBrowser = YES;
      LOG(ERROR) << "Arc: the app never gave the focused page to a window";
    }
    return;
  }
  ArcBrowser* browser = [ArcBrowser browserForWindow:native->GetNativeView().GetNativeNSView().window
                                             profile:Profile::FromBrowserContext(native->GetBrowserContext())
                                            intended:_intendedBrowser];
  if (!browser) { return; }
  [self setIntendedBrowser:browser];
  [browser takeLatePage:self];
  if (!_ownedContents) { LOG(ERROR) << "Arc: a page had no window; gave it back to one"; }
}
// After the app is done showing the page: it can still give it to a browser itself.
- (void)returnToBrowserSoon {
  if (_isReturningToBrowser) { return; }
  _isReturningToBrowser = YES;
  __weak ArcWebContents* weak_self = self;
  content::GetUIThreadTaskRunner({})->PostDelayedTask(FROM_HERE, base::BindOnce(^{
    ArcWebContents* page __attribute__((objc_precise_lifetime)) = weak_self;
    if (!page) { return; }
    page->_isReturningToBrowser = NO;
    [page returnToBrowser];
  }), base::Milliseconds(300));
}
- (instancetype)initWithWebContents:(const void*)contents {
  if ((self = [super init])) {
    auto* native = static_cast<content::WebContents*>(const_cast<void*>(contents));
    _contents = native->GetWeakPtr();
    compass::webkit::AttachPresentAsUserAgent(native);
    if (auto* helper = sessions::SessionTabHelper::FromWebContents(native)) {
      _sessionIdentifier = helper->session_id().id();
    }
    _diagnosticId = @(NextDiagnosticID());
    _services = [NSMutableDictionary dictionary];
    self.title = native->GetTitle().empty() ? nil : ArcNSString(native->GetTitle());
    self.url = ArcPageNSURL(native->GetVisibleURL());
    self.selectedText = nil;
    self.isLoading = native->ShouldShowLoadingUI();
    self.loadProgress = 0;
    self.favicon = nil;
    self.backForwardList = [ArcBackForwardList snapshotForWebContents:native];
    self.undoableFieldActive = NO;
    self.freeformTextFieldActive = NO;
    self.passwordTextFieldActive = NO;
    self.tabTraits = [NSMutableIndexSet indexSet];
    self.state = 0;
    self.zoomLevel = blink::ZoomLevelToZoomFactor(zoom::ZoomController::GetZoomLevelForWebContents(native));
    self.themeColor = nil;
    self.isReadyToDisplay = NO;
    self.pendingRenderFrameViewportSize = CGSizeZero;
    self.navigationID = 0;
    self.canGoBack = native->GetController().CanGoBack();
    self.canGoForward = native->GetController().CanGoForward();
    self.hadFormOrUserEdits = NO;
    self.hasDirtyTextField = NO;
    self.rootBackgroundColor = nil;
    self.blockedResourceCount = 0;
    self.visibility = static_cast<NSInteger>(native->GetVisibility());
    self.hasFocus = NO;
    _observer = std::make_unique<ArcContentsObserver>(native, self);
    _observer->FillFromLivePage();
    _renderStateObserver = arc::CreateCoreRenderStateObserver(self, native);
  }
  return self;
}
- (void)dealloc {
  _renderStateObserver.reset();
  _observer.reset();
  if (_ownedContents) {
    ArcBrowserContext* context =
        [ArcBrowserContext wrapperForProfile:Profile::FromBrowserContext(_ownedContents->GetBrowserContext())];
    [context closeLater:std::move(_ownedContents)];
  }
}
- (content::WebContents*)webContents { return _contents.get(); }
- (std::unique_ptr<content::WebContents>)takeOwnedWebContents {
  if (_ownedContents) {
    ArcContentsData::FromWebContents(_ownedContents.get())->wrapper = self;
  }
  return std::move(_ownedContents);
}
- (void)nativeContentsClosing {
  if (_closing) { return; }
  _closing = YES;
  id<CoreContentsDelegate> delegate = _uiDelegate;
  if ([delegate respondsToSelector:@selector(webContentsClosingImminent:withSessionID:)]) {
    const auto native = SessionID::FromSerializedValue(_sessionIdentifier);
    [delegate webContentsClosingImminent:self
        withSessionID:[[ArcSessionID alloc] initWithSessionId:&native]];
  }
}
- (void)nativeContentsClosingWithRestorationID:(ArcSessionID*)identifier {
  _restorationSessionID = identifier;
  [self nativeContentsClosing];
}
- (void)nativeContentsDestroyed {
  // Match the original Closed producer: quit suppresses its app delivery while
  // cleanup still runs. Snapshot before any app callout can change quit state.
  const bool trying_to_quit = browser_shutdown::IsTryingToQuit();
  // Native removal records carry an optional historical ID. Absence (including
  // a whole-window close) is exposed as an engaged ArcSessionID(-1), not nil.
  ArcSessionID* restoration = _restorationSessionID ?: [[ArcSessionID alloc] initWithID:-1];
  [self nativeContentsClosing];
  _contents.reset();
  if (!trying_to_quit) {
    id<CoreContentsDelegate> delegate = _uiDelegate;
    if ([delegate respondsToSelector:@selector(webContents:didCloseWithSessionID:)]) {
      [delegate webContents:self didCloseWithSessionID:restoration];
    }
  }
}
// The page goes on without this wrapper. The app hears about it in a new task: it can answer by opening a page, and the
// tab strip can't change while it is still moving this one.
- (void)nativePageMovedAway {
  _renderStateObserver.reset();
  _observer.reset();
  const auto page = _contents;
  _contents.reset();
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(^{
    auto* picture = PictureInPictureWindowManager::GetInstance();
    // A video's window belongs to this wrapper. A window with its own page doesn't, and stays.
    if (page && picture->GetWebContents() == page.get() && !picture->GetChildWebContents()) {
      picture->ExitPictureInPicture();
    }
    [self nativeContentsDestroyed];
  }));
}
- (BOOL)foregroundForInsertion { return _foreground; }
- (BOOL)isInitialized { return !!_contents; }
- (void)invalidateNativeStateRefresh { ++_refreshGeneration; }
- (void)nativeNavigationStateChanged:(content::InvalidateTypes)flags
                       fromContents:(content::WebContents*)contents {
  if (_contents.get() == contents && _observer) { _observer->NativeNavigationStateChanged(flags); }
}
- (void)nativeTargetURLChanged:(const GURL&)url fromContents:(content::WebContents*)contents {
  if (_contents.get() == contents && _observer) { _observer->NativeTargetURLChanged(url); }
}
- (CoreUIDelegateBridge*)coreUIDelegateBridge { return _activeUIDelegateBridge; }
- (id)coreUIDelegate { return _uiDelegate; }
- (void)refreshNativeState {
  // Native invalidation hooks now own URL/title/loading/history flags/favicon.
  // Zoom's existing per-commit scheduling is outside this dispatcher audit.
  if (_contents) {
    self.zoomLevel = blink::ZoomLevelToZoomFactor(
        zoom::ZoomController::GetZoomLevelForWebContents(_contents.get()));
  }
}
// Sub-objects (DevTools, media session, ...) that implement -initWithArcWebContents: get this wrapper;
// shell classes get plain init.
- (id)serviceNamed:(NSString*)className {
  id service = _services[className];
  if (!service) {
    Class cls = NSClassFromString(className);
    SEL withContents = NSSelectorFromString(@"initWithArcWebContents:");
    service = [cls instancesRespondToSelector:withContents]
                  ? ((id (*)(id, SEL, id))objc_msgSend)([cls alloc], withContents, self)
                  : [[cls alloc] init];
    if (service) {
      _services[className] = service;
    }
  }
  return service;
}
- (id)devTools { return [self serviceNamed:@"ArcWebContentsDevTools"]; }
- (id)mediaSession { return [self serviceNamed:@"ArcWebContentsMediaSession"]; }
- (id)boostIDE { return [self serviceNamed:@"ArcWebContentsBoostIDE"]; }
- (id)aiAgent { return [self serviceNamed:@"ArcWebContentsAIAgent"]; }
- (id)thumbnailsGenerator { return [self serviceNamed:@"ArcWebContentsThumbnailsGenerator"]; }
- (ArcWebContentsNavigationController*)navigationController { return [self coreNavigationController]; }
- (ArcWebContentsNavigationController*)coreNavigationController {
  if (!_navigationController) {
    _navigationController = [[ArcWebContentsNavigationController alloc] initForWebContents:self];
  }
  return _navigationController;
}
- (NSNumber*)diagnosticId { return _diagnosticId; }
- (NSNumber*)coreDiagnosticID { return _diagnosticId; }
- (ArcSessionID*)sessionId {
  if (!_contents) {
    return nil;
  }
  auto* helper = sessions::SessionTabHelper::FromWebContents(_contents.get());
  if (!helper) { return nil; }
  const auto identifier = helper->session_id();
  return [[ArcSessionID alloc] initWithSessionId:&identifier];
}
- (void)setNavigationDelegate:(id)delegate { _navigationDelegate = delegate; }
- (id)navigationDelegate { return _navigationDelegate; }
- (void)setUIDelegate:(id)delegate {
  _uiDelegate = delegate;
  if (delegate) {
    CoreUIDelegateBridge* bridge = [[CoreUIDelegateBridge alloc] init];
    bridge.delegate = delegate;
    _uiDelegateBridge = bridge;
    _activeUIDelegateBridge = bridge;
    arc::ShowWaitingInfoBars(_contents.get());
  } else {
    // Native nil unregister leaves the last stored shared bridge alive. Old
    // queued weak-bridge status tasks remain eligible; future captures stop.
    _activeUIDelegateBridge = nil;
  }
}
- (id)uiDelegate { return _uiDelegate; }
- (void)setActionsDelegate:(id)delegate { _actionsDelegate = delegate; }
- (void)setTopBandColorDelegate:(id)delegate { _topBandColorDelegate = delegate; }
- (NSView*)nativeView { return [self hostView]; }
- (WebContentsHostView*)hostView {
  NSView* view = _contents ? _contents->GetNativeView().GetNativeNSView() : nil;
  // Chromium hides the view of contents created hidden (background tabs, and createWithProfile: by default)
  // and leaves showing it to a views host. Arc's app hosts the view itself, so its hierarchy decides
  // visibility: left hidden, a selected background tab never paints or becomes ready to display.
  if (view.hidden) {
    view.hidden = NO;
  }
  if (!view) {
    return nil;
  }
  if (!_hostView) {
    _hostView = [[WebContentsHostView alloc] initWithContents:self];
    // The page takes on the host's size, and a new one in the background has to keep its own until it's shown.
    [_hostView setFrameSize:view.frame.size];
    if (auto* toolbox = ToolboxOf(_contents.get())) {
      [_hostView showToolbox:toolbox->page->GetNativeView().GetNativeNSView()];
      [_hostView placePageInToolbox:toolbox->place.ToCGRect()];
    }
  }
  [_hostView hostPageView:view];
  return _hostView;
}
- (NSView*)renderWidgetHostView {
  content::RenderWidgetHostView* view = _contents ? _contents->GetRenderWidgetHostView() : nullptr;
  return view ? view->GetNativeView().GetNativeNSView() : nil;
}
- (void)focusPage {
  if (_contents) {
    _contents->Focus();
  }
}
- (NSView*)createPaneHostView { return [[WebContentsPaneHostView alloc] initWithFrame:NSZeroRect]; }
- (void)attachToPaneHostView:(NSView*)host {
  if (![host isMemberOfClass:[WebContentsPaneHostView class]]) {
    return;
  }
  NSView* view = [self nativeView];
  if (!view || view.superview == host) {
    return;
  }
  WebContentsPaneHostView* pane = (WebContentsPaneHostView*)host;
  [pane.hostedContents detachFromPaneHostView:host];
  NSView* previousHost = view.superview;
  if ([previousHost isMemberOfClass:[WebContentsPaneHostView class]]) {
    [self detachFromPaneHostView:previousHost];
  } else {
    [view removeFromSuperview];
  }
  pane.hostedContents = self;
  view.frame = host.bounds;
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [host addSubview:view];
  if (_contents) {
    _contents->WasShown();
  }
}
- (void)detachFromPaneHostView:(NSView*)host {
  if ([host isMemberOfClass:[WebContentsPaneHostView class]] && [self nativeView].superview == host) {
    ((WebContentsPaneHostView*)host).hostedContents = nil;
    [[self nativeView] removeFromSuperview];
    if (_contents) {
      _contents->WasHidden();
    }
  }
}
- (void)stop { if (_contents) { _contents->Stop(); } }
- (void)close {
  // Native 4410bac and the accepted sessions golden forward the nonzero
  // timing value. The older spec's default-zero description is incorrect.
  [self closeWithForegroundCommitTiming:1];
}
- (void)closeIfOwned { if (_ownedContents) { [self close]; } }
- (void)closeWithForegroundCommitTiming:(NSInteger)timing {
  // Dispatch accounting and the timing-zero native continuation are still
  // pending; preserve the existing destruction deferral in either mode.
  if (_ownedContents) {
    // Native observers invoke app KVO callbacks. Destruction must wait until
    // Chromium has finished notifying every observer.
    ArcBrowserContext* context =
        [ArcBrowserContext wrapperForProfile:Profile::FromBrowserContext(_ownedContents->GetBrowserContext())];
    [context closeLater:std::move(_ownedContents)];
  } else if (_contents) {
    // It closes in the window it's in, and stays there if it refuses. A move that still waits for another window is off.
    auto* tab = tabs::TabInterface::MaybeGetFromContents(_contents.get());
    if (ArcBrowser* browser = tab ? [ArcBrowser wrapperForBrowser:tab->GetBrowserWindowInterface()] : nil) {
      [self setIntendedBrowser:browser];
    }
    content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
        [](base::WeakPtr<content::WebContents> contents) {
          // Arc's idle native route is WebContents::Close, including the Mac
          // event-tracking check and delegate CloseContents dispatch.
          if (contents) { contents->Close(); }
        }, _contents));
  }
}
- (BOOL)muted { return _contents && _contents->IsAudioMuted(); }
- (void)setMuted:(BOOL)muted { if (_contents) { _contents->SetAudioMuted(muted); } }
- (BOOL)audible { return _contents && _contents->IsCurrentlyAudible(); }
- (BOOL)isScaleFactorOne {
  auto* controller = _contents
      ? zoom::ZoomController::FromWebContents(_contents.get()) : nullptr;
  return controller ? controller->PageScaleFactorIsOne() : YES;
}
- (BOOL)shareable { return _contents && _contents->GetLastCommittedURL().SchemeIsHTTPOrHTTPS(); }
- (BOOL)isEqual:(id)other { return self == other; }
- (BOOL)disallowDownloads { return _disallowDownloads; }
- (void)setDisallowDownloads:(BOOL)disallow { _disallowDownloads = disallow; }
- (int)javascriptPopupsDisplayedCount {
  return std::bit_cast<int32_t>(_javascriptPopupsDisplayedCount);
}
- (void)coreDidShowJavaScriptPopup {
  if (!_isBlockingJavascriptPopups) {
    // Unsigned arithmetic preserves the native counter's 32-bit wrap without
    // signed overflow. The count belongs to this wrapper across navigation.
    ++_javascriptPopupsDisplayedCount;
  }
}
- (BOOL)isBlockingJavascriptPopups { return _isBlockingJavascriptPopups; }
- (void)setIsBlockingJavascriptPopups:(BOOL)blocking { _isBlockingJavascriptPopups = blocking; }
@end

@implementation ArcBrowserContext (Core)
- (ArcWebContents*)createWebContents:(ArcWebContentsConfiguration*)configuration {
  return [ArcWebContents createWithProfile:[self profileForNewBrowser] configuration:configuration];
}
@end

// UI's dialog producer calls this before looking up the UI delegate. This
// definition alone does not wire the producer; its shared declaration is owned
// by the lead. Never create a wrapper in response to a late native event.
namespace arc {
void DidShowJavaScriptPopup(content::WebContents* contents) {
  if (!contents) {
    return;
  }
  auto* data = ArcContentsData::FromWebContents(contents);
  if (!data) {
    return;
  }
  ArcWebContents* __attribute__((objc_precise_lifetime)) wrapper =
      data->wrapper ?: data->weak_wrapper;
  if (wrapper && [wrapper webContents] == contents) {
    [wrapper coreDidShowJavaScriptPopup];
  }
}
}  // namespace arc

// Weak default so the framework links before the renderer package defines it (renderer's definition wins).
namespace arc {
__attribute__((weak)) void InitializeRendererBridge(content::WebContents* contents) {}
}  // namespace arc

// Core-only marker test used before the tab-strip observer creates wrappers.
// Existing empty/expired userdata still marks contents as already managed,
// matching the native userdata-presence gate rather than wrapper liveness.
namespace arc {
bool HasCoreWebContentsData(content::WebContents* contents) {
  return contents && ArcContentsData::FromWebContents(contents);
}

void InstallNavigationPolicy() {
  content::GetHostNavigationStateCallback() = base::BindRepeating(&ForwardNavigationState);
  content::GetHostTargetURLCallback() = base::BindRepeating(&ForwardTargetURL);
  arcmod::GetNavigationThrottleHook() = base::BindRepeating(
      [](content::NavigationThrottleRegistry& registry) {
        registry.AddThrottle(std::make_unique<CoreNavigationPolicyThrottle>(registry));
        compass::webkit::MaybeAddPresentAsThrottle(registry);
      });
  arcmod::GetAgentTabCreatedHook() = base::BindRepeating(&AgentPage::MarkCreated);
  RememberLastKeyWindow();
  arcmod::GetAppBrowsersHook() = base::BindRepeating(&BrowsersForAgents);
  // ArcMod's app side shows the site in Safari's engine instead, as for a refused license.
  compass::webkit::WebKitPlayerFactoryImpl::SetFailedCallback(
      base::BindRepeating([](content::WebContents* contents, bool unsure) {
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"ArcModProtectedMediaFailed"
                          object:[ArcWebContents wrapperForWebContents:contents]
                        userInfo:@{@"keySystem" : @(compass::webkit::kFairPlayKeySystem), @"gaveUp" : @(unsure)}];
      }));
}

bool AgentMayNotOpen(content::WebContents* source, const GURL& url) { return AgentPage::Blocks(source, url); }

bool AgentWantsBackground(content::WebContents* contents) { return AgentPage::IsNewInBackground(contents); }

bool IsAgentPage(content::WebContents* contents) { return AgentPage::FromWebContents(contents); }

void MarkOpenedFrom(content::WebContents* source, content::WebContents* opened) {
  AgentPage::MarkOpened(source, opened);
}

bool AppKnowsPage(content::WebContents* contents) {
  auto* data = contents ? ArcContentsData::FromWebContents(contents) : nullptr;
  ArcWebContents* wrapper = data ? (data->wrapper ?: data->weak_wrapper) : nil;
  return [wrapper uiDelegate] || [wrapper navigationDelegate];
}

void ReleaseMovedPage(content::WebContents* contents) {
  auto* data = contents ? ArcContentsData::FromWebContents(contents) : nullptr;
  if (!data) { return; }
  ArcWebContents* wrapper __attribute__((objc_precise_lifetime)) = data->wrapper ?: data->weak_wrapper;
  // While the app can still find the panel it shows for this page.
  if (auto* dialogs = GetJavaScriptDialogManager(contents)) { dialogs->CancelDialogs(contents, /*reset_state=*/true); }
  contents->RemoveUserData(ArcContentsData::UserDataKey());
  [wrapper nativePageMovedAway];
}
}  // namespace arc

// Existing-only lookup for app consumers. The ID belongs to the canonical
// wrapper; userdata can outlive an expired weak wrapper without retaining its ID.
bool ArcExistingWebContentsDiagnosticID(content::WebContents* contents,
                                        uint64_t* output) {
  if (!contents) { return false; }
  auto* data = ArcContentsData::FromWebContents(contents);
  if (!data) { return false; }
  ArcWebContents* wrapper __attribute__((objc_precise_lifetime)) =
      data->wrapper ?: data->weak_wrapper;
  if (!wrapper || [wrapper webContents] != contents) { return false; }
  NSNumber* identifier = [wrapper coreDiagnosticID];
  if (!identifier) { return false; }
  if (output) { *output = identifier.unsignedLongLongValue; }
  return true;
}
