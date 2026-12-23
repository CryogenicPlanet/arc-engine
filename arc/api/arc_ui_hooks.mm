// Copyright 2026 ArcMod. Chrome invokes these only for --arcmod-host-app.
#include "arc/browser/ui_hooks.h"
#include "arc/browser/ui_notifications.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_factory_impl.h"

#import "arc/api/arc_internal.h"
#import "arc/browser/ui_values.h"

#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "base/apple/foundation_util.h"
#include "base/functional/bind.h"
#include "base/json/values_util.h"
#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "base/task/sequenced_task_runner.h"
#include "base/time/time.h"
#include "base/uuid.h"
#include "base/values.h"
#include "net/base/auth.h"
#include "chrome/browser/notifications/notification_platform_bridge.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/external_protocol/external_protocol_handler.h"
#include "chrome/browser/profiles/profile.h"
#include "components/prefs/pref_service.h"
#include "components/prefs/scoped_user_pref_update.h"
#include "components/url_formatter/elide_url.h"
#include "content/public/browser/browser_task_traits.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/render_widget_host_view.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "url/origin.h"

@interface ArcWebContents (ActivateContentsHook)
- (id)uiDelegate;
@end

@protocol ArcActivateContentsUI <NSObject>
@optional
- (void)webContentsActivate:(ArcWebContents*)contents;
@end

@protocol ArcExternalProtocolUI <NSObject>
@optional
- (void)webContents:(ArcWebContents*)contents showExternalProtocolDialog:(ArcExternalProtocolDialog*)dialog;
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

// "Open Zoom?" for a link that Chromium handles by itself: in a frame, a form or a redirect. The app asks about the
// others before they get this far, with the same alert.
bool AskToOpenApp(content::WebContents* contents, const GURL& url, const std::u16string& program,
                  const std::optional<url::Origin>& origin, const content::WeakDocumentPtr& document) {
  ArcWebContents* owner = [ArcWebContents wrapperForWebContents:contents->GetOutermostWebContents()];
  id<ArcExternalProtocolUI> ui = [owner respondsToSelector:@selector(uiDelegate)] ? [owner uiDelegate] : nil;
  if (![ui respondsToSelector:@selector(webContents:showExternalProtocolDialog:)]) { return false; }
  // Only the first answer counts, and none after the page is gone.
  auto page = std::make_shared<base::WeakPtr<content::WebContents>>(contents->GetWeakPtr());
  auto refuse = [page] {
    if (std::exchange(*page, nullptr)) {
      ExternalProtocolHandler::RecordHandleStateMetrics(false, ExternalProtocolHandler::BLOCK);
    }
  };
  arc::UIExternalProtocolDialogData data;
  data.program_name = program;
  if (origin && !origin->opaque()) { data.origin = url_formatter::FormatOriginForSecurityDisplay(*origin); }
  data.accepted = [page, url, origin, document](bool remember) {
    auto asked = std::exchange(*page, nullptr);
    if (!asked) { return; }
    ExternalProtocolHandler::RecordHandleStateMetrics(remember, ExternalProtocolHandler::DONT_BLOCK);
    if (remember && origin) {
      ExternalProtocolHandler::SetBlockState(std::string(url.scheme()), *origin, ExternalProtocolHandler::DONT_BLOCK,
                                             Profile::FromBrowserContext(asked->GetBrowserContext()));
    }
    ExternalProtocolHandler::LaunchUrlWithoutSecurityCheck(url, asked.get(), document);
  };
  data.cancelled = refuse;
  data.closed = refuse;
  ArcExternalProtocolDialog* dialog = [[ArcExternalProtocolDialog alloc] initWithExternalProtocolDialog:&data];
  content::GetUIThreadTaskRunner({})->PostTask(
      FROM_HERE, base::BindOnce(^{ [ui webContents:owner showExternalProtocolDialog:dialog]; }));
  return true;
}

NSView* PageView(content::WebContents* contents) {
  content::RenderWidgetHostView* page = contents->GetRenderWidgetHostView();
  return page ? page->GetNativeView().GetNativeNSView() : nil;
}

bool PageHasKeyboard(content::WebContents* contents) {
  NSView* view = PageView(contents);
  NSResponder* focused = view.window.firstResponder;
  return view && [focused isKindOfClass:[NSView class]] && [static_cast<NSView*>(focused) isDescendantOf:view];
}

bool TypingOutsidePage(content::WebContents* contents) {
  // A text field that's being edited hands the keyboard to an NSTextView.
  return [PageView(contents).window.firstResponder isKindOfClass:[NSText class]];
}

// Tells records of this launch from those an earlier one left behind.
const std::string& ThisLaunch() {
  static const base::NoDestructor<std::string> launch(base::Uuid::GenerateRandomV4().AsLowercaseString());
  return *launch;
}

