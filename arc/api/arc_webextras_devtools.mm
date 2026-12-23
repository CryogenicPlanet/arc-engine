// Copyright 2026 ArcMod.
#import "arc/api/arc_internal.h"

#include <map>
#include <memory>
#include <limits>
#include "base/containers/span.h"
#include "base/functional/bind.h"
#include "base/json/json_reader.h"
#include "base/json/json_writer.h"
#include "base/location.h"
#include "base/supports_user_data.h"
#include "net/base/auth.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/devtools/devtools_dock_side.h"
#include "chrome/browser/devtools/devtools_toggle_action.h"
#include "chrome/browser/devtools/devtools_ui_bindings.h"
#include "chrome/browser/devtools/devtools_window.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/devtools_agent_host.h"
#include "content/public/browser/devtools_agent_host_client.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "ui/gfx/geometry/rect.h"

@protocol ArcDevToolsProtocolCommand
- (NSString*)domain;
- (NSString*)name;
- (NSString*)params;
@end
@protocol ArcDevToolsProtocolEvent
- (NSString*)domain;
- (NSString*)name;
@end
@protocol WebExtrasDevToolsDelegate <NSObject>
- (void)webContentsDevTools:(id)tools displayAs:(NSUInteger)mode;
- (void)webContentsDevToolsDidClose:(id)tools;
- (void)webContentsDevToolsNeedsFocus:(id)tools;
- (void)webContentsDevTools:(id)tools inspectModeDidChange:(NSUInteger)mode;
@end

using ProtocolNotification = void (^)(NSString*, NSError*);
using SubscriptionNotification = void (^)(NSNumber*, NSString*, NSError*);

@class ArcWebContentsDevTools;

// BEGIN WEBEXTRAS_DEVTOOLS_DISPLAY
// A queued native notification owns its bridge, whose delegate and service stay
// weak. Non-nil delegate replacement updates that same bridge; nil drops only
// the current bridge and does not invalidate already queued bridge captures.
@interface WebextrasDevToolsDelegateBridge : NSObject
@property(nonatomic, weak) id<WebExtrasDevToolsDelegate> delegate;
@property(nonatomic, weak) ArcWebContentsDevTools* owner;
@end
@implementation WebextrasDevToolsDelegateBridge
@synthesize delegate = _delegate, owner = _owner;
@end

static NSUInteger DevToolsDisplayMode(devtools::DockSide side) {
  switch (side) {
    case devtools::DockSide::kLeft: return 2;
    case devtools::DockSide::kRight: return 3;
    case devtools::DockSide::kBottom: return 4;
    case devtools::DockSide::kNone: return 1;
  }
  return 0;
}
// END WEBEXTRAS_DEVTOOLS_DISPLAY

// What the frontend's button for picking an element, or for a screenshot of an area, turned on. 0 is off.
static NSUInteger DevToolsInspectMode(const std::string& command) {
  const auto message = base::JSONReader::ReadDict(command, base::JSON_PARSE_RFC);
  const std::string* mode = message ? message->FindStringByDottedPath("params.mode") : nullptr;
  if (!mode) { return 0; }
  if (*mode == "searchForNode") { return 1; }
  if (*mode == "searchForUAShadowDOM") { return 2; }
  if (*mode == "captureAreaScreenshot") { return 3; }
  return *mode == "showDistances" ? 4 : 0;
}

@interface NSObject (WebExtrasDevToolsInternal)
- (void)didShowFrontend:(content::WebContents*)frontend side:(devtools::DockSide)side;
- (void)didCreateToolbox:(content::WebContents*)toolbox;
- (void)frontendNeedsFocus;
@end

