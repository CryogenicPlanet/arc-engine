// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/webkit_renderer_hooks.h"

#include <memory>
#include <optional>
#include <set>
#include <string>

#include "base/containers/flat_set.h"

#include "base/functional/bind.h"
#include "base/memory/ref_counted.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "base/synchronization/lock.h"
#include "base/unguessable_token.h"
#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "arc/third_party/compass/media/webkit/renderer/fairplay_key_system_info.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_cdm_factory.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_mse_relay.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_renderer.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_url_demuxer.h"
#include "media/base/cdm_context.h"
#include "media/base/renderer_factory_selector.h"
#include "media/filters/chunk_demuxer.h"
#include "media/filters/demuxer_manager.h"
#include "mojo/public/cpp/bindings/remote.h"
#include "net/base/data_url.h"
#include "url/gurl.h"
#include "url/url_constants.h"

namespace compass::webkit {

namespace {

std::unique_ptr<media::ChunkDemuxerObserver> CreateRelay() {
  return std::make_unique<WebKitMseRelay>();
}

// An HLS playlist that the page wrote itself and gave a media element: WebKit
// plays it, because Chromium's HLS demuxer can't decrypt FairPlay's. The
// browser checks the site and the playlist.
std::unique_ptr<media::Demuxer> CreateUrlDemuxer(
    BindInterfaceCallback bind_interface,
    const GURL& url,
    media::Demuxer::EncryptedMediaInitDataCB encrypted_media_init_data_cb) {
  std::string mime_type, charset, playlist;
  if (!net::DataURL::Parse(url, &mime_type, &charset, &playlist)) {
    return nullptr;
  }
  mojo::PendingRemote<mojom::WebKitPlayerFactory> factory;
  bind_interface.Run(factory.InitWithNewPipeAndPassReceiver());
  return std::make_unique<WebKitUrlDemuxer>(
      std::move(playlist), std::move(factory),
      std::move(encrypted_media_init_data_cb));
}

base::Lock& FairPlayCdmsLock() {
  static base::NoDestructor<base::Lock> lock;
  return *lock;
}

std::set<base::UnguessableToken>& FairPlayCdms() {
  static base::NoDestructor<std::set<base::UnguessableToken>> cdms;
  return *cdms;
}

}  // namespace

void InstallRelays() {
  // Every MediaSource from then on records its operations from the start,
  // so its player gets the init segments however late it's made.
  static const bool installed = [] {
    media::SetChunkDemuxerObserverFactory(base::BindRepeating(&CreateRelay));
    return true;
  }();
  (void)installed;
}

void AddRendererFactory(media::RendererFactorySelector* selector,
                        const GURL& url,
                        bool safari_page,
                        BindInterfaceCallback bind_interface) {
  if (!IsFairPlayEnabled()) {
    return;
  }
  VLOG(1) << __func__ << " " << url.scheme() << " safari_page=" << safari_page;
  // A MediaSource on a WebKit player site (a page that presents as Safari:
  // the browser decides, with the user's per-site switch) keeps a relay.
  if (url.SchemeIs(url::kBlobScheme) && safari_page) {
    InstallRelays();
  }
  // For the player about to be made, on this thread and right after this.
  if (safari_page) {
    media::DemuxerManager::SetNextEmbedderHlsDemuxerFactory(
        base::BindRepeating(&CreateUrlDemuxer, bind_interface));
  }
  // The pipeline picks it for FairPlay's CDMs (CdmRequiresEmbedderRenderer(),
  // media/base/pipeline_impl.cc) and for WebKitUrlDemuxer, and nothing else does.
  selector->AddConditionalFactory(
      media::RendererType::kContentEmbedderDefined,
      std::make_unique<WebKitRendererFactory>(std::move(bind_interface)),
      base::BindRepeating([] { return false; }));
}

void RegisterFairPlayCdm(const base::UnguessableToken& cdm_id) {
  base::AutoLock lock(FairPlayCdmsLock());
  FairPlayCdms().insert(cdm_id);
}

bool IsFairPlayCdm(const base::UnguessableToken& cdm_id) {
  base::AutoLock lock(FairPlayCdmsLock());
  return FairPlayCdms().contains(cdm_id);
}

// FairPlay decodes in WebKit, in hardware.
static bool IsFairPlayKeySystem(const std::string& key_system) {
  return key_system == kFairPlayKeySystem;
}

std::unique_ptr<media::CdmFactory> WrapCdmFactory(
    std::unique_ptr<media::CdmFactory> factory,
    BindInterfaceCallback bind_interface) {
  if (!IsFairPlayEnabled()) {
    return factory;
  }
  media::SetCdmRequiresEmbedderRendererCB(&IsFairPlayCdm);
  return std::make_unique<WebKitCdmFactory>(std::move(factory),
                                            std::move(bind_interface));
}

namespace {

// Chrome's key systems, changed once the browser said whether the frame is
// a WebKit player site.
class KeySystemsForWebKit : public base::RefCounted<KeySystemsForWebKit> {
 public:
  explicit KeySystemsForWebKit(media::GetSupportedKeySystemsCB callback)
      : callback_(std::move(callback)) {}

