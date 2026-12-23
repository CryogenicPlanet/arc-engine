// Copyright 2026 ArcMod.
// Use of this source code is governed by the BSD-style license in
// arc/third_party/compass/LICENSE.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYLIST_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYLIST_H_

#include <stddef.h>

#include <optional>
#include <string>
#include <string_view>

class GURL;

namespace compass::webkit {

// The longest audiobooks need about half of it.
inline constexpr size_t kMaxPlaylistBytes = 4 * 1024 * 1024;

// An HLS playlist from a page, for the hidden WKWebView, which isn't bound by
// what the page may load. Written again from its parts, or null if it's too
// long or has anything but:
//  - tags that FairPlay playlists for video on demand are made of;
//  - media that `page`'s site may have there (IsPlaylistMedia());
//  - FairPlay's own keys (skd:);
//  - in a playlist of variants, the variants as data: URLs, checked the same.
std::optional<std::string> CheckPlaylist(std::string_view playlist,
                                         const GURL& page);

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYLIST_H_
