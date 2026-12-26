// Copyright 2026 ArcMod. Asks "Allow remote debugging?" for each program that wants to connect. "Always Allow Claude Code":
// a known program that was allowed for good connects without the question. Only a click there adds one, and only Settings
// removes one.
#include "arc/browser/arc_agent_access.h"

#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <utility>

#include "base/base64.h"
#include "base/command_line.h"
#include "base/containers/span.h"
#include "base/functional/bind.h"
#include "base/functional/callback_helpers.h"
#include "base/memory/raw_ptr.h"
#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "base/strings/strcat.h"
#include "base/strings/utf_string_conversions.h"
#include "base/task/thread_pool.h"
#include "base/values.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/browser_process.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface_iterator.h"
#include "chrome/browser/ui/browser_window/public/desktop_browser_window_capabilities.h"
#include "chrome/browser/ui/navigator/browser_navigator.h"
#include "chrome/browser/ui/navigator/browser_navigator_params.h"
#include "chrome/grit/generated_resources.h"
#include "components/constrained_window/constrained_window_views.h"
#include "components/os_crypt/async/browser/keychain_key_provider.h"
#include "components/os_crypt/async/browser/os_crypt_async.h"
#include "components/os_crypt/common/os_crypt_switches.h"
#include "components/prefs/pref_service.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/devtools_manager_delegate.h"
#include "crypto/hash.h"
#include "crypto/hmac.h"
#include "net/base/ip_endpoint.h"
#include "ui/base/base_window.h"
#include "ui/base/interaction/element_identifier.h"
#include "ui/base/l10n/l10n_util.h"
#include "ui/base/models/dialog_model.h"
#include "ui/base/models/dialog_model_host.h"
#include "ui/base/page_transition_types.h"
#include "ui/views/bubble/bubble_dialog_model_host.h"
#include "ui/views/controls/link.h"
#include "ui/views/widget/widget.h"
#include "url/gurl.h"

