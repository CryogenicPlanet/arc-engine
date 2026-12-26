// Copyright 2026 ArcMod. Frame-local stylesheet injection through Blink.
#include "arc/renderer/render_frame_agent.h"

#include <map>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "arc/common/renderer.mojom.h"
#include "arc/renderer/ad_block_filter.h"
#include "arc/renderer/render_process_agent.h"
#include "base/command_line.h"
#include "base/functional/bind.h"
#include "base/functional/callback_helpers.h"
#include "base/memory/weak_ptr.h"
#include "base/task/sequenced_task_runner.h"
#include "base/time/time.h"
#include "base/supports_user_data.h"
#include "components/subresource_filter/core/common/memory_mapped_ruleset.h"
#include "content/public/renderer/render_frame.h"
#include "content/public/renderer/render_frame_observer.h"
#include "mojo/public/cpp/bindings/associated_receiver_set.h"
#include "mojo/public/cpp/bindings/associated_remote.h"
#include "third_party/blink/public/common/associated_interfaces/associated_interface_registry.h"
#include "third_party/blink/public/platform/scheduler/web_agent_group_scheduler.h"
#include "third_party/blink/public/platform/web_string.h"
#include "third_party/blink/public/platform/web_document_subresource_filter.h"
#include "third_party/blink/public/platform/web_security_origin.h"
#include "third_party/blink/public/web/arc_renderer_policies.h"
#include "third_party/blink/public/web/web_document.h"
#include "third_party/blink/public/web/web_dom_event.h"
#include "third_party/blink/public/web/web_element.h"
#include "third_party/blink/public/web/web_form_control_element.h"
#include "third_party/blink/public/web/web_form_element.h"
#include "third_party/blink/public/web/web_document_loader.h"
#include "third_party/blink/public/web/web_css_origin.h"
#include "third_party/blink/public/web/web_local_frame.h"
#include "third_party/blink/public/web/web_script_source.h"
#include "url/gurl.h"
#include "url/origin.h"
#include "v8/include/v8-isolate.h"

namespace arc {
namespace {
constexpr int kFrameAgentKey = 0;
class RenderFrameAgent;
struct FrameAgentReference final : public base::SupportsUserData::Data {
  explicit FrameAgentReference(base::WeakPtr<RenderFrameAgent> reference)
      : agent(std::move(reference)) {}
  base::WeakPtr<RenderFrameAgent> agent;
};

class RenderFrameAgent final : public content::RenderFrameObserver,
                               public mojom::RenderFrameAgent {
 public:
  explicit RenderFrameAgent(content::RenderFrame* frame)
      : content::RenderFrameObserver(frame) {
    frame->SetUserData(&kFrameAgentKey, std::make_unique<FrameAgentReference>(
                                           weak_ptr_factory_.GetWeakPtr()));
    frame->GetAssociatedInterfaceRegistry()->AddInterface<mojom::RenderFrameAgent>(
        base::BindRepeating(&RenderFrameAgent::Bind, base::Unretained(this)));
    blink::SetArcProtectedMediaCallback(&RenderFrameAgent::OnProtectedMedia);
    InheritInitialPopupEffects(frame->GetWebFrame());
  }

  // One refused license is a failure, unless something plays soon after: players ask for several qualities at once, and
  // some of those may be refused. Once something has played, keys that this screen may not play are such a quality, and
  // giving up is skipping, but a refusal still counts: a trailer may play where the films don't. Closing a session early also happens when someone leaves a video before it starts, so
  // that takes three. (SoundCloud only shows up that way: its player hears the refusal itself, closes the session and
  // tries the next track.) A license that doesn't come can be the network's doing, so then the person is asked. If
  // another session got its key meanwhile, it was for a track that someone skipped.
  static void OnProtectedMedia(blink::WebLocalFrame* web_frame,
                               const blink::WebString& key_system,
                               blink::ArcProtectedMediaEvent event) {
    auto* frame = content::RenderFrame::FromWebFrame(web_frame);
    auto* reference = frame ? static_cast<FrameAgentReference*>(frame->GetUserData(&kFrameAgentKey)) : nullptr;
    if (!reference || !reference->agent) {
      return;
    }
    RenderFrameAgent& agent = *reference->agent;
    if (!agent.host_) {
      return;
    }
    if (event == blink::ArcProtectedMediaEvent::kUsableKey) {
      ++agent.media_usable_keys_;
      agent.media_last_usable_key_ = base::TimeTicks::Now();
      if (!agent.media_played_) {
        agent.media_played_ = true;
        agent.host_->ProtectedMediaPlayed(key_system.Utf8());
      }
      return;
    }
    const bool unanswered = event == blink::ArcProtectedMediaEvent::kUnanswered;
    if (unanswered && base::TimeTicks::Now() - agent.media_last_usable_key_ < base::Seconds(10)) {
      return;
    }
    if (agent.media_played_ && !unanswered && event != blink::ArcProtectedMediaEvent::kRefused) {
      return;
    }
    const bool closed = event == blink::ArcProtectedMediaEvent::kClosedUnanswered;
    const bool gave_up = closed || unanswered;
    if (agent.media_failure_pending_ || (closed && ++agent.media_unanswered_ < 3)) {
      return;
    }
    agent.media_failure_pending_ = true;
    // Another quality's license may still be on its way.
    base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
        FROM_HERE,
        base::BindOnce(&RenderFrameAgent::ReportProtectedMediaFailure, reference->agent, agent.document_number_,
                       agent.media_usable_keys_, key_system.Utf8(), gave_up),
        base::Seconds(3));
  }

