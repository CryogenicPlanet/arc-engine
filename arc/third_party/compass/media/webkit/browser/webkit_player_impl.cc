// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/browser/webkit_player_impl.h"

#include <cmath>
#include <cstdint>
#include <limits>
#include <optional>
#include <set>
#include <utility>
#include <vector>

#include "arc/third_party/compass/media/webkit/browser/webkit_playlist.h"
#include "base/base64.h"
#include "base/containers/span.h"
#include "base/functional/bind.h"
#include "base/memory/weak_ptr.h"
#include "base/task/sequenced_task_runner.h"
#include "ui/gfx/geometry/size.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_user_data.h"

namespace compass::webkit {

namespace {

// Seconds for the page; Infinity and NaN as strings, which the page turns
// back into numbers (webkit_player.html's time()).
base::Value Seconds(double seconds) {
  if (std::isnan(seconds)) {
    return base::Value("NaN");
  }
  if (std::isinf(seconds)) {
    return base::Value(seconds > 0 ? "Infinity" : "-Infinity");
  }
  return base::Value(seconds);
}

base::Value Seconds(base::TimeDelta time) {
  if (time.is_max()) {
    return base::Value("Infinity");
  }
  if (time.is_min()) {
    return base::Value("-Infinity");
  }
  return Seconds(time.InSecondsF());
}

}  // namespace

WebKitPlayerImpl::WebKitPlayerImpl(
    scoped_refptr<WebKitPlayerPage> page,
    mojo::PendingReceiver<mojom::WebKitPlayer> receiver,
    mojo::PendingRemote<mojom::WebKitPlayerClient> client,
    const std::optional<base::UnguessableToken>& cdm_id,
    content::WebContents* web_contents,
    base::OnceClosure on_disconnect,
    base::OnceClosure on_failed,
    base::RepeatingCallback<void(bool plays)> on_playlist,
    const GURL& playlist_page)
    : content::WebContentsObserver(web_contents),
      page_(std::move(page)),
      receiver_(this, std::move(receiver)),
      client_(std::move(client)),
      on_failed_(std::move(on_failed)),
      on_playlist_(std::move(on_playlist)),
      playlist_page_(playlist_page) {
  receiver_.set_disconnect_handler(std::move(on_disconnect));
  if (on_playlist_ && page_->player() && page_->player()->IsBusy()) {
    page_->Wait(this);
    return;
  }
  TakePage();
  if (cdm_id) {
    SetCdm(*cdm_id);
  }
}

void WebKitPlayerImpl::TakePage() {
  WebKitPlayerPage::Client* before = page_->player();
  page_->set_player(this);
  page_taken_ = false;
  if (before) {
    page_->Reset();
    before->OnPageTaken();
  }
  if (on_playlist_) {
    StartLoading();
    page_->OfferIn(kMayLoad);
  }
  if (volume_) {
    SetVolume(*volume_);
  }
  // The page's video may be muted from a player before.
  DidUpdateAudioMutingState(web_contents() && web_contents()->IsAudioMuted());
}

void WebKitPlayerImpl::StartLoading() {
  loading_ = base::TimeTicks::Now();
  load_timer_.Start(FROM_HERE, kMayLoad, this,
                    &WebKitPlayerImpl::OnLoadingTooLong);
}

void WebKitPlayerImpl::OnLoadingTooLong() {
  if (!HasPage() || loading_.is_null()) {
    return;
  }
  // One that is only for later may take its time, but not keep the page.
  if (rate_ == 0) {
    page_->Offer();
    return;
  }
  // Nor may it start after all, once its element has the error.
  page_->Reset();
  OnPlaylistError("it didn't load in time");
  ReportPlaylistFailed();
}

void WebKitPlayerImpl::OnPlaylistError(const std::string& message) {
  loading_ = base::TimeTicks();
  erred_ = true;
  SetAudible(false);
  page_->OfferIn(base::TimeDelta());
  client_->OnError(message);
}

bool WebKitPlayerImpl::IsBusy() const {
  // The seek back to where it was belongs to its loading, which has a limit.
  const bool seeking = seeks_.size() > seeks_.count(resume_seek_);
  return HasPage() && !ended_ && !erred_ &&
         (rate_ > 0 || seeking ||
          (!loading_.is_null() &&
           base::TimeTicks::Now() - loading_ < kMayLoad) ||
          (!stopped_.is_null() &&
           base::TimeTicks::Now() - stopped_ < kStaysBusy));
}

void WebKitPlayerImpl::OnPageTaken() {
  SetAudible(false);
  page_taken_ = true;
  if (!on_playlist_) {
    return;
  }
  if (erred_) {
    // Its element knows.
  } else if (ready_state_ && (rate_ == 0 || ended_)) {
    // Paused, or at its end, where Chromium sets the rate to 0 a moment later:
    // it takes the page back when it plays.
    SendPaused();
  } else {
    // It would never finish loading, or stop without a word.
    client_->OnError("another player took the page");
  }
  // The page doesn't answer these any more.
  for (auto& [seq, callback] : std::exchange(seeks_, {})) {
    std::move(callback).Run();
  }
}

void WebKitPlayerImpl::SendPaused() {
  auto state = ready_state_.Clone();
  state->media_time = base::Seconds(playlist_time_);
  state->rate = 0;
  client_->OnStateChange(std::move(state));
}

bool WebKitPlayerImpl::TakePageBack() {
  if (erred_) {
    return false;
  }
  if (!ready_state_ || page_->is_gone()) {
    client_->OnError("another player took the page");
    return false;
  }
  TakePage();
  LoadCheckedPlaylist();
  resume_seek_ = next_seek_;
  Seek(base::Seconds(playlist_time_), base::DoNothing());
  return true;
}

void WebKitPlayerImpl::OnPageFree() {
  TakePage();
  LoadCheckedPlaylist();
}

void WebKitPlayerImpl::DidUpdateAudioMutingState(bool muted) {
  Relay(base::DictValue().Set("op", "muted").Set("muted", muted));
}

namespace {

// The tab's one audible registration (WebContents::MarkAudible()) while any
// of its WebKit players is audible. Players come and go in any order (a
// site's next MediaSource, a document's), so they never hold a registration
// themselves; changes apply in a task of their own, outside the audio
// monitor's notifications; and it goes before the tab's monitor does.
class AudibleTab : public content::WebContentsObserver,
                   public content::WebContentsUserData<AudibleTab> {
 public:
  ~AudibleTab() override = default;

  void Set(const void* player, bool audible) {
    const auto key = reinterpret_cast<uintptr_t>(player);
    if (audible) {
      players_.insert(key);
    } else {
      players_.erase(key);
    }
    if (!pending_) {
      pending_ = true;
      base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE,
          base::BindOnce(&AudibleTab::Apply, weak_factory_.GetWeakPtr()));
    }
  }

