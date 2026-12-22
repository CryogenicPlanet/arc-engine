// Copyright 2026 ArcMod. Chrome invokes these only for --arcmod-host-app.
#include "arc/browser/ui_hooks.h"
#include "arc/browser/ui_notifications.h"

#import "arc/api/arc_internal.h"
#include "base/functional/bind.h"
#include "net/base/auth.h"
#include "chrome/browser/notifications/notification_platform_bridge.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "content/public/browser/render_widget_host_view.h"
#include "content/public/browser/web_contents.h"

@interface ArcWebContents (ActivateContentsHook)
- (id)uiDelegate;
@end

@protocol ArcActivateContentsUI <NSObject>
@optional
- (void)webContentsActivate:(ArcWebContents*)contents;
@end

namespace {

// Arc's engine tells the tab's UI delegate (webContentsActivate:, arcmod-tabs-restore golden), which selects it.
bool ActivateContents(content::WebContents* contents) {
  ArcWebContents* owner = [ArcWebContents wrapperForWebContents:contents];
  id<ArcActivateContentsUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
  if (![ui respondsToSelector:@selector(webContentsActivate:)]) {
    return false;
  }
  [ui webContentsActivate:owner];
  return true;
}

bool PageHasKeyboard(content::WebContents* contents) {
  content::RenderWidgetHostView* page = contents->GetRenderWidgetHostView();
  NSView* view = page ? page->GetNativeView().GetNativeNSView() : nil;
  NSResponder* focused = view.window.firstResponder;
  return view && [focused isKindOfClass:[NSView class]] && [static_cast<NSView*>(focused) isDescendantOf:view];
}

}  // namespace

__attribute__((constructor)) static void InstallArcHostUIHooks() {
  arcmod::GetActivateContentsHook() = base::BindRepeating(&ActivateContents);
  arcmod::GetPageHasKeyboardHook() = base::BindRepeating(&PageHasKeyboard);
  arcmod::GetJavaScriptDialogManagerHook() = base::BindRepeating(&arc::GetJavaScriptDialogManager);
  arcmod::GetContextMenuHook() = base::BindRepeating(&arc::ShowContextMenu);
  arcmod::GetPermissionPromptHook() = base::BindRepeating(
      [](content::WebContents* contents, void* delegate) {
        return arc::CreatePermissionPrompt(contents,
            static_cast<permissions::PermissionPrompt::Delegate*>(delegate));
      });
  arcmod::GetNotificationBridgeHook() = base::BindRepeating(&arc::CreateNotificationPlatformBridge);
  arcmod::GetShowHungRendererHook() = base::BindRepeating(&arc::ShowHungRendererDialog);
  arcmod::GetHideHungRendererHook() = base::BindRepeating(&arc::HideHungRendererDialog);
  arcmod::GetLoginHandlerHook() = base::BindRepeating(&arc::CreateLoginHandler);
}
