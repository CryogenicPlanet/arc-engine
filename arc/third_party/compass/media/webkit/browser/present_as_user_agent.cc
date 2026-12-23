// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/browser/present_as_user_agent.h"

#include <stdint.h>

#include <memory>
#include <set>
#include <utility>

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "base/functional/bind.h"
#include "base/memory/weak_ptr.h"
#include "base/task/sequenced_task_runner.h"
#include "content/public/browser/document_user_data.h"
#include "content/public/browser/navigation_controller.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/navigation_throttle.h"
#include "content/public/browser/navigation_throttle_registry.h"
#include "content/public/browser/page_navigator.h"
#include "content/public/browser/reload_type.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/web_contents_user_data.h"
#include "net/base/net_errors.h"
#include "third_party/blink/public/common/user_agent/user_agent_metadata.h"
#include "ui/base/page_transition_types.h"

namespace compass::webkit {
namespace {

// On the main frame's document of a page that loaded as Safari. The page stays
// that, whatever is said about its service later.
class SafariPage : public content::DocumentUserData<SafariPage> {
 public:
  ~SafariPage() override = default;

 private:
  explicit SafariPage(content::RenderFrameHost* rfh)
      : content::DocumentUserData<SafariPage>(rfh) {}
  friend class content::DocumentUserData<SafariPage>;
  DOCUMENT_USER_DATA_KEY_DECL();
};

DOCUMENT_USER_DATA_KEY_IMPL(SafariPage);

class PresentAsTabHelper
    : public content::WebContentsObserver,
      public content::WebContentsUserData<PresentAsTabHelper> {
 public:
  PresentAsTabHelper(const PresentAsTabHelper&) = delete;
  PresentAsTabHelper& operator=(const PresentAsTabHelper&) = delete;
  ~PresentAsTabHelper() override = default;

  // Whether the navigation started as Safari's.
  bool IsSafari(int64_t navigation_id) const {
    return safari_navigations_.contains(navigation_id);
  }

  // content::WebContentsObserver:
  void DidStartNavigation(content::NavigationHandle* handle) override {
    content::WebContents* contents = web_contents();
    if (!handle->IsInPrimaryMainFrame()) {
      // Another site in a listed site's frame would be asked for as Safari,
      // like the page around it, while its scripts see Chrome. Make it Chrome
      // in both. Chromium keeps the last answer for the tab's next frames, so
      // the listed site's own frames need theirs too.
      content::RenderFrameHost* parent = handle->GetParentFrame();
      if (parent && !handle->IsSameDocument() &&
          handle->GetURL().SchemeIsHTTPOrHTTPS() &&
          contents->GetUserAgentOverride().ua_string_override ==
              kSafariUserAgent) {
        handle->SetIsOverridingUserAgent(
            IsSafariPage(parent->GetMainFrame()) &&
            IsListedSite(handle->GetURL()));
      }
      return;
    }
    // A page back from the back/forward cache keeps the identity it has.
    if (handle->IsSameDocument() || handle->IsServedFromBackForwardCache()) {
      return;
    }
    if (IsSafariSite(handle->GetURL())) {
      // No client hints: Safari sends none.
      contents->SetUserAgentOverride(
          blink::UserAgentOverride::UserAgentOnly(kSafariUserAgent),
          /*override_in_new_tabs=*/false);
      handle->SetIsOverridingUserAgent(true);
      safari_navigations_.insert(handle->GetNavigationId());
      return;
    }
    // Leave other overrides (DevTools) alone.
    if (contents->GetUserAgentOverride().ua_string_override ==
        kSafariUserAgent) {
      handle->SetIsOverridingUserAgent(false);
    }
  }

  void DidFinishNavigation(content::NavigationHandle* handle) override {
    const bool safari = safari_navigations_.erase(handle->GetNavigationId());
    if (handle->IsInPrimaryMainFrame() && handle->HasCommitted()) {
      if (safari) {
        SafariPage::CreateForCurrentDocument(handle->GetRenderFrameHost());
      }
      restarts_ = 0;
    }
  }

  // Each restart starts Chromium's own count of redirects over, so two sites
  // that redirect to each other would load forever.
  bool MayRestart() { return ++restarts_ <= kMaxRestarts; }

  void Restart(content::OpenURLParams params) {
    // Not OpenURL(): a tab without a delegate yet would drop it.
    web_contents()->GetController().LoadURLWithParams(
        content::NavigationController::LoadURLParams(params));
  }

  base::WeakPtr<PresentAsTabHelper> GetWeakPtr() {
    return weak_factory_.GetWeakPtr();
  }

 private:
  explicit PresentAsTabHelper(content::WebContents* contents)
      : content::WebContentsObserver(contents),
        content::WebContentsUserData<PresentAsTabHelper>(*contents) {}
  friend class content::WebContentsUserData<PresentAsTabHelper>;
  WEB_CONTENTS_USER_DATA_KEY_DECL();

  static constexpr int kMaxRestarts = 10;

  std::set<int64_t> safari_navigations_;
  int restarts_ = 0;
  base::WeakPtrFactory<PresentAsTabHelper> weak_factory_{this};
};

WEB_CONTENTS_USER_DATA_KEY_IMPL(PresentAsTabHelper);

class PresentAsThrottle : public content::NavigationThrottle {
 public:
  explicit PresentAsThrottle(content::NavigationThrottleRegistry& registry)
      : content::NavigationThrottle(registry) {}

