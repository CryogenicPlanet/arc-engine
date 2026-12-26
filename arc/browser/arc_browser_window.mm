// Copyright 2012 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/browser/arc_browser_window.h"

#include "arc/api/arc_save_requests.h"
#include "arc/browser/arc_modal_dialog_host.h"
#include "base/strings/sys_string_conversions.h"
#include "chrome/browser/ui/exclusive_access/exclusive_access_manager.h"
#include "chrome/browser/ui/exclusive_access/fullscreen_controller.h"
#include "chrome/browser/ui/exclusive_access/pointer_lock_controller.h"
#include "components/input/native_web_keyboard_event.h"
#include "content/public/browser/render_frame_host.h"
#include "ui/display/types/display_constants.h"
#include "chrome/browser/ui/autofill/autofill_bubble_handler.h"

#import <AppKit/AppKit.h>

#import "arc/api/arc_internal.h"

#include <utility>

#include "base/feature_list.h"
#include "base/values.h"
#include "build/build_config.h"
#include "chrome/browser/browser_process.h"
#include "chrome/browser/browser_process_platform_part.h"
#include "chrome/browser/ui/browser_active_state_manager/browser_active_state_manager.h"
#include "chrome/browser/ui/browser_init_state.h"
#include "chrome/browser/ui/browser_window/public/browser_window_features.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/create_browser_window.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/find_bar/find_bar.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "chrome/browser/ui/user_education/browser_user_education_interface.h"
#include "chrome/browser/ui/views/bubble_anchor_util_views.h"
#include "chrome/browser/ui/views/eye_dropper/eye_dropper.h"
#include "content/public/browser/eye_dropper.h"
#include "components/sharing_message/sharing_dialog_data.h"
#include "components/tabs/public/tab_interface.h"
#include "components/user_education/common/new_badge/new_badge_controller.h"
#include "content/public/browser/keyboard_event_processing_result.h"
#include "content/public/browser/visibility.h"
#include "content/public/browser/web_contents.h"
#include "ui/base/mojom/window_show_state.mojom.h"
#include "ui/color/color_provider_key.h"
#include "ui/color/color_provider_manager.h"
#include "ui/gfx/geometry/rect.h"
#include "ui/gfx/mac/coordinate_conversion.h"
#include "base/functional/bind.h"
#include "base/task/sequenced_task_runner.h"
#include "base/time/time.h"

// The native adapter and its notification tracker each retain the bound window.
// The tracker keeps it alive while the synchronous WillClose callback clears
// the adapter's reference and its own registration.
@interface CoreWindowBindingTracker : NSObject {
 @private
  NSWindow* __strong _window;
  base::OnceClosure _onClose;
  base::RepeatingClosure _onFullscreenChange;
  base::RepeatingCallback<void(bool)> _onKeyChange;
}
- (instancetype)initWithWindow:(NSWindow*)window
                      onClose:(base::OnceClosure)onClose
           onFullscreenChange:(base::RepeatingClosure)onFullscreenChange
                  onKeyChange:(base::RepeatingCallback<void(bool)>)onKeyChange;
@end

@interface ArcWebContents (BrowserWindowFullscreen)
- (id)uiDelegate;
@end
@interface ArcBrowser (BrowserWindowFullscreen)
- (id)delegate;
@end
@protocol ArcPageFullscreenUI <NSObject>
- (void)webContentsDidRequestEnterFullscreen:(ArcWebContents*)contents
                               withDisplayId:(int64_t)displayId
                            requestingOrigin:(NSString*)origin;
- (void)webContentsDidRequestExitFullscreen:(ArcWebContents*)contents;
- (void)webContents:(ArcWebContents*)contents
    didChangePointerLock:(BOOL)locked
        requestingOrigin:(NSString*)origin;
@end
@protocol ArcBrowserFullscreenDelegate <NSObject>
- (void)browser:(ArcBrowser*)browser didChangeFullscreenState:(BOOL)fullscreen initiatedBy:(int64_t)initiator;
@end