 private:
  explicit AudibleTab(content::WebContents* contents)
      : content::WebContentsObserver(contents),
        content::WebContentsUserData<AudibleTab>(*contents) {}
  friend class content::WebContentsUserData<AudibleTab>;
  WEB_CONTENTS_USER_DATA_KEY_DECL();

  void Apply() {
    pending_ = false;
    if (players_.empty() || !web_contents()) {
      registration_.RunAndReset();
    } else if (!registration_) {
      registration_ = web_contents()->MarkAudible();
    }
  }

  // content::WebContentsObserver:
  void WebContentsDestroyed() override {
    players_.clear();
    registration_.RunAndReset();
  }

  // The audible players, by address: only compared, never followed.
  std::set<uintptr_t> players_;
  bool pending_ = false;
  base::ScopedClosureRunner registration_;
  base::WeakPtrFactory<AudibleTab> weak_factory_{this};
};

WEB_CONTENTS_USER_DATA_KEY_IMPL(AudibleTab);

}  // namespace

void WebKitPlayerImpl::WebContentsDestroyed() {
  audible_ = false;
}

void WebKitPlayerImpl::SetAudible(bool audible) {
  audible = audible && HasPage();
  if (audible == audible_ || !web_contents()) {
    return;
  }
  audible_ = audible;
  AudibleTab::CreateForWebContents(web_contents());
  AudibleTab::FromWebContents(web_contents())->Set(this, audible);
}

WebKitPlayerImpl::~WebKitPlayerImpl() {
  SetAudible(false);
  page_->StopWaiting(this);
  for (auto& [seq, callback] : seeks_) {
    std::move(callback).Run();
  }
  if (HasPage()) {
    page_->set_player(nullptr);
    // The page outlives its player (its CDMs keep it): empty the video
    // element for the next.
    page_->Reset();
    page_->OfferIn(base::TimeDelta());
  }
}

void WebKitPlayerImpl::SetCdm(const base::UnguessableToken& cdm_id) {
  // The page only knows its own document's CDMs; any other id leaves the
  // video without keys.
  Relay(base::DictValue().Set("op", "cdm.attach").Set("cdm",
                                                      cdm_id.ToString()));
}

