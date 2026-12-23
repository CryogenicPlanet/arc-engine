// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/browser/webkit_player_factory_impl.h"

#include <utility>

#include "base/functional/bind.h"
#include "base/containers/span.h"
#include "base/files/file_path.h"
#include "base/hash/sha1.h"
#include "base/location.h"
#include "base/task/sequenced_task_runner.h"
#include "base/logging.h"
#include "base/strings/string_number_conversions.h"
#include "content/public/browser/browser_context.h"
#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "arc/third_party/compass/media/webkit/browser/present_as_user_agent.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_cdm.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_impl.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_page.h"
#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "arc/third_party/compass/ui/external_layer/mojom/external_layer_registry.mojom.h"
#include "content/public/browser/gpu_service_registry.h"
#include "content/public/browser/document_user_data.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "mojo/public/cpp/bindings/remote.h"
#include "net/base/network_change_notifier.h"
#include "url/gurl.h"
#include "url/origin.h"

namespace compass::webkit {

namespace {

mojom::ExternalLayerRegistry& GetExternalLayerRegistry() {
  static base::NoDestructor<mojo::Remote<mojom::ExternalLayerRegistry>>
      registry;
  if (!registry->is_bound() || !registry->is_connected()) {
    // A new GPU process (after a crash) starts with an empty registry;
    // players made before it show nothing until they're made again.
    registry->reset();
    content::BindInterfaceInGpuProcess(registry->BindNewPipeAndPassReceiver());
    registry->reset_on_disconnect();
  }
  return *registry->get();
}

WebKitPlayerFactoryImpl::FailedCallback& GetFailedCallback() {
  static base::NoDestructor<WebKitPlayerFactoryImpl::FailedCallback> callback;
  return *callback;
}

// The WebKit data store a profile's player pages share, by a UUID made from
// the profile's path.
std::string DataStoreIdFor(const base::FilePath& profile_path) {
  std::string hash = base::SHA1HashString("compass-webkit-player:" +
                                          profile_path.AsUTF8Unsafe());
  std::string hex =
      base::HexEncode(base::as_byte_span(hash).first(16u));
  // A name-based (version 5) UUID's layout.
  hex[12] = '5';
  const int nibble = static_cast<uint8_t>(hash[8]) >> 4;
  hex[16] = "89AB"[nibble & 3];
  return hex.substr(0, 8) + "-" + hex.substr(8, 4) + "-" + hex.substr(12, 4) +
         "-" + hex.substr(16, 4) + "-" + hex.substr(20, 12);
}

// None for Incognito (WebKitPlayerPage::Create()).
std::optional<std::string> DataStoreIdFor(content::BrowserContext* context) {
  if (!context || context->IsOffTheRecord()) {
    return std::nullopt;
  }
  return DataStoreIdFor(context->GetPath());
}

// The address of the document's own site, also for one without an address of its
// own (about:blank). Empty if it's sandboxed.
GURL SiteOf(content::RenderFrameHost& render_frame_host) {
  return render_frame_host.GetLastCommittedOrigin().GetURL();
}

// In a task of its own: the embedder may put something else in the page's place.
void ReportFailedFor(content::RenderFrameHost& render_frame_host,
                     bool unsure = false) {
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
      FROM_HERE,
      base::BindOnce(
          [](content::WeakDocumentPtr document, bool unsure) {
            content::RenderFrameHost* rfh = document.AsRenderFrameHostIfValid();
            // A document on its way out has nothing left to show another way.
            if (rfh && rfh->IsActive() && GetFailedCallback()) {
              GetFailedCallback().Run(
                  content::WebContents::FromRenderFrameHost(rfh), unsure);
            }
          },
          render_frame_host.GetWeakDocumentPtr(), unsure));
}

// The document's FairPlay CDMs, by id. They belong to the document, not to
// the factory connection that made them: each connection is its own
// WebKitPlayerFactoryImpl, and the renderer closes the one it made a CDM
// with as soon as it has it. A CDM goes when its own pipe closes, or with
// the document.
class DocumentCdms : public content::DocumentUserData<DocumentCdms> {
 public:
  ~DocumentCdms() override = default;

  std::map<base::UnguessableToken, std::unique_ptr<WebKitCdm>> cdms;

