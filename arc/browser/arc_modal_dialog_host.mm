// Copyright 2026 ArcMod. Puts Chrome's dialogs over Arc's windows: the ones that belong to a tab, and at the end the ones
// that belong to a window.
//
// Hosts Chrome's tab-modal views dialogs (WebAuthn, payments, file access, ...)
// over Arc's windows. Chrome asks the browser window for a WebContentsModalDialogHost and CHECKs it; Arc's
// engine parents the dialog to the tab's view and tells the app about the dialog's window
// (ArcWebContentsUIDelegate webContents:showsAuxiliaryWindow:, webauthn-dialog golden).
#include "arc/browser/arc_modal_dialog_host.h"

#import <Cocoa/Cocoa.h>

#include <algorithm>

#include "arc/api/arc_internal.h"
#include "base/functional/bind.h"
#include "base/observer_list.h"
#include "base/scoped_multi_source_observation.h"
#include "base/scoped_observation.h"
#include "base/task/sequenced_task_runner.h"
#include "components/constrained_window/constrained_window_views.h"
#include "components/web_modal/modal_dialog_host.h"
#include "components/web_modal/web_contents_modal_dialog_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_user_data.h"
#include "ui/base/mojom/ui_base_types.mojom-shared.h"
#include "ui/gfx/mac/coordinate_conversion.h"
#include "ui/views/widget/native_widget.h"
#include "ui/views/widget/widget.h"
#include "ui/views/widget/widget_delegate.h"
#include "ui/views/widget/widget_observer.h"

@interface ArcWebContents (ModalDialogHost)
- (id)uiDelegate;
@end

@protocol ArcAuxiliaryWindowUI <NSObject>
@optional
- (void)webContents:(ArcWebContents*)contents showsAuxiliaryWindow:(NSWindow*)window;
@end

// Tells when a window that was visible no longer is.
@interface WindowHidingObserver : NSObject
- (instancetype)initWithWindow:(NSWindow*)window hidden:(void (^)())hidden;
- (void)stop;
@end

@implementation WindowHidingObserver {
  NSWindow* __strong _window;
  void (^_hidden)();
}
- (instancetype)initWithWindow:(NSWindow*)window hidden:(void (^)())hidden {
  if ((self = [super init])) {
    _window = window;
    _hidden = [hidden copy];
    [window addObserver:self forKeyPath:@"visible" options:0 context:nullptr];
  }
  return self;
}
- (void)observeValueForKeyPath:(NSString*)path ofObject:(id)object change:(NSDictionary*)change context:(void*)context {
  if (!_window.visible) { _hidden(); }
}
- (void)stop {
  [_window removeObserver:self forKeyPath:@"visible"];
  _window = nil;
}
@end

namespace arc {
namespace {

class TabModalDialogHost : public web_modal::WebContentsModalDialogHost,
                           public views::WidgetObserver,
                           public content::WebContentsUserData<TabModalDialogHost> {
 public:
  ~TabModalDialogHost() override {
    for (auto& observer : observers_) {
      observer.OnHostDestroying();
    }
  }

  // web_modal::ModalDialogHost:
  gfx::NativeView GetHostView() const override { return contents_->GetNativeView(); }
  // Top-centered over the tab, like Chrome's tab-modal sheets.
  gfx::Point GetDialogPosition(const gfx::Size& size) override {
    const gfx::Size host = GetMaximumDialogSize();
    return gfx::Point(std::max(0, (host.width() - size.width()) / 2), 0);
  }
  void AddObserver(web_modal::ModalDialogHostObserver* observer) override {
    observers_.AddObserver(observer);
    // Chrome registers a dialog's observer right after creating its widget. Without a views parent the
    // widget is a free-standing window, so find it among the app's windows now and report it once shown.
    for (NSWindow* window in [NSApp windows]) {
      if (IsConstrainedDialog(window) && ![SeenDialogs() containsObject:window]) {
        [SeenDialogs() addObject:window];
        [pending_ addObject:window];
        dialogs_.AddObservation(views::Widget::GetWidgetForNativeWindow(gfx::NativeWindow(window)));
      }
    }
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&TabModalDialogHost::ReportNewDialogs, weak_factory_.GetWeakPtr()));
  }
  void RemoveObserver(web_modal::ModalDialogHostObserver* observer) override {
    observers_.RemoveObserver(observer);
  }

