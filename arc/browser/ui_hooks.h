// Copyright 2026 ArcMod. Host UI entry points called by Chromium's gated hooks.
#ifndef ARC_BROWSER_UI_HOOKS_H_
#define ARC_BROWSER_UI_HOOKS_H_

#include <memory>
#include <string>
#include "components/permissions/permission_prompt.h"
#include "chrome/browser/ui/login/login_handler.h"

namespace content {
class JavaScriptDialogManager;
class RenderWidgetHost;
class WebContents;
struct ContextMenuParams;
}
namespace infobars { class InfoBar; }
namespace ui { class MenuModel; }

void ArcUIWebContentsCreated(content::WebContents* contents);

namespace arc {
// Shows the app the infobars a page already had before the app took it on.
void ShowWaitingInfoBars(content::WebContents* contents);
// Whether |bar| is a tab-sharing bar that offers to share its own tab instead.
bool CanShareTabInstead(infobars::InfoBar* bar);
bool ShowHungRendererDialog(content::WebContents* contents, content::RenderWidgetHost* widget,
                            base::RepeatingClosure restarter);
bool HideHungRendererDialog(content::WebContents* contents, content::RenderWidgetHost* widget);
content::JavaScriptDialogManager* GetJavaScriptDialogManager(content::WebContents* contents);
bool ShowContextMenu(content::WebContents* contents, ui::MenuModel* model,
                     const content::ContextMenuParams& params);
// A two-finger swipe in a page with no history that way: whether the app has somewhere to go, and then going there.
bool CanSwipeOutOfPage(content::WebContents* contents, bool forward);
void SwipeOutOfPage(content::WebContents* contents, bool forward);
void DidCopyLinkToHighlight(content::WebContents* contents, const std::string& link);
std::unique_ptr<permissions::PermissionPrompt> CreatePermissionPrompt(
    content::WebContents* contents, permissions::PermissionPrompt::Delegate* delegate);
std::unique_ptr<LoginHandler> CreateLoginHandler(const net::AuthChallengeInfo& info,
    content::WebContents* contents, content::LoginDelegate::LoginAuthRequiredCallback callback);
}
#endif