  // The document's player page: every CDM's MediaKeys and the player's
  // video, so the player can switch between them as the element switches
  // MediaKeys (Apple's player does when its keys come). Null if WebKit
  // isn't there.
  scoped_refptr<WebKitPlayerPage> GetPage() {
    if (!page_ || page_->is_gone()) {
      page_ = WebKitPlayerPage::Create(
          DataStoreIdFor(render_frame_host().GetBrowserContext()));
    }
    return page_;
  }

  void Remove(const base::UnguessableToken& id) { cdms.erase(id); }
  void ReportFailed() { ReportFailedFor(render_frame_host()); }
  // One track that fails is the site's to skip. Several with none played
  // between them are for the embedder. Offline, they all fail.
  void OnPlaylist(bool plays) {
    if (plays) {
      failed_playlists_ = 0;
    } else if (!net::NetworkChangeNotifier::IsOffline() &&
               ++failed_playlists_ == kMaxFailedPlaylists) {
      ReportFailedFor(render_frame_host(), /*unsure=*/true);
    }
  }
  base::WeakPtr<DocumentCdms> GetWeakPtr() {
    return weak_factory_.GetWeakPtr();
  }

 private:
  explicit DocumentCdms(content::RenderFrameHost* rfh)
      : content::DocumentUserData<DocumentCdms>(rfh) {}
  friend class content::DocumentUserData<DocumentCdms>;
  DOCUMENT_USER_DATA_KEY_DECL();

  static constexpr int kMaxFailedPlaylists = 3;

  scoped_refptr<WebKitPlayerPage> page_;
  int failed_playlists_ = 0;

  base::WeakPtrFactory<DocumentCdms> weak_factory_{this};
};

DOCUMENT_USER_DATA_KEY_IMPL(DocumentCdms);

}  // namespace

// static
void WebKitPlayerFactoryImpl::Create(
    content::RenderFrameHost* render_frame_host,
    mojo::PendingReceiver<mojom::WebKitPlayerFactory> receiver) {
  if (!IsFairPlayEnabled()) {
    return;
  }
  // DocumentService deletes itself with the document or the connection.
  base::MakeSelfDeleting<WebKitPlayerFactoryImpl>(*render_frame_host,
                                                  std::move(receiver));
}

// static
bool WebKitPlayerFactoryImpl::IsWebKitPlayerSiteFor(
    content::RenderFrameHost* render_frame_host) {
  // Another site's frame in such a page sees Chrome (present_as_user_agent.cc),
  // and keeps Widevine.
  return IsFairPlayEnabled() &&
         IsSafariPage(render_frame_host->GetOutermostMainFrame()) &&
         IsListedSite(SiteOf(*render_frame_host));
}

WebKitPlayerFactoryImpl::WebKitPlayerFactoryImpl(
    content::RenderFrameHost& render_frame_host,
    mojo::PendingReceiver<mojom::WebKitPlayerFactory> receiver,
    base::SelfDeletingPassKey key)
    : DocumentService(render_frame_host, std::move(receiver), key) {}

WebKitPlayerFactoryImpl::~WebKitPlayerFactoryImpl() {
  for (const auto& [id, player] : players_) {
    GetExternalLayerRegistry().Unregister(player->overlay_plane_id());
  }
  // A player keeps its page (its CDM's, maybe) alive until it goes.
  players_.clear();
}