@implementation CoreWindowBindingTracker
- (instancetype)initWithWindow:(NSWindow*)window
                      onClose:(base::OnceClosure)onClose
           onFullscreenChange:(base::RepeatingClosure)onFullscreenChange
                  onKeyChange:(base::RepeatingCallback<void(bool)>)onKeyChange {
  if ((self = [super init])) {
    _window = window;
    _onClose = std::move(onClose);
    _onFullscreenChange = std::move(onFullscreenChange);
    _onKeyChange = std::move(onKeyChange);
    for (NSNotificationName name in @[ NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification ]) {
      [NSNotificationCenter.defaultCenter addObserver:self
                                             selector:@selector(onFullscreenChange:)
                                                 name:name
                                               object:window];
    }
    for (NSNotificationName name in @[ NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification ]) {
      [NSNotificationCenter.defaultCenter addObserver:self
                                             selector:@selector(onKeyChange:)
                                                 name:name
                                               object:window];
    }
    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(onWindowWillClose:)
               name:NSWindowWillCloseNotification
             object:window];
  }
  return self;
}
- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)onFullscreenChange:(NSNotification*)notification {
  // The app can release this tracker while it reacts.
  __attribute__((objc_precise_lifetime)) CoreWindowBindingTracker* keep_alive = self;
  base::RepeatingClosure changed = _onFullscreenChange;
  if (changed) {
    changed.Run();
  }
}
- (void)onKeyChange:(NSNotification*)notification {
  // As above: Chromium tells extensions and others, and the app may react.
  __attribute__((objc_precise_lifetime)) CoreWindowBindingTracker* keep_alive = self;
  base::RepeatingCallback<void(bool)> changed = _onKeyChange;
  if (changed) {
    changed.Run([notification.name isEqualToString:NSWindowDidBecomeKeyNotification]);
  }
}
- (void)onWindowWillClose:(NSNotification*)notification {
  // Clearing the adapter also releases its tracker. Keep this notification
  // receiver alive until after its separate window reference is released.
  __attribute__((objc_precise_lifetime)) CoreWindowBindingTracker* keep_alive = self;
  [NSNotificationCenter.defaultCenter removeObserver:self];
  base::OnceClosure on_close = std::move(_onClose);
  if (on_close) {
    std::move(on_close).Run();
  }
  _window = nil;
}
@end

namespace arc {

bool IsPageIn(content::WebContents* page, gfx::NativeWindow window) {
  NSView* view = page->GetNativeView().GetNativeNSView();
  return view && view.window == window.GetNativeNSWindow() && !view.hiddenOrHasHiddenAncestor;
}

struct ArcBrowserWindow::NativeWindowBinding {
  // Member destruction releases the tracker before the adapter-held window.
  gfx::NativeWindow visible_window;
  NSWindow* __strong window = nil;
  CoreWindowBindingTracker* __strong tracker = nil;
};

struct ArcBrowserWindow::PointerLock {
  base::WeakPtr<content::WebContents> page;
  // The page can close before the app hears that it lost the pointer.
  __weak ArcWebContents* owner = nil;
  NSString* __strong origin = nil;
};

namespace {

bool ShowsPageIn(BrowserWindowInterface* browser, NSWindow* window) {
  TabStripModel* tabs = browser->GetTabStripModel();
  for (int i = 0; i < tabs->count(); ++i) {
    content::WebContents* page = tabs->GetWebContentsAt(i);
    if (page->GetVisibility() == content::Visibility::VISIBLE && IsPageIn(page, gfx::NativeWindow(window))) {
      return true;
    }
  }
  return false;
}

// Chrome's AppController does this, which Arc's app replaces. Extensions learn from it that Arc isn't in front.
void CheckForNoKeyWindowSoon() {
  if (!base::SequencedTaskRunner::HasCurrentDefault()) {
    return;  // the app is quitting
  }
  // AppKit takes the key status from one window before it gives it to the next.
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE, base::BindOnce([] {
    if (g_browser_process && g_browser_process->platform_part() && !NSApp.keyWindow) {
      g_browser_process->platform_part()->key_window_notifier().NotifyNoKeyWindow();
    }
  }));
}

}  // namespace

// ArcBrowserWindow::ArcLocationBar -----------------------------------------

OmniboxView* ArcBrowserWindow::ArcLocationBar::GetOmniboxView() {
  return nullptr;
}

OmniboxPopupView* ArcBrowserWindow::ArcLocationBar::GetOmniboxPopupView() {
  return nullptr;
}

OmniboxController* ArcBrowserWindow::ArcLocationBar::GetOmniboxController() {
  return nullptr;
}

bool ArcBrowserWindow::ArcLocationBar::ShouldCloseOmniboxPopup(
    ui::MouseEvent* event) {
  return false;
}

ChipController* ArcBrowserWindow::ArcLocationBar::GetChipController() {
  return nullptr;
}

