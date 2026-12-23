// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/webkit_renderer.h"

#include <utility>

#include "base/functional/bind.h"
#include "base/logging.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_renderer_hooks.h"
#include "arc/third_party/compass/media/webkit/renderer/webkit_url_demuxer.h"
#include "media/base/cdm_context.h"
#include "media/base/demuxer.h"
#include "media/base/media_resource.h"
#include "media/base/pipeline_status.h"
#include "media/base/renderer_client.h"
#include "media/base/video_frame.h"
#include "media/base/video_renderer_sink.h"
#include "media/filters/chunk_demuxer.h"

namespace compass::webkit {

WebKitRenderer::WebKitRenderer(
    scoped_refptr<base::SequencedTaskRunner> media_task_runner,
    media::VideoRendererSink* video_renderer_sink,
    mojo::PendingRemote<mojom::WebKitPlayerFactory> factory)
    : media_task_runner_(std::move(media_task_runner)),
      video_renderer_sink_(video_renderer_sink),
      factory_(std::move(factory)) {}

WebKitRenderer::~WebKitRenderer() {
  // The pipeline destroys its renderer when it suspends (a paused or
  // background player); the WebKit player lives on with the demuxer, so
  // stop it.
  if (relay_ && playing_) {
    relay_->SetRate(0);
  }
}

void WebKitRenderer::Initialize(media::MediaResource* media_resource,
                                media::RendererClient* client,
                                media::PipelineStatusCallback init_cb) {
  client_ = client;
  // The pipeline's media resource is its demuxer.
  auto* demuxer = static_cast<media::Demuxer*>(media_resource);
  if (WebKitUrlDemuxer* url_demuxer = WebKitUrlDemuxer::FromDemuxer(demuxer)) {
    // Its demuxer made the player, which this takes over.
    url_demuxer_ = url_demuxer->GetWeakPtr();
    relay_ = url_demuxer->relay();
    std::move(init_cb).Run(media::PIPELINE_OK);
    AttachIfNeeded();
    return;
  }
  if (demuxer->GetDemuxerType() == media::DemuxerType::kChunkDemuxer) {
    relay_ = WebKitMseRelay::FromChunkDemuxer(
        static_cast<media::ChunkDemuxer*>(demuxer));
  }
  if (!relay_) {
    LOG(ERROR) << "WebKitRenderer: neither an MSE stream with a relay nor a playlist";
    std::move(init_cb).Run(media::PIPELINE_ERROR_INITIALIZATION_FAILED);
    return;
  }
  // The pipeline sets the CDM after this, if there's one: the player is made
  // then, or when playback starts.
  std::move(init_cb).Run(media::PIPELINE_OK);
}

void WebKitRenderer::AttachIfNeeded() {
  if (attached_ || !relay_) {
    return;
  }
  attached_ = true;
  VLOG(1) << __func__ << " cdm=" << (cdm_id_ ? cdm_id_->ToString() : "none");
  relay_->Attach(media_task_runner_, std::move(factory_),
                 weak_factory_.GetWeakPtr(), cdm_id_);
  if (volume_) {
    relay_->SetVolume(*volume_);
  }
}

void WebKitRenderer::SetCdm(media::CdmContext* cdm_context,
                            CdmAttachedCB cdm_attached_cb) {
  // Only FairPlay's (WebKitCdmFactory's MojoCdm): its keys are in the
  // WKWebView the player will play in.
  std::optional<base::UnguessableToken> cdm_id =
      cdm_context ? cdm_context->GetCdmId() : std::nullopt;
  VLOG(1) << __func__ << " cdm=" << (cdm_id ? cdm_id->ToString() : "none")
          << " fairplay=" << (cdm_id && IsFairPlayCdm(*cdm_id))
          << " attached=" << attached_;
  if (!cdm_id || !IsFairPlayCdm(*cdm_id)) {
    std::move(cdm_attached_cb).Run(false);
    return;
  }
  if (attached_) {
    // The element's MediaKeys changed while it plays (Apple's player sets
    // new ones when its keys come): the document's page has them too.
    cdm_id_ = cdm_id;
    relay_->SetCdm(*cdm_id);
    std::move(cdm_attached_cb).Run(true);
    return;
  }
  cdm_id_ = cdm_id;
  AttachIfNeeded();
  std::move(cdm_attached_cb).Run(true);
}

void WebKitRenderer::SetLatencyHint(
    std::optional<base::TimeDelta> latency_hint) {}

void WebKitRenderer::Flush(base::OnceClosure flush_cb) {
  playing_ = false;
  ended_ = false;
  UpdateRate();
  base::TimeDelta now = GetMediaTime();
  {
    base::AutoLock lock(time_lock_);
    base_time_ = now;
    time_rate_ = 0;
  }
  // The pipeline waits for HAVE_ENOUGH again after the next
  // StartPlayingFrom(); make sure it's sent.
  buffering_state_ = media::BUFFERING_HAVE_NOTHING;
  std::move(flush_cb).Run();
}

void WebKitRenderer::StartPlayingFrom(base::TimeDelta time) {
  VLOG(1) << __func__ << " " << time;
  AttachIfNeeded();
  playing_ = true;
  seeking_ = true;
  {
    base::AutoLock lock(time_lock_);
    base_time_ = time;
    base_ticks_ = base::TimeTicks::Now();
    time_rate_ = 0;
  }
  relay_->Seek(time, base::BindOnce(&WebKitRenderer::OnSeekDone,
                                    weak_factory_.GetWeakPtr()));
}

void WebKitRenderer::OnSeekDone() {
  VLOG(1) << __func__ << " playing=" << playing_ << " have_enough=" << have_enough_;
  seeking_ = false;
  if (!playing_) {
    return;
  }
  if (have_enough_) {
    SetBufferingState(media::BUFFERING_HAVE_ENOUGH);
  }
  UpdateRate();
}

void WebKitRenderer::SetPlaybackRate(double playback_rate) {
  VLOG(1) << __func__ << " " << playback_rate;
  playback_rate_ = playback_rate;
  UpdateRate();
}

void WebKitRenderer::UpdateRate() {
  if (relay_ && !seeking_) {
    relay_->SetRate(playing_ ? playback_rate_ : 0);
  }
}

void WebKitRenderer::SetVolume(float volume) {
  // The pipeline sets it before there's a player, and not again.
  volume_ = volume;
  if (attached_) {
    relay_->SetVolume(volume);
  }
}

base::TimeDelta WebKitRenderer::GetMediaTime() {
  base::AutoLock lock(time_lock_);
  base::TimeDelta time = base_time_;
  if (time_rate_ != 0) {
    time += (base::TimeTicks::Now() - base_ticks_) * time_rate_;
  }
  return time;
}

media::RendererType WebKitRenderer::GetRendererType() {
  return media::RendererType::kContentEmbedderDefined;
}

void WebKitRenderer::OnTracksChanged(media::DemuxerStream::Type track_type,
                                     media::DemuxerStream* enabled_track,
                                     base::OnceClosure change_completed_cb) {
  // WebKit plays every track. Chromium turns the video track off in a tab
  // hidden for a while and drops its frame: when it's back, the picture
  // needs the hole frame again (Prime Video showed black after a tab was
  // left and come back to).
  if (track_type == media::DemuxerStream::VIDEO && enabled_track) {
    PaintHoleFrame();
  }
  std::move(change_completed_cb).Run();
}

void WebKitRenderer::OnPlayerReady(
    const base::UnguessableToken& overlay_plane_id) {
  overlay_plane_id_ = overlay_plane_id;
  PaintHoleFrame();
}

void WebKitRenderer::OnPlayerState(const mojom::WebKitPlayerState& state) {
  VLOG(2) << __func__ << " t=" << state.media_time << " rate=" << state.rate
          << " have_enough=" << state.have_enough;
  if (url_demuxer_) {
    url_demuxer_->OnPlayerState(state);  // Duration changes.
  }
  have_enough_ = state.have_enough;
  if (state.natural_size != natural_size_ && !state.natural_size.IsEmpty()) {
    natural_size_ = state.natural_size;
    PaintHoleFrame();
    client_->OnVideoNaturalSizeChange(natural_size_);
  }
  UpdateStatistics(state);
  if (seeking_) {
    // Times from before the seek; the seek's reply says when it's done.
    return;
  }
  {
    base::AutoLock lock(time_lock_);
    base_time_ = state.media_time;
    base_ticks_ = base::TimeTicks::Now();
    time_rate_ = playing_ && !ended_ ? state.rate : 0;
  }
  if (playing_) {
    SetBufferingState(state.have_enough ? media::BUFFERING_HAVE_ENOUGH
                                        : media::BUFFERING_HAVE_NOTHING);
  }
}

void WebKitRenderer::UpdateStatistics(const mojom::WebKitPlayerState& state) {
  // The page's counts start over with each MediaSource; Chromium's add up.
  if (state.total_video_frames < last_total_frames_ ||
      state.dropped_video_frames < last_dropped_frames_) {
    last_total_frames_ = 0;
    last_dropped_frames_ = 0;
  }
  media::PipelineStatistics stats;
  stats.video_frames_decoded = state.total_video_frames - last_total_frames_;
  stats.video_frames_decoded_power_efficient = stats.video_frames_decoded;
  stats.video_frames_dropped =
      state.dropped_video_frames - last_dropped_frames_;
  last_total_frames_ = state.total_video_frames;
  last_dropped_frames_ = state.dropped_video_frames;
  if (stats.video_frames_decoded || stats.video_frames_dropped) {
    client_->OnStatisticsUpdate(stats);
  }
}

void WebKitRenderer::OnPlayerEnded() {
  if (!playing_ || ended_) {
    return;
  }
  ended_ = true;
  {
    base::AutoLock lock(time_lock_);
    time_rate_ = 0;
  }
  client_->OnEnded();
}

void WebKitRenderer::OnPlayerError(const std::string& message) {
  client_->OnError(media::PIPELINE_ERROR_DECODE);
}

void WebKitRenderer::OnPlayerEncrypted(const std::vector<uint8_t>& init_data) {
  if (url_demuxer_) {
    url_demuxer_->OnPlayerEncrypted(init_data);
  }
}

void WebKitRenderer::PaintHoleFrame() {
  VLOG(1) << __func__ << " plane=" << overlay_plane_id_.has_value()
          << " size=" << natural_size_.ToString();
  if (!overlay_plane_id_ || natural_size_.IsEmpty()) {
    return;
  }
  video_renderer_sink_->PaintSingleFrame(media::VideoFrame::CreateVideoHoleFrame(
      *overlay_plane_id_, natural_size_, base::TimeDelta()));
}

void WebKitRenderer::SetBufferingState(media::BufferingState state) {
  if (buffering_state_ == state) {
    return;
  }
  buffering_state_ = state;
  client_->OnBufferingStateChange(state,
                                  media::BUFFERING_CHANGE_REASON_UNKNOWN);
}

WebKitRendererFactory::WebKitRendererFactory(
    base::RepeatingCallback<void(mojo::GenericPendingReceiver)> bind_interface)
    : bind_interface_(std::move(bind_interface)) {}
WebKitRendererFactory::~WebKitRendererFactory() = default;

std::unique_ptr<media::Renderer> WebKitRendererFactory::CreateRenderer(
    const scoped_refptr<base::SequencedTaskRunner>& media_task_runner,
    const scoped_refptr<base::TaskRunner>& worker_task_runner,
    media::AudioRendererSink* audio_renderer_sink,
    media::VideoRendererSink* video_renderer_sink,
    media::RequestOverlayInfoCB request_overlay_info_cb,
    const gfx::ColorSpace& target_color_space) {
  // On the main thread: bind the factory here, use it on the media thread.
  mojo::PendingRemote<mojom::WebKitPlayerFactory> factory;
  bind_interface_.Run(factory.InitWithNewPipeAndPassReceiver());
  return std::make_unique<WebKitRenderer>(media_task_runner,
                                          video_renderer_sink,
                                          std::move(factory));
}

}  // namespace compass::webkit
