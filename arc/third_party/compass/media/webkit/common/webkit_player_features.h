// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_COMMON_WEBKIT_PLAYER_FEATURES_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_COMMON_WEBKIT_PLAYER_FEATURES_H_

#include <string_view>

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

// The sites that present as Safari and play FairPlay in the WebKit player:
// `url`'s host is one of a fixed list or under one. No page, setting or
// failure adds to it. Tests add one host of their own with the feature's
// "test_site" parameter.
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool IsSafariSite(const GURL& url);

// Whether `host` is the feature's "test_site".
COMPONENT_EXPORT(COMPASS_WEBKIT_PLAYER_COMMON)
bool IsFairPlayTestHost(std::string_view host);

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
