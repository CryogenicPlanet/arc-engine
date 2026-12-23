// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/webkit_mse_relay.h"

#include <algorithm>
#include <utility>

#include "base/functional/bind.h"
#include "base/logging.h"
#include "mojo/public/cpp/base/big_buffer.h"
#include "mojo/public/cpp/bindings/receiver.h"
#include "mojo/public/cpp/bindings/remote.h"

namespace compass::webkit {

namespace {

size_t BytesOf(const WebKitMseRelay::Op& op) {
  if (const auto* append = std::get_if<WebKitMseRelay::Append>(&op)) {
    return append->data.size();
  }
  return 0;
}

// The parts of `before` that aren't in `after`.
std::vector<std::pair<base::TimeDelta, base::TimeDelta>> Removed(
    const media::Ranges<base::TimeDelta>& before,
    const media::Ranges<base::TimeDelta>& after) {
  std::vector<std::pair<base::TimeDelta, base::TimeDelta>> removed;
  for (size_t i = 0; i < before.size(); ++i) {
    base::TimeDelta start = before.start(i);
    const base::TimeDelta end = before.end(i);
    for (size_t j = 0; j < after.size() && start < end; ++j) {
      if (after.end(j) <= start || after.start(j) >= end) {
        continue;
      }
      if (after.start(j) > start) {
        removed.emplace_back(start, after.start(j));
      }
      start = std::max(start, after.end(j));
    }
    if (start < end) {
      removed.emplace_back(start, end);
    }
  }
  return removed;
}

}  // namespace

// The player, on the media thread.
class WebKitMseRelay::Connection : public mojom::WebKitPlayerClient {
 public:
  Connection(mojo::PendingRemote<mojom::WebKitPlayerFactory> factory,
             base::WeakPtr<WebKitPlayerObserver> observer,
             std::optional<base::UnguessableToken> cdm_id,
             bool for_playlist)
      : factory_(std::move(factory)), observer_(std::move(observer)) {
    factory_->CreatePlayer(
        player_.BindNewPipeAndPassReceiver(),
        client_.BindNewPipeAndPassRemote(), cdm_id, for_playlist,
        base::BindOnce(&Connection::OnCreated, weak_factory_.GetWeakPtr()));
    player_.set_disconnect_handler(base::BindOnce(
        &Connection::OnError, weak_factory_.GetWeakPtr(), "player gone"));
  }

  void SetObserver(base::WeakPtr<WebKitPlayerObserver> observer) {
    observer_ = std::move(observer);
    if (observer_ && overlay_plane_id_) {
      observer_->OnPlayerReady(*overlay_plane_id_);
    }
    if (observer_ && last_state_) {
      observer_->OnPlayerState(*last_state_);
    }
  }

  void Send(Op op) {
    std::visit([this](auto& o) { SendOp(o); }, op);
  }

  void SetRate(double rate) { player_->SetRate(rate); }
  void Seek(base::TimeDelta time, base::OnceClosure done) {
    player_->Seek(time, std::move(done));
  }
  void SetVolume(float volume) { player_->SetVolume(volume); }
  void SetCdm(const base::UnguessableToken& cdm_id) {
    player_->SetCdm(cdm_id);
  }

  // mojom::WebKitPlayerClient:
  void OnStateChange(mojom::WebKitPlayerStatePtr state) override {
    last_state_ = state.Clone();
    if (observer_) {
      observer_->OnPlayerState(*state);
    }
  }
  void OnEnded() override {
    if (observer_) {
      observer_->OnPlayerEnded();
    }
  }
  void OnError(const std::string& message) override {
    LOG(ERROR) << "WebKit player: " << message;
    if (observer_) {
      observer_->OnPlayerError(message);
    }
  }
  void OnEncrypted(const std::vector<uint8_t>& init_data) override {
    if (observer_) {
      observer_->OnPlayerEncrypted(init_data);
    }
  }

 private:
  void OnCreated(const std::optional<base::UnguessableToken>& plane_id) {
    if (!plane_id) {
      OnError("no player");
      return;
    }
    overlay_plane_id_ = plane_id;
    if (observer_) {
      observer_->OnPlayerReady(*plane_id);
    }
  }