LocationBarTesting*
ArcBrowserWindow::ArcLocationBar::GetLocationBarForTesting() {
  return nullptr;
}

LocationBarModel* ArcBrowserWindow::ArcLocationBar::GetLocationBarModel() {
  return nullptr;
}

content::WebContents* ArcBrowserWindow::ArcLocationBar::GetWebContents() {
  return nullptr;
}

std::optional<bubble_anchor_util::AnchorConfiguration>
ArcBrowserWindow::ArcLocationBar::GetChipAnchor() {
  return {};
}

ui::TrackedElement* ArcBrowserWindow::ArcLocationBar::GetAnchorOrNull() {
  return nullptr;
}

BrowserWindowInterface* ArcBrowserWindow::ArcLocationBar::GetBrowser() {
  return nullptr;
}

Profile* ArcBrowserWindow::ArcLocationBar::GetProfile() {
  return nullptr;
}

bool ArcBrowserWindow::ArcLocationBar::IsInitialized() const {
  return true;
}

bool ArcBrowserWindow::ArcLocationBar::IsVisible() const {
  return true;
}

bool ArcBrowserWindow::ArcLocationBar::IsDrawn() const {
  return true;
}

bool ArcBrowserWindow::ArcLocationBar::IsFullscreen() const {
  return false;
}

bool ArcBrowserWindow::ArcLocationBar::IsEditingOrEmpty() const {
  return false;
}

bool ArcBrowserWindow::ArcLocationBar::IsMouseHovered() const {
  return false;
}

bool ArcBrowserWindow::ArcLocationBar::IsFocusWithin() const {
  return false;
}

gfx::Rect ArcBrowserWindow::ArcLocationBar::Bounds() const {
  return gfx::Rect();
}

gfx::Rect ArcBrowserWindow::ArcLocationBar::BoundsInScreen() const {
  return gfx::Rect();
}

gfx::Size ArcBrowserWindow::ArcLocationBar::MinimumSize() const {
  return gfx::Size();
}

gfx::Size ArcBrowserWindow::ArcLocationBar::PreferredSize() const {
  return gfx::Size();
}

bool ArcBrowserWindow::ArcLocationBar::HasSecurityStateChanged() {
  return false;
}

// ArcBrowserWindow ----------------------------------------------------------

ArcBrowserWindow::ArcBrowserWindow()
    : native_window_(std::make_shared<NativeWindowBinding>()) {
  // The adapter is supplied before Browser construction; bind it once Chrome publishes the browser.
  browser_collection_observation_.Observe(
      GlobalBrowserCollection::GetInstance());
}

ArcBrowserWindow::~ArcBrowserWindow() {
  if (browser_) {
    // BrowserWindow implementations are expected to call
    // TearDownPreBrowserWindowDestruction() before destruction.
    browser_->GetFeatures().TearDownPreBrowserWindowDestruction();
    browser_ = nullptr;
  }
}

void ArcBrowserWindow::Close() {
  if (!browser_ || is_closed_) {
    return;
  }
  UnloadController::From(browser_.get())->OnWindowClosing();
}

bool ArcBrowserWindow::IsActive() const {
  return [GetNativeWindow().GetNativeNSWindow() isKeyWindow];
}

ui::ZOrderLevel ArcBrowserWindow::GetZOrderLevel() const {
  return ui::ZOrderLevel::kNormal;
}

gfx::NativeWindow ArcBrowserWindow::GetNativeWindow() const {
  return native_window_->visible_window;
}

bool ArcBrowserWindow::IsOnCurrentWorkspace() const {
  return true;
}

bool ArcBrowserWindow::IsVisibleOnScreen() const {
  return IsVisible();
}

void ArcBrowserWindow::SetTopControlsShownRatio(
    content::WebContents* web_contents,
    float ratio) {}

bool ArcBrowserWindow::DoBrowserControlsShrinkRendererSize(
    const content::WebContents* contents) const {
  return false;
}

ui::NativeTheme* ArcBrowserWindow::GetNativeTheme() {
  return nullptr;
}

const ui::ThemeProvider* ArcBrowserWindow::GetThemeProvider() const {
  return nullptr;
}

const ui::ColorProvider* ArcBrowserWindow::GetColorProvider() const {
  return ui::ColorProviderManager::Get().GetColorProviderFor(
      ui::ColorProviderKey());
}

int ArcBrowserWindow::GetTopControlsHeight() const {
  return 0;
}

void ArcBrowserWindow::SetTopControlsGestureScrollInProgress(
    bool in_progress) {}

