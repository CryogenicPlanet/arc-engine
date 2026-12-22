// Copyright 2026 ArcMod. Chrome invokes these only for --arcmod-host-app.
#include "arc/browser/ui_hooks.h"
#include "arc/browser/ui_notifications.h"

#import "arc/api/arc_internal.h"
#include "base/apple/foundation_util.h"
#include "base/functional/bind.h"
#include "base/time/time.h"
#include "net/base/auth.h"
#include "chrome/browser/notifications/notification_platform_bridge.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/profiles/profile.h"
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

// ArcMod's app side (mods/local/SafariStreaming.m) keeps the sign-ins of some sites in Safari's engine, one store for
// each profile, and clears the same there. "profile" is the name of the profile's folder.
void BrowsingDataCleared(Profile* profile, bool site_data, bool cache, base::Time since) {
  [NSNotificationCenter.defaultCenter
      postNotificationName:@"ArcModBrowsingDataCleared"
                    object:nil
                  userInfo:@{
                    @"profile" : base::apple::FilePathToNSString(profile->GetBaseName()),
                    @"siteData" : @(site_data),
                    @"cache" : @(cache),
                    @"since" : since.is_null() ? NSDate.distantPast : since.ToNSDate(),
                  }];
}

}  // namespace

__attribute__((constructor)) static void InstallArcHostUIHooks() {
  arcmod::GetActivateContentsHook() = base::BindRepeating(&ActivateContents);
  arcmod::GetPageHasKeyboardHook() = base::BindRepeating(&PageHasKeyboard);
  arcmod::GetBrowsingDataClearedHook() = base::BindRepeating(&BrowsingDataCleared);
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