  void SendOp(AddSourceBuffer& o) {
    player_->AddSourceBuffer(o.id, o.content_type, o.codecs);
  }
  void SendOp(RemoveSourceBuffer& o) { player_->RemoveSourceBuffer(o.id); }
  void SendOp(Append& o) {
    player_->Append(o.id, mojo_base::BigBuffer(o.data), o.window_start,
                    o.window_end, o.timestamp_offset);
  }
  void SendOp(ResetParserState& o) { player_->ResetParserState(o.id); }
  void SendOp(Remove& o) { player_->Remove(o.id, o.start, o.end); }
  void SendOp(ChangeType& o) {
    player_->ChangeType(o.id, o.content_type, o.codecs);
  }
  void SendOp(SetSequenceMode& o) {
    player_->SetSequenceMode(o.id, o.sequence_mode);
  }
  void SendOp(SetGroupStartTimestamp& o) {
    player_->SetGroupStartTimestamp(o.id, o.timestamp);
  }
  void SendOp(SetDuration& o) { player_->SetDuration(o.duration); }
  void SendOp(MarkEndOfStream& o) { player_->MarkEndOfStream(o.error); }
  void SendOp(UnmarkEndOfStream&) { player_->UnmarkEndOfStream(); }
  void SendOp(Playlist& o) {
    player_->LoadPlaylist(
        mojo_base::BigBuffer(base::as_byte_span(o.text)));
  }