std::vector<StatusBubble*> ArcBrowserWindow::GetStatusBubbles() {
  return {};
}

gfx::Rect ArcBrowserWindow::GetRestoredBounds() const {
  return GetBounds();
}

ui::mojom::WindowShowState ArcBrowserWindow::GetRestoredState() const {
  return ui::mojom::WindowShowState::kDefault;
}

gfx::Rect ArcBrowserWindow::GetBounds() const {
  NSWindow* window = GetNativeWindow().GetNativeNSWindow();
  return window ? gfx::ScreenRectFromNSRect(window.frame) : gfx::Rect();
}

gfx::Size ArcBrowserWindow::GetContentsSize() const {
  NSSize size = [GetNativeWindow().GetNativeNSWindow().contentView frame].size;
  return gfx::Size(size.width, size.height);
}

void ArcBrowserWindow::SetContentsSize(const gfx::Size& size) {
  [GetNativeWindow().GetNativeNSWindow() setContentSize:NSMakeSize(size.width(), size.height())];
}

bool ArcBrowserWindow::IsMaximized() const {
  return [GetNativeWindow().GetNativeNSWindow() isZoomed];
}

bool ArcBrowserWindow::IsMinimized() const {
  return [GetNativeWindow().GetNativeNSWindow() isMiniaturized];
}

bool ArcBrowserWindow::GetCanResize() {
  return (GetNativeWindow().GetNativeNSWindow().styleMask & NSWindowStyleMaskResizable) != 0;
}

ui::mojom::WindowShowState ArcBrowserWindow::GetWindowShowState() const {
  return ui::mojom::WindowShowState::kDefault;
}

bool ArcBrowserWindow::IsFullscreen() const {
  // Counting a window that is still entering lets a page leave again before the animation ends.
  return page_entering_fullscreen_ ||
         (GetNativeWindow().GetNativeNSWindow().styleMask & NSWindowStyleMaskFullScreen) != 0;
}

bool ArcBrowserWindow::UpdateToolbarSecurityState() {
  return false;
}

bool ArcBrowserWindow::IsVisible() const {
  return [GetNativeWindow().GetNativeNSWindow() isVisible];
}

LocationBar* ArcBrowserWindow::GetLocationBar() const {
  return const_cast<ArcLocationBar*>(&location_bar_);
}

ui::AcceleratorProvider* ArcBrowserWindow::GetAcceleratorProvider() {
  return nullptr;
}

PinnedToolbarActions* ArcBrowserWindow::GetPinnedToolbarActions() {
  return nullptr;
}

autofill::AutofillBubbleHandler* ArcBrowserWindow::GetAutofillBubbleHandler() {
  return autofill_bubble_handler_.get();
}

content::KeyboardEventProcessingResult
ArcBrowserWindow::PreHandleKeyboardEvent(
    const input::NativeWebKeyboardEvent& event) {
  return content::KeyboardEventProcessingResult::NOT_HANDLED;
}