  void ReportProtectedMediaFailure(int document_number, int usable_keys, const std::string& key_system, bool gave_up) {
    if (document_number != document_number_) {
      return;
    }
    if (usable_keys != media_usable_keys_) {
      media_failure_pending_ = false;  // it plays after all; a later refusal is a new one
    } else if (host_) {
      host_->ProtectedMediaFailed(key_system, gave_up);
    }
  }

  void InsertStylesheet(const std::string& identifier,
                        const std::string& stylesheet) override {
    auto document = render_frame()->GetWebFrame()->GetDocument();
    if (document.IsNull()) {
      return;
    }
    auto it = stylesheets_.find(identifier);
    // Blink permits several sheets with the same key: reusing the key alone
    // would accumulate rules, and a later removal would leave old rules active.
    if (it != stylesheets_.end()) {
      document.RemoveInsertedStyleSheet(it->second, blink::WebCssOrigin::kUser);
    }
    auto key = document.InsertStyleSheet(blink::WebString::FromUtf8(stylesheet), nullptr,
                                        blink::WebCssOrigin::kUser,
                                        blink::BackForwardCacheAware::kAllow);
    stylesheets_.insert_or_assign(identifier, std::move(key));
  }

  void RemoveStylesheet(const std::string& identifier) override {
    auto it = stylesheets_.find(identifier);
    if (it == stylesheets_.end()) {
      return;
    }
    auto document = render_frame()->GetWebFrame()->GetDocument();
    if (!document.IsNull()) {
      document.RemoveInsertedStyleSheet(it->second, blink::WebCssOrigin::kUser);
    }
    stylesheets_.erase(it);
  }

  void ConfigureAdBlock(base::File, bool, const std::vector<std::string>&,
                        uint64_t, uint64_t,
                        mojo::PendingAssociatedRemote<mojom::RendererHost> host) override {
    host_.reset();
    host_.Bind(std::move(host));
  }

  void GetAdBlockDebugInfo(const std::string& url,
                           GetAdBlockDebugInfoCallback callback) override {
    const GURL parsed(url);
    auto result = EvaluateProcessAdBlockCosmetics(parsed, url::Origin::Create(parsed));
    std::move(callback).Run("/* Result: " + result.state + " */\n/ * CSS: */\n" + result.css);
  }

  void SetRendererHost(mojo::PendingAssociatedRemote<mojom::RendererHost> host,
                       SetRendererHostCallback callback) override {
    host_.reset();
    host_.Bind(std::move(host));
    std::move(callback).Run();
  }