  // content::NavigationThrottle:
  const char* GetNameForLogging() override { return "ArcPresentAsSafari"; }

  // Also catches a page that started loading before its tab had the helper.
  ThrottleCheckResult WillStartRequest() override { return CheckIdentity(); }
  ThrottleCheckResult WillRedirectRequest() override { return CheckIdentity(); }

 private:
  ThrottleCheckResult CheckIdentity() {
    auto* handle = navigation_handle();
    const bool safari_site = IsSafariSite(handle->GetURL());
    if (handle->IsInPrerenderedMainFrame()) {
      // It would load with the identity of the page before it.
      return safari_site ? CANCEL_AND_IGNORE : PROCEED;
    }
    if (!handle->IsInPrimaryMainFrame()) {
      return PROCEED;
    }
    PresentAsTabHelper::CreateForWebContents(handle->GetWebContents());
    auto* helper = PresentAsTabHelper::FromWebContents(handle->GetWebContents());
    if (helper->IsSafari(handle->GetNavigationId()) == safari_site ||
        // Its body can't be sent again.
        handle->IsPost()) {
      return PROCEED;
    }
    if (!helper->MayRestart()) {
      return {CANCEL, net::ERR_TOO_MANY_REDIRECTS};
    }
    content::OpenURLParams params =
        content::OpenURLParams::FromNavigationHandle(handle);
    // location.replace() and redirects by script leave no entry behind. A page's
    // own reload has the same flag, but Chromium stops at one that replaces.
    params.should_replace_current_entry =
        handle->GetReloadType() == content::ReloadType::NONE &&
        (handle->GetPageTransition() & ui::PAGE_TRANSITION_CLIENT_REDIRECT) !=
            0;
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&PresentAsTabHelper::Restart,
                                  helper->GetWeakPtr(), std::move(params)));
    return CANCEL_AND_IGNORE;
  }
};

}  // namespace

bool IsSafariPage(content::RenderFrameHost* main_frame) {
  return SafariPage::GetForCurrentDocument(main_frame) &&
         IsListedSite(main_frame->GetLastCommittedURL());
}

void AttachPresentAsUserAgent(content::WebContents* web_contents) {
  if (IsFairPlayEnabled()) {
    PresentAsTabHelper::CreateForWebContents(web_contents);
  }
}

void MaybeAddPresentAsThrottle(content::NavigationThrottleRegistry& registry) {
  if (IsFairPlayEnabled() &&
      registry.GetNavigationHandle().IsInMainFrame()) {
    registry.AddThrottle(std::make_unique<PresentAsThrottle>(registry));
  }
}

}  // namespace compass::webkit