namespace {
constexpr size_t kMaximumProtocolBytes = 8 * 1024 * 1024;
// Native subscriptions allocate IDs across all DevTools services on the UI sequence.
constinit int g_nextSubscription = 0;
constinit int g_nextCommand = 0;
constinit char kDevToolsBindingKey = 0;
// On a DevTools frontend: the service of the page it inspects. Apart from the key above, because Arc's app also asks for
// the frontend's own service, when it puts DevTools in a window.
constinit char kDevToolsInspectedKey = 0;
class DevToolsBinding final : public base::SupportsUserData::Data {
 public:
  explicit DevToolsBinding(id value) : owner(value) {}
  __weak id owner;
};
id ToolsForContents(content::WebContents* contents, const void* key = &kDevToolsBindingKey) {
  auto* binding = contents ? static_cast<DevToolsBinding*>(contents->GetUserData(key)) : nullptr;
  return binding ? binding->owner : nil;
}
NSError* DevToolsError(NSInteger code, NSString* text) {
  return [NSError errorWithDomain:@"company.thebrowser.Arc" code:code
                        userInfo:@{NSLocalizedDescriptionKey:text}];
}
BOOL DevToolsFail(NSError** out, NSInteger code, NSString* text) {
  if (out) { *out = DevToolsError(code, text); }
  return NO;
}
void Notify(ProtocolNotification callback, NSString* message, NSError* error) {
  if (!callback) { return; }
  // Copy the callable into the task. Closing/unsubscribing cannot invalidate
  // notifications which were already queued, as in Arc's native transport.
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE,
      base::BindOnce([](ProtocolNotification callback, NSString* message, NSError* error) {
        callback(message, error);
      }, callback, message, error));
}
void NotifySubscription(SubscriptionNotification callback, NSNumber* identifier,
                        NSString* payload, NSError* error) {
  if (!callback) { return; }
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE,
      base::BindOnce([](SubscriptionNotification callback, NSNumber* identifier,
                        NSString* payload, NSError* error) {
        callback(identifier, payload, error);
      }, callback, identifier, payload, error));
}

class ProtocolClient final : public content::DevToolsAgentHostClient,
                             public std::enable_shared_from_this<ProtocolClient> {
 public:
  explicit ProtocolClient(ProtocolNotification callback, bool post_notifications = true)
      : callback_([callback copy]), post_notifications_(post_notifications) {}
  ~ProtocolClient() override { Close(); }
  bool Attach(content::WebContents* contents) {
    host_ = content::DevToolsAgentHost::GetOrCreateFor(contents);
    attached_ = host_->AttachClient(this);
    if (!attached_) { host_.reset(); }
    return attached_;
  }
  bool is_open() const { return attached_ && !closing_; }
  bool Send(NSString* message, NSError** error) {
    if (!attached_ || closing_) { return DevToolsFail(error, 10, @"DevTools connection closed"); }
    const std::string bytes = ArcUTF8(message);
    if (post_notifications_ && bytes.size() > kMaximumProtocolBytes) {
      return DevToolsFail(error, 10, @"DevTools message exceeds 8 MiB");
    }
    auto envelope = base::JSONReader::ReadDict(bytes, base::JSON_PARSE_RFC, 200);
    if (!envelope || !envelope->FindInt("id") || !envelope->FindString("method")) {
      return DevToolsFail(error, 2, @"Invalid CDP command envelope");
    }
    host_->DispatchProtocolMessage(this, base::as_byte_span(bytes));
    return true;
  }
  void Close() {
    if (!attached_) { return; }
    attached_ = false;
    host_->DetachClient(this);
    host_.reset();
    Notify(callback_, nil, DevToolsError(10, @"DevTools connection closed"));
    callback_ = nil;
  }
  void DispatchProtocolMessage(content::DevToolsAgentHost*,
                               base::span<const uint8_t> bytes) override {
    if (closing_) { return; }
    if (post_notifications_ && bytes.size() > kMaximumProtocolBytes) {
      closing_ = true;
      content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE,
          base::BindOnce([](std::shared_ptr<ProtocolClient> client) { client->Close(); }, shared_from_this()));
      return;
    }
    NSString* message = [[NSString alloc] initWithBytes:bytes.data() length:bytes.size()
                                             encoding:NSUTF8StringEncoding];
    if (post_notifications_) { Notify(callback_, message, nil); }
    else if (callback_) {
      // A synchronous command completion may release the owner/client.
      auto keep_alive = shared_from_this();
      callback_(message, nil);
    }
  }
  void AgentHostClosed(content::DevToolsAgentHost*) override {
    if (!attached_) { return; }
    auto keep_alive = shared_from_this();
    attached_ = false;
    host_.reset();
    Notify(callback_, nil, DevToolsError(10, @"DevTools connection closed"));
    callback_ = nil;
  }
 private:
  scoped_refptr<content::DevToolsAgentHost> host_;
  ProtocolNotification callback_;
  const bool post_notifications_;
  bool attached_ = false;
  bool closing_ = false;
};