void WebKitPlayerImpl::LoadPlaylist(mojo_base::BigBuffer playlist) {
  std::optional<std::string> checked;
  if (on_playlist_ && playlist.size() <= kMaxPlaylistBytes) {
    // A copy: the page's process can still change a buffer that it shares.
    const std::string text(base::as_string_view(playlist));
    checked = CheckPlaylist(text, playlist_page_);
  }
  if (!checked) {
    loading_ = base::TimeTicks();
    // Our own check refused what the site wrote, so its next track would fail
    // too: the embedder shows the site another way right now. But not while
    // another track has the page: then this is one for later, and the site
    // moves once it's that one's turn.
    if (on_playlist_ && HasPage()) {
      Fail("a playlist that isn't allowed");
      return;
    }
    page_->StopWaiting(this);
    client_->OnError("a playlist that isn't allowed");
    ReportPlaylistFailed();
    return;
  }
  playlist_url_ = "data:application/vnd.apple.mpegurl;base64," +
                  base::Base64Encode(*checked);
  LoadCheckedPlaylist();
}

void WebKitPlayerImpl::LoadCheckedPlaylist() {
  if (HasPage() && !playlist_url_.empty()) {
    auto load = base::DictValue().Set("op", "load").Set("url", playlist_url_);
    if (loaded_generation_) {
      load.Set("before", *loaded_generation_);
    }
    loaded_generation_ = page_->generation();
    Relay(std::move(load));
  }
}

void WebKitPlayerImpl::ReportPlaylistFailed() {
  if (on_playlist_ && !playlist_failed_) {
    playlist_failed_ = true;
    on_playlist_.Run(false);
  }
}

void WebKitPlayerImpl::OnPageGone() {
  SetAudible(false);
  Fail("WebKit's web content process ended");
}

void WebKitPlayerImpl::Fail(const std::string& message) {
  client_->OnError(message);
  if (on_failed_) {
    std::move(on_failed_).Run();
  }
}

void WebKitPlayerImpl::OnPageMessage(const std::string& op,
                                     const base::DictValue& message) {
  if (!HasPage() || erred_) {
    return;
  }
  if (op == "state") {
    auto state = mojom::WebKitPlayerState::New();
    state->media_time =
        base::Seconds(message.FindDouble("time").value_or(0));
    state->rate = message.FindDouble("rate").value_or(0);
    state->have_enough = message.FindBool("haveEnough").value_or(false);
    state->natural_size =
        gfx::Size(static_cast<int>(message.FindDouble("width").value_or(0)),
                  static_cast<int>(message.FindDouble("height").value_or(0)));
    state->total_video_frames = static_cast<uint32_t>(
        message.FindDouble("totalFrames").value_or(0));
    state->dropped_video_frames = static_cast<uint32_t>(
        message.FindDouble("droppedFrames").value_or(0));
    // A number, or "NaN" or "Infinity", which JSON doesn't have.
    state->duration = message.FindDouble("duration").value_or(
        std::numeric_limits<double>::quiet_NaN());
    if (const std::string* duration = message.FindString("duration");
        duration && *duration == "Infinity") {
      state->duration = std::numeric_limits<double>::infinity();
    }
    if (seeks_.contains(resume_seek_)) {
      // The playlist starts over, but the element is still where it was.
      state->media_time = base::Seconds(playlist_time_);
      state->rate = 0;
      state->have_enough = false;
    }
    // Seeks jump further.
    const double moved = state->media_time.InSecondsF() - playlist_time_;
    playlist_time_ = state->media_time.InSecondsF();
    if (on_playlist_ && state->have_enough) {
      ready_state_ = state.Clone();
    }
    if (on_playlist_ && state->rate > 0 && moved > 0 && moved < 2) {
      playlist_played_ += moved;
      if (playlist_played_ > kPlaylistPlays) {
        on_playlist_.Run(true);
      }
    }
    if (state->have_enough && !loading_.is_null()) {
      loading_ = base::TimeTicks();
      // Its play() comes now, if it does.
      stopped_ = base::TimeTicks::Now();
      page_->OfferIn(kStaysBusy);
    }
    SetAudible(message.FindBool("audible").value_or(false));
    client_->OnStateChange(std::move(state));
  } else if (op == "seeked") {
    auto it =
        seeks_.find(static_cast<int>(message.FindDouble("seq").value_or(-1)));
    if (it != seeks_.end()) {
      SeekCallback callback = std::move(it->second);
      seeks_.erase(it);
      std::move(callback).Run();
      // Chromium sets the rate again now, if it was playing.
      stopped_ = base::TimeTicks::Now();
      page_->OfferIn(kStaysBusy);
    }
  } else if (op == "encrypted") {
    const std::string* data = message.FindString("data");
    std::optional<std::vector<uint8_t>> bytes =
        data ? base::Base64Decode(*data) : std::nullopt;
    if (bytes && !bytes->empty()) {
      client_->OnEncrypted(std::move(*bytes));
    }
  } else if (op == "ended") {
    client_->OnEnded();
    if (on_playlist_) {
      on_playlist_.Run(true);
    }
    ended_ = true;
    page_->Offer();
  } else if (op == "error") {
    const std::string* text = message.FindString("message");
    if (!on_playlist_) {
      Fail(text ? *text : "error");
      return;
    }
    OnPlaylistError(text ? *text : "error");
    if (!message.FindBool("network").value_or(false)) {
      ReportPlaylistFailed();
    }
  }
}