// ArcMod's app side (mods/local/SafariStreaming.m) keeps the sign-ins of some sites in Safari's engine, one store for
// each profile, and clears the same there. "profile" is the name of the profile's folder.
void BrowsingDataCleared(base::WeakPtr<Profile> profile, base::DictValue record) {
  if (!profile) {
    return;
  }
  if (const std::optional<base::Time> since = base::ValueToTime(record.Find("since"))) {
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"ArcModBrowsingDataCleared"
                      object:nil
                    userInfo:@{
                      @"profile" : base::apple::FilePathToNSString(profile->GetBaseName()),
                      @"siteData" : @(record.FindBool("site_data").value_or(false)),
                      @"cache" : @(record.FindBool("cache").value_or(false)),
                      @"since" : since->is_null() ? NSDate.distantPast : since->ToNSDate(),
                    }];
    // The hidden pages that play FairPlay in the tab keep a store of their own.
    if (record.FindBool("site_data").value_or(false)) {
      compass::webkit::WebKitPlayerFactoryImpl::ClearProfileData(profile->GetPath(), *since, /*all=*/false);
    }
  }
  if (!profile) {
    return;
  }
  {
    ScopedListPrefUpdate records(profile->GetPrefs(), arcmod::kBrowsingDataClearedPref);
    records->EraseValue(base::Value(std::move(record)));
  }
  profile->GetPrefs()->CommitPendingWrite();
}

base::OnceClosure BrowsingDataWillBeCleared(Profile* profile, bool site_data, bool cache, base::Time since) {
  base::DictValue record;
  record.Set("launch", ThisLaunch());
  record.Set("site_data", site_data);
  record.Set("cache", cache);
  record.Set("since", base::TimeToValue(since));
  {
    ScopedListPrefUpdate records(profile->GetPrefs(), arcmod::kBrowsingDataClearedPref);
    records->Append(record.Clone());
  }
  profile->GetPrefs()->CommitPendingWrite();
  return base::BindOnce(&BrowsingDataCleared, profile->GetWeakPtr(), std::move(record));
}

// The app then deletes everything in Safari's engine from "since" on. So if someone signs in there after deleting the
// data, and the app hears of the deletion only at a later launch, that newer sign-in goes too. We accept this: it takes
// a quit before Chromium is done, and keeping data that someone deleted would be worse.
void TellOfUnfinishedClearing(base::WeakPtr<Profile> profile) {
  if (!profile) {
    return;
  }
  std::vector<base::DictValue> left;
  for (const base::Value& value : profile->GetPrefs()->GetList(arcmod::kBrowsingDataClearedPref)) {
    const base::DictValue* record = value.GetIfDict();
    const std::string* launch = record ? record->FindString("launch") : nullptr;
    if (launch && *launch != ThisLaunch()) {
      left.push_back(record->Clone());
    }
  }
  for (base::DictValue& record : left) {
    BrowsingDataCleared(profile, std::move(record));
  }
}

}  // namespace

namespace arc {
void TellOfUnfinishedClearingSoon(Profile* profile) {
  if (base::SequencedTaskRunner::HasCurrentDefault() &&
      !profile->GetPrefs()->GetList(arcmod::kBrowsingDataClearedPref).empty()) {
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&TellOfUnfinishedClearing, profile->GetWeakPtr()));
  }
}
}  // namespace arc

__attribute__((constructor)) static void InstallArcHostUIHooks() {
  arcmod::GetActivateContentsHook() = base::BindRepeating(&ActivateContents);
  arcmod::GetPageHasKeyboardHook() = base::BindRepeating(&PageHasKeyboard);
  arcmod::GetTypingOutsidePageHook() = base::BindRepeating(&TypingOutsidePage);
  arcmod::GetBrowsingDataClearedHook() = base::BindRepeating(&BrowsingDataWillBeCleared);
  arcmod::GetJavaScriptDialogManagerHook() = base::BindRepeating(&arc::GetJavaScriptDialogManager);
  arcmod::GetContextMenuHook() = base::BindRepeating(&arc::ShowContextMenu);
  arcmod::GetCanSwipeOutOfPageHook() = base::BindRepeating(&arc::CanSwipeOutOfPage);
  arcmod::GetSwipeOutOfPageHook() = base::BindRepeating(&arc::SwipeOutOfPage);
  arcmod::GetLinkToHighlightCopiedHook() = base::BindRepeating(&arc::DidCopyLinkToHighlight);
  arcmod::GetPermissionPromptHook() = base::BindRepeating(
      [](content::WebContents* contents, void* delegate) {
        return arc::CreatePermissionPrompt(contents,
            static_cast<permissions::PermissionPrompt::Delegate*>(delegate));
      });
  arcmod::GetNotificationBridgeHook() = base::BindRepeating(&arc::CreateNotificationPlatformBridge);
  arcmod::GetShowHungRendererHook() = base::BindRepeating(&arc::ShowHungRendererDialog);
  arcmod::GetHideHungRendererHook() = base::BindRepeating(&arc::HideHungRendererDialog);
  arcmod::GetLoginHandlerHook() = base::BindRepeating(&arc::CreateLoginHandler);
  arcmod::GetExternalProtocolDialogHook() = base::BindRepeating(&AskToOpenApp);
}