// Keep retired blocks/wrappers alive until state reset and close notification
// finish. Releasing them during reset could reenter the service halfway through.
struct FrontendRetiredState {
  ArcWebContents* toolbox;
  NSArray<ProtocolNotification>* panel_queries;
};

void FrontendClosed(ArcWebContentsDevTools* owner);

class FrontendObserver final : public content::WebContentsObserver {
 public:
  FrontendObserver(content::WebContents* contents, ArcWebContentsDevTools* owner)
      : content::WebContentsObserver(contents), owner_(owner) {}
  void WebContentsDestroyed() override { FrontendClosed(owner_); }
 private:
  __weak ArcWebContentsDevTools* owner_;
};

void QueryPanel(content::WebContents* frontend, ProtocolNotification completion) {
  if (auto* bindings = DevToolsUIBindings::ForWebContents(frontend)) {
    bindings->CallClientMethod("DevToolsAPI", "currentPanel", {}, {}, {},
        base::BindOnce([](ProtocolNotification callback, base::Value result) {
          if (!callback) { return; }
          if (result.is_string()) { callback(ArcNSString(result.GetString()), nil); }
          else { callback(nil, DevToolsError(3, @"panelName not found")); }
        }, completion));
  }
}
}  // namespace

ARC_EXPORT @interface ArcWebContentsDevTools : NSObject {
  __weak ArcWebContents* _owner;
  __weak id<WebExtrasDevToolsDelegate> _delegate;
  WebextrasDevToolsDelegateBridge* _delegateBridge;
  __weak WebextrasDevToolsDelegateBridge* _registeredDelegateBridge;
  std::map<int, std::shared_ptr<ProtocolClient>> _connections;
  std::shared_ptr<ProtocolClient> _commands;
  NSMutableDictionary<NSNumber*, ProtocolNotification>* _pending;
  NSMutableDictionary<NSNumber*, NSDictionary*>* _subscriptions;
  int _nextConnection;
  ArcWebContents* _toolboxWebContents;
  base::WeakPtr<content::WebContents> _toolbox;
  base::WeakPtr<content::WebContents> _frontend;
  std::unique_ptr<FrontendObserver> _frontendObserver;
  NSMutableArray<ProtocolNotification>* _panelQueries;
  NSString* _requestedPanel;
  BOOL _opening;
  BOOL _shown;
  NSUInteger _displayMode;
  NSUInteger _inspectMode;
}
- (instancetype)initWithArcWebContents:(ArcWebContents*)owner;
@property(nonatomic, readonly) ArcWebContents* toolboxWebContents;
- (void)setDelegate:(id<WebExtrasDevToolsDelegate>)delegate;
- (void)receiveMessage:(NSString*)message error:(NSError*)error __attribute__((objc_direct));
- (void)didShowFrontend:(content::WebContents*)frontend side:(devtools::DockSide)side;
- (void)didChangeInspectMode:(NSUInteger)mode;
- (void)frontendClosed __attribute__((objc_direct));
- (void)resetFrontendState __attribute__((objc_direct));
- (void)notifyFrontendClosed __attribute__((objc_direct));
- (BOOL)ensureCommandClient:(NSError**)error __attribute__((objc_direct));
- (BOOL)sendCommand:(NSString*)method params:(const base::DictValue&)params
        completion:(ProtocolNotification)completion error:(NSError**)error __attribute__((objc_direct));
@end

