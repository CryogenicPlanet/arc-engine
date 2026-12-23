// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"

#include <algorithm>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "base/containers/span.h"
#include "base/mac/mac_util.h"
#include "base/metrics/field_trial_params.h"
#include "base/no_destructor.h"
#include "url/gurl.h"
#include "url/url_constants.h"

namespace compass::webkit {

BASE_FEATURE(kArcFairPlay, base::FEATURE_DISABLED_BY_DEFAULT);

namespace {

// Spotify's server names the address of each track, so its player's code has no
// full list of hosts. These are the domains it uses for media.
constexpr std::string_view kSpotifyMedia[] = {
    "scdn.co",   "spotifycdn.com", "spotifycdn.net",
    "pscdn.co", "spotify.com",
};
// Its hosts at a CDN that others use too: these ends of a name are Spotify's.
constexpr std::string_view kSpotifyMediaEnds[] = {
    "-spotify-com.akamaized.net",
};

struct SafariSite {
  std::string_view domain;
  // Where the media of the playlists that it writes may be; none for a site that
  // doesn't write any.
  base::span<const std::string_view> media;
  base::span<const std::string_view> media_ends;
};
constexpr SafariSite kSafariSites[] = {
    {"netflix.com", {}, {}},
    {"spotify.com", kSpotifyMedia, kSpotifyMediaEnds},
};

// Where the test site's protected streams are.
constexpr std::string_view kTestMedia = "axprod.net";

BASE_FEATURE_PARAM(std::string, kTestSite, &kArcFairPlay, "test_site", "");

bool IsTestHost(std::string_view host) {
  const std::string test_site = kTestSite.Get();
  return !test_site.empty() && host == test_site;
}

// `host` is `domain` or under it.
bool IsUnder(std::string_view host, std::string_view domain) {
  return host == domain ||
         (host.ends_with(domain) && host.size() > domain.size() &&
          host[host.size() - domain.size() - 1] == '.');
}

// The browser process's: the services that play another way.
std::vector<std::string>& ServicesOff() {
  static base::NoDestructor<std::vector<std::string>> off;
  return *off;
}

const SafariSite* FindSite(std::string_view host) {
  for (const SafariSite& site : kSafariSites) {
    if (IsUnder(host, site.domain)) {
      return &site;
    }
  }
  return nullptr;
}

}  // namespace

bool IsFairPlayEnabled() {
  // macOS 14 or later: FairPlay's device identity is kept in a WebKit data
  // store per profile (WKWebsiteDataStore dataStoreForIdentifier:, macOS
  // 14). Without it each launch would be a new device to a service's limit.
  return base::mac::MacOSMajorVersion() >= 14 &&
         base::FeatureList::IsEnabled(kArcFairPlay);
}

bool IsListedSite(const GURL& url) {
  // http too: http://netflix.com redirects to https, and that first request
  // already says which browser this is.
  return url.SchemeIsHTTPOrHTTPS() &&
         (IsTestHost(url.host()) || FindSite(url.host()));
}

bool IsSafariSite(const GURL& url) {
  if (!IsListedSite(url)) {
    return false;
  }
  const SafariSite* site = FindSite(url.host());
  return !std::ranges::contains(ServicesOff(),
                                site ? site->domain : url.host());
}

std::vector<std::string> SafariServices() {
  std::vector<std::string> services;
  if (!IsFairPlayEnabled()) {
    return services;
  }
  for (const SafariSite& site : kSafariSites) {
    services.emplace_back(site.domain);
  }
  if (const std::string test_site = kTestSite.Get(); !test_site.empty()) {
    services.push_back(test_site);
  }
  return services;
}

void SetSafariServicesOff(std::vector<std::string> services) {
  ServicesOff() = std::move(services);
}

bool MayPlayPlaylists(const GURL& page) {
  if (page.SchemeIsHTTPOrHTTPS() && IsTestHost(page.host())) {
    return true;
  }
  const SafariSite* site =
      page.SchemeIs(url::kHttpsScheme) ? FindSite(page.host()) : nullptr;
  return site && !site->media.empty();
}

bool IsPlaylistMedia(const GURL& page, const GURL& media) {
  if (!media.is_valid() || media.has_username() || media.has_password() ||
      !MayPlayPlaylists(page)) {
    return false;
  }
  if (IsTestHost(page.host())) {
    return (media.SchemeIsHTTPOrHTTPS() && IsTestHost(media.host())) ||
           (media.SchemeIs(url::kHttpsScheme) &&
            IsUnder(media.host(), kTestMedia));
  }
  if (!media.SchemeIs(url::kHttpsScheme) || media.EffectiveIntPort() != 443) {
    return false;
  }
  const SafariSite* site = FindSite(page.host());
  for (std::string_view domain : site->media) {
    if (IsUnder(media.host(), domain)) {
      return true;
    }
  }
  for (std::string_view end : site->media_ends) {
    if (media.host().ends_with(end)) {
      return true;
    }
  }
  return false;
}

}  // namespace compass::webkit