namespace arc {
namespace {

using Result = content::DevToolsManagerDelegate::AcceptConnectionResult;

DEFINE_LOCAL_ELEMENT_IDENTIFIER_VALUE(kCancelButton);

// The saved list: {"apps": ["claude-code"], "signature": <base64>}. Local State is a file that every program of this
// user can write, so a list without the right signature is no list. The key comes from ArcMod's Keychain password.
constexpr char kApps[] = "apps";
constexpr char kSignature[] = "signature";

std::optional<std::array<uint8_t, 32>> SigningKey() {
  // The test key is public. Outside the test app, someone could start ArcMod with it to have their own list accepted.
  if (base::CommandLine::ForCurrentProcess()->HasSwitch(os_crypt::switches::kUseMockKeychain) &&
      !IsValidationBuild()) {
    return std::nullopt;
  }
  return os_crypt_async::KeychainKeyProvider::GetArcModSigningKey();
}
std::string SignedText(const base::ListValue& apps) {
  std::string text = "arcmod.allowed_agents";
  for (const base::Value& app : apps) {
    base::StrAppend(&text, {"\n", app.is_string() ? app.GetString() : ""});
  }
  return text;
}

base::ListValue SavedApps() {
  const std::optional<std::array<uint8_t, 32>> key = SigningKey();
  const base::DictValue& saved = g_browser_process->local_state()->GetDict(arcmod::kAllowedAgentsPref);
  const base::ListValue* apps = saved.FindList(kApps);
  const std::string* text = saved.FindString(kSignature);
  if (!key || !apps || !text) {
    return base::ListValue();
  }
  const std::optional<std::vector<uint8_t>> signature = base::Base64Decode(*text);
  if (!signature || signature->size() != crypto::hash::kSha256Size ||
      !crypto::hmac::VerifySha256(*key, base::as_byte_span(SignedText(*apps)),
                                  base::span(*signature).first<crypto::hash::kSha256Size>())) {
    return base::ListValue();
  }
  return apps->Clone();
}
void SaveApps(base::ListValue apps) {
  PrefService* local_state = g_browser_process->local_state();
  const std::optional<std::array<uint8_t, 32>> key = SigningKey();
  if (apps.empty() || !key) {
    local_state->ClearPref(arcmod::kAllowedAgentsPref);
  } else {
    const std::string signature =
        base::Base64Encode(crypto::hmac::SignSha256(*key, base::as_byte_span(SignedText(apps))));
    local_state->SetDict(arcmod::kAllowedAgentsPref,
                         base::DictValue().Set(kApps, std::move(apps)).Set(kSignature, signature));
  }
  local_state->CommitPendingWrite();
  [NSNotificationCenter.defaultCenter postNotificationName:@"ArcModAllowedAgentsChanged" object:nil];
}
bool IsAllowed(const AgentApp& app) {
  const std::vector<const AgentApp*> allowed = AllowedAgentApps();
  return std::ranges::find(allowed, &app) != allowed.end();
}
void Allow(const AgentApp& app) {
  if (!IsAllowed(app)) {
    base::ListValue apps = SavedApps();
    apps.Append(app.id);
    SaveApps(std::move(apps));
  }
}

// Each app's connections, to end them when the app is removed. One that's over is cancelled.
std::map<std::string_view, std::vector<base::OnceClosure>>& Connections() {
  static base::NoDestructor<std::map<std::string_view, std::vector<base::OnceClosure>>> connections;
  return *connections;
}

enum class Choice { kCancel, kAllow, kAlwaysAllow };

std::u16string WhatItWants(const AgentApp* app) {
  if (!app) {
    return l10n_util::GetStringUTF16(IDS_DEV_TOOLS_CONNECTION_DIALOG_MESSAGE_PART_1);
  }
  if (app->is_arcmod()) {
    return u"arcmod, ArcMod's tool for coding agents, wants full control over this browser. It can see and use all your "
           u"open tabs, open any site, and get at your saved data, cookies and site data, signed in as you.";
  }
  return base::StrCat({base::UTF8ToUTF16(app->name),
                       u" wants full control over this browser to debug it. This includes access to your saved data, "
                       u"cookies and site data, and the ability to navigate to any URL."});
}

std::u16string WhatAlwaysMeans(const AgentApp& app) {
  if (app.is_arcmod()) {
    return u"Always Allow is for every program on this Mac that uses arcmod, until you remove it in Settings → ArcMod. "
           u"They can then use everything you're signed in to, without asking.";
  }
  return base::StrCat({u"Always Allow is for every ", base::UTF8ToUTF16(app.name),
                       u" session and every program it runs, until you remove it in Settings → ArcMod. They can then use "
                       u"everything you're signed in to."});
}

// The ArcMod window in front, whichever profile it has. Chrome looks for a browser of the profile used last instead, and
// refuses without asking if there's none, such as with only an incognito window. If every window is minimized, it's the
// one used last: the question is on the screen by itself, and goes over the window when that comes back.
NSWindow* FrontWindow() {
  for (NSWindow* window in NSApp.orderedWindows) {
    if (window.visible && window.canBecomeMainWindow && !window.parentWindow && !window.sheetParent &&
        !views::Widget::GetWidgetForNativeWindow(gfx::NativeWindow(window))) {
      return window;
    }
  }
  NSWindow* minimized = nil;
  ForEachCurrentBrowserWindowInterfaceOrderedByActivation([&minimized](BrowserWindowInterface* browser) {
    ui::BaseWindow* window = browser->GetWindow();
    if (browser->GetType() == BrowserWindowInterface::TYPE_NORMAL && window && window->IsMinimized()) {
      minimized = window->GetNativeWindow().GetNativeNSWindow();
    }
    return !minimized;
  });
  return minimized;
}

// Where the setting can open. Without one, Navigate() would make a window that Arc doesn't know.
BrowserWindowInterface* OrdinaryBrowser() {
  BrowserWindowInterface* found = nullptr;
  ForEachCurrentBrowserWindowInterfaceOrderedByActivation([&found](BrowserWindowInterface* browser) {
    if (browser->GetType() == BrowserWindowInterface::TYPE_NORMAL && browser->GetProfile()->IsRegularProfile() &&
        !browser->capabilities()->IsAttemptingToCloseBrowser()) {
      found = browser;
    }
    return !found;
  });
  return found;
}

// Chrome's question, with a known app's name and "Always Allow". It keeps Chrome's title and its other choices.
class Question : public ui::DialogModelDelegate {
 public:
  Question(const AgentApp* app, base::OnceCallback<void(Choice)> answer) : app_(app), answer_(std::move(answer)) {
    Open().push_back(this);
  }
  ~Question() override {
    std::erase(Open(), this);
    Answer(Choice::kCancel);
  }