  // Arc's engine stores these in renderer-process globals, not per frame or per navigation.
  void SetSkipUserActivationForPiP(bool enabled) override {
    blink::SetArcSkipUserActivationForPictureInPicture(enabled);
  }
  void SetIgnoreDisablePiPAttribute(bool enabled) override {
    blink::SetArcIgnoreDisablePictureInPictureAttribute(enabled);
  }

  void AdBlockConfigurationChanged() {
    InstallAdBlockFilter();
    ApplyAdBlockCosmetics();
  }

  void ConfigureEffects(mojom::HostEffectsConfigurationPtr configuration) override {
    effects_ = std::move(configuration);
  }

  // window.open() can write the initial document synchronously, before the
  // browser can send anything. Reuse only a local top-level opener's already
  // selected rule. The popup must still match its host before applying it.
  void InheritInitialPopupEffects(blink::WebLocalFrame* frame) {
    if (frame->IsProvisional() || !frame->IsOutermostMainFrame()) {
      return;
    }
    auto* opener = frame->Opener();
    auto* loader = frame->GetDocumentLoader();
    if (!opener || !opener->IsWebLocalFrame() || !opener->IsOutermostMainFrame() ||
        !loader || loader->HasLoadedNonInitialEmptyDocument()) {
      return;
    }
    auto* local = opener->ToWebLocalFrame();
    auto* source = content::RenderFrame::FromWebFrame(local);
    auto* reference = source ? static_cast<FrameAgentReference*>(source->GetUserData(&kFrameAgentKey)) : nullptr;
    if (!reference || !reference->agent || !reference->agent->effects_ ||
        local->GetDocument().IsNull()) {
      return;
    }
    const GURL url(local->GetDocument().Url());
    const auto& rule = reference->agent->effects_;
    if (url.SchemeIsHTTPOrHTTPS() && url.host() == rule->host) {
      ConfigureEffects(rule.Clone());
    }
  }

  void ApplyAdBlockCosmetics() {
    auto* frame = render_frame()->GetWebFrame();
    auto document = frame->GetDocument();
    if (document.IsNull()) {
      return;
    }
    auto result = EvaluateProcessAdBlockCosmetics(GURL(document.Url()), frame->GetSecurityOrigin());
    // The original cosmetic helper uses literal identifier "blocklist" in the
    // same frame-local user sheet map used by direct CSS and profile Boosts.
    if (!result.css.empty()) {
      InsertStylesheet("blocklist", result.css);
    } else {
      RemoveStylesheet("blocklist");
    }
  }

  void ApplyEffectsAtDocumentStart() {
    // document.open() can create another root, and a javascript: result
    // can replace the document, both without another browser commit.
    if (!effects_ || !render_frame()->IsMainFrame()) {
      return;
    }
    auto* frame = render_frame()->GetWebFrame();
    auto document = frame->GetDocument();
    if (document.IsNull()) {
      return;
    }
    const GURL url(document.Url());
    const url::Origin origin = frame->GetSecurityOrigin();
    if (!url.SchemeIsHTTPOrHTTPS() || !origin.IsSameOriginWith(url) ||
        origin.host() != effects_->host) {
      return;
    }
    // A script may reenter and replace the frame's configuration.
    auto selected = effects_.Clone();
    for (const auto& source : selected->stylesheets) {
      // Direct CSS and profile Boosts use the same original frame-local helper
      // and identifier map (0x43a9608), including replacement/removal collisions.
      InsertStylesheet(source->identifier, source->source);
    }
    auto weak = weak_ptr_factory_.GetWeakPtr();
    const int document_number = document_number_;
    for (const auto& source : selected->scripts) {
      frame->ExecuteScriptInIsolatedWorld(
          6, blink::WebScriptSource(blink::WebString::FromUtf8(source->source),
                                   blink::WebURL(GURL("arc://effect/" + source->identifier))),
          blink::BackForwardCacheAware::kAllow);
      if (!weak || weak->document_number_ != document_number) {
        return;
      }
    }
  }