  mojo::Remote<mojom::WebKitPlayerFactory> factory_;
  mojo::Remote<mojom::WebKitPlayer> player_;
  mojo::Receiver<mojom::WebKitPlayerClient> client_{this};
  base::WeakPtr<WebKitPlayerObserver> observer_;
  std::optional<base::UnguessableToken> overlay_plane_id_;
  mojom::WebKitPlayerStatePtr last_state_;
  base::WeakPtrFactory<Connection> weak_factory_{this};
};

WebKitMseRelay::WebKitMseRelay() = default;
WebKitMseRelay::~WebKitMseRelay() = default;

// static
WebKitMseRelay* WebKitMseRelay::FromChunkDemuxer(
    media::ChunkDemuxer* demuxer) {
  // The only observers are relays (webkit_renderer_hooks.cc installs the
  // factory).
  return static_cast<WebKitMseRelay*>(demuxer->compass_observer());
}

void WebKitMseRelay::Attach(
    scoped_refptr<base::SequencedTaskRunner> media_task_runner,
    mojo::PendingRemote<mojom::WebKitPlayerFactory> factory,
    base::WeakPtr<WebKitPlayerObserver> observer,
    std::optional<base::UnguessableToken> cdm_id) {
  base::AutoLock lock(lock_);
  if (attached_) {
    connection_.AsyncCall(&Connection::SetObserver)
        .WithArgs(std::move(observer));
    return;
  }
  attached_ = true;
  connection_ = base::SequenceBound<Connection>(
      std::move(media_task_runner), std::move(factory), std::move(observer),
      std::move(cdm_id), for_playlist_);
  while (!cache_.empty()) {
    connection_.AsyncCall(&Connection::Send)
        .WithArgs(std::move(cache_.front()));
    cache_.pop_front();
  }
  cached_bytes_.clear();
}

void WebKitMseRelay::SetRate(double rate) {
  base::AutoLock lock(lock_);
  if (!attached_) {
    return;
  }
  connection_.AsyncCall(&Connection::SetRate).WithArgs(rate);
}

void WebKitMseRelay::Seek(base::TimeDelta time, base::OnceClosure done) {
  base::AutoLock lock(lock_);
  if (!attached_) {
    std::move(done).Run();
    return;
  }
  connection_.AsyncCall(&Connection::Seek).WithArgs(time, std::move(done));
}

void WebKitMseRelay::SetVolume(float volume) {
  base::AutoLock lock(lock_);
  if (!attached_) {
    return;
  }
  connection_.AsyncCall(&Connection::SetVolume).WithArgs(volume);
}

void WebKitMseRelay::SetCdm(const base::UnguessableToken& cdm_id) {
  base::AutoLock lock(lock_);
  if (!attached_) {
    return;
  }
  connection_.AsyncCall(&Connection::SetCdm).WithArgs(cdm_id);
}

void WebKitMseRelay::LoadPlaylist(std::string playlist) {
  {
    base::AutoLock lock(lock_);
    for_playlist_ = true;
  }
  Send(Playlist{std::move(playlist)});
}

void WebKitMseRelay::Send(Op op) {
  base::AutoLock lock(lock_);
  if (attached_) {
    connection_.AsyncCall(&Connection::Send).WithArgs(std::move(op));
    return;
  }
  if (const auto* append = std::get_if<Append>(&op)) {
    const std::string id = append->id;
    cached_bytes_[id] += append->data.size();
    cache_.push_back(std::move(op));
    TrimCache(id);
    return;
  }
  cache_.push_back(std::move(op));
}

void WebKitMseRelay::TrimCache(const std::string& id) {
  bool first = true;
  for (auto it = cache_.begin();
       it != cache_.end() &&
       cached_bytes_[id] > kMaxCachedBytesPerSourceBuffer;) {
    auto* append = std::get_if<Append>(&*it);
    if (!append || append->id != id) {
      ++it;
      continue;
    }
    if (first) {
      // Most likely the init segment.
      first = false;
      ++it;
      continue;
    }
    cached_bytes_[id] -= BytesOf(*it);
    it = cache_.erase(it);
  }
}

size_t WebKitMseRelay::cached_bytes_for_testing(const std::string& id) const {
  base::AutoLock lock(lock_);
  auto it = cached_bytes_.find(id);
  return it == cached_bytes_.end() ? 0 : it->second;
}

std::vector<WebKitMseRelay::Op> WebKitMseRelay::TakeCachedOpsForTesting() {
  base::AutoLock lock(lock_);
  std::vector<Op> ops(std::make_move_iterator(cache_.begin()),
                      std::make_move_iterator(cache_.end()));
  cache_.clear();
  cached_bytes_.clear();
  return ops;
}

void WebKitMseRelay::OnAddId(const std::string& id,
                             const std::string& content_type,
                             const std::string& codecs) {
  Send(AddSourceBuffer{id, content_type, codecs});
}

void WebKitMseRelay::OnUnsupportedSourceBuffer(const std::string& id) {
  // WebCodecs chunks (or the HLS demuxer's auto-detected parsers) can't be
  // replayed as bytes; the player will fail on this id.
  LOG(ERROR) << "WebKit player: SourceBuffer " << id << " can't be relayed";
}

void WebKitMseRelay::OnRemoveId(const std::string& id) {
  pending_bytes_.erase(id);
  Send(RemoveSourceBuffer{id});
}

void WebKitMseRelay::OnAppendToParseBuffer(const std::string& id,
                                           base::span<const uint8_t> data) {
  std::vector<uint8_t>& pending = pending_bytes_[id];
  pending.insert(pending.end(), data.begin(), data.end());
}

void WebKitMseRelay::OnRunSegmentParserLoop(
    const std::string& id,
    base::TimeDelta append_window_start,
    base::TimeDelta append_window_end,
    base::TimeDelta timestamp_offset) {
  // Blink may run the loop several times for one append; the bytes go with
  // the first run, which has the offset the page set (later runs see what
  // parsing made of it, which WebKit works out itself).
  auto it = pending_bytes_.find(id);
  if (it == pending_bytes_.end() || it->second.empty()) {
    return;
  }
  std::vector<uint8_t> data = std::move(it->second);
  pending_bytes_.erase(it);
  Send(Append{id, std::move(data), append_window_start, append_window_end,
              timestamp_offset});
}

void WebKitMseRelay::OnResetParserState(const std::string& id) {
  pending_bytes_.erase(id);
  Send(ResetParserState{id});
}

void WebKitMseRelay::OnRemove(const std::string& id,
                              base::TimeDelta start,
                              base::TimeDelta end) {
  Send(Remove{id, start, end});
}

void WebKitMseRelay::OnEvicted(const std::string& id,
                               const media::Ranges<base::TimeDelta>& before,
                               const media::Ranges<base::TimeDelta>& after) {
  // What Chromium dropped, WebKit drops too, so it never holds less than the
  // page thinks is buffered (it may hold more until then).
  for (const auto& [start, end] : Removed(before, after)) {
    Send(Remove{id, start, end});
  }
}

void WebKitMseRelay::OnChangeType(const std::string& id,
                                  const std::string& content_type,
                                  const std::string& codecs) {
  Send(ChangeType{id, content_type, codecs});
}

void WebKitMseRelay::OnSetSequenceMode(const std::string& id,
                                       bool sequence_mode) {
  Send(SetSequenceMode{id, sequence_mode});
}

void WebKitMseRelay::OnSetGroupStartTimestamp(const std::string& id,
                                              base::TimeDelta timestamp) {
  Send(SetGroupStartTimestamp{id, timestamp});
}

void WebKitMseRelay::OnSetDuration(double duration) {
  Send(SetDuration{duration});
}

void WebKitMseRelay::OnMarkEndOfStream(bool error) {
  Send(MarkEndOfStream{error});
}

void WebKitMseRelay::OnUnmarkEndOfStream() {
  Send(UnmarkEndOfStream{});
}

}  // namespace compass::webkit
