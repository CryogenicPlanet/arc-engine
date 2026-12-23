// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"

#include <string>
#include <string_view>

#include "base/mac/mac_util.h"
#include "base/metrics/field_trial_params.h"
#include "url/gurl.h"
#include "url/url_constants.h"

namespace compass::webkit {

BASE_FEATURE(kArcFairPlay, base::FEATURE_DISABLED_BY_DEFAULT);

namespace {

constexpr std::string_view kSafariSites[] = {
    "netflix.com",
    "spotify.com",
};

BASE_FEATURE_PARAM(std::string, kTestSite, &kArcFairPlay, "test_site", "");

}  // namespace

bool IsFairPlayTestHost(std::string_view host) {
  const std::string test_site = kTestSite.Get();
  return !test_site.empty() && host == test_site;
}

bool IsFairPlayEnabled() {
  // macOS 14 or later: FairPlay's device identity is kept in a WebKit data
  // store per profile (WKWebsiteDataStore dataStoreForIdentifier:, macOS
  // 14). Without it each launch would be a new device to a service's limit.
  return base::mac::MacOSMajorVersion() >= 14 &&
         base::FeatureList::IsEnabled(kArcFairPlay);
}

bool IsSafariSite(const GURL& url) {
  if (!url.SchemeIsHTTPOrHTTPS()) {
    return false;
  }
  std::string_view host = url.host();
  if (IsFairPlayTestHost(host)) {
    return true;
  }
  // http too: http://netflix.com redirects to https, and that first request
  // already says which browser this is.
  for (std::string_view site : kSafariSites) {
    if (host == site || (host.ends_with(site) && host.size() > site.size() &&
                         host[host.size() - site.size() - 1] == '.')) {
      return true;
    }
  }
  return false;
}

}  // namespace compass::webkit