bool ArcBrowserWindow::HandleKeyboardEvent(
    const input::NativeWebKeyboardEvent& event) {
  // A focused page takes every shortcut first. Give the ones it didn't use to the app's menus, as Chrome does.
  NSEvent* native_event = event.os_event.Get();
  if (event.skip_if_unhandled || !native_event || native_event.type != NSEventTypeKeyDown ||
      !(native_event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) {
    return false;
  }
  // The page can answer late, after another window took over. The menus act on the key window.
  if (!native_event.window.keyWindow) {
    return false;
  }
  return [NSApp.mainMenu performKeyEquivalent:native_event];
}

bool ArcBrowserWindow::IsTabStripEditable() const {
  return is_tab_strip_editable_;
}

void ArcBrowserWindow::DisableTabStripEditingForTesting() {
  is_tab_strip_editable_ = false;
}

bool ArcBrowserWindow::IsToolbarVisible() const {
  return false;
}

bool ArcBrowserWindow::IsToolbarShowing() const {
  return false;
}

bool ArcBrowserWindow::IsLocationBarVisible() const {
  return false;
}

bool ArcBrowserWindow::IsUnframedModeEnabled() const {
  return false;
}

BrowserView* ArcBrowserWindow::AsBrowserView() {
  return nullptr;
}

void ArcBrowserWindow::DeleteBrowserWindow() {
  delete this;
}

ShowTranslateBubbleResult ArcBrowserWindow::ShowTranslateBubble(
    content::WebContents* contents,
    translate::TranslateStep step,
    const std::string& source_language,
    const std::string& target_language,
    translate::TranslateErrors error_type,
    bool is_user_gesture) {
  return ShowTranslateBubbleResult::kSuccess;
}

#if BUILDFLAG(IS_CHROMEOS)
void ArcBrowserWindow::ToggleMultitaskMenu() {
  return;
}
#endif  // BUILDFLAG(IS_CHROMEOS)

DownloadBubbleUIController* ArcBrowserWindow::GetDownloadBubbleUIController() {
  return nullptr;
}

std::unique_ptr<FindBar> ArcBrowserWindow::CreateFindBar() {
  return nullptr;
}

// Chrome's tab-modal dialogs are parented to the tab's view (arc_modal_dialog_host.mm).
web_modal::WebContentsModalDialogHost*
ArcBrowserWindow::GetWebContentsModalDialogHost() {
  return browser_ ? ModalDialogHostForWebContents(browser_->GetTabStripModel()->GetActiveWebContents())
                  : nullptr;
}

web_modal::WebContentsModalDialogHost*
ArcBrowserWindow::GetWebContentsModalDialogHostFor(
    content::WebContents* web_contents) {
  return ModalDialogHostForWebContents(web_contents);
}

ExclusiveAccessContext* ArcBrowserWindow::GetExclusiveAccessContext() {
  return this;
}

std::string ArcBrowserWindow::GetWorkspace() const {
  return workspace_;
}

bool ArcBrowserWindow::IsVisibleOnAllWorkspaces() const {
  return visible_on_all_workspaces_;
}

std::unique_ptr<content::EyeDropper> ArcBrowserWindow::OpenEyeDropper(
    content::RenderFrameHost* frame,
    content::EyeDropperListener* listener) {
  // macOS's own color sampler; it needs no Chrome window.
  return ShowEyeDropper(frame, listener);
}

void ArcBrowserWindow::SetNativeWindow(gfx::NativeWindow window) {
  auto binding = native_window_;
  const auto weak_self = weak_factory_.GetWeakPtr();
  if (binding->visible_window.GetNativeNSWindow()) {
    return;
  }
  NSWindow* native_window = window.GetNativeNSWindow();
  binding->visible_window = gfx::NativeWindow(native_window);
  binding->window = native_window;
  if (weak_self) {
    binding->tracker = [[CoreWindowBindingTracker alloc]
        initWithWindow:native_window
               onClose:base::BindOnce(&ArcBrowserWindow::ClearNativeWindow,
                                      weak_self)
    onFullscreenChange:base::BindRepeating(&ArcBrowserWindow::OnWindowFullscreenChanged,
                                           weak_self)
           onKeyChange:base::BindRepeating(&ArcBrowserWindow::OnWindowKeyChanged,
                                           weak_self)];
    ObservePageFullscreen();
    if (native_window.keyWindow) {
      UpdateActiveBrowser();
    }
  }
}

void ArcBrowserWindow::ClearNativeWindow() {
  // Retain binding storage across any release-time reentry. The tracker still
  // retains the window while the adapter releases its hold, then publishes the
  // cleared binding, and finally releases its tracker registration.
  auto binding = native_window_;
  binding->window = nil;
  binding->visible_window = gfx::NativeWindow();
  binding->tracker = nil;
  // The window loses its key status after the tracker stopped listening.
  CheckForNoKeyWindowSoon();
  SetIsActiveBrowser(false);
}

void ArcBrowserWindow::ConfirmBrowserCloseWithPendingDownloads(
    int download_count,
    UnloadController::DownloadCloseType dialog_type,
    base::OnceCallback<void(bool)> callback) {
  // Like Arc's engine, close without a question. UnloadController is only ready for the answer after this returns.
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE, base::BindOnce(std::move(callback), true));
}

void ArcBrowserWindow::OnWindowKeyChanged(bool is_key) {
  if (is_key) {
    UpdateActiveBrowser();
  } else {
    CheckForNoKeyWindowSoon();
    SetIsActiveBrowser(false);
  }
}

