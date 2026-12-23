// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_CDM_FACTORY_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_CDM_FACTORY_H_

#include <memory>

#include "base/functional/callback.h"
#include "media/base/cdm_factory.h"
#include "mojo/public/cpp/bindings/generic_pending_receiver.h"

namespace compass::webkit {

// The frame's CDM factory, with com.apple.fps added: a media::MojoCdm for a
// WebKitCdm in the browser. Other key systems go to the factory it wraps.
class WebKitCdmFactory : public media::CdmFactory {
 public:
  using BindInterfaceCallback =
      base::RepeatingCallback<void(mojo::GenericPendingReceiver)>;

  WebKitCdmFactory(std::unique_ptr<media::CdmFactory> other,
                   BindInterfaceCallback bind_interface);
  WebKitCdmFactory(const WebKitCdmFactory&) = delete;
  WebKitCdmFactory& operator=(const WebKitCdmFactory&) = delete;
  ~WebKitCdmFactory() override;

  // media::CdmFactory:
  void Create(const media::CdmConfig& cdm_config,
              const media::SessionMessageCB& session_message_cb,
              const media::SessionClosedCB& session_closed_cb,
              const media::SessionKeysChangeCB& session_keys_change_cb,
              const media::SessionExpirationUpdateCB&
                  session_expiration_update_cb,
              media::CdmCreatedCB cdm_created_cb) override;

 private:
  const std::unique_ptr<media::CdmFactory> other_;
  const BindInterfaceCallback bind_interface_;
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_CDM_FACTORY_H_