  // |app| is null if ArcMod doesn't know the program.
  static void Ask(const AgentApp* app, bool can_remember, base::OnceCallback<void(Choice)> answer) {
    NSWindow* window = FrontWindow();
    if (!window.miniaturized) {
      [window makeKeyWindow];
    }
    auto owned = std::make_unique<Question>(app, std::move(answer));
    Question* question = owned.get();
    ui::DialogModel::Builder builder(std::move(owned));
    builder.SetTitle(l10n_util::GetStringUTF16(IDS_DEV_TOOLS_CONNECTION_DIALOG_TITLE))
        .AddParagraph(ui::DialogModelLabel(WhatItWants(app)))
        .AddParagraph(ui::DialogModelLabel(IDS_DEV_TOOLS_CONNECTION_DIALOG_MESSAGE_PART_2));
    if (can_remember) {
      builder.AddParagraph(ui::DialogModelLabel(WhatAlwaysMeans(*app)));
      builder.AddExtraButton(
          base::BindRepeating(&Question::AlwaysAllow, base::Unretained(question)),
          ui::DialogModel::Button::Params().SetLabel(base::StrCat({u"Always Allow ", base::UTF8ToUTF16(app->name)})));
    }
    if (OrdinaryBrowser()) {
      auto turn_off =
          std::make_unique<views::Link>(l10n_util::GetStringUTF16(IDS_DEV_TOOLS_CONNECTION_DIALOG_DISABLE_TEXT));
      turn_off->SetHorizontalAlignment(gfx::ALIGN_LEFT);
      turn_off->SetCallback(base::BindRepeating(&Question::TurnOff, base::Unretained(question)));
      builder.AddCustomField(std::make_unique<views::BubbleDialogModelHost::CustomView>(
          std::move(turn_off), views::BubbleDialogModelHost::FieldType::kText));
    }
    builder.AddOkButton(base::BindOnce(&Question::Answer, base::Unretained(question), Choice::kAllow),
                     ui::DialogModel::Button::Params()
                         .SetStyle(ui::ButtonStyle::kTonal)
                         .SetLabel(l10n_util::GetStringUTF16(IDS_DEV_TOOLS_CONNECTION_DIALOG_ALLOW_TEXT)))
        .AddCancelButton(base::BindOnce(&Question::Answer, base::Unretained(question), Choice::kCancel),
                         ui::DialogModel::Button::Params().SetStyle(ui::ButtonStyle::kTonal).SetId(kCancelButton))
        .SetInitiallyFocusedField(kCancelButton)
        .OverrideDefaultButton(ui::mojom::DialogButton::kNone);
    // Without a window it's one of its own.
    constrained_window::ShowBrowserModal(builder.Build(), gfx::NativeWindow(window));
  }

 private:
  static std::vector<Question*>& Open() {
    static base::NoDestructor<std::vector<Question*>> open;
    return *open;
  }
  // Closing the dialog in any other way counts as Cancel (~Question).
  void Answer(Choice choice) {
    if (answer_) {
      std::move(answer_).Run(choice);
    }
  }
  void AlwaysAllow(const ui::Event&) {
    Answer(Choice::kAlwaysAllow);
    // Some tools connect twice at once. That app's other questions have the same answer now. Closing a dialog can delete
    // its question at once, this one too.
    const AgentApp* app = app_;
    const std::vector<Question*> open = Open();
    for (Question* question : open) {
      if (question->app_ == app) {
        question->Answer(Choice::kAllow);
        question->dialog_model()->host()->Close();
      }
    }
  }
  void TurnOff() {
    if (BrowserWindowInterface* browser = OrdinaryBrowser()) {
      NavigateParams params(browser, GURL("chrome://inspect#remote-debugging"), ui::PAGE_TRANSITION_LINK);
      params.disposition = WindowOpenDisposition::kNewForegroundTab;
      Navigate(&params);
    }
    Answer(Choice::kCancel);
    dialog_model()->host()->Close();
  }