void ArcBrowserWindow::UpdateActiveBrowser() {
  NSWindow* window = GetNativeWindow().GetNativeNSWindow();
  if (!window) {
    return;
  }
  std::vector<base::WeakPtr<ArcBrowserWindow>> behind;
  base::WeakPtr<ArcBrowserWindow> front;
  int front_rank = -1;
  GlobalBrowserCollection::GetInstance()->ForEach([&](BrowserWindowInterface* browser) {
    if (browser->IsDeleteScheduled() || BrowserWindow::FromBrowser(browser)->AsBrowserView()) {
      return true;
    }
    auto* candidate = static_cast<ArcBrowserWindow*>(browser->GetWindow());
    if (candidate->GetNativeWindow().GetNativeNSWindow() != window) {
      return true;
    }
    // While a Space slides in, two browsers can show a page. The one that leaves reports it, and this runs again.
    auto* state = BrowserActiveStateManager::From(browser);
    const int rank = ShowsPageIn(browser, window) ? 2 : state && state->IsActive() ? 1 : 0;
    if (rank > front_rank) {
      if (front) {
        behind.push_back(front);
      }
      front = candidate->weak_factory_.GetWeakPtr();
      front_rank = rank;
    } else {
      behind.push_back(candidate->weak_factory_.GetWeakPtr());
    }
    return true;
  });
  // This tells many observers, so any of these browsers can go away meanwhile.
  for (const auto& browser_window : behind) {
    if (browser_window) {
      browser_window->SetIsActiveBrowser(false);
    }
  }
  if (front) {
    front->SetIsActiveBrowser(true);
  }
}

void ArcBrowserWindow::SetIsActiveBrowser(bool active) {
  if (!browser_ || is_closed_ || browser_->IsDeleteScheduled()) {
    return;
  }
  auto* state = BrowserActiveStateManager::From(browser_.get());
  if (!state) {
    return;
  }
  if (active) {
    state->DidBecomeActive();
  } else {
    state->DidBecomeInactive();
  }
}

// static
void ArcBrowserWindow::PageVisibilityChanged(base::WeakPtr<content::WebContents> page) {
  auto* tab = page ? tabs::TabInterface::MaybeGetFromContents(page.get()) : nullptr;
  BrowserWindowInterface* browser = tab ? tab->GetBrowserWindowInterface() : nullptr;
  if (!browser || browser->IsDeleteScheduled() || BrowserWindow::FromBrowser(browser)->AsBrowserView()) {
    return;
  }
  auto* window = static_cast<ArcBrowserWindow*>(browser->GetWindow());
  if (window->IsActive()) {
    window->UpdateActiveBrowser();
  }
}

void ArcBrowserWindow::SetCloseCallback(base::OnceClosure close_callback) {
  close_callback_ = std::move(close_callback);
}

void ArcBrowserWindow::OnBrowserCreated(BrowserWindowInterface* browser) {
  if (BrowserInitState::From(browser)->create_params().window == this) {
    browser_ = browser->GetWeakPtr();
    browser_collection_observation_.Reset();
    autofill_bubble_handler_ = CreateAutofillBubbleHandler(browser);
    close_subscription_ = browser->RegisterBrowserDidClose(base::BindRepeating(
        [](ArcBrowserWindow* window, BrowserWindowInterface*) {
          window->is_closed_ = true;
          if (window->close_callback_) {
            std::move(window->close_callback_).Run();
          }
        }, base::Unretained(this)));
  }
}

void ArcBrowserWindow::Show() {
  [GetNativeWindow().GetNativeNSWindow() orderFront:nil];
}
void ArcBrowserWindow::ShowInactive() {
  [GetNativeWindow().GetNativeNSWindow() orderFront:nil];
}
void ArcBrowserWindow::Hide() {
  [GetNativeWindow().GetNativeNSWindow() orderOut:nil];
}
void ArcBrowserWindow::Activate() {
  [GetNativeWindow().GetNativeNSWindow() makeKeyWindow];
}
void ArcBrowserWindow::Deactivate() {
  [GetNativeWindow().GetNativeNSWindow() resignKeyWindow];
}
void ArcBrowserWindow::Maximize() {
  NSWindow* window = GetNativeWindow().GetNativeNSWindow();
  if (!window.zoomed) { [window zoom:nil]; }
}
void ArcBrowserWindow::Minimize() {
  [GetNativeWindow().GetNativeNSWindow() miniaturize:nil];
}
void ArcBrowserWindow::Restore() {
  NSWindow* window = GetNativeWindow().GetNativeNSWindow();
  if (window.miniaturized) {
    [window deminiaturize:nil];
  } else if (window.zoomed && !(window.styleMask & NSWindowStyleMaskFullScreen)) {
    [window zoom:nil];
  }
}
void ArcBrowserWindow::SetBounds(const gfx::Rect& bounds) {
  [GetNativeWindow().GetNativeNSWindow()
      setFrame:gfx::ScreenRectToNSRect(bounds)
       display:YES];
}

