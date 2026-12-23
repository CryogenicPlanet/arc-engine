// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_IMPL_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_IMPL_H_

#include <map>
#include <memory>
#include <optional>
#include <string>

#include "base/functional/callback.h"
#include "base/functional/callback_helpers.h"
#include "base/memory/scoped_refptr.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "base/unguessable_token.h"
#include "base/values.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_page.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "content/public/browser/web_contents_observer.h"
#include "mojo/public/cpp/base/big_buffer.h"
#include "mojo/public/cpp/bindings/pending_receiver.h"
#include "mojo/public/cpp/bindings/pending_remote.h"
#include "mojo/public/cpp/bindings/receiver.h"
#include "mojo/public/cpp/bindings/remote.h"
#include "url/gurl.h"

namespace compass::webkit {

// One WebKit player: the page's MediaSource
// and video element in a WebKitPlayerPage, its own or its CDM's. UI thread
// only.
// The tab's audio state applies to WebKit's sound, which doesn't go through
// Chromium's audio service: the tab shows it's playing audio while the
// player is audible (WebContents::MarkAudible(), as for Media Foundation's
// renderer on Windows), and muting the tab mutes it.
class WebKitPlayerImpl : public mojom::WebKitPlayer,
                         public WebKitPlayerPage::Client,
                         public content::WebContentsObserver {
 public:
  // Takes over `page`: a player the page still has (the element's previous
  // one, on its way out) stops driving it, and the page's video gets a new
  // MediaSource, and the MediaKeys of FairPlay CDM `cdm_id` if given. A
  // playlist's player first waits while another plays or loads: a page can have
  // a second element ready for the next track.
  WebKitPlayerImpl(scoped_refptr<WebKitPlayerPage> page,
                   mojo::PendingReceiver<mojom::WebKitPlayer> receiver,
                   mojo::PendingRemote<mojom::WebKitPlayerClient> client,
                   const std::optional<base::UnguessableToken>& cdm_id,
                   content::WebContents* web_contents,
                   base::OnceClosure on_disconnect,
                   base::OnceClosure on_failed,
                   // For a playlist, whose errors end one track: called with
                   // whether it plays or erred, instead of `on_failed` (which is
                   // still for one that isn't allowed when it's its turn).
                   // WebKit takes any license, and fails once it needs the
                   // key, which can be some seconds into a track (the start of Spotify's
                   // isn't protected). So it plays once it has for 30 s, or to
                   // its end.
                   // It's for a page at `playlist_page`.
                   base::RepeatingCallback<void(bool plays)> on_playlist,
                   const GURL& playlist_page);
  WebKitPlayerImpl(const WebKitPlayerImpl&) = delete;
  WebKitPlayerImpl& operator=(const WebKitPlayerImpl&) = delete;
  ~WebKitPlayerImpl() override;

  const base::UnguessableToken& overlay_plane_id() const {
    return overlay_plane_id_;
  }
  uint32_t ca_context_id() const { return page_->ca_context_id(); }

  // mojom::WebKitPlayer:
  void AddSourceBuffer(const std::string& id,
                       const std::string& content_type,
                       const std::string& codecs) override;
  void RemoveSourceBuffer(const std::string& id) override;
  void Append(const std::string& id,
              mojo_base::BigBuffer data,
              base::TimeDelta append_window_start,
              base::TimeDelta append_window_end,
              base::TimeDelta timestamp_offset) override;
  void ResetParserState(const std::string& id) override;
  void Remove(const std::string& id,
              base::TimeDelta start,
              base::TimeDelta end) override;
  void ChangeType(const std::string& id,
                  const std::string& content_type,
                  const std::string& codecs) override;
  void SetSequenceMode(const std::string& id, bool sequence_mode) override;
  void SetGroupStartTimestamp(const std::string& id,
                              base::TimeDelta timestamp) override;
  void SetDuration(double duration) override;
  void MarkEndOfStream(bool error) override;
  void UnmarkEndOfStream() override;
  void SetRate(double rate) override;
  void Seek(base::TimeDelta time, SeekCallback callback) override;
  void SetVolume(float volume) override;
  void SetCdm(const base::UnguessableToken& cdm_id) override;
  void LoadPlaylist(mojo_base::BigBuffer playlist) override;

  // WebKitPlayerPage::Client:
  void OnPageMessage(const std::string& op,
                     const base::DictValue& message) override;
  void OnPageGone() override;
  bool IsBusy() const override;
  void OnPageTaken() override;
  void OnPageFree() override;

  // content::WebContentsObserver:
  void DidUpdateAudioMutingState(bool muted) override;
  void WebContentsDestroyed() override;

 private:
  // Whether the page is still this player's (a newer player took it over).
  bool HasPage() const { return page_->player() == this; }
  void TakePage();
  // For a playlist that lost the page while it was paused, and plays again.
  bool TakePageBack();
  // While it has no page, it's paused where it was, and can go on.
  void SendPaused();
  void StartLoading();
  // It should be playing, and never got there.
  void OnLoadingTooLong();
  // One track's error, for its element. The page is free for the next.
  void OnPlaylistError(const std::string& message);
  void LoadCheckedPlaylist();
  void ReportPlaylistFailed();
  void SetAudible(bool audible);
  void Fail(const std::string& message);
  void Relay(base::DictValue message) {
    if (HasPage()) {
      page_->Relay(std::move(message));
    }
  }

  scoped_refptr<WebKitPlayerPage> page_;
  mojo::Receiver<mojom::WebKitPlayer> receiver_;
  mojo::Remote<mojom::WebKitPlayerClient> client_;
  const base::UnguessableToken overlay_plane_id_ =
      base::UnguessableToken::Create();

  base::OnceClosure on_failed_;
  base::RepeatingCallback<void(bool plays)> on_playlist_;
  const GURL playlist_page_;
  // The checked playlist's data: URL. Loaded once there's a page, and again
  // when the player takes the page back.
  std::string playlist_url_;
  // The page's generation() when it was loaded last.
  std::optional<int> loaded_generation_;
  // The last state in which it could play.
  mojom::WebKitPlayerStatePtr ready_state_;
  // The seek to where it was, after it took the page back.
  int resume_seek_ = -1;
  std::optional<float> volume_;
  // Each playlist counts once.
  bool playlist_failed_ = false;
  // A newer player has the page.
  bool page_taken_ = false;
  // What the element wants. Chromium also sets 0 for a moment around a seek.
  double rate_ = 0;
  bool ended_ = false;
  // A playlist's element has its error, and nothing more comes from here.
  bool erred_ = false;
  base::TimeTicks stopped_;
  // Since when a playlist loads; null once it can play or erred.
  base::TimeTicks loading_;
  base::OneShotTimer load_timer_;
  // One that never gets there doesn't keep the page from the others.
  static constexpr base::TimeDelta kMayLoad = base::Seconds(30);
  static constexpr base::TimeDelta kStaysBusy = base::Seconds(1);
  static constexpr double kPlaylistPlays = 30;
  double playlist_time_ = 0;
  double playlist_played_ = 0;
  int next_seek_ = 0;
  std::map<int, SeekCallback> seeks_;
  // Whether the player told the tab it's audible (AudibleTab).
  bool audible_ = false;
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_WEBKIT_PLAYER_IMPL_H_
