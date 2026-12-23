// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/webkit_url_demuxer.h"

#include <cmath>
#include <set>
#include <utility>

#include "base/logging.h"
#include "base/no_destructor.h"
#include "base/synchronization/lock.h"
#include "base/task/sequenced_task_runner.h"
#include "media/base/audio_decoder_config.h"
#include "media/base/channel_layout.h"
#include "media/base/demuxer_stream.h"
#include "media/base/media_util.h"
#include "media/base/video_decoder_config.h"
#include "ui/gfx/geometry/rect.h"

namespace compass::webkit {

namespace {

base::Lock& DemuxersLock() {
  static base::NoDestructor<base::Lock> lock;
  return *lock;
}

std::set<const media::Demuxer*>& Demuxers() {
  static base::NoDestructor<std::set<const media::Demuxer*>> demuxers;
  return *demuxers;
}

// What the pipeline is told the audio is (WebKit decodes the real one).
media::AudioDecoderConfig AudioConfig() {
  return media::AudioDecoderConfig(
      media::AudioCodec::kAAC, media::kSampleFormatF32,
      media::ChannelLayoutConfig::Stereo(), 48000, media::EmptyExtraData(),
      media::EncryptionScheme::kUnencrypted);
}

}  // namespace

// A stream that's never read: what the pipeline's metadata (and the media
// element's audio and video tracks) come from. WebKit decodes the real ones.
class WebKitUrlDemuxer::Stream : public media::DemuxerStream {
 public:
  explicit Stream(media::AudioDecoderConfig config)
      : type_(AUDIO), audio_config_(std::move(config)) {}
  explicit Stream(media::VideoDecoderConfig config)
      : type_(VIDEO), video_config_(std::move(config)) {}

  // media::DemuxerStream:
  void Read(uint32_t count, ReadCB read_cb) override {
    std::move(read_cb).Run(kAborted, {});
  }
  media::AudioDecoderConfig audio_decoder_config() override {
    return audio_config_;
  }
  media::VideoDecoderConfig video_decoder_config() override {
    return video_config_;
  }
  Type type() const override { return type_; }
  bool SupportsConfigChanges() override { return false; }