Profile* ArcBrowserWindow::GetProfile() {
  return browser_ ? browser_->GetProfile() : nullptr;
}
void ArcBrowserWindow::EnterFullscreen(const url::Origin& origin,
                                       ExclusiveAccessBubbleType bubble_type,
                                       FullscreenTabParams fullscreen_tab_params) {
  if (SyncPageFullscreen(fullscreen_tab_params.display_id, &origin)) {
    return;  // the app changes the window
  }
  if (!IsFullscreen()) {
    [GetNativeWindow().GetNativeNSWindow() toggleFullScreen:nil];
  }
}
void ArcBrowserWindow::ExitFullscreen() {
  if (SyncPageFullscreen(display::kInvalidDisplayId)) {
    return;
  }
  if (IsFullscreen()) {
    [GetNativeWindow().GetNativeNSWindow() toggleFullScreen:nil];
  }
}

void ArcBrowserWindow::ObservePageFullscreen() {
  auto* manager = browser_ ? ExclusiveAccessManager::From(browser_.get()) : nullptr;
  if (!manager || fullscreen_subscription_) {
    return;
  }
  // Covers a page entering or leaving full screen while the window stays full screen.
  fullscreen_subscription_ = manager->fullscreen_controller()->RegisterOnFullscreenStateChanged(
      base::BindRepeating([](ArcBrowserWindow* window) { window->SyncPageFullscreen(display::kInvalidDisplayId); },
                          base::Unretained(this)));
}

bool ArcBrowserWindow::SyncPageFullscreen(int64_t display_id, const url::Origin* origin) {
  auto* manager = browser_ ? ExclusiveAccessManager::From(browser_.get()) : nullptr;
  const bool wanted = manager && manager->fullscreen_controller()->IsTabFullscreen();
  if (wanted == page_fullscreen_) {
    return false;
  }
  content::WebContents* page = wanted ? GetWebContentsForExclusiveAccess() : fullscreen_page_.get();
  ArcWebContents* owner = page ? [ArcWebContents wrapperForWebContents:page] : nil;
  id<ArcPageFullscreenUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
  if (![ui respondsToSelector:@selector(webContentsDidRequestEnterFullscreen:withDisplayId:requestingOrigin:)]) {
    page_fullscreen_ = false;
    page_entering_fullscreen_ = false;
    fullscreen_page_.reset();
    return false;
  }
  page_fullscreen_ = wanted;
  page_entering_fullscreen_ = wanted && !IsFullscreen();
  if (page_entering_fullscreen_) {
    page_started_transition_ = true;
    base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
        FROM_HERE,
        base::BindOnce(&ArcBrowserWindow::CheckEnteredFullscreen, weak_factory_.GetWeakPtr(), ++fullscreen_attempt_),
        base::Seconds(5));
  }
  fullscreen_page_ = wanted ? page->GetWeakPtr() : nullptr;
  if (wanted) {
    const url::Origin requester = origin ? *origin : page->GetPrimaryMainFrame()->GetLastCommittedOrigin();
    [ui webContentsDidRequestEnterFullscreen:owner
                               withDisplayId:display_id
                            requestingOrigin:base::SysUTF8ToNSString(requester.Serialize())];
  } else {
    [ui webContentsDidRequestExitFullscreen:owner];
  }
  return true;
}

void ArcBrowserWindow::LeaveFullscreenAfterPage() {
  if (page_fullscreen_ || !IsFullscreen()) {
    return;
  }
  content::WebContents* page = GetWebContentsForExclusiveAccess();
  ArcWebContents* owner = page ? [ArcWebContents wrapperForWebContents:page] : nil;
  id<ArcPageFullscreenUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
  if ([ui respondsToSelector:@selector(webContentsDidRequestExitFullscreen:)]) {
    [ui webContentsDidRequestExitFullscreen:owner];
  } else {
    [GetNativeWindow().GetNativeNSWindow() toggleFullScreen:nil];
  }
}

void ArcBrowserWindow::CheckEnteredFullscreen(int attempt) {
  if (attempt != fullscreen_attempt_) {
    return;
  }
  page_started_transition_ = false;
  if (!page_entering_fullscreen_) {
    return;
  }
  page_entering_fullscreen_ = false;
  if (auto* manager = browser_ ? ExclusiveAccessManager::From(browser_.get()) : nullptr) {
    manager->fullscreen_controller()->WindowFullscreenStateChanged();
  }
}