namespace {
void FrontendClosed(ArcWebContentsDevTools* owner) { [owner frontendClosed]; }
}  // namespace

namespace arc {
// arc_web_contents.mm
bool AppKnowsPage(content::WebContents* contents);
void ShowDevToolsToolbox(content::WebContents* contents, content::WebContents* toolbox);
void PlacePageInDevToolsToolbox(content::WebContents* contents, const gfx::Rect& bounds);
}  // namespace arc

@implementation ArcWebContentsDevTools
- (instancetype)initWithArcWebContents:(ArcWebContents*)owner {
  if ((self = [super init])) {
    _owner = owner;
    _pending = [NSMutableDictionary dictionary];
    _subscriptions = [NSMutableDictionary dictionary];
    _panelQueries = [NSMutableArray array];
    if (auto* contents = [owner webContents]) {
      contents->SetUserData(&kDevToolsBindingKey, std::make_unique<DevToolsBinding>(self));
    }
    arcmod::GetDevToolsShowHook() = base::BindRepeating(
        [](content::WebContents* inspected, content::WebContents* frontend, devtools::DockSide side) {
          // A service worker has no page, so Arc has nowhere to show DevTools; Chrome opens its own window.
          if (!inspected) { return false; }
          id tools = ToolsForContents(inspected);
          // A page in a window Chrome draws, such as an extension's pop-up window, isn't Arc's: Chrome shows it.
          if (!tools) { return arc::AppKnowsPage(inspected); }
          [tools didShowFrontend:frontend side:side];
          return true;
        });
    arcmod::GetDevToolsPlacedByAppHook() = base::BindRepeating([](content::WebContents* inspected) {
      return ToolsForContents(inspected) || arc::AppKnowsPage(inspected);
    });
    arcmod::GetDevToolsToolboxHook() = base::BindRepeating(
        [](content::WebContents* inspected, content::WebContents* toolbox) {
          if (!inspected) { return; }
          [ToolsForContents(inspected) didCreateToolbox:toolbox];
          arc::ShowDevToolsToolbox(inspected, toolbox);
        });
    arcmod::GetDevToolsPageBoundsHook() = base::BindRepeating(&arc::PlacePageInDevToolsToolbox);
    arcmod::GetDevToolsFocusHook() = base::BindRepeating(
        [](content::WebContents* inspected) { [ToolsForContents(inspected) frontendNeedsFocus]; });
    arcmod::GetDevToolsInspectModeHook() = base::BindRepeating(
        [](content::WebContents* frontend, const std::string& command) {
          [ToolsForContents(frontend, &kDevToolsInspectedKey) didChangeInspectMode:DevToolsInspectMode(command)];
        });
  }
  return self;
}
- (void)setDelegate:(id<WebExtrasDevToolsDelegate>)delegate {
  _delegate = delegate;
  if (!delegate) { _delegateBridge = nil; return; }
  if (!_delegateBridge) {
    _delegateBridge = [WebextrasDevToolsDelegateBridge new];
    _delegateBridge.owner = self;
    _registeredDelegateBridge = _delegateBridge;
  }
  _delegateBridge.delegate = delegate;
  // A tab that an extension moves to another window gets a new service there. DevTools is still attached to its page, and
  // could stop it at a breakpoint without anyone seeing why, so the app hears where to show it.
  content::WebContents* contents = [_owner webContents];
  if (_shown || !contents || !DevToolsWindow::GetInTabWebContents(contents, nullptr)) { return; }
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](base::WeakPtr<content::WebContents> page) {
        if (page && DevToolsWindow::GetInTabWebContents(page.get(), nullptr)) {
          DevToolsWindow::OpenDevToolsWindow(page.get(), DevToolsToggleAction::Show(), DevToolsOpenedByAction::kUnknown);
        }
      }, contents->GetWeakPtr()));
}
- (ArcWebContents*)webContents {
  return _frontend ? [ArcWebContents wrapperForWebContents:_frontend.get()] : nil;
}
// The page that shows device mode, while DevToolsWindow has one.
- (ArcWebContents*)toolboxWebContents {
  if ([_toolboxWebContents webContents] != _toolbox.get()) { _toolboxWebContents = nil; }
  if (_toolbox && !_toolboxWebContents) { _toolboxWebContents = [ArcWebContents wrapperForWebContents:_toolbox.get()]; }
  return _toolboxWebContents;
}
- (void)didCreateToolbox:(content::WebContents*)toolbox { _toolbox = toolbox->GetWeakPtr(); }
- (void)didShowFrontend:(content::WebContents*)frontend side:(devtools::DockSide)side {
  const NSUInteger mode = DevToolsDisplayMode(side);
  // Chromium also shows DevTools again to inspect another element. Arc's engine tells the app only about a new place
  // (recorded 2026-12-22).
  const BOOL placed = _shown && _frontend.get() == frontend && _displayMode == mode;
  _displayMode = mode;
  _opening = NO;
  _shown = YES;
  if (_frontend.get() != frontend) {
    _frontend = frontend->GetWeakPtr();
    frontend->SetUserData(&kDevToolsInspectedKey, std::make_unique<DevToolsBinding>(self));
    _frontendObserver = std::make_unique<FrontendObserver>(frontend, self);
  }
  if (_requestedPanel) {
    if (auto* bindings = DevToolsUIBindings::ForWebContents(frontend)) {
      bindings->CallClientMethod("DevToolsAPI", "showPanel", base::Value(ArcUTF8(_requestedPanel)));
    }
    _requestedPanel = nil;
  }
  NSArray* queries = [_panelQueries copy];
  [_panelQueries removeAllObjects];
  for (ProtocolNotification callback in queries) { QueryPanel(frontend, callback); }
  if (placed) { return; }
  content::WebContents* contents = [_owner webContents];
  if (!contents) { return; }
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](WebextrasDevToolsDelegateBridge* bridge, base::WeakPtr<content::WebContents> page, NSUInteger mode) {
        id<WebExtrasDevToolsDelegate> delegate = page ? bridge.delegate : nil;
        ArcWebContentsDevTools* owner = bridge.owner;
        // Not after DevTools closed or moved on: the app would show it, or put it back.
        if (owner && owner->_shown && owner->_displayMode == mode &&
            [delegate respondsToSelector:@selector(webContentsDevTools:displayAs:)]) {
          [delegate webContentsDevTools:owner displayAs:mode];
        }
      }, _registeredDelegateBridge, contents->GetWeakPtr(), mode));
}
- (void)frontendNeedsFocus {
  content::WebContents* contents = [_owner webContents];
  if (!contents) { return; }
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](WebextrasDevToolsDelegateBridge* bridge, base::WeakPtr<content::WebContents> page) {
        id<WebExtrasDevToolsDelegate> delegate = page ? bridge.delegate : nil;
        ArcWebContentsDevTools* owner = bridge.owner;
        if (owner && owner->_shown && [delegate respondsToSelector:@selector(webContentsDevToolsNeedsFocus:)]) {
          [delegate webContentsDevToolsNeedsFocus:owner];
        }
      }, _registeredDelegateBridge, contents->GetWeakPtr()));
}
// The frontend sends the command once for each process of the page. Arc's engine tells the app once.
- (void)didChangeInspectMode:(NSUInteger)mode {
  content::WebContents* contents = [_owner webContents];
  if (mode == _inspectMode || !contents) { return; }
  _inspectMode = mode;
  WebextrasDevToolsDelegateBridge* bridge = _registeredDelegateBridge;
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](WebextrasDevToolsDelegateBridge* bridge, base::WeakPtr<content::WebContents> page, NSUInteger mode) {
        id<WebExtrasDevToolsDelegate> delegate = page ? bridge.delegate : nil;
        ArcWebContentsDevTools* owner = bridge.owner;
        if (owner && [delegate respondsToSelector:@selector(webContentsDevTools:inspectModeDidChange:)]) {
          [delegate webContentsDevTools:owner inspectModeDidChange:mode];
        }
      }, bridge, contents->GetWeakPtr(), mode));
}
- (void)resetFrontendState {
  _inspectMode = 0;
  _toolboxWebContents = nil;
  _toolbox.reset();
  _frontend.reset();
  _opening = NO;
  _shown = NO;
  _requestedPanel = nil;
  _panelQueries = [NSMutableArray array];
  // A retired frontend's delayed destruction must not close a replacement.
  _frontendObserver.reset();
}
- (void)notifyFrontendClosed {
  WebextrasDevToolsDelegateBridge* bridge = _registeredDelegateBridge;
  id<WebExtrasDevToolsDelegate> delegate = bridge.delegate;
  ArcWebContentsDevTools* owner = bridge.owner;
  if ([delegate respondsToSelector:@selector(webContentsDevToolsDidClose:)]) {
    [delegate webContentsDevToolsDidClose:owner];
  }
}
- (void)frontendClosed {
  const BOOL notify = _shown;
  [[maybe_unused]] FrontendRetiredState retired{_toolboxWebContents, _panelQueries};
  [self resetFrontendState];
  if (notify) { [self notifyFrontendClosed]; }
}
- (void)openWithAction:(const DevToolsToggleAction&)action {
  auto* contents = [_owner webContents];
  if (!contents) { return; }
  auto weakContents = contents->GetWeakPtr();
  DevToolsWindow::OpenDevToolsWindow(contents, action, DevToolsOpenedByAction::kUnknown);
  // Display delegates may destroy the inspected contents while opening the UI.
  _opening = !_shown && weakContents &&
      DevToolsWindow::GetInstanceForInspectedWebContents(weakContents.get());
}
- (void)open { [self openWithAction:DevToolsToggleAction::ShowElementsPanel()]; }
- (void)openInspectView { [self openWithAction:DevToolsToggleAction::Inspect()]; }
- (void)openConsoleView { [self openWithAction:DevToolsToggleAction::ShowConsolePanel()]; }
- (void)openNetworkView {
  _requestedPanel = @"network";
  [self openWithAction:DevToolsToggleAction::Show()];
  auto* frontend = _frontend.get();
  if (frontend) {
    if (auto* bindings = DevToolsUIBindings::ForWebContents(frontend)) {
      bindings->CallClientMethod("DevToolsAPI", "showPanel", base::Value("network"));
      _requestedPanel = nil;
    }
  }
}
- (void)inspectElementAt:(NSPoint)point {
  auto* contents = [_owner webContents];
  if (contents) {
    DevToolsWindow::InspectElement(contents->GetPrimaryMainFrame(), point.x, point.y);
  }
}
- (void)close {
  ArcWebContentsDevTools* retainedSelf = self;
  base::WeakPtr<content::WebContents> frontend = _frontend;
  auto* contents = [_owner webContents];
  auto* window = frontend ? DevToolsWindow::AsDevToolsWindow(frontend.get()) : nullptr;
  if (!window && contents) { window = DevToolsWindow::GetInstanceForInspectedWebContents(contents); }
  const BOOL notify = _shown || window;
  [[maybe_unused]] FrontendRetiredState retired{_toolboxWebContents, _panelQueries};
  [self resetFrontendState];
  // Use the public delegate interface, which enters Chromium's normal before-unload path. Native close precedes the
  // synchronous app notification.
  if (window) { static_cast<DevToolsUIBindings::Delegate*>(window)->CloseWindow(); }
  else if (frontend) { frontend->ClosePage(); }
  if (notify) { [retainedSelf notifyFrontendClosed]; }
  // No state cleanup here: native/app reentry may already have opened a new UI.
}
- (BOOL)currentPanel:(ProtocolNotification)completion error:(NSError**)error {
  auto* frontend = _frontend.get();
  auto* bindings = frontend ? DevToolsUIBindings::ForWebContents(frontend) : nullptr;
  if (!bindings) {
    if (_opening) {
      if (completion) { [_panelQueries addObject:[completion copy]]; }
      return YES;
    }
    return DevToolsFail(error, 10, @"DevTools window not open");
  }
  QueryPanel(frontend, completion);
  return YES;
}
- (NSNumber*)openProtocolConnection:(ProtocolNotification)notification error:(NSError**)error {
  auto* contents = [_owner webContents];
  if (!contents) {
    DevToolsFail(error, 10, @"Associated WebContents is not available");
    return nil;
  }
  auto client = std::make_shared<ProtocolClient>(notification);
  if (!client->Attach(contents)) {
    DevToolsFail(error, 10, @"Unable to attach DevTools client");
    return nil;
  }
  int identifier = ++_nextConnection;
  _connections.emplace(identifier, std::move(client));
  return @(identifier);
}
- (BOOL)sendProtocolMessage:(NSString*)message connectionID:(NSNumber*)identifier error:(NSError**)error {
  auto found = _connections.find(identifier.intValue);
  if (found == _connections.end()) { return DevToolsFail(error, 3, @"Unknown DevTools connection"); }
  auto client = found->second;
  return client->Send(message, error);
}
- (void)closeProtocolConnection:(NSNumber*)identifier {
  auto found = _connections.find(identifier.intValue);
  if (found == _connections.end()) { return; }
  auto client = found->second;
  _connections.erase(found);
  // A pending oversized-message task can still own the client. Detach now,
  // rather than relying on its eventual destruction to close the connection.
  client->Close();
}
- (BOOL)ensureCommandClient:(NSError**)error {
  if (_commands) { return YES; }
  auto* contents = [_owner webContents];
  if (!contents) { return DevToolsFail(error, 10, @"Associated WebContents is not available."); }
  __weak ArcWebContentsDevTools* weakSelf = self;
  auto client = std::make_shared<ProtocolClient>(^(NSString* message, NSError* failure) {
    [weakSelf receiveMessage:message error:failure];
  }, false);
  if (!client->Attach(contents)) { return DevToolsFail(error, 10, @"Failed to attach DevTools client"); }
  _commands = std::move(client);
  return YES;
}
- (BOOL)sendCommand:(NSString*)method params:(const base::DictValue&)params
        completion:(ProtocolNotification)completion error:(NSError**)error {
  if (![self ensureCommandClient:error]) { return NO; }
  if (!_commands->is_open()) { return DevToolsFail(error, 10, @"DevTools agent host closed"); }
  NSNumber* identifier = @(++g_nextCommand);
  base::DictValue envelope;
  envelope.Set("id", identifier.intValue);
  envelope.Set("method", ArcUTF8(method));
  envelope.Set("params", params.Clone());
  auto data = base::WriteJson(envelope);
  if (completion) { _pending[identifier] = [completion copy]; }
  auto client = _commands;
  if (!client->Send(data ? ArcNSString(*data) : nil, error)) {
    [_pending removeObjectForKey:identifier];
    return NO;
  }
  return YES;
}
- (BOOL)execute:(id<ArcDevToolsProtocolCommand>)command completion:(ProtocolNotification)completion error:(NSError**)error {
  NSString* domain = [command.domain copy];
  NSString* name = [command.name copy];
  NSString* text = [command.params copy];
  if (![_owner webContents]) { return DevToolsFail(error, 10, @"Associated WebContents is not available."); }
  auto params = base::JSONReader::ReadDict(ArcUTF8(text), base::JSON_PARSE_CHROMIUM_EXTENSIONS, 200);
  if (!params) { return DevToolsFail(error, 2, @"Malformed params."); }
  return [self sendCommand:[NSString stringWithFormat:@"%@.%@",domain ?: @"",name ?: @""]
                   params:*params completion:completion error:error];
}
- (NSNumber*)subscribe:(id<ArcDevToolsProtocolEvent>)event autoEnable:(BOOL)enable notification:(SubscriptionNotification)notification {
  NSString* domain = [event.domain copy] ?: @"";
  NSString* name = [event.name copy] ?: @"";
  if (![self ensureCommandClient:nil]) { return nil; }
  NSNumber* identifier = @(++g_nextSubscription);
  NSMutableDictionary* subscription = [@{@"method":[NSString stringWithFormat:@"%@.%@",domain,name],
                                         @"domain":domain, @"identifier":identifier} mutableCopy];
  if (notification) { subscription[@"callback"] = [notification copy]; }
  _subscriptions[identifier] = subscription;
  if (enable) {
    [self sendCommand:[domain stringByAppendingString:@".enable"] params:base::DictValue() completion:nil error:nil];
  }
  return identifier;
}
- (BOOL)unsubscribe:(NSNumber*)identifier {
  NSDictionary* removed = _subscriptions[identifier];
  if (!removed) { return NO; }
  [_subscriptions removeObjectForKey:identifier];
  BOOL stillSubscribed = NO;
  for (NSDictionary* other in _subscriptions.allValues) {
    if ([other[@"method"] isEqual:removed[@"method"]]) { stillSubscribed = YES; }
  }
  if (!stillSubscribed) {
    [self sendCommand:[removed[@"domain"] stringByAppendingString:@".disable"] params:base::DictValue() completion:nil error:nil];
  }
  return YES;
}
- (void)receiveMessage:(NSString*)message error:(NSError*)error {
  // The native command router ignores the empty envelope delivered when its
  // transport closes. It keeps pending completions and never reconnects here.
  if (error) { return; }
  auto envelope = base::JSONReader::ReadDict(ArcUTF8(message), base::JSON_PARSE_CHROMIUM_EXTENSIONS, 200);
  if (!envelope) { return; }
  auto commandID = envelope->FindInt("id");
  if (commandID) {
    NSNumber* identifier = @(*commandID);
    ProtocolNotification callback = _pending[identifier];
    [_pending removeObjectForKey:identifier];
    if (!callback) { return; }
    if (auto* result = envelope->FindDict("result")) {
      auto bytes = base::WriteJson(*result);
      callback(bytes ? ArcNSString(*bytes) : nil, nil);
    } else if (auto* failure = envelope->FindDict("error")) {
      auto bytes = base::WriteJson(*failure);
      callback(nil, DevToolsError(7, bytes ? ArcNSString(*bytes) : @""));
    } else { callback(nil, DevToolsError(1, @"Missing the `result` or `error` field")); }
  } else {
    NSString* payload = nil;
    NSError* failure = nil;
    if (auto* params = envelope->FindDict("params")) {
      auto bytes = base::WriteJson(*params);
      payload = bytes ? ArcNSString(*bytes) : nil;
    } else {
      failure = DevToolsError(3, @"Missing the `params`");
    }
    NSArray<NSNumber*>* identifiers = [_subscriptions.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSNumber* identifier in identifiers) {
      NSDictionary* subscription = _subscriptions[identifier];
      auto* method = envelope->FindString("method");
      if (method && [subscription[@"method"] isEqual:ArcNSString(*method)]) {
        SubscriptionNotification callback = subscription[@"callback"];
        NotifySubscription(callback, subscription[@"identifier"], payload, failure);
      }
    }
  }
}
@end

ARC_EXPORT @interface ArcBrowserContextDevTools : NSObject {
  __weak ArcBrowserContext* _context;
  base::WeakPtr<content::WebContents> _nativeContents;
}
- (instancetype)initWithArcBrowserContext:(ArcBrowserContext*)context;
- (instancetype)initWithBrowserContextDevTools:(const void*)native;
@end
@implementation ArcBrowserContextDevTools
- (instancetype)initWithArcBrowserContext:(ArcBrowserContext*)context {
  if ((self = [super init])) { _context = context; }
  return self;
}
- (instancetype)initWithBrowserContextDevTools:(const void*)native {
  if ((self = [super init]) && native) {
    _nativeContents = *static_cast<const base::WeakPtr<content::WebContents>*>(native);
  }
  return self;
}
- (ArcWebContents*)webContents {
  return _nativeContents ? [ArcWebContents wrapperForWebContents:_nativeContents.get()] : nil;
}
- (void)close { if (_nativeContents) { _nativeContents->ClosePage(); } }
@end