  // views::WidgetObserver. Chrome hides a tab's dialog along with the tab, and AppKit then separates it from the
  // Arc window; put it back over the page each time it shows.
  void OnWidgetVisibilityChanged(views::Widget* widget, bool visible) override {
    if (!visible) { return; }
    __weak NSWindow* window = widget->GetNativeWindow().GetNativeNSWindow();
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
                       [](base::WeakPtr<TabModalDialogHost> host, NSWindow* __weak weak_window) {
                         NSWindow* dialog = weak_window;
                         if (host && dialog) { host->Attach(dialog); }
                       },
                       weak_factory_.GetWeakPtr(), window));
  }
  void OnWidgetDestroying(views::Widget* widget) override { dialogs_.RemoveObservation(widget); }

  // web_modal::WebContentsModalDialogHost:
  gfx::Size GetMaximumDialogSize() override { return contents_->GetContainerBounds().size(); }

 private:
  friend class content::WebContentsUserData<TabModalDialogHost>;
  explicit TabModalDialogHost(content::WebContents* contents)
      : content::WebContentsUserData<TabModalDialogHost>(*contents),
        contents_(contents),
        pending_([NSHashTable weakObjectsHashTable]) {}

  static NSHashTable<NSWindow*>* SeenDialogs() {
    static NSHashTable<NSWindow*>* seen = [NSHashTable weakObjectsHashTable];
    return seen;
  }

  static bool IsConstrainedDialog(NSWindow* window) {
    views::Widget* widget = views::Widget::GetWidgetForNativeWindow(gfx::NativeWindow(window));
    // A window's dialog has the same name, but isn't this tab's (WindowDialog).
    return widget &&
           widget->GetNativeWindowProperty(views::kWidgetIdentifierKey) ==
               constrained_window::kConstrainedWindowWidgetIdentifier &&
           widget->widget_delegate()->GetModalType() == ui::mojom::ModalType::kChild;
  }

  void ReportNewDialogs() {
    NSArray<NSWindow*>* windows = [pending_ allObjects];
    [pending_ removeAllObjects];
    ArcWebContents* owner = [ArcWebContents wrapperForWebContents:contents_];
    id<ArcAuxiliaryWindowUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
    if (![ui respondsToSelector:@selector(webContents:showsAuxiliaryWindow:)]) {
      return;
    }
    for (NSWindow* window in windows) {
      [ui webContents:owner showsAuxiliaryWindow:window];
      Attach(window);
    }
  }

  // Chrome centers a dialog without a views parent on the screen. Put it over its tab, and keep it there when
  // the Arc window moves.
  void Attach(NSWindow* window) {
    NSWindow* host = contents_->GetTopLevelNativeWindow().GetNativeNSWindow();
    views::Widget* widget = views::Widget::GetWidgetForNativeWindow(gfx::NativeWindow(window));
    if (!host || !host.visible || !window.visible || window.parentWindow || window.sheetParent || !widget) {
      return;
    }
    const gfx::Rect tab = contents_->GetContainerBounds();
    widget->SetBounds(gfx::Rect(tab.origin() + GetDialogPosition(widget->GetSize()).OffsetFromOrigin(),
                                widget->GetSize()));
    [host addChildWindow:window ordered:NSWindowAbove];
  }

  const raw_ptr<content::WebContents> contents_;
  base::ObserverList<web_modal::ModalDialogHostObserver> observers_;
  base::ScopedMultiSourceObservation<views::Widget, views::WidgetObserver> dialogs_{this};
  // Dialogs found for this tab, reported after the current task.
  NSHashTable<NSWindow*>* __strong pending_;
  base::WeakPtrFactory<TabModalDialogHost> weak_factory_{this};
  WEB_CONTENTS_USER_DATA_KEY_DECL();
};
WEB_CONTENTS_USER_DATA_KEY_IMPL(TabModalDialogHost);

// Keeps a dialog that belongs to a whole window over the middle of it, and on the screen. Chrome shows these as sheets on
// its own windows. Arc's window isn't one of those, so the dialog came up as a window of its own around the screen's top
// left corner, half off it. Lives as long as the dialog.
class WindowDialog : public views::WidgetObserver {
 public:
  static void Created(views::Widget* widget, gfx::NativeWindow parent) {
    NSWindow* owner = parent.GetNativeNSWindow();
    // On one of Chrome's own windows it's a sheet.
    if (!owner || !views::Widget::GetWidgetForNativeWindow(parent)) {
      new WindowDialog(widget, owner);
    }
  }

  // views::WidgetObserver:
  void OnWidgetVisibilityChanged(views::Widget* widget, bool visible) override {
    if (visible) { PlaceSoon(); }
  }
  void OnWidgetBoundsChanged(views::Widget* widget, const gfx::Rect& bounds) override {
    if (bounds.size() != size_) { PlaceSoon(); }
  }
  void OnWidgetDestroying(views::Widget* widget) override { delete this; }

