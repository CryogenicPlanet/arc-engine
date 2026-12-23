// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_COMMON_WEBKIT_PLAYER_FEATURES_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_COMMON_WEBKIT_PLAYER_FEATURES_H_

#include <string>
#include <string_view>
#include <vector>

#include "base/component_export.h"
#include "base/feature_list.h"

class GURL;

namespace compass::webkit {

// FairPlay (com.apple.fps) through the WebKit player, on the sites in
// IsSafariSite(), which see Safari's identity. Off by default: with it off,
// nothing here runs. ArcMod's app turns it on with
// --enable-features=ArcFairPlay.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
BASE_DECLARE_FEATURE(kArcFairPlay);

// Whether FairPlay through the WebKit player is on (macOS 14 or later).
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON) bool IsFairPlayEnabled();

// The sites that can present as Safari and play FairPlay in the WebKit player:
// `url`'s host is one of a fixed list or under one. No page, setting or
// failure adds to it. Tests add one host of their own with the feature's
// "test_site" parameter.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool IsListedSite(const GURL& url);

// Those that a page loading now would present as Safari to: the list without
// the ones in SetSafariServicesOff(). A page that has loaded keeps what it is
// (IsSafariPage()).
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool IsSafariSite(const GURL& url);

// The services in the list, by domain; none with the feature off.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
std::vector<std::string> SafariServices();

// Browser process, UI thread: IsSafariSite() is false for these ones, until the
// next call. It can only take listed services away, never add a site.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
void SetSafariServicesOff(std::vector<std::string> services);

// Whether pages at `page` may play an HLS playlist they wrote in the WebKit
// player: on an https page of a site in the list that has media hosts there, or
// the test site.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool MayPlayPlaylists(const GURL& page);

// Whether such a playlist may have `media` in it: https, on one of the hosts
// where that site keeps its media. The test site may use itself and the host of
// the public test streams.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool IsPlaylistMedia(const GURL& page, const GURL& media);

inline constexpr char kFairPlayKeySystem[] = "com.apple.fps";

// Safari 26's user agent, as WebKit's on macOS 26: IsSafariSite()'s pages
// get it (present_as_user_agent.cc), and the renderer knows them by it. The
// same on every Mac and launch: sites sign people out when a session's
// browser changes.
inline constexpr char kSafariUserAgent[] =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
    "(KHTML, like Gecko) Version/26.1 Safari/605.1.15";

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_COMMON_WEBKIT_PLAYER_FEATURES_H_