  void DidCreateNewDocument() override {
    form_changed_ = false;
    changed_form_.reset();
    media_played_ = false;
    media_failure_pending_ = false;
    ++document_number_;
    media_unanswered_ = 0;
    media_usable_keys_ = 0;
    media_last_usable_key_ = base::TimeTicks();
    stylesheets_.clear();
    installed_ad_block_filter_ = false;
    installed_filter_ruleset_.reset();
    InstallAdBlockFilter();
  }
  void OnDestruct() override { delete this; }

  void WillSubmitForm(const blink::WebFormElement& form) override {
    if (changed_form_ == form.GetDomNodeId() && host_.is_bound()) {
      form_changed_ = false;  // so the next change counts again: Back can bring this very document back
      host_->ChangedFormSent();
    }
  }

  // Arc's engine reports the focused field and each input/click on the page (ArcWebContents field state and
  // inputEvent). Listeners live on the current document and go with it.
  void DidCreateDocumentElement() override {
    input_listeners_.clear();
    last_focus_ = {false, false};
    blink::WebDocument document = render_frame()->GetWebFrame()->GetDocument();
    if (document.IsNull()) {
      return;
    }
    input_listeners_.push_back(document.AddEventListener(
        blink::WebNode::EventType::kInput,
        base::BindRepeating(&RenderFrameAgent::OnDOMEvent, weak_ptr_factory_.GetWeakPtr(), true),
        /*use_capture=*/true));
    input_listeners_.push_back(document.AddEventListener(
        blink::WebNode::EventType::kClick,
        base::BindRepeating(&RenderFrameAgent::OnDOMEvent, weak_ptr_factory_.GetWeakPtr(), false),
        /*use_capture=*/true));
  }

  void FocusedElementChanged(const blink::WebElement& element) override {
    const bool editable = !element.IsNull() && element.IsEditable();
    bool password = false;
    if (editable && element.IsFormControlElement()) {
      password = element.To<blink::WebFormControlElement>().FormControlType() ==
                 blink::mojom::FormControlType::kInputPassword;
    }
    if (last_focus_ == std::make_pair(editable, password) || !host_.is_bound()) {
      return;
    }
    last_focus_ = {editable, password};
    host_->FocusedFieldChanged(editable, password);
  }

 private:
  // The form that sends a field's value, or 0: text outside a form, a field without a name, which isn't sent, or one in a
  // site's shadow root, which isn't seen from here.
  static int FormOf(const blink::WebNode& target) {
    if (!target.IsElementNode() || !target.To<blink::WebElement>().IsFormControlElement()) {
      return 0;
    }
    const blink::WebFormElement form = target.To<blink::WebFormControlElement>().Form();
    return form.IsNull() || target.To<blink::WebElement>().GetAttribute("name").IsEmpty() ? 0 : form.GetDomNodeId();
  }

  void OnDOMEvent(bool is_input, blink::WebDOMEvent event) {
    const blink::WebNode target = event.Target();
    if (target.IsNull() || !host_.is_bound()) {
      return;
    }
    host_->ReportUserInput(target.GetDomNodeId(), is_input);
    // Setting a value from script sends no event, but a script's click() on a box does, and some scripts send their own.
    // Those count only once someone has touched the page: a site's own boxes often work that way. Without a script on the
    // stack it's a person, or an app that types for them. An event from the browser's own video or sound controls comes
    // from that element, and changes no form.
    const bool from_player = target.IsElementNode() &&
        (target.To<blink::WebElement>().HasHTMLTagName("video") || target.To<blink::WebElement>().HasHTMLTagName("audio"));
    blink::WebLocalFrame* frame = render_frame()->GetWebFrame();
    if (!is_input || from_player ||
        (!frame->HasStickyUserActivation() && frame->GetAgentGroupScheduler()->Isolate()->InContext())) {
      return;
    }
    const int form = FormOf(target);
    changed_form_ = changed_form_.value_or(form) == form ? form : 0;
    if (!form_changed_) {
      form_changed_ = true;
      host_->FormChangedByUser();
    }
  }

