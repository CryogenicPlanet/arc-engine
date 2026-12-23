// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/fairplay_key_system_info.h"

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "media/base/eme_constants.h"

namespace compass::webkit {

FairPlayKeySystemInfo::FairPlayKeySystemInfo() = default;
FairPlayKeySystemInfo::~FairPlayKeySystemInfo() = default;

std::string FairPlayKeySystemInfo::GetBaseKeySystemName() const {
  return kFairPlayKeySystem;
}

bool FairPlayKeySystemInfo::IsSupportedKeySystem(
    const std::string& key_system) const {
  // As in Safari (CDMFactoryFairPlayStreaming::supportsKeySystem): players
  // ask for "com.apple.fps.1_0" ... "com.apple.fps.3_0" too (Apple TV+'s
  // asks for 3_0).
  return key_system == kFairPlayKeySystem ||
         key_system.starts_with(std::string(kFairPlayKeySystem) + ".");
}

bool FairPlayKeySystemInfo::ShouldUseBaseKeySystemName() const {
  // The CDM is made for "com.apple.fps" whatever the page asked for.
  return true;
}

bool FairPlayKeySystemInfo::IsSupportedInitDataType(
    media::EmeInitDataType init_data_type) const {
  // cenc: what Chromium's MP4 parser finds (pssh boxes); sinf: what players
  // ask Safari for (Shaka's FairPlay), passed on to WebKit as it is; skd: the
  // key requests of HLS playlists (WebKitUrlDemuxer).
  return init_data_type == media::EmeInitDataType::CENC ||
         init_data_type == media::EmeInitDataType::SINF ||
         init_data_type == media::EmeInitDataType::SKD;
}

media::EmeConfig::Rule FairPlayKeySystemInfo::GetEncryptionSchemeConfigRule(
    media::EncryptionScheme encryption_scheme) const {
  // FairPlay is 'cbcs', but pages that name no scheme are checked against
  // 'cenc' (Chromium's default), and WebKit, not the page's configuration,
  // decides what the stream is.
  return encryption_scheme == media::EncryptionScheme::kUnencrypted
             ? media::EmeConfig::UnsupportedRule()
             : media::EmeConfig::SupportedRule();
}

media::SupportedCodecs FairPlayKeySystemInfo::GetSupportedCodecs() const {
  // HEVC and Dolby aren't offered in ArcMod yet.
  return media::EME_CODEC_AVC1 | media::EME_CODEC_AAC;
}

media::EmeConfig::Rule FairPlayKeySystemInfo::GetRobustnessConfigRule(
    const std::string& key_system,
    media::EmeMediaType media_type,
    const std::string& requested_robustness,
    const bool* hw_secure_requirement) const {
  return requested_robustness.empty() ? media::EmeConfig::SupportedRule()
                                      : media::EmeConfig::UnsupportedRule();
}

media::EmeConfig::Rule
FairPlayKeySystemInfo::GetPersistentLicenseSessionSupport() const {
  return media::EmeConfig::UnsupportedRule();
}

media::EmeFeatureSupport FairPlayKeySystemInfo::GetPersistentStateSupport()
    const {
  return media::EmeFeatureSupport::NOT_SUPPORTED;
}

media::EmeFeatureSupport
FairPlayKeySystemInfo::GetDistinctiveIdentifierSupport() const {
  return media::EmeFeatureSupport::NOT_SUPPORTED;
}

}  // namespace compass::webkit