void ArcBrowserWindow::OnWindowFullscreenChanged() {
  page_entering_fullscreen_ = false;
  if (std::exchange(page_started_transition_, false) && !page_fullscreen_ && IsFullscreen()) {
    // macOS ignores a request to leave while the window is still entering, so ask again now.
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&ArcBrowserWindow::LeaveFullscreenAfterPage, weak_factory_.GetWeakPtr()));
  }
  auto weak_self = weak_factory_.GetWeakPtr();
  ObservePageFullscreen();
  if (!browser_) {
    return;
  }
  ArcBrowser* owner = [ArcBrowser wrapperForBrowser:browser_.get()];
  const bool by_page = page_fullscreen_;
  if (auto* manager = ExclusiveAccessManager::From(browser_.get())) {
    manager->fullscreen_controller()->WindowFullscreenStateChanged();
  }
  if (!weak_self) {
    return;
  }
  id<ArcBrowserFullscreenDelegate> delegate = [owner respondsToSelector:@selector(delegate)] ? [owner delegate] : nil;
  if ([delegate respondsToSelector:@selector(browser:didChangeFullscreenState:initiatedBy:)]) {
    [delegate browser:owner didChangeFullscreenState:IsFullscreen() initiatedBy:by_page ? 1 : 0];
  }
}
void ArcBrowserWindow::UpdateExclusiveAccessBubble(
    const ExclusiveAccessBubbleParams& params,
    ExclusiveAccessBubbleHideCallback first_hide_callback) {
  if (!base::SequencedTaskRunner::HasCurrentDefault()) {
    return;
  }
  // Chromium calls this while it closes or switches tabs, and the app must not run in the middle of that. If the page
  // closes first, this keeps the app's side of it until the app has heard that the pointer is back.
  ArcWebContents* told = told_pointer_lock_ ? told_pointer_lock_->owner : nil;
  id told_ui = [told respondsToSelector:@selector(uiDelegate)] ? [told uiDelegate] : nil;
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE, base::BindOnce(
                     [](base::WeakPtr<ArcBrowserWindow> window, ArcWebContents* told, id told_ui) {
                       if (window) {
                         window->SyncPointerLock();
                       }
                     },
                     weak_factory_.GetWeakPtr(), told, told_ui));
}
void ArcBrowserWindow::SyncPointerLock() {
  auto* manager = browser_ ? ExclusiveAccessManager::From(browser_.get()) : nullptr;
  PointerLockController* controller = manager ? manager->pointer_lock_controller() : nullptr;
  content::WebContents* page = controller && controller->IsPointerLocked() ? controller->exclusive_access_tab() : nullptr;
  if (told_pointer_lock_ ? page && told_pointer_lock_->page.get() == page : !page) {
    return;
  }
  std::unique_ptr<PointerLock> now;
  if (page) {
    now = std::make_unique<PointerLock>();
    now->page = page->GetWeakPtr();
    now->owner = [ArcWebContents wrapperForWebContents:page];
    now->origin = base::SysUTF8ToNSString(page->GetPrimaryMainFrame()->GetLastCommittedOrigin().Serialize());
  }
  const std::unique_ptr<PointerLock> before = std::exchange(told_pointer_lock_, std::move(now));
  auto tell = [](ArcWebContents* owner, NSString* origin, bool locked) {
    id<ArcPageFullscreenUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
    if ([ui respondsToSelector:@selector(webContents:didChangePointerLock:requestingOrigin:)]) {
      [ui webContents:owner didChangePointerLock:locked requestingOrigin:origin];
    }
  };
  auto weak_self = weak_factory_.GetWeakPtr();
  if (before) {
    tell(before->owner, before->origin, false);
  }
  // The app can close the page or this window from that call.
  if (weak_self && told_pointer_lock_ && told_pointer_lock_->page) {
    tell(told_pointer_lock_->owner, told_pointer_lock_->origin, true);
  }
}
bool ArcBrowserWindow::IsExclusiveAccessBubbleDisplayed() const { return false; }
void ArcBrowserWindow::OnExclusiveAccessUserInput() {}
content::WebContents* ArcBrowserWindow::GetWebContentsForExclusiveAccess() {
  return browser_ ? browser_->GetTabStripModel()->GetActiveWebContents() : nullptr;
}
bool ArcBrowserWindow::CanUserEnterFullscreen() const { return true; }
bool ArcBrowserWindow::CanUserExitFullscreen() const { return true; }

}  // namespace arc
