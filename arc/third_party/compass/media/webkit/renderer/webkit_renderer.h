// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_H_

#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "base/functional/callback.h"
#include "base/memory/raw_ptr.h"
#include "base/memory/weak_ptr.h"
#include "base/synchronization/lock.h"
#include "base/task/sequenced_task_runner.h"
#include "base/thread_annotations.h"
#include "base/time/time.h"
#include "base/unguessable_token.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_mse_relay.h"
#include "media/base/buffering_state.h"
#include "media/base/demuxer_stream.h"
#include "media/base/renderer.h"
#include "media/base/renderer_factory.h"
#include "mojo/public/cpp/bindings/generic_pending_receiver.h"
#include "mojo/public/cpp/bindings/pending_remote.h"
#include "ui/gfx/geometry/size.h"

namespace media {
class VideoRendererSink;
}

namespace compass::webkit {

class WebKitUrlDemuxer;

// The media::Renderer of an MSE player that plays in WebKit
//. The pipeline
// drives it as any renderer; it drives the WebKit player through the
// demuxer's WebKitMseRelay, takes its clock from WebKit's, and shows the
// picture by painting a video-hole frame, which the GPU process replaces with
// the player's CoreAnimation layer.
class WebKitRenderer : public media::Renderer, public WebKitPlayerObserver {
 public:
  WebKitRenderer(scoped_refptr<base::SequencedTaskRunner> media_task_runner,
                 media::VideoRendererSink* video_renderer_sink,
                 mojo::PendingRemote<mojom::WebKitPlayerFactory> factory);
  WebKitRenderer(const WebKitRenderer&) = delete;
  WebKitRenderer& operator=(const WebKitRenderer&) = delete;
  ~WebKitRenderer() override;

  // media::Renderer:
  void Initialize(media::MediaResource* media_resource,
                  media::RendererClient* client,
                  media::PipelineStatusCallback init_cb) override;
  void SetCdm(media::CdmContext* cdm_context,
              CdmAttachedCB cdm_attached_cb) override;
  void SetLatencyHint(std::optional<base::TimeDelta> latency_hint) override;
  void Flush(base::OnceClosure flush_cb) override;
  void StartPlayingFrom(base::TimeDelta time) override;
  void SetPlaybackRate(double playback_rate) override;
  void SetVolume(float volume) override;
  base::TimeDelta GetMediaTime() override;
  media::RendererType GetRendererType() override;
  void OnTracksChanged(media::DemuxerStream::Type track_type,
                       media::DemuxerStream* enabled_track,
                       base::OnceClosure change_completed_cb) override;

  // WebKitPlayerObserver:
  void OnPlayerReady(const base::UnguessableToken& overlay_plane_id) override;
  void OnPlayerState(const mojom::WebKitPlayerState& state) override;
  void OnPlayerEnded() override;
  void OnPlayerError(const std::string& message) override;
  void OnPlayerEncrypted(const std::vector<uint8_t>& init_data) override;

 private:
  // Makes (or finds) the WebKit player, once: at the first
  // StartPlayingFrom(), or when a FairPlay CDM is set, whose WKWebView it
  // then plays in.
  void AttachIfNeeded();
  void OnSeekDone();
  void UpdateRate();
  void PaintHoleFrame();
  void UpdateStatistics(const mojom::WebKitPlayerState& state);
  void SetBufferingState(media::BufferingState state);

  const scoped_refptr<base::SequencedTaskRunner> media_task_runner_;
  const raw_ptr<media::VideoRendererSink> video_renderer_sink_;
  mojo::PendingRemote<mojom::WebKitPlayerFactory> factory_;
  raw_ptr<media::RendererClient> client_ = nullptr;
  raw_ptr<WebKitMseRelay> relay_ = nullptr;
  // A playlist's demuxer, which owns `relay_`.
  base::WeakPtr<WebKitUrlDemuxer> url_demuxer_;

  bool attached_ = false;
  std::optional<base::UnguessableToken> cdm_id_;
  std::optional<base::UnguessableToken> overlay_plane_id_;
  gfx::Size natural_size_;

  double playback_rate_ = 0;
  std::optional<float> volume_;
  bool playing_ = false;  // Between StartPlayingFrom() and Flush().
  bool seeking_ = false;
  bool have_enough_ = false;
  // The page's frame counts last reported to the client.
  uint32_t last_total_frames_ = 0;
  uint32_t last_dropped_frames_ = 0;
  bool ended_ = false;
  media::BufferingState buffering_state_ = media::BUFFERING_HAVE_NOTHING;

  // GetMediaTime() may be called on any thread.
  mutable base::Lock time_lock_;
  base::TimeDelta base_time_ GUARDED_BY(time_lock_);
  base::TimeTicks base_ticks_ GUARDED_BY(time_lock_);
  double time_rate_ GUARDED_BY(time_lock_) = 0;

  base::WeakPtrFactory<WebKitRenderer> weak_factory_{this};
};

// Makes WebKitRenderers; the pipeline picks it for players whose CDM
// is FairPlay's (webkit_renderer_hooks.cc).
class WebKitRendererFactory : public media::RendererFactory {
 public:
  explicit WebKitRendererFactory(
      base::RepeatingCallback<void(mojo::GenericPendingReceiver)>
          bind_interface);
  ~WebKitRendererFactory() override;

  std::unique_ptr<media::Renderer> CreateRenderer(
      const scoped_refptr<base::SequencedTaskRunner>& media_task_runner,
      const scoped_refptr<base::TaskRunner>& worker_task_runner,
      media::AudioRendererSink* audio_renderer_sink,
      media::VideoRendererSink* video_renderer_sink,
      media::RequestOverlayInfoCB request_overlay_info_cb,
      const gfx::ColorSpace& target_color_space) override;

 private:
  base::RepeatingCallback<void(mojo::GenericPendingReceiver)> bind_interface_;
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_RENDERER_H_
