// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_FAIRPLAY_KEY_SYSTEM_INFO_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_FAIRPLAY_KEY_SYSTEM_INFO_H_

#include <string>

#include "media/base/key_system_info.h"

namespace compass::webkit {

// com.apple.fps, offered to pages whose protected video plays in the WebKit
// player: MSE with cenc init data, the codecs
// Chromium's MP4 parser takes (it parses every append, which WebKit then
// plays), temporary sessions only.
class FairPlayKeySystemInfo : public media::KeySystemInfo {
 public:
  FairPlayKeySystemInfo();
  ~FairPlayKeySystemInfo() override;

  // media::KeySystemInfo:
  std::string GetBaseKeySystemName() const override;
  bool IsSupportedKeySystem(const std::string& key_system) const override;
  bool ShouldUseBaseKeySystemName() const override;
  bool IsSupportedInitDataType(
      media::EmeInitDataType init_data_type) const override;
  media::EmeConfig::Rule GetEncryptionSchemeConfigRule(
      media::EncryptionScheme encryption_scheme) const override;
  media::SupportedCodecs GetSupportedCodecs() const override;
  media::EmeConfig::Rule GetRobustnessConfigRule(
      const std::string& key_system,
      media::EmeMediaType media_type,
      const std::string& requested_robustness,
      const bool* hw_secure_requirement) const override;
  media::EmeConfig::Rule GetPersistentLicenseSessionSupport() const override;
  media::EmeFeatureSupport GetPersistentStateSupport() const override;
  media::EmeFeatureSupport GetDistinctiveIdentifierSupport() const override;
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_FAIRPLAY_KEY_SYSTEM_INFO_H_