void WebKitPlayerFactoryImpl::CreatePlayer(
    mojo::PendingReceiver<mojom::WebKitPlayer> player,
    mojo::PendingRemote<mojom::WebKitPlayerClient> client,
    const std::optional<base::UnguessableToken>& cdm_id,
    bool for_playlist,
    CreatePlayerCallback callback) {
  VLOG(1) << "WebKit player factory: CreatePlayer cdm="
          << (cdm_id ? cdm_id->ToString() : "none")
          << " playlist=" << for_playlist;
  base::RepeatingCallback<void(bool)> on_playlist;
  scoped_refptr<WebKitPlayerPage> page;
  if (cdm_id) {
    // Only this document's CDMs; its page, where their keys are.
    DocumentCdms* document_cdms =
        DocumentCdms::GetForCurrentDocument(&render_frame_host());
    if (document_cdms) {
      auto it = document_cdms->cdms.find(*cdm_id);
      if (it != document_cdms->cdms.end()) {
        page = it->second->page();
      }
    }
  } else if (for_playlist) {
    if (!IsWebKitPlayerSiteFor(&render_frame_host()) ||
        !MayPlayPlaylists(SiteOf(render_frame_host()))) {
      // Not a failure to report: Safari's engine is no way around this.
      std::move(callback).Run(std::nullopt);
      return;
    }
    // The document's page, where the CDMs that its keys come from are.
    DocumentCdms* document_cdms =
        DocumentCdms::GetOrCreateForCurrentDocument(&render_frame_host());
    page = document_cdms->GetPage();
    on_playlist = base::BindRepeating(&DocumentCdms::OnPlaylist,
                                      document_cdms->GetWeakPtr());
  }
  // A CDM's page whose WebKit ended can't play: the element errs, and the
  // site's player starts over with new MediaKeys (a new page).
  if (!page || page->is_gone()) {
    ReportFailed();
    std::move(callback).Run(std::nullopt);
    return;
  }
  int id = next_id_++;
  auto impl = std::make_unique<WebKitPlayerImpl>(
      std::move(page), std::move(player), std::move(client), cdm_id,
      content::WebContents::FromRenderFrameHost(&render_frame_host()),
      base::BindOnce(&WebKitPlayerFactoryImpl::OnPlayerGone,
                     // `this` owns the player.
                     base::Unretained(this), id),
      base::BindOnce(&WebKitPlayerFactoryImpl::ReportFailed,
                     weak_factory_.GetWeakPtr()),
      std::move(on_playlist), SiteOf(render_frame_host()));
  GetExternalLayerRegistry().Register(impl->overlay_plane_id(),
                                      impl->ca_context_id());
  std::move(callback).Run(impl->overlay_plane_id());
  players_[id] = std::move(impl);
}

void WebKitPlayerFactoryImpl::IsWebKitPlayerSite(
    IsWebKitPlayerSiteCallback callback) {
  std::move(callback).Run(IsWebKitPlayerSiteFor(&render_frame_host()));
}

void WebKitPlayerFactoryImpl::CreateCdm(CreateCdmCallback callback) {
  VLOG(1) << "WebKit player factory: CreateCdm site="
          << IsWebKitPlayerSiteFor(&render_frame_host());
  DocumentCdms* document_cdms = nullptr;
  scoped_refptr<WebKitPlayerPage> page;
  if (IsWebKitPlayerSiteFor(&render_frame_host())) {
    document_cdms =
        DocumentCdms::GetOrCreateForCurrentDocument(&render_frame_host());
    page = document_cdms->GetPage();
  }
  if (!page) {
    if (document_cdms) {
      ReportFailed();
    }
    std::move(callback).Run(mojo::NullRemote(), nullptr);
    return;
  }
  mojo::PendingRemote<media::mojom::ContentDecryptionModule> remote;
  const base::UnguessableToken id = base::UnguessableToken::Create();
  document_cdms->cdms[id] = std::make_unique<WebKitCdm>(
      id, std::move(page), remote.InitWithNewPipeAndPassReceiver(),
      base::BindOnce(&DocumentCdms::Remove, document_cdms->GetWeakPtr(), id),
      base::BindOnce(&DocumentCdms::ReportFailed, document_cdms->GetWeakPtr()));
  auto context = media::mojom::CdmContext::New();
  context->cdm_id = id;
  std::move(callback).Run(std::move(remote), std::move(context));
}

// static
void WebKitPlayerFactoryImpl::SetFailedCallback(FailedCallback callback) {
  GetFailedCallback() = std::move(callback);
}

// static
void WebKitPlayerFactoryImpl::ClearProfileData(
    const base::FilePath& profile_path,
    base::Time since,
    bool all) {
  WebKitPlayerPage::ClearDataStore(DataStoreIdFor(profile_path), since, all);
}

void WebKitPlayerFactoryImpl::ReportFailed() {
  ReportFailedFor(render_frame_host());
}

void WebKitPlayerFactoryImpl::OnPlayerGone(int id) {
  auto it = players_.find(id);
  if (it == players_.end()) {
    return;
  }
  GetExternalLayerRegistry().Unregister(it->second->overlay_plane_id());
  players_.erase(it);
}

}  // namespace compass::webkit
