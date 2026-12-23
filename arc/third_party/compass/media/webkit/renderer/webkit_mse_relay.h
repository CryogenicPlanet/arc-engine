// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_MSE_RELAY_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_MSE_RELAY_H_

#include <deque>
#include <map>
#include <optional>
#include <memory>
#include <string>
#include <variant>
#include <vector>

#include "base/containers/span.h"
#include "base/functional/callback.h"
#include "base/memory/scoped_refptr.h"
#include "base/memory/weak_ptr.h"
#include "base/synchronization/lock.h"
#include "base/task/sequenced_task_runner.h"
#include "base/thread_annotations.h"
#include "base/threading/sequence_bound.h"
#include "base/time/time.h"
#include "base/unguessable_token.h"
#include "arc/third_party/compass/media/webkit/public/mojom/webkit_player.mojom.h"
#include "media/filters/chunk_demuxer.h"
#include "mojo/public/cpp/bindings/pending_remote.h"

namespace compass::webkit {

// What a WebKitRenderer hears from its player (media thread).
class WebKitPlayerObserver {
 public:
  virtual ~WebKitPlayerObserver() = default;
  virtual void OnPlayerReady(const base::UnguessableToken& overlay_plane_id) = 0;
  virtual void OnPlayerState(const mojom::WebKitPlayerState& state) = 0;
  virtual void OnPlayerEnded() = 0;
  virtual void OnPlayerError(const std::string& message) = 0;
  // A playlist needs a key (WebKitUrlDemuxer): Safari's "webkitneedkey" data.
  virtual void OnPlayerEncrypted(const std::vector<uint8_t>& init_data) {}
};

// One per ChunkDemuxer (it owns it), in pages whose MSE players go to WebKit
//. It sees every MSE
// operation on the thread that makes it (Blink's main thread, or an MSE
// worker's) and keeps them until a WebKitRenderer attaches; from then on
// they go to the WebKit player as they come, through a connection on the
// media thread that outlives renderers (the pipeline makes a new renderer
// after each suspend).
class WebKitMseRelay : public media::ChunkDemuxerObserver {
 public:
  // How much appended data is kept per SourceBuffer before a renderer
  // attaches; past it, the oldest media appends are dropped (the latest init
  // segment never is, but it isn't told apart: the first append is kept).
  static constexpr size_t kMaxCachedBytesPerSourceBuffer = 64 * 1024 * 1024;

  WebKitMseRelay();
  WebKitMseRelay(const WebKitMseRelay&) = delete;
  WebKitMseRelay& operator=(const WebKitMseRelay&) = delete;
  ~WebKitMseRelay() override;

  // The relay of the demuxer a renderer plays, or null.
  static WebKitMseRelay* FromChunkDemuxer(media::ChunkDemuxer* demuxer);

  // Called by a WebKitRenderer on the media thread. The first call creates
  // the player (with `factory`, bound on any sequence; in the WKWebView of
  // FairPlay CDM `cdm_id`, if given) and replays what was kept; later calls
  // (a renderer after a suspend) only change the observer, which is called
  // on `media_task_runner`.
  void Attach(scoped_refptr<base::SequencedTaskRunner> media_task_runner,
              mojo::PendingRemote<mojom::WebKitPlayerFactory> factory,
              base::WeakPtr<WebKitPlayerObserver> observer,
              std::optional<base::UnguessableToken> cdm_id);

  // Playback control from the renderer (media thread, once attached).
  void SetRate(double rate);
  void Seek(base::TimeDelta time, base::OnceClosure done);
  void SetVolume(float volume);
  void SetCdm(const base::UnguessableToken& cdm_id);

  // Makes this the relay of a player that plays an HLS playlist itself
  // (WebKitUrlDemuxer's). Before Attach().
  void LoadPlaylist(std::string playlist);

  // media::ChunkDemuxerObserver:
  void OnAddId(const std::string& id,
               const std::string& content_type,
               const std::string& codecs) override;
  void OnUnsupportedSourceBuffer(const std::string& id) override;
  void OnRemoveId(const std::string& id) override;
  void OnAppendToParseBuffer(const std::string& id,
                             base::span<const uint8_t> data) override;
  void OnRunSegmentParserLoop(const std::string& id,
                              base::TimeDelta append_window_start,
                              base::TimeDelta append_window_end,
                              base::TimeDelta timestamp_offset) override;
  void OnResetParserState(const std::string& id) override;
  void OnRemove(const std::string& id,
                base::TimeDelta start,
                base::TimeDelta end) override;
  void OnEvicted(const std::string& id,
                 const media::Ranges<base::TimeDelta>& before,
                 const media::Ranges<base::TimeDelta>& after) override;
  void OnChangeType(const std::string& id,
                    const std::string& content_type,
                    const std::string& codecs) override;
  void OnSetSequenceMode(const std::string& id, bool sequence_mode) override;
  void OnSetGroupStartTimestamp(const std::string& id,
                                base::TimeDelta timestamp) override;
  void OnSetDuration(double duration) override;
  void OnMarkEndOfStream(bool error) override;
  void OnUnmarkEndOfStream() override;

  // What's kept for a SourceBuffer, for tests.
  size_t cached_bytes_for_testing(const std::string& id) const;

  // One MSE operation, as the player gets it.
  struct AddSourceBuffer {
    std::string id, content_type, codecs;
  };
  struct RemoveSourceBuffer {
    std::string id;
  };
  struct Append {
    std::string id;
    std::vector<uint8_t> data;
    base::TimeDelta window_start, window_end, timestamp_offset;
  };
  struct ResetParserState {
    std::string id;
  };
  struct Remove {
    std::string id;
    base::TimeDelta start, end;
  };
  struct ChangeType {
    std::string id, content_type, codecs;
  };
  struct SetSequenceMode {
    std::string id;
    bool sequence_mode;
  };
  struct SetGroupStartTimestamp {
    std::string id;
    base::TimeDelta timestamp;
  };
  struct SetDuration {
    double duration;
  };
  struct MarkEndOfStream {
    bool error;
  };
  struct UnmarkEndOfStream {};
  struct Playlist {
    std::string text;
  };
  using Op = std::variant<AddSourceBuffer,
                          RemoveSourceBuffer,
                          Append,
                          ResetParserState,
                          Remove,
                          ChangeType,
                          SetSequenceMode,
                          SetGroupStartTimestamp,
                          SetDuration,
                          MarkEndOfStream,
                          UnmarkEndOfStream,
                          Playlist>;

  // The ops kept so far, for tests.
  std::vector<Op> TakeCachedOpsForTesting();

 private:
  class Connection;

  void Send(Op op);
  // Drops the oldest appends of `id` (after its first) while over the bound.
  void TrimCache(const std::string& id) EXCLUSIVE_LOCKS_REQUIRED(lock_);

  mutable base::Lock lock_;
  bool attached_ GUARDED_BY(lock_) = false;
  // Set by LoadPlaylist().
  bool for_playlist_ GUARDED_BY(lock_) = false;
  // Before Attach(): the ops, in order, and the bytes they hold per id.
  std::deque<Op> cache_ GUARDED_BY(lock_);
  std::map<std::string, size_t> cached_bytes_ GUARDED_BY(lock_);
  // After Attach(): the player, on the media thread.
  base::SequenceBound<Connection> connection_ GUARDED_BY(lock_);

  // appendBuffer()'s bytes, until the parser loop runs with the append
  // window and offset in force (main thread only).
  std::map<std::string, std::vector<uint8_t>> pending_bytes_;
};

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_WEBKIT_MSE_RELAY_H_
