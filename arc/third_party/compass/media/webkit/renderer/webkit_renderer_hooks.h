// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_HOOKS_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_HOOKS_H_

#include <memory>

#include "base/functional/callback.h"
#include "base/functional/function_ref.h"
#include "media/base/key_system_info.h"
#include "mojo/public/cpp/bindings/generic_pending_receiver.h"

class GURL;

namespace base {
class UnguessableToken;
}

namespace media {
class CdmFactory;
class RendererFactorySelector;
}  // namespace media

// The WebKit player's hooks in the renderer.
// `bind_interface` binds a receiver through the frame's browser interface
// broker.
namespace compass::webkit {

using BindInterfaceCallback =
    base::RepeatingCallback<void(mojo::GenericPendingReceiver)>;

// Called by content/renderer/media/media_factory.cc for each media player:
// adds the WebKit renderer factory, which the pipeline picks for players
// whose CDM is FairPlay's, and makes this process's MediaSources keep a relay
// once it shows a page that presents as Safari (`safari_page`,
// IsSafariPage() for the player's frame). There, HLS playlists that the page
// writes itself play in WebKit too.
void AddRendererFactory(media::RendererFactorySelector* selector,
                        const GURL& url,
                        bool safari_page,
                        BindInterfaceCallback bind_interface);

// Called by media_factory.cc for the frame's CDM factory: adds FairPlay's.
std::unique_ptr<media::CdmFactory> WrapCdmFactory(
    std::unique_ptr<media::CdmFactory> factory,
    BindInterfaceCallback bind_interface);

// Called by ChromeContentRendererClient::GetSupportedKeySystems(): on
// WebKit player sites, com.apple.fps is added and Widevine taken out, as in
// Safari. `bind_interface` is used before this returns.
media::GetSupportedKeySystemsCB WrapKeySystemsCallback(
    media::GetSupportedKeySystemsCB callback,
    base::FunctionRef<void(mojo::GenericPendingReceiver)> bind_interface);

// The CDMs WebKitCdmFactory made, by id.
void RegisterFairPlayCdm(const base::UnguessableToken& cdm_id);
bool IsFairPlayCdm(const base::UnguessableToken& cdm_id);

// From then on, every MediaSource made in this process keeps a
// WebKitMseRelay (the process shows a WebKit player site).
void InstallRelays();

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_HOOKS_H_
