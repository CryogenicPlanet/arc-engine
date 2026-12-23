// Copyright 2026 ArcMod.
// Use of this source code is governed by the BSD-style license in
// arc/third_party/compass/LICENSE.

#include "arc/third_party/compass/media/webkit/browser/webkit_playlist.h"

#include <algorithm>
#include <utility>
#include <vector>

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "base/base64.h"
#include "base/containers/fixed_flat_map.h"
#include "base/logging.h"
#include "base/strings/strcat.h"
#include "base/strings/string_split.h"
#include "base/strings/string_util.h"
#include "net/base/data_url.h"
#include "url/gurl.h"

namespace compass::webkit {

namespace {

// What a tag's URI attribute may be.
enum class Uri { kNone, kMedia, kKey, kVariant };

struct Tag {
  // Whether its value is a list of attributes; otherwise it's kept as it is.
  bool attributes;
  Uri uri;
};

constexpr auto kTags = base::MakeFixedFlatMap<std::string_view, Tag>({
    {"#EXT-X-BITRATE", {false, Uri::kNone}},
    {"#EXT-X-BYTERANGE", {false, Uri::kNone}},
    {"#EXT-X-DISCONTINUITY", {false, Uri::kNone}},
    {"#EXT-X-DISCONTINUITY-SEQUENCE", {false, Uri::kNone}},
    {"#EXT-X-ENDLIST", {false, Uri::kNone}},
    {"#EXT-X-GAP", {false, Uri::kNone}},
    {"#EXT-X-I-FRAMES-ONLY", {false, Uri::kNone}},
    {"#EXT-X-INDEPENDENT-SEGMENTS", {false, Uri::kNone}},
    {"#EXT-X-KEY", {true, Uri::kKey}},
    {"#EXT-X-MAP", {true, Uri::kMedia}},
    {"#EXT-X-MEDIA", {true, Uri::kVariant}},
    {"#EXT-X-MEDIA-SEQUENCE", {false, Uri::kNone}},
    {"#EXT-X-PLAYLIST-TYPE", {false, Uri::kNone}},
    {"#EXT-X-PROGRAM-DATE-TIME", {false, Uri::kNone}},
    {"#EXT-X-SESSION-KEY", {true, Uri::kKey}},
    {"#EXT-X-START", {true, Uri::kNone}},
    {"#EXT-X-STREAM-INF", {true, Uri::kNone}},
    {"#EXT-X-TARGETDURATION", {false, Uri::kNone}},
    {"#EXT-X-VERSION", {false, Uri::kNone}},
    {"#EXTINF", {false, Uri::kNone}},
    {"#EXTM3U", {false, Uri::kNone}},
});

// Tags that the rest of a playlist can't do without: variables in its addresses,
// and segments that it leaves out.
constexpr std::string_view kNeededTags[] = {"#EXT-X-DEFINE", "#EXT-X-SKIP"};

std::optional<std::string> CheckMedia(std::string_view text, const GURL& page) {
  const GURL url(text);
  if (!IsPlaylistMedia(page, url)) {
    // The host alone: the rest of an address can be a person's.
    LOG(ERROR) << "WebKit playlist: media from a host that isn't allowed: "
               << (url.is_valid() ? url.host() : std::string());
    return std::nullopt;
  }
  return url.spec();
}

std::optional<std::string> Check(std::string_view playlist,
                                 const GURL& page,
                                 bool nested);

std::optional<std::string> CheckVariant(std::string_view text,
                                        const GURL& page,
                                        bool nested) {
  std::string mime_type, charset, data;
  if (nested || !base::StartsWith(text, "data:") ||
      !net::DataURL::Parse(GURL(text), &mime_type, &charset, &data)) {
    return std::nullopt;
  }
  std::optional<std::string> checked = Check(data, page, /*nested=*/true);
  if (!checked) {
    return std::nullopt;
  }
  return base::StrCat({"data:application/vnd.apple.mpegurl;base64,",
                       base::Base64Encode(*checked)});
}

std::optional<std::string> CheckUri(Uri kind,
                                    std::string_view text,
                                    const GURL& page,
                                    bool nested) {
  switch (kind) {
    case Uri::kNone:
      return std::nullopt;
    case Uri::kMedia:
      return CheckMedia(text, page);
    case Uri::kKey:
      return base::StartsWith(text, "skd://")
                 ? std::make_optional(std::string(text))
                 : std::nullopt;
    case Uri::kVariant:
      return CheckVariant(text, page, nested);
  }
}

// NAME=value and NAME="value", separated by commas.
std::optional<std::string> CheckAttributes(std::string_view text,
                                           Uri kind,
                                           const GURL& page,
                                           bool nested) {
  std::vector<std::string> out;
  while (true) {
    const size_t equals = text.find('=');
    if (equals == std::string_view::npos) {
      return std::nullopt;
    }
    const std::string_view name =
        base::TrimWhitespaceASCII(text.substr(0, equals), base::TRIM_ALL);
    if (name.empty() || !std::ranges::all_of(name, [](char c) {
          return base::IsAsciiUpper(c) || base::IsAsciiDigit(c) || c == '-';
        })) {
      return std::nullopt;
    }
    text.remove_prefix(equals + 1);
    const bool quoted = text.starts_with('"');
    if (quoted) {
      text.remove_prefix(1);
    }
    const size_t end = std::min(text.find(quoted ? '"' : ','), text.size());
    if (quoted && end == text.size()) {
      return std::nullopt;
    }
    std::string value(text.substr(0, end));
    text.remove_prefix(end + (quoted ? 1 : 0));
    if (!quoted && value.find('"') != std::string::npos) {
      return std::nullopt;
    }
    if (name == "URI") {
      std::optional<std::string> uri =
          quoted ? CheckUri(kind, value, page, nested) : std::nullopt;
      if (!uri) {
        return std::nullopt;
      }
      value = std::move(*uri);
    } else if (name.ends_with("URI")) {
      return std::nullopt;
    }
    const std::string_view quote = quoted ? "\"" : "";
    out.push_back(base::StrCat({name, "=", quote, value, quote}));
    text = base::TrimWhitespaceASCII(text, base::TRIM_LEADING);
    if (text.empty()) {
      return base::JoinString(out, ",");
    }
    if (!text.starts_with(',')) {
      return std::nullopt;
    }
    text.remove_prefix(1);
  }
}

std::optional<std::string> Check(std::string_view playlist,
                                 const GURL& page,
                                 bool nested) {
  if (playlist.size() > kMaxPlaylistBytes || !base::IsStringUTF8(playlist) ||
      std::ranges::any_of(playlist, [](char c) {
        return base::IsAsciiControl(c) && c != '\n' && c != '\r' && c != '\t';
      })) {
    return std::nullopt;
  }
  std::vector<std::string> out;
  bool variant_next = false;
  for (std::string_view line :
       base::SplitStringPiece(playlist, "\r\n", base::TRIM_WHITESPACE,
                              base::SPLIT_WANT_NONEMPTY)) {
    if (out.empty() && line != "#EXTM3U") {
      return std::nullopt;
    }
    if (!line.starts_with('#')) {
      std::optional<std::string> uri =
          CheckUri(variant_next ? Uri::kVariant : Uri::kMedia, line, page,
                   nested);
      if (!uri) {
        LOG(ERROR) << "WebKit playlist: an address that isn't allowed";
        return std::nullopt;
      }
      variant_next = false;
      out.push_back(std::move(*uri));
      continue;
    }
    if (!line.starts_with("#EXT")) {
      continue;  // A comment.
    }
    const size_t colon = line.find(':');
    const std::string_view name = line.substr(0, colon);
    const auto tag = kTags.find(name);
    if (tag == kTags.end()) {
      const bool needed = std::ranges::contains(kNeededTags, name);
      // The letters of its name alone, in case a page writes more there.
      const std::string_view letters = name.substr(1);
      const auto end = std::ranges::find_if_not(letters, [](char c) {
        return base::IsAsciiUpper(c) || base::IsAsciiDigit(c) || c == '-';
      });
      LOG(ERROR) << "WebKit playlist: a tag that isn't known, "
                 << (needed ? "refused: " : "left out: ")
                 << letters.substr(0, std::min<size_t>(
                                          end - letters.begin(), 40));
      if (needed) {
        return std::nullopt;
      }
      // What's left means the same without it: a duration or a byte range is
      // for the next address, whatever tags are between them, and every address
      // is checked by itself. The tag's own addresses go with it.
      continue;
    }
    if (!tag->second.attributes) {
      out.emplace_back(line);
      continue;
    }
    std::optional<std::string> attributes =
        colon == std::string_view::npos
            ? std::nullopt
            : CheckAttributes(line.substr(colon + 1), tag->second.uri, page,
                              nested);
    if (!attributes) {
      LOG(ERROR) << "WebKit playlist: attributes that aren't allowed";
      return std::nullopt;
    }
    variant_next = variant_next || name == "#EXT-X-STREAM-INF";
    out.push_back(base::StrCat({name, ":", *attributes}));
  }
  if (out.empty()) {
    return std::nullopt;
  }
  return base::JoinString(out, "\n") + "\n";
}

}  // namespace

std::optional<std::string> CheckPlaylist(std::string_view playlist,
                                         const GURL& page) {
  return Check(playlist, page, /*nested=*/false);
}

}  // namespace compass::webkit