  const raw_ptr<const AgentApp> app_;
  base::OnceCallback<void(Choice)> answer_;
};

// |disconnect| is cancelled once the program has left. Allowing it then would leave a connection open that nobody has.
void Decide(base::OnceClosure disconnect, arcmod::DebuggerAnswer answer, const AgentApp* app) {
  if (disconnect.IsCancelled()) {
    std::move(answer).Run(Result::kDeny);
    return;
  }
  if (!app) {
    Question::Ask(nullptr, /*can_remember=*/false,
                  base::BindOnce(
                      [](base::OnceClosure disconnect, arcmod::DebuggerAnswer answer, Choice choice) {
                        const bool allow = choice == Choice::kAllow && !disconnect.IsCancelled();
                        std::move(answer).Run(allow ? Result::kAllow : Result::kDeny);
                      },
                      std::move(disconnect), std::move(answer)));
    return;
  }
  auto accept = base::BindOnce(
      [](const AgentApp* app, base::OnceClosure disconnect, arcmod::DebuggerAnswer answer) {
        if (disconnect.IsCancelled()) {
          std::move(answer).Run(Result::kDeny);
          return;
        }
        std::vector<base::OnceClosure>& connections = Connections()[app->id];
        std::erase_if(connections, [](const base::OnceClosure& connection) { return connection.IsCancelled(); });
        connections.push_back(std::move(disconnect));
        std::move(answer).Run(Result::kAllow);
      },
      app, std::move(disconnect));
  if (IsAllowed(*app)) {
    std::move(accept).Run(std::move(answer));
    return;
  }
  Question::Ask(app, /*can_remember=*/SigningKey().has_value(),
                base::BindOnce(
                    [](const AgentApp* app, base::OnceCallback<void(arcmod::DebuggerAnswer)> accept,
                       arcmod::DebuggerAnswer answer, Choice choice) {
                      if (choice == Choice::kCancel) {
                        std::move(answer).Run(Result::kDeny);
                        return;
                      }
                      if (choice == Choice::kAlwaysAllow) {
                        Allow(*app);
                      }
                      std::move(accept).Run(std::move(answer));
                    },
                    app, std::move(accept), std::move(answer)));
}

void OnDebuggerConnection(const net::IPEndPoint& peer,
                          const net::IPEndPoint& server,
                          base::OnceClosure disconnect,
                          arcmod::DebuggerAnswer answer) {
  // The signing key is there once Chrome's own encryption is.
  g_browser_process->os_crypt_async()->GetInstance(base::BindOnce(
      [](net::IPEndPoint peer, net::IPEndPoint server, base::OnceCallback<void(const AgentApp*)> decide,
         scoped_refptr<os_crypt_async::Encryptor>) {
        base::ThreadPool::PostTaskAndReplyWithResult(FROM_HERE,
                                                     {base::MayBlock(), base::TaskPriority::USER_BLOCKING,
                                                      base::TaskShutdownBehavior::CONTINUE_ON_SHUTDOWN},
                                                     base::BindOnce(&FindAgentApp, peer, server), std::move(decide));
      },
      peer, server, base::BindOnce(&Decide, std::move(disconnect), std::move(answer))));
}

}  // namespace

std::vector<const AgentApp*> AllowedAgentApps() {
  CHECK_CURRENTLY_ON(content::BrowserThread::UI);
  std::vector<const AgentApp*> allowed;
  const base::ListValue saved = SavedApps();
  for (const AgentApp& app : KnownAgentApps()) {
    if (saved.contains(app.id)) {
      allowed.push_back(&app);
    }
  }
  return allowed;
}

void RemoveAllowedAgentApp(std::string_view id) {
  CHECK_CURRENTLY_ON(content::BrowserThread::UI);
  base::ListValue apps = SavedApps();
  apps.EraseIf([&](const base::Value& app) { return app.is_string() && app.GetString() == id; });
  SaveApps(std::move(apps));
  auto connections = Connections().find(id);
  if (connections == Connections().end()) {
    return;
  }
  std::vector<base::OnceClosure> disconnects = std::move(connections->second);
  Connections().erase(connections);
  for (base::OnceClosure& disconnect : disconnects) {
    std::move(disconnect).Run();
  }
}

}  // namespace arc

__attribute__((constructor)) static void InstallAgentAccess() {
  arcmod::GetDebuggerConnectionHook() = base::BindRepeating(&arc::OnDebuggerConnection);
  // This also runs in the helper processes, which never get this far.
  [NSNotificationCenter.defaultCenter
      addObserverForName:NSApplicationDidFinishLaunchingNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification*) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ arc::ReadOwnArcMod(); });
              }];
}