 private:
  WindowDialog(views::Widget* widget, NSWindow* owner) : widget_(widget), owner_(owner), tokens_([NSMutableArray array]) {
    observation_.Observe(widget);
    // A sheet has no title bar, so the dialog draws its own title there.
    NSWindow* window = widget->GetNativeWindow().GetNativeNSWindow();
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    if (owner) {
      for (NSNotificationName name in @[
             NSWindowDidMoveNotification, NSWindowDidResizeNotification, NSWindowDidChangeScreenNotification,
             NSWindowDidDeminiaturizeNotification
           ]) {
        Listen(name, owner, ^{ Place(); });
      }
      // As a sheet does, it goes with its window: Chrome's code may still refer to that window's browser.
      Listen(NSWindowWillCloseNotification, owner, ^{ Close(); });
      // Arc only hides a closed window while others are open, and its dialog with it. Nobody could answer it then.
      const base::WeakPtr<WindowDialog> dialog = weak_factory_.GetWeakPtr();
      hiding_ = [[WindowHidingObserver alloc] initWithWindow:owner hidden:^{
        base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
            FROM_HERE, base::BindOnce(&WindowDialog::CloseIfOwnerIsGone, dialog), base::Milliseconds(500));
      }];
    }
    Listen(NSApplicationDidChangeScreenParametersNotification, nil, ^{ Place(); });
    Place();
  }
  ~WindowDialog() override {
    for (id token in tokens_) { [NSNotificationCenter.defaultCenter removeObserver:token]; }
    [hiding_ stop];
  }
  void Listen(NSNotificationName name, id object, void (^block)()) {
    [tokens_ addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                       object:object
                                                                        queue:nil
                                                                   usingBlock:^(NSNotification*) { block(); }]];
  }

  void Close() {
    NSWindow* window = widget_->GetNativeWindow().GetNativeNSWindow();
    [window.parentWindow removeChildWindow:window];
    widget_->Close();
  }
  // A minimized window comes back, and so do all windows of a hidden app.
  void CloseIfOwnerIsGone() {
    NSWindow* owner = owner_;
    if (!widget_->IsClosed() && !owner.visible && !owner.miniaturized && !NSApp.hidden) { Close(); }
  }
  void PlaceSoon() {
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&WindowDialog::Place, weak_factory_.GetWeakPtr()));
  }
  void Place() {
    if (widget_->IsClosed()) { return; }
    NSWindow* window = widget_->GetNativeWindow().GetNativeNSWindow();
    NSWindow* owner = owner_;
    // A minimized window has no place on the screen. Its dialog shows by itself until the window is back.
    const bool over_owner = owner.visible && !owner.miniaturized;
    const NSRect screen = ((over_owner ? owner.screen : nil) ?: NSScreen.mainScreen).visibleFrame;
    const NSRect under = over_owner ? owner.frame : screen;
    NSRect frame = window.frame;
    frame.origin.x = std::max(std::min(NSMidX(under) - NSWidth(frame) / 2, NSMaxX(screen) - NSWidth(frame)), NSMinX(screen));
    // One that's taller than the screen keeps its top on it.
    frame.origin.y = std::min(std::max(NSMidY(under) - NSHeight(frame) / 2, NSMinY(screen)), NSMaxY(screen) - NSHeight(frame));
    const gfx::Rect bounds = gfx::ScreenRectFromNSRect(frame);
    size_ = bounds.size();
    if (bounds != widget_->GetWindowBoundsInScreen()) { widget_->SetBounds(bounds); }
    // As a child it moves with the window and stays above it.
    if (over_owner && window.visible && !window.parentWindow) { [owner addChildWindow:window ordered:NSWindowAbove]; }
  }

  const raw_ptr<views::Widget> widget_;
  NSWindow* const __weak owner_;
  NSMutableArray* const __strong tokens_;
  WindowHidingObserver* __strong hiding_;
  gfx::Size size_;
  base::ScopedObservation<views::Widget, views::WidgetObserver> observation_{this};
  base::WeakPtrFactory<WindowDialog> weak_factory_{this};
};

}  // namespace

web_modal::WebContentsModalDialogHost* ModalDialogHostForWebContents(content::WebContents* contents) {
  if (!contents) {
    return nullptr;
  }
  TabModalDialogHost::CreateForWebContents(contents);
  return TabModalDialogHost::FromWebContents(contents);
}

}  // namespace arc

__attribute__((constructor)) static void InstallWindowDialogs() {
  constrained_window::SetBrowserModalDialogCreatedCallback(base::BindRepeating(&arc::WindowDialog::Created));
}