  void InstallAdBlockFilter() {
    auto* frame = render_frame()->GetWebFrame();
    auto* loader = frame->GetDocumentLoader();
    if (!loader || frame->GetDocument().IsNull()) {
      return;
    }
    auto ruleset = GetProcessAdBlockRuleset();
    if (!ruleset) {
      if (installed_ad_block_filter_ && installed_filter_ruleset_) {
        // Blink requires a non-null filter. Replace the former blocking filter
        // with an allow-all adapter; process rules stay null for NoBlockList.
        loader->SetSubresourceFilter(
            CreateAdBlockFilter(installed_filter_ruleset_, frame->GetSecurityOrigin(),
                               true, base::RepeatingClosure())
                .release());
        installed_ad_block_filter_ = false;
        installed_filter_ruleset_.reset();
      }
      return;
    }
    const url::Origin origin = frame->GetSecurityOrigin();
    const url::Origin top_origin = frame->Top()->GetSecurityOrigin();
    const bool excluded = IsProcessAdBlockOriginExcluded(origin) ||
                          IsProcessAdBlockOriginExcluded(top_origin);
    loader->SetSubresourceFilter(
        CreateAdBlockFilter(ruleset, origin, excluded,
                           base::BindRepeating(&RenderFrameAgent::ReportDisallowedLoad,
                                               weak_ptr_factory_.GetWeakPtr()))
            .release());
    installed_ad_block_filter_ = true;
    installed_filter_ruleset_ = std::move(ruleset);
  }

  void ReportDisallowedLoad() {
    if (host_.is_bound()) {
      host_->ReportDisallowedLoad();
    }
  }

  void Bind(mojo::PendingAssociatedReceiver<mojom::RenderFrameAgent> receiver) {
    receivers_.Add(this, std::move(receiver));
  }
  std::map<std::string, blink::WebStyleSheetKey> stylesheets_;
  mojom::HostEffectsConfigurationPtr effects_;
  scoped_refptr<const subresource_filter::MemoryMappedRuleset> installed_filter_ruleset_;
  bool installed_ad_block_filter_ = false;
  mojo::AssociatedRemote<mojom::RendererHost> host_;
  bool form_changed_ = false;        // reported for the current document, and not sent since
  std::optional<int> changed_form_;  // the one form that was changed, or 0 if there's more to lose than that
  // Protected media on the current document (OnProtectedMedia).
  bool media_played_ = false;
  bool media_failure_pending_ = false;
  int document_number_ = 0;
  int media_unanswered_ = 0;
  int media_usable_keys_ = 0;
  base::TimeTicks media_last_usable_key_;
  std::vector<base::ScopedClosureRunner> input_listeners_;
  std::pair<bool, bool> last_focus_{false, false};
  mojo::AssociatedReceiverSet<mojom::RenderFrameAgent> receivers_;
  base::WeakPtrFactory<RenderFrameAgent> weak_ptr_factory_{this};
};
}  // namespace

void CreateRenderFrameAgent(content::RenderFrame* frame) {
  if (base::CommandLine::ForCurrentProcess()->HasSwitch("arcmod-host-app")) {
    EnsureRenderProcessAgent();
    new RenderFrameAgent(frame);
  }
}

void UpdateFrameAdBlockCosmetics(content::RenderFrame* frame) {
  auto* reference = static_cast<FrameAgentReference*>(frame->GetUserData(&kFrameAgentKey));
  if (reference && reference->agent) {
    reference->agent->ApplyAdBlockCosmetics();
  }
}

void UpdateFrameAdBlockConfiguration(content::RenderFrame* frame) {
  auto* reference = static_cast<FrameAgentReference*>(frame->GetUserData(&kFrameAgentKey));
  if (reference && reference->agent) {
    reference->agent->AdBlockConfigurationChanged();
  }
}

bool RunEffectsAtDocumentStart(content::RenderFrame* frame) {
  auto* reference = static_cast<FrameAgentReference*>(frame->GetUserData(&kFrameAgentKey));
  if (!reference || !reference->agent) {
    return true;
  }
  auto agent = reference->agent;
  agent->ApplyEffectsAtDocumentStart();
  if (!agent) {
    return false;
  }
  agent->ApplyAdBlockCosmetics();
  return static_cast<bool>(agent);
}
}  // namespace arc
