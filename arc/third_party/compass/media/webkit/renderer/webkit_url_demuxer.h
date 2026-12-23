// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_URL_DEMUXER_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_URL_DEMUXER_H_

#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "base/memory/raw_ptr.h"
#include "base/memory/weak_ptr.h"
#include "base/time/time.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_mse_relay.h"
#include "media/base/demuxer.h"
#include "media/base/pipeline_status.h"
#include "mojo/public/cpp/bindings/pending_remote.h"

namespace compass::webkit {

// The demuxer of an HLS playlist that the page wrote itself (a data: URL), on a
// WebKit player site, which WebKit plays as Safari does. It reads nothing: the
// WebKit player loads it, and this reports what Chromium's pipeline needs from a
// demuxer (streams, duration) once WebKit has the metadata, and passes the
// element's key requests ("skd") to the page's element. The pipeline plays it
// with WebKitRenderer (RequiresEmbedderRenderer()), which takes over the
// player this made.
class WebKitUrlDemuxer : public media::Demuxer, public WebKitPlayerObserver {
 public:
  // On the main thread, with the frame's WebKitPlayerFactory. `playlist` is the
  // text; the browser checks it.
  WebKitUrlDemuxer(std::string playlist,
                   mojo::PendingRemote<mojom::WebKitPlayerFactory> factory,
                   EncryptedMediaInitDataCB encrypted_media_init_data_cb);
  WebKitUrlDemuxer(const WebKitUrlDemuxer&) = delete;
  WebKitUrlDemuxer& operator=(const WebKitUrlDemuxer&) = delete;
  ~WebKitUrlDemuxer() override;

  // The URL demuxer a renderer plays, or null (media thread).
  static WebKitUrlDemuxer* FromDemuxer(media::Demuxer* demuxer);

  WebKitMseRelay* relay() { return &relay_; }
  base::WeakPtr<WebKitUrlDemuxer> GetWeakPtr() {
    return weak_factory_.GetWeakPtr();
  }

  // media::Demuxer:
  std::vector<raw_ptr<media::DemuxerStream>> GetAllStreams() override;
  std::string GetDisplayName() const override;
  media::DemuxerType GetDemuxerType() const override;
  void Initialize(media::DemuxerHost* host,
                  media::PipelineStatusCallback status_cb) override;
  void AbortPendingReads() override {}
  void StartWaitingForSeek(base::TimeDelta seek_time) override {}
  void CancelPendingSeek(base::TimeDelta seek_time) override {}
  void Seek(base::TimeDelta time,
            media::PipelineStatusCallback status_cb) override;
  bool IsSeekable() const override;
  void Stop() override;
  base::TimeDelta GetStartTime() const override;
  base::Time GetTimelineOffset() const override;
  int64_t GetMemoryUsage() const override;
  std::optional<media::container_names::MediaContainerName>
  GetContainerForMetrics() const override;
  void OnTracksChanged(media::DemuxerStream::Type track_type,
                       std::optional<media::MediaTrack::Id> track_id,
                       base::TimeDelta curr_time,
                       TrackChangeCB change_completed_cb) override;
  void SetPlaybackRate(double rate) override {}
  bool RequiresEmbedderRenderer() const override;

  // WebKitPlayerObserver: until a renderer takes the player over, then from
  // the renderer (media thread).
  void OnPlayerReady(const base::UnguessableToken& overlay_plane_id) override {}
  void OnPlayerState(const mojom::WebKitPlayerState& state) override;
  void OnPlayerEnded() override {}
  void OnPlayerError(const std::string& message) override;
  void OnPlayerEncrypted(const std::vector<uint8_t>& init_data) override;

 private:
  class Stream;

  WebKitMseRelay relay_;
  mojo::PendingRemote<mojom::WebKitPlayerFactory> factory_;
  EncryptedMediaInitDataCB encrypted_media_init_data_cb_;

  raw_ptr<media::DemuxerHost> host_ = nullptr;
  media::PipelineStatusCallback init_cb_;
  std::vector<std::unique_ptr<Stream>> streams_;
  // The duration last given to the host.
  std::optional<double> duration_;
  bool live_ = false;

  base::WeakPtrFactory<WebKitUrlDemuxer> weak_factory_{this};
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_URL_DEMUXER_H_