void WebKitPlayerImpl::AddSourceBuffer(const std::string& id,
                                       const std::string& content_type,
                                       const std::string& codecs) {
  Relay(base::DictValue()
            .Set("op", "add")
            .Set("id", id)
            .Set("type", content_type)
            .Set("codecs", codecs));
}

void WebKitPlayerImpl::RemoveSourceBuffer(const std::string& id) {
  Relay(base::DictValue().Set("op", "removeBuffer").Set("id", id));
}

void WebKitPlayerImpl::Append(const std::string& id,
                              mojo_base::BigBuffer data,
                              base::TimeDelta append_window_start,
                              base::TimeDelta append_window_end,
                              base::TimeDelta timestamp_offset) {
  // Nothing would fetch it.
  if (!HasPage() || page_->is_gone()) {
    return;
  }
  int chunk = page_->AddChunk(data);
  Relay(base::DictValue()
            .Set("op", "append")
            .Set("id", id)
            .Set("chunk", chunk)
            .Set("windowStart", Seconds(append_window_start))
            .Set("windowEnd", Seconds(append_window_end))
            .Set("offset", Seconds(timestamp_offset)));
}

void WebKitPlayerImpl::ResetParserState(const std::string& id) {
  Relay(base::DictValue().Set("op", "abort").Set("id", id));
}

void WebKitPlayerImpl::Remove(const std::string& id,
                              base::TimeDelta start,
                              base::TimeDelta end) {
  Relay(base::DictValue()
            .Set("op", "remove")
            .Set("id", id)
            .Set("start", Seconds(start))
            .Set("end", Seconds(end)));
}

void WebKitPlayerImpl::ChangeType(const std::string& id,
                                  const std::string& content_type,
                                  const std::string& codecs) {
  Relay(base::DictValue()
            .Set("op", "changeType")
            .Set("id", id)
            .Set("type", content_type)
            .Set("codecs", codecs));
}

void WebKitPlayerImpl::SetSequenceMode(const std::string& id,
                                       bool sequence_mode) {
  Relay(base::DictValue()
            .Set("op", "mode")
            .Set("id", id)
            .Set("sequence", sequence_mode));
}

void WebKitPlayerImpl::SetGroupStartTimestamp(const std::string& id,
                                              base::TimeDelta timestamp) {
  Relay(base::DictValue()
            .Set("op", "groupStart")
            .Set("id", id)
            .Set("time", Seconds(timestamp)));
}

void WebKitPlayerImpl::SetDuration(double duration) {
  Relay(base::DictValue().Set("op", "duration").Set("duration",
                                                     Seconds(duration)));
}

void WebKitPlayerImpl::MarkEndOfStream(bool error) {
  Relay(base::DictValue().Set("op", "endOfStream").Set("error", error));
}

void WebKitPlayerImpl::UnmarkEndOfStream() {
  // WebKit reopens an ended MediaSource itself on the next append or
  // remove, as Chromium's does.
}

void WebKitPlayerImpl::SetRate(double rate) {
  if (page_taken_ && on_playlist_ && rate > 0 && !TakePageBack()) {
    return;
  }
  if (rate == 0 && rate_ > 0) {
    stopped_ = base::TimeTicks::Now();
    page_->OfferIn(kStaysBusy);
  }
  if (rate > 0 && rate_ == 0 && !loading_.is_null()) {
    // It was loading for later; from now on someone waits for it.
    StartLoading();
  }
  rate_ = rate;
  Relay(base::DictValue().Set("op", "rate").Set("rate", rate));
}

void WebKitPlayerImpl::Seek(base::TimeDelta time, SeekCallback callback) {
  ended_ = false;
  if (on_playlist_) {
    playlist_time_ = time.InSecondsF();
  }
  if (on_playlist_ && page_taken_) {
    if (ready_state_) {
      SendPaused();
    }
    std::move(callback).Run();
    return;
  }
  int seq = next_seek_++;
  seeks_[seq] = std::move(callback);
  Relay(base::DictValue()
            .Set("op", "seek")
            .Set("seq", seq)
            .Set("time", Seconds(time)));
}

void WebKitPlayerImpl::SetVolume(float volume) {
  volume_ = volume;
  Relay(base::DictValue().Set("op", "volume").Set("volume", volume));
}

}  // namespace compass::webkit