 private:
  const Type type_;
  media::AudioDecoderConfig audio_config_;
  media::VideoDecoderConfig video_config_;
};

WebKitUrlDemuxer::WebKitUrlDemuxer(
    std::string playlist,
    mojo::PendingRemote<mojom::WebKitPlayerFactory> factory,
    EncryptedMediaInitDataCB encrypted_media_init_data_cb)
    : factory_(std::move(factory)),
      encrypted_media_init_data_cb_(std::move(encrypted_media_init_data_cb)) {
  relay_.LoadPlaylist(std::move(playlist));
  base::AutoLock lock(DemuxersLock());
  Demuxers().insert(this);
}

WebKitUrlDemuxer::~WebKitUrlDemuxer() {
  base::AutoLock lock(DemuxersLock());
  Demuxers().erase(this);
}

// static
WebKitUrlDemuxer* WebKitUrlDemuxer::FromDemuxer(media::Demuxer* demuxer) {
  base::AutoLock lock(DemuxersLock());
  return Demuxers().contains(demuxer) ? static_cast<WebKitUrlDemuxer*>(demuxer)
                                      : nullptr;
}

std::vector<raw_ptr<media::DemuxerStream>> WebKitUrlDemuxer::GetAllStreams() {
  std::vector<raw_ptr<media::DemuxerStream>> streams;
  for (auto& stream : streams_) {
    streams.push_back(stream.get());
  }
  return streams;
}

std::string WebKitUrlDemuxer::GetDisplayName() const {
  return "WebKitUrlDemuxer";
}

media::DemuxerType WebKitUrlDemuxer::GetDemuxerType() const {
  // HLS, as Chromium's own HLS demuxer: the element treats it the same, and
  // the demuxer manager deletes it on the media thread, where its player's
  // calls come.
  return media::DemuxerType::kManifestDemuxer;
}

void WebKitUrlDemuxer::Initialize(media::DemuxerHost* host,
                                  media::PipelineStatusCallback status_cb) {
  host_ = host;
  init_cb_ = std::move(status_cb);
  VLOG(1) << __func__;
  // The player starts now: its key requests have to reach the page before
  // WebKit has metadata. A renderer takes it over later (WebKitRenderer).
  relay_.Attach(base::SequencedTaskRunner::GetCurrentDefault(),
                std::move(factory_), weak_factory_.GetWeakPtr(), std::nullopt);
}

void WebKitUrlDemuxer::Seek(base::TimeDelta time,
                            media::PipelineStatusCallback status_cb) {
  // The renderer seeks the WebKit player.
  std::move(status_cb).Run(media::PIPELINE_OK);
}

bool WebKitUrlDemuxer::IsSeekable() const {
  return !live_;
}

void WebKitUrlDemuxer::Stop() {
  // The host is gone after this, and the demuxer lives on for a moment.
  host_ = nullptr;
  weak_factory_.InvalidateWeakPtrs();
  if (init_cb_) {
    std::move(init_cb_).Run(media::PIPELINE_ERROR_ABORT);
  }
}

base::TimeDelta WebKitUrlDemuxer::GetStartTime() const {
  return base::TimeDelta();
}

base::Time WebKitUrlDemuxer::GetTimelineOffset() const {
  return base::Time();
}

int64_t WebKitUrlDemuxer::GetMemoryUsage() const {
  return 0;
}

std::optional<media::container_names::MediaContainerName>
WebKitUrlDemuxer::GetContainerForMetrics() const {
  return std::nullopt;
}

void WebKitUrlDemuxer::OnTracksChanged(
    media::DemuxerStream::Type track_type,
    std::optional<media::MediaTrack::Id> track_id,
    base::TimeDelta curr_time,
    TrackChangeCB change_completed_cb) {
  // WebKit plays every track.
  media::DemuxerStream* stream = nullptr;
  for (auto& s : streams_) {
    if (s->type() == track_type) {
      stream = s.get();
    }
  }
  std::move(change_completed_cb).Run(track_id ? stream : nullptr);
}

bool WebKitUrlDemuxer::RequiresEmbedderRenderer() const {
  return true;
}

void WebKitUrlDemuxer::OnPlayerState(const mojom::WebKitPlayerState& state) {
  if (!host_ || std::isnan(state.duration)) {
    return;  // Stopped, or no metadata yet.
  }
  if (init_cb_ && state.natural_size.IsEmpty() && !state.have_enough) {
    // WebKit has the duration before the video's size (a moment later, from
    // the first variant it loads). Streams are only reported once, and an
    // element whose pipeline has no video stream never shows a picture: wait
    // for the size, or for enough data, when it's audio only.
    return;
  }
  if (init_cb_) {
    // What the element knows at metadata: a video size if there's video.
    VLOG(1) << "WebKitUrlDemuxer: metadata, duration " << state.duration
            << " size " << state.natural_size.ToString();
    streams_.push_back(std::make_unique<Stream>(AudioConfig()));
    if (!state.natural_size.IsEmpty()) {
      streams_.push_back(std::make_unique<Stream>(media::VideoDecoderConfig(
          media::VideoCodec::kH264, media::H264PROFILE_HIGH,
          media::VideoDecoderConfig::AlphaMode::kIsOpaque,
          media::VideoColorSpace(), media::kNoTransformation,
          state.natural_size, gfx::Rect(state.natural_size),
          state.natural_size, media::EmptyExtraData(),
          media::EncryptionScheme::kUnencrypted)));
    }
  }
  if (duration_ != state.duration) {
    duration_ = state.duration;
    live_ = std::isinf(state.duration);
    host_->SetDuration(live_ ? media::kInfiniteDuration
                             : base::Seconds(state.duration));
  }
  if (init_cb_) {
    std::move(init_cb_).Run(media::PIPELINE_OK);
  }
}

void WebKitUrlDemuxer::OnPlayerError(const std::string& message) {
  if (init_cb_) {
    LOG(ERROR) << "WebKitUrlDemuxer: " << message;
    std::move(init_cb_).Run(media::DEMUXER_ERROR_COULD_NOT_OPEN);
  } else if (host_) {
    // Between the metadata and the renderer that takes the player over.
    host_->OnDemuxerError(media::DEMUXER_ERROR_COULD_NOT_PARSE);
  }
}

void WebKitUrlDemuxer::OnPlayerEncrypted(
    const std::vector<uint8_t>& init_data) {
  VLOG(1) << "WebKitUrlDemuxer: key request, " << init_data.size() << " bytes";
  encrypted_media_init_data_cb_.Run(media::EmeInitDataType::SKD, init_data);
}

}  // namespace compass::webkit