  // After construction: binding `this` needs a reference held.
  void Start(
      base::FunctionRef<void(mojo::GenericPendingReceiver)> bind_interface) {
    bind_interface(factory_.BindNewPipeAndPassReceiver());
    factory_->IsWebKitPlayerSite(
        base::BindOnce(&KeySystemsForWebKit::OnAnswer, this));
    // A frame without the interface still gets its key systems.
    factory_.set_disconnect_handler(
        base::BindOnce(&KeySystemsForWebKit::OnAnswer, this, false));
  }

  void OnUpdate(media::KeySystemInfos key_systems,
                base::flat_set<std::string> pending_key_systems) {
    if (!webkit_site_) {
      pending_ = Update{std::move(key_systems), std::move(pending_key_systems)};
      return;
    }
    Run(std::move(key_systems), std::move(pending_key_systems));
  }

 private:
  friend class base::RefCounted<KeySystemsForWebKit>;
  ~KeySystemsForWebKit() = default;

  void OnAnswer(bool webkit_site) {
    if (webkit_site_) {
      return;
    }
    webkit_site_ = webkit_site;
    factory_.reset();
    if (webkit_site) {
      InstallRelays();
    }
    if (pending_) {
      Update update = std::move(*pending_);
      pending_.reset();
      Run(std::move(update.key_systems), std::move(update.pending));
    }
  }

  void Run(media::KeySystemInfos key_systems,
           base::flat_set<std::string> pending_key_systems) {
    if (*webkit_site_) {
      std::erase_if(key_systems, [](const auto& info) {
        return info->GetBaseKeySystemName() == "com.widevine.alpha";
      });
      pending_key_systems.erase("com.widevine.alpha");
      key_systems.push_back(std::make_unique<FairPlayKeySystemInfo>());
    }
    callback_.Run(std::move(key_systems), std::move(pending_key_systems));
  }

  struct Update {
    media::KeySystemInfos key_systems;
    base::flat_set<std::string> pending;
  };

  media::GetSupportedKeySystemsCB callback_;
  mojo::Remote<mojom::WebKitPlayerFactory> factory_;
  std::optional<bool> webkit_site_;
  std::optional<Update> pending_;
};

}  // namespace

media::GetSupportedKeySystemsCB WrapKeySystemsCallback(
    media::GetSupportedKeySystemsCB callback,
    base::FunctionRef<void(mojo::GenericPendingReceiver)> bind_interface) {
  if (!IsFairPlayEnabled()) {
    return callback;
  }
  media::SetKeySystemDecodesInHardwareCB(&IsFairPlayKeySystem);
  auto state = base::MakeRefCounted<KeySystemsForWebKit>(std::move(callback));
  state->Start(bind_interface);
  return base::BindRepeating(&KeySystemsForWebKit::OnUpdate, state);
}

}  // namespace compass::webkit
