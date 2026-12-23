// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_FACTORY_IMPL_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_FACTORY_IMPL_H_

#include <map>
#include <memory>

#include "base/functional/callback.h"
#include "base/memory/self_deleting.h"
#include "base/memory/weak_ptr.h"
#include "base/unguessable_token.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "content/public/browser/document_service.h"

namespace base {
class FilePath;
class Time;
}  // namespace base

namespace content {
class RenderFrameHost;
class WebContents;
}  // namespace content

namespace compass::webkit {

class WebKitCdm;
class WebKitPlayerImpl;

// compass.mojom.WebKitPlayerFactory for one connection from a document
//. Owns the players made through it (the
// document owns its FairPlay CDMs), and tells the GPU process which
// CoreAnimation context to show for each player's video hole.
class WebKitPlayerFactoryImpl
    : public content::DocumentService<mojom::WebKitPlayerFactory> {
 public:
  // Bound by chrome_browser_interface_binders.cc
  static void Create(content::RenderFrameHost* render_frame_host,
                     mojo::PendingReceiver<mojom::WebKitPlayerFactory> receiver);

  // Whether `render_frame_host`'s protected video plays in the WebKit
  // player: FairPlay is on and both its site and its top-level page's
  // are WebKit player sites.
  static bool IsWebKitPlayerSiteFor(
      content::RenderFrameHost* render_frame_host);

  // Called when a page's FairPlay stops working: no page or player could be
  // made, WebKit's process ended, or its video failed. The embedder can show
  // the site another way. `unsure`: several playlists in a row failed, which
  // could also be the site's doing.
  using FailedCallback =
      base::RepeatingCallback<void(content::WebContents* web_contents,
                                   bool unsure)>;
  static void SetFailedCallback(FailedCallback callback);

  // Deletes what the profile's player pages keep in WebKit since `since`; with
  // `all`, their data store too, for a profile that's being deleted.
  static void ClearProfileData(const base::FilePath& profile_path,
                               base::Time since,
                               bool all);

  // Through base::MakeSelfDeleting() (Create()).
  WebKitPlayerFactoryImpl(
      content::RenderFrameHost& render_frame_host,
      mojo::PendingReceiver<mojom::WebKitPlayerFactory> receiver,
      base::SelfDeletingPassKey key);

  WebKitPlayerFactoryImpl(const WebKitPlayerFactoryImpl&) = delete;
  WebKitPlayerFactoryImpl& operator=(const WebKitPlayerFactoryImpl&) = delete;

  // mojom::WebKitPlayerFactory:
  void CreatePlayer(mojo::PendingReceiver<mojom::WebKitPlayer> player,
                    mojo::PendingRemote<mojom::WebKitPlayerClient> client,
                    const std::optional<base::UnguessableToken>& cdm_id,
                    bool for_playlist,
                    CreatePlayerCallback callback) override;
  void IsWebKitPlayerSite(IsWebKitPlayerSiteCallback callback) override;
  void CreateCdm(CreateCdmCallback callback) override;

 private:
  ~WebKitPlayerFactoryImpl() override;

  void OnPlayerGone(int id);
  void ReportFailed();

  int next_id_ = 0;
  std::map<int, std::unique_ptr<WebKitPlayerImpl>> players_;
  base::WeakPtrFactory<WebKitPlayerFactoryImpl> weak_factory_{this};
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_FACTORY_IMPL_H_
