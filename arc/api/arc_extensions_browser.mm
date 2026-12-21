// Copyright 2026 ArcMod. Chrome owns extension execution; Arc's app owns its UI.
#import <AppKit/AppKit.h>

#import "arc/browser/extensions_bridge.h"
#import "arc/browser/extensions_values.h"
#import "arc/browser/extensions_context.h"

#include <map>
#include <memory>
#include <utility>

#include "base/auto_reset.h"
#include "base/check_op.h"
#include "base/functional/bind.h"
#include "base/command_line.h"
#include "base/memory/raw_ptr.h"
#include "base/memory/raw_ref.h"
#include "base/memory/weak_ptr.h"
#include "base/task/single_thread_task_runner.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "base/numerics/safe_conversions.h"
#include "arc/browser/arc_browser_window.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/extensions/api/omnibox/omnibox_api.h"
#include "chrome/browser/extensions/extension_view.h"
#include "chrome/browser/extensions/extension_view_host.h"
#include "chrome/browser/devtools/devtools_window.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/browser_window/public/profile_browser_collection.h"
#include "chrome/browser/ui/extensions/extension_action_delegate.h"
#include "chrome/browser/ui/extensions/extension_action_view_model.h"
#include "chrome/browser/ui/extensions/extensions_container.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "chrome/browser/tab_list/tab_list_interface.h"
#include "chrome/browser/tab_list/tab_list_interface_observer.h"
#include "components/tabs/public/tab_interface.h"
#include "components/input/native_web_keyboard_event.h"
#include "chrome/browser/ui/toolbar/toolbar_actions_model.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/render_widget_host_view.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "components/sessions/content/session_tab_helper.h"
#include "extensions/common/permissions/permission_message_provider.h"
#include "extensions/common/permissions/permission_set.h"
#include "ui/base/models/image_model.h"
#include "ui/base/accelerators/platform_accelerator_cocoa.h"
#include "ui/base/models/menu_model.h"
#include "ui/base/unowned_user_data/scoped_unowned_user_data.h"
#include "ui/gfx/image/image.h"
#include "ui/gfx/image/image_skia.h"
#include "ui/native_theme/native_theme.h"

@protocol ArcExtensionsBrowserDelegate <NSObject>
- (void)browser:(ArcBrowser*)browser didUpdateExtensionToolbarActions:(NSArray*)actions;
- (void)browser:(ArcBrowser*)browser didUpdateExtensionToolbarAction:(ArcExtensionToolbarAction*)action;
- (void)browser:(ArcBrowser*)browser didOpenExtensionPopup:(NSString*)extensionID webContents:(ArcWebContents*)contents;
- (void)browser:(ArcBrowser*)browser didCloseExtensionPopup:(NSString*)extensionID;
- (void)browser:(ArcBrowser*)browser didResizeExtensionPopup:(NSString*)extensionID size:(CGSize)size;
- (long long)browser:(ArcBrowser*)browser extensionGroupIdForTabWithSessionId:(long long)identifier;
- (void)browser:(ArcBrowser*)browser didRequestExtensionPermissions:(ArcExtensionInfo*)info completion:(void (^)(BOOL))completion;
@end

namespace arc {
namespace {
class BrowserExtensions;

// Finds a browser's BrowserExtensions from its unowned user data. BrowserExtensions can't declare its own
// user data key: its base ExtensionsContainer already does, and Chromium 159 forbids a key on both a class and
// its descendant. So this handle carries the typed key and points back at its owner.
class BrowserExtensionsHandle {
 public:
  DECLARE_USER_DATA(BrowserExtensionsHandle);
  BrowserExtensionsHandle(ui::UnownedUserDataHost& host, BrowserExtensions& owner)
      : owner_(owner), scoped_data_(host, *this) {}
  BrowserExtensions& owner() { return *owner_; }
 private:
  raw_ref<BrowserExtensions> owner_;
  ui::ScopedUnownedUserData<BrowserExtensionsHandle> scoped_data_;
};

// The host remains the WebContentsDelegate. This view only supplies Arc's native
// view and size notifications; replacing the host delegate loses extension IPC.
class ActionDelegate : public ExtensionActionDelegate,
                       public extensions::ExtensionView {
 public:
  ActionDelegate(ArcBrowser* browser, id delegate,
                 base::WeakPtr<BrowserExtensions> container)
      : browser_(browser), delegate_(delegate), container_(std::move(container)) {}
  ~ActionDelegate() override {
    weak_factory_.InvalidateWeakPtrs(); delegate_ = nil; HidePopup();
  }
  void AttachToModel(ExtensionActionViewModel* model) override { model_ = model; }
  void DetachFromModel() override { HidePopup(); model_ = nullptr; }
  void RegisterCommand() override {}
  void UnregisterCommand() override {}
  bool IsShowingPopup() const override { return !!host_; }
  gfx::NativeView GetPopupNativeViewForTesting() override { return GetNativeView(); }
  gfx::NativeView GetNativeView() override {
    return host_ ? host_->host_contents()->GetNativeView() : gfx::NativeView();
  }
  void HidePopup() override {
    if (!host_) return;
    ++popup_generation_;
    ShowPopupCallback pending = std::move(pending_callback_);
    NSString* identifier = ArcNSString(model_->GetId());
    // Native queues the event-time close payload before detaching the host.
    QueuePopupCallback(^(id<ArcExtensionsBrowserDelegate> delegate,
                         ArcBrowser* browser) {
      if ([delegate respondsToSelector:@selector(browser:didCloseExtensionPopup:)])
        [delegate browser:browser didCloseExtensionPopup:identifier];
    });
    host_->set_view(nullptr);
    host_.reset();
    if (pending) std::move(pending).Run(nullptr);
  }
  void TriggerPopup(std::unique_ptr<extensions::ExtensionViewHost> host,
                    PopupShowAction show_action, bool by_user,
                    ShowPopupCallback callback) override;
  void ShowContextMenuAsFallback() override;
  void CloseExtensionsMenuIfOpen() override {}
  void ResizeDueToAutoResize(content::WebContents* contents,
                             const gfx::Size& size) override {
    NSString* identifier = ArcNSString(model_->GetId());
    const CGSize snapshot_size = CGSizeMake(size.width(), size.height());
    QueuePopupCallback(^(id<ArcExtensionsBrowserDelegate> delegate,
                         ArcBrowser* browser) {
      if ([delegate respondsToSelector:@selector(browser:didResizeExtensionPopup:size:)])
        [delegate browser:browser didResizeExtensionPopup:identifier
                     size:snapshot_size];
    });
  }
  void RenderFrameCreated(content::RenderFrameHost* frame) override {
    if (auto* view = frame->GetView())
      view->EnableAutoResize(extensions::kExtensionPopupMinSize,
                            extensions::kExtensionPopupMaxSize);
  }
  bool HandleKeyboardEvent(content::WebContents*,
                           const input::NativeWebKeyboardEvent& event) override {
    NSEvent* native_event = event.os_event.Get();
    if (!native_event || native_event.type != NSEventTypeKeyDown ||
        !(native_event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) ||
        !NSApp || !NSApp.mainMenu) {
      return false;
    }
    return [NSApp.mainMenu performKeyEquivalent:native_event];
  }
  void OnLoaded() override {
    if (!host_) return;
    host_->host_contents()->Focus();
    auto weak = weak_factory_.GetWeakPtr();
    ShowPopupCallback callback = std::move(pending_callback_);
    if (show_action_ == PopupShowAction::kShowAndInspect)
      DevToolsWindow::OpenDevToolsWindow(host_->host_contents(),
          DevToolsToggleAction::ShowConsolePanel(),
          DevToolsOpenedByAction::kContextMenuInspect);
    if (callback) std::move(callback).Run(weak ? weak->host_.get() : nullptr);
  }
  void ShowContextMenu();
  base::WeakPtr<ActionDelegate> GetWeakPtr() { return weak_factory_.GetWeakPtr(); }
  void SetDelegate(id delegate) { delegate_ = delegate; }
  void SuppressDelegate() { delegate_ = nil; }
 private:
  void QueuePopupCallback(
      void (^callback)(id<ArcExtensionsBrowserDelegate>, ArcBrowser*)) {
    // SuppressDelegate and destruction intentionally suppress new events.
    // Already queued events use the browser bridge's own weak/epoch policy.
    if (!delegate_) return;
    ArcBrowser* browser = browser_;
    __weak ArcBrowser* weak_browser = browser;
    DispatchBrowserExtensionRequest(browser, ^(id target) {
      ArcBrowser* callback_browser = weak_browser;
      if (callback_browser) callback(target, callback_browser);
    });
  }
  __weak ArcBrowser* browser_;
  __weak id<ArcExtensionsBrowserDelegate> delegate_;
  base::WeakPtr<BrowserExtensions> container_;
  raw_ptr<ExtensionActionViewModel> model_ = nullptr;
  std::unique_ptr<extensions::ExtensionViewHost> host_;
  ShowPopupCallback pending_callback_;
  PopupShowAction show_action_ = PopupShowAction::kShow;
  uint64_t popup_generation_ = 0;
  base::WeakPtrFactory<ActionDelegate> weak_factory_{this};
};

class BrowserExtensions : public base::SupportsUserData::Data,
                          public ExtensionsContainer,
                          public ToolbarActionsModel::Observer,
                          public TabListInterfaceObserver,
                          public content::WebContentsObserver {
 public:
  BrowserExtensions(ArcBrowser* wrapper, id delegate)
      : browser_([wrapper browser]->GetWeakPtr()), wrapper_(wrapper),
        delegate_(delegate), scoped_data_(std::make_unique<
            ui::ScopedUnownedUserData<ExtensionsContainer>>(
                browser_->GetUnownedUserDataHost(), *this)) {
    typed_data_ = std::make_unique<BrowserExtensionsHandle>(browser_->GetUnownedUserDataHost(), *this);
    model_ = ToolbarActionsModel::Get(browser_->GetProfile());
    if (model_) model_->AddObserver(this);
    tab_list_ = TabListInterface::From(browser_.get());
    if (tab_list_) {
      tab_list_->AddTabListInterfaceObserver(this);
      if (auto* active = tab_list_->GetActiveTab()) Observe(active->GetContents());
    }
    close_ = browser_->RegisterBrowserDidClose(base::BindRepeating(
        [](base::WeakPtr<BrowserExtensions> self, BrowserWindowInterface*) {
          if (self) self->Shutdown();
        }, weak_factory_.GetWeakPtr()));
    // Native defers initialization for an already-ready toolbar model.
    // Otherwise its real initialized observer supplies the first population.
    if (model_ && model_->actions_initialized()) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE,
          base::BindOnce(&BrowserExtensions::OnToolbarModelInitialized,
                         weak_factory_.GetWeakPtr()));
    }
  }
  ~BrowserExtensions() override { Shutdown(); }
  void Shutdown() {
    if (shutting_down_) return;
    shutting_down_ = true;
    weak_factory_.InvalidateWeakPtrs();
    Observe(nullptr);
    if (tab_list_) tab_list_->RemoveTabListInterfaceObserver(this);
    tab_list_ = nullptr;
    scoped_data_.reset();
    typed_data_.reset();
    action_updates_.clear();
    if (model_) model_->RemoveObserver(this);
    model_ = nullptr;
    auto actions = std::move(actions_);
    for (auto& [id, action] : actions) {
      auto* delegate = static_cast<ActionDelegate*>(action->delegate());
      delegate->SuppressDelegate();
      delegate->HidePopup();
    }
    actions.clear();
  }
  void SetDelegate(id delegate) {
    if (shutting_down_) return;
    delegate_ = delegate;
    callback_target_present_ = delegate != nil;
    if (!delegate) ++callback_epoch_;
    // Delegate transport changes preserve Chrome's action, popup and timer state.
    for (auto& [id, action] : actions_)
      static_cast<ActionDelegate*>(action->delegate())->SetDelegate(delegate);
  }
  bool DispatchRequest(void (^request)(id delegate)) {
    DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
    if (shutting_down_ || !browser_ || !callback_target_present_) return false;
    content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE,
        base::BindOnce([](base::WeakPtr<BrowserExtensions> self,
                          uint64_t epoch, void (^request)(id)) {
          if (!self || self->callback_epoch_ != epoch) return;
          id delegate = self->delegate_;
          if (delegate) request(delegate);
        }, weak_factory_.GetWeakPtr(), callback_epoch_, request));
    return true;
  }
  id GetDelegate() const { return delegate_; }
  ArcBrowser* GetWrapper() const { return wrapper_; }
  base::WeakPtr<BrowserExtensions> GetWeakPtr() { return weak_factory_.GetWeakPtr(); }
  uint64_t BeginPopup() { return ++popup_serial_; }
  bool IsPopupRequestCurrent(uint64_t serial) const { return popup_serial_ == serial; }
  ToolbarActionViewModel* GetActionForId(const std::string& id) override {
    if (!browser_ || !model_ || !model_->HasAction(id)) return nullptr;
    auto found = actions_.find(id);
    if (found == actions_.end()) {
      auto action = ExtensionActionViewModel::Create(id, browser_.get(),
          std::make_unique<ActionDelegate>(wrapper_, delegate_, weak_factory_.GetWeakPtr()));
      if (!action) return nullptr;
      found = actions_.emplace(id, std::move(action)).first;
    }
    return found->second.get();
  }
  void HideActivePopup() override {
    ++popup_serial_;
    HideActivePopups();
  }
  void HideActivePopups() {
    auto weak = weak_factory_.GetWeakPtr();
    const uint64_t serial = popup_serial_;
    std::vector<base::WeakPtr<ActionDelegate>> delegates;
    for (auto& [id, action] : actions_)
      delegates.push_back(static_cast<ActionDelegate*>(action->delegate())->GetWeakPtr());
    for (auto& delegate : delegates) {
      if (delegate) delegate->HidePopup();
      if (!weak || weak->popup_serial_ != serial) return;
    }
  }
  void CloseExtensionsMenuIfOpen() override {}
  bool ShowToolbarActionPopupForAPICall(const std::string& id,
                                        ShowPopupCallback callback) override {
    auto* action = GetActionForId(id);
    if (!action) { std::move(callback).Run(nullptr); return false; }
    action->TriggerPopupForAPI(std::move(callback)); return true;
  }
  void ToggleExtensionsMenu() override {}
  bool HasAnyExtensions() const override { return model_ && !model_->action_ids().empty(); }
  void OnToolbarActionAdded(const std::string& identifier) override {
    GetActionForId(identifier);
    ScheduleSnapshot();
  }
  void OnToolbarActionRemoved(const std::string& id) override {
    auto weak = weak_factory_.GetWeakPtr();
    action_updates_.erase(id);
    auto removed = actions_.extract(id);
    if (!removed.empty()) removed.mapped()->HidePopup();
    if (weak) weak->ScheduleSnapshot();
  }
  void OnToolbarActionUpdated(const std::string& action_id) override {
    if (updating_action_ || !model_ || shutting_down_) return;
    auto& throttle = action_updates_[action_id];
    if (!throttle) throttle = std::make_unique<ActionUpdateThrottle>();
    const base::TimeDelta interval = model_->IsActionPinned(action_id)
        ? base::Seconds(1) : base::Seconds(5);
    const base::TimeTicks now = base::TimeTicks::Now();
    if (throttle->last_fired.is_null() ||
        now - throttle->last_fired >= interval) {
      FireActionUpdate(action_id);
      return;
    }
    // Repeated updates coalesce at the previous firing's deadline, rather than
    // extending the delay from each incoming event.
    throttle->timer.Start(FROM_HERE,
        interval - (now - throttle->last_fired),
        base::BindOnce(&BrowserExtensions::FireActionUpdate,
                       weak_factory_.GetWeakPtr(), action_id));
  }
  void FireActionUpdate(const std::string& action_id) {
    base::AutoReset<bool> updating(&updating_action_, true);
    PublishActionUpdate(action_id);
    auto found = action_updates_.find(action_id);
    if (found != action_updates_.end()) {
      found->second->last_fired = base::TimeTicks::Now();
      found->second->timer.Stop();
    }
  }
  void PublishActionUpdate(const std::string& action_id) {
    if (!callback_target_present_) return;
    ArcExtensionToolbarAction* snapshot = Snapshot(action_id);
    if (snapshot) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE,
          base::BindOnce([](base::WeakPtr<BrowserExtensions> self,
                            uint64_t epoch, ArcExtensionToolbarAction* value) {
            if (!self || self->callback_epoch_ != epoch) return;
            id<ArcExtensionsBrowserDelegate> delegate = self->delegate_;
            if ([delegate respondsToSelector:@selector(browser:didUpdateExtensionToolbarAction:)])
              [delegate browser:self->wrapper_ didUpdateExtensionToolbarAction:value];
          }, weak_factory_.GetWeakPtr(), callback_epoch_, snapshot));
    }
  }
  void OnToolbarModelInitialized() override {
    if (model_)
      for (const auto& identifier : model_->action_ids()) GetActionForId(identifier);
    ScheduleSnapshot();
  }
  void OnActiveTabChanged(TabListInterface&, tabs::TabInterface* tab) override {
    Observe(tab->GetContents());
    ScheduleActionUpdates();
  }
  void OnTabListDestroyed(TabListInterface& tab_list) override {
    tab_list.RemoveTabListInterfaceObserver(this);
    tab_list_ = nullptr;
    Observe(nullptr);
  }
  void DidFinishNavigation(content::NavigationHandle*) override {
    ScheduleActionUpdates();
  }
  void ScheduleActionUpdates() {
    if (!model_) return;
    for (const auto& identifier : model_->action_ids())
      PublishActionUpdate(identifier);
  }
  void OnToolbarPinnedActionsChanged() override { ScheduleSnapshot(); }
  void OnToolbarActionsModelShutdown() override {
    Shutdown();
  }
  ArcExtensionToolbarAction* Snapshot(const std::string& id) {
    if (!browser_) return nil;
    auto found = actions_.find(id);
    if (found == actions_.end() || !found->second) return nil;
    auto* action = found->second.get();
    auto* active = tab_list_ ? tab_list_->GetActiveTab() : nullptr;
    auto* contents = active ? active->GetContents() : nullptr;
    if (!contents) return nil;
    ExtensionToolbarAction result;
    result.id = id;
    result.accessible_name = action->GetAccessibleName(contents);
    result.tooltip_text = action->GetTooltip(contents);
    result.enabled = action->IsEnabled(contents);
    ui::ImageModel icon = action->GetIcon(contents, gfx::Size(32,32));
    result.icon = Image(gfx::Image(icon.Rasterize(static_cast<ArcBrowserWindow*>(browser_->GetWindow())->GetColorProvider())));
    const auto& pinned = model_->pinned_action_ids();
    for (size_t index = 0; index < pinned.size(); ++index)
      if (pinned[index] == id) result.pinned_position = static_cast<int>(index);
    return [[ArcExtensionToolbarAction alloc] initWithExtensionToolbarAction:&result];
  }
  void ScheduleSnapshot() {
    if (!callback_target_present_ || !model_ || !model_->actions_initialized()) return;
    // Native full refresh snapshots the cache at the event, before posting the
    // delegate. A model with IDs but no valid active-tab snapshots emits none.
    NSMutableArray* snapshots = [NSMutableArray array];
    for (const auto& id : model_->action_ids()) {
      ArcExtensionToolbarAction* value = Snapshot(id);
      if (value) [snapshots addObject:value];
    }
    if (!snapshots.count && !model_->action_ids().empty()) return;
    NSArray* values = [snapshots copy];
    base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE,
        base::BindOnce([](base::WeakPtr<BrowserExtensions> self, uint64_t epoch,
                          NSArray* values) {
          if (!self || self->callback_epoch_ != epoch) return;
          id<ArcExtensionsBrowserDelegate> delegate = self->delegate_;
          if ([delegate respondsToSelector:@selector(browser:didUpdateExtensionToolbarActions:)])
            [delegate browser:self->wrapper_ didUpdateExtensionToolbarActions:values];
        }, weak_factory_.GetWeakPtr(), callback_epoch_, values));
  }
 private:
  base::WeakPtr<BrowserWindowInterface> browser_;
  __weak ArcBrowser* wrapper_;
  __weak id<ArcExtensionsBrowserDelegate> delegate_;
  std::unique_ptr<ui::ScopedUnownedUserData<ExtensionsContainer>> scoped_data_;
  std::unique_ptr<BrowserExtensionsHandle> typed_data_;
  raw_ptr<ToolbarActionsModel> model_ = nullptr;
  raw_ptr<TabListInterface> tab_list_ = nullptr;
  std::map<std::string, std::unique_ptr<ExtensionActionViewModel>> actions_;
  struct ActionUpdateThrottle {
    base::TimeTicks last_fired;
    base::OneShotTimer timer;
  };
  std::map<std::string, std::unique_ptr<ActionUpdateThrottle>> action_updates_;
  bool updating_action_ = false;
  bool shutting_down_ = false;
  bool callback_target_present_ = true;
  uint64_t callback_epoch_ = 0;
  uint64_t popup_serial_ = 0;
  base::CallbackListSubscription close_;
  base::WeakPtrFactory<BrowserExtensions> weak_factory_{this};
};
DEFINE_USER_DATA(BrowserExtensionsHandle);
const char kExtensionsKey[] = "ArcBrowserExtensions";
BrowserExtensions* Bridge(ArcBrowser* wrapper) {
  auto* browser = [wrapper browser];
  if (!browser) return nullptr;
  auto* window = static_cast<ArcBrowserWindow*>(browser->GetWindow());
  return static_cast<BrowserExtensions*>(window->GetUserData(kExtensionsKey));
}

WindowOpenDisposition ExtensionOmniboxDisposition(long long disposition) {
  // Arc's public navigation ordinals differ from Chromium's. Recovered from
  // the original 0x42fc7e0 mapping; unrecognized native values use current tab.
  switch (disposition) {
    case 0: return WindowOpenDisposition::kIgnoreAction;
    case 2:
    case 9:
    case 10: return WindowOpenDisposition::kNewForegroundTab;
    case 3: return WindowOpenDisposition::kNewBackgroundTab;
    case 5: return WindowOpenDisposition::kNewWindow;
    case 6: return WindowOpenDisposition::kNewPopup;
    case 8: return WindowOpenDisposition::kOffTheRecord;
    default: return WindowOpenDisposition::kCurrentTab;
  }
}

void ActionDelegate::TriggerPopup(std::unique_ptr<extensions::ExtensionViewHost> host,
                                  PopupShowAction show_action, bool by_user,
                                  ShowPopupCallback callback) {
  auto weak_before_hide = weak_factory_.GetWeakPtr();
  auto weak_container = container_;
  if (!weak_container) {
    if (callback) std::move(callback).Run(nullptr);
    return;
  }
  const uint64_t serial = weak_container->BeginPopup();
  weak_container->HideActivePopups();
  if (!weak_before_hide || !weak_container || !weak_container->IsPopupRequestCurrent(serial)) {
    if (callback) std::move(callback).Run(nullptr);
    return;
  }
  host_ = std::move(host);
  const uint64_t generation = ++popup_generation_;
  pending_callback_ = std::move(callback);
  show_action_ = show_action;
  host_->set_view(this);
  host_->SetCloseHandler(base::BindOnce([](base::WeakPtr<ActionDelegate> self,
                                          uint64_t generation,
                                          extensions::ExtensionHost*) {
    if (!self) return;
    base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE,
        base::BindOnce([](base::WeakPtr<ActionDelegate> self, uint64_t generation) {
          if (self && self->popup_generation_ == generation) self->HidePopup();
        }, self, generation));
  }, weak_factory_.GetWeakPtr(), generation));
  host_->CreateRendererSoon();
  auto weak = weak_factory_.GetWeakPtr();
  // Native starts the real renderer, then queues DidOpen. Loading/OnLoaded
  // remains a separate path; the queued payload owns only event-time values.
  NSString* identifier = ArcNSString(model_->GetId());
  ArcWebContents* contents =
      [ArcWebContents wrapperForWebContents:host_->host_contents()];
  QueuePopupCallback(^(id<ArcExtensionsBrowserDelegate> delegate,
                       ArcBrowser* browser) {
    if ([delegate respondsToSelector:@selector(browser:didOpenExtensionPopup:webContents:)])
      [delegate browser:browser didOpenExtensionPopup:identifier
                webContents:contents];
  });
  if (weak && weak->popup_generation_ == generation && weak->host_ &&
      weak->host_->has_loaded_once()) weak->OnLoaded();
}

// NSMenu targets carry the model index, including submenus. Chrome's menu model
// owns command enablement, toggles and dispatch, rather than Arc-specific copies.
}  // namespace
}  // namespace arc

@interface ExtensionsMenuTarget : NSObject
- (instancetype)initWithModel:(ui::MenuModel*)model index:(size_t)index;
- (void)invoke:(id)sender;
@end
@implementation ExtensionsMenuTarget {
  base::WeakPtr<ui::MenuModel> _model;
  size_t _index;
}
- (instancetype)initWithModel:(ui::MenuModel*)model index:(size_t)index {
  if ((self = [super init])) { _model = model->AsWeakPtr(); _index = index; } return self;
}
- (void)invoke:(id)sender { if (_model) _model->ActivatedAt(_index); }
@end

namespace arc {
namespace {
NSMenu* MakeMenu(ui::MenuModel* model, NSMutableArray* targets,
                 const ui::ColorProvider* colors) {
  NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
  menu.autoenablesItems = NO;
  for (size_t i=0; i<model->GetItemCount(); ++i) {
    if (!model->IsVisibleAt(i)) continue;
    if (model->GetTypeAt(i) == ui::MenuModel::TYPE_SEPARATOR) {
      [menu addItem:[NSMenuItem separatorItem]]; continue;
    }
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:ArcNSString(model->GetLabelAt(i))
                                               action:@selector(invoke:) keyEquivalent:@""];
    auto* submenu = model->GetSubmenuModelAt(i);
    if (submenu) item.submenu = MakeMenu(submenu, targets, colors);
    else {
      ExtensionsMenuTarget* target = [[ExtensionsMenuTarget alloc] initWithModel:model index:i];
      [targets addObject:target]; item.target = target;
    }
    item.enabled = model->IsEnabledAt(i);
    item.state = model->IsItemCheckedAt(i) ? NSControlStateValueOn : NSControlStateValueOff;
    ui::ImageModel icon = model->GetIconAt(i);
    if (colors && !icon.IsEmpty()) item.image = gfx::Image(icon.Rasterize(colors)).AsNSImage();
    if (model->GetForceShowAcceleratorForItemAt(i)) {
      ui::Accelerator accelerator;
      if (model->GetAcceleratorAt(i, &accelerator)) {
        KeyEquivalentAndModifierMask* key = ui::GetKeyEquivalentAndModifierMaskFromAccelerator(accelerator);
        item.keyEquivalent = key.keyEquivalent ?: @"";
        item.keyEquivalentModifierMask = key.modifierMask;
      }
    }
    [menu addItem:item];
  }
  return menu;
}
void ActionDelegate::ShowContextMenu() {
  auto* model = model_->GetContextMenu(extensions::ExtensionContextMenuModel::ContextMenuSource::kToolbarAction);
  if (!model) return;
  auto weak_model = model->AsWeakPtr();
  model->MenuWillShow();
  if (!weak_model) return;
  auto* browser = [browser_ browser];
  const ui::ColorProvider* colors = browser
      ? static_cast<ArcBrowserWindow*>(browser->GetWindow())->GetColorProvider() : nullptr;
  NSMutableArray* __attribute__((objc_precise_lifetime)) targets = [NSMutableArray array];
  NSMenu* menu = MakeMenu(weak_model.get(), targets, colors);
  [menu popUpMenuPositioningItem:nil atLocation:NSEvent.mouseLocation inView:nil];
  if (weak_model) weak_model->MenuWillClose();
}
void ActionDelegate::ShowContextMenuAsFallback() { ShowContextMenu(); }
}  // namespace

void InstallBrowserExtensions(ArcBrowser* wrapper, id delegate) {
  if (!base::CommandLine::ForCurrentProcess()->HasSwitch("arcmod-host-app") ||
      ![wrapper browser]) return;
  RegisterHostedExtensionAPIs();
  EnsureInternalExtension([wrapper browser]->GetProfile());
  arcmod::GetExtensionGroupIdHook() = base::BindRepeating(
      [](content::WebContents* contents) -> std::optional<int> {
        auto* browser = GlobalBrowserCollection::GetInstance()->FindBrowserWithTab(contents);
        if (!browser) return std::nullopt;
        ArcBrowser* wrapper = BrowserForHostedExtensions(browser);
        if (!wrapper) return std::nullopt;
        id<ArcExtensionsBrowserDelegate> delegate = BrowserExtensionDelegate(wrapper);
        if (![delegate respondsToSelector:@selector(browser:extensionGroupIdForTabWithSessionId:)])
          return std::nullopt;
        return base::saturated_cast<int>([delegate browser:wrapper
            extensionGroupIdForTabWithSessionId:sessions::SessionTabHelper::IdForTab(contents).id()]);
      });
  arcmod::GetExtensionPermissionsHook() = base::BindRepeating(
      [](Profile* profile, const extensions::Extension* extension,
         const extensions::PermissionSet* permissions,
         base::OnceCallback<void(bool)> done) {
        auto* browser = ProfileBrowserCollection::GetForProfile(profile)->GetLastActiveBrowser();
        if (!browser) return false;
        ArcBrowser* wrapper = BrowserForHostedExtensions(browser);
        if (!wrapper) return false;
        id<ArcExtensionsBrowserDelegate> delegate = BrowserExtensionDelegate(wrapper);
        if (![delegate respondsToSelector:@selector(browser:didRequestExtensionPermissions:completion:)])
          return false;
        auto snapshot = MakeExtensionInfo(profile, *extension);
        if (permissions) {
          snapshot.permissions.clear();
          auto* provider = extensions::PermissionMessageProvider::Get();
          for (const auto& message : provider->GetPermissionMessages(
                   provider->GetAllPermissionIDs(*permissions, extension->GetType())))
            snapshot.permissions.push_back(message.message());
        }
        ArcExtensionInfo* info = [[ArcExtensionInfo alloc] initWithExtensionInfo:&snapshot];
        auto completion = std::make_shared<base::OnceCallback<void(bool)>>(std::move(done));
        return DispatchBrowserExtensionRequest(wrapper, ^(id target) {
          id<ArcExtensionsBrowserDelegate> request_delegate = target;
          if (![request_delegate respondsToSelector:
                  @selector(browser:didRequestExtensionPermissions:completion:)]) return;
          [request_delegate browser:wrapper didRequestExtensionPermissions:info
              completion:^(BOOL allowed) {
                // Native permission completion invokes its callback directly.
                // Once dispatched, a later delegate clear does not cancel it.
                if (*completion) std::move(*completion).Run(allowed);
              }];
        });
      });
  if (auto* bridge = Bridge(wrapper)) { bridge->SetDelegate(delegate); return; }
  if (!delegate || ![wrapper browser]) return;
  auto* window = static_cast<ArcBrowserWindow*>([wrapper browser]->GetWindow());
  window->SetUserData(kExtensionsKey, std::make_unique<BrowserExtensions>(wrapper,delegate));
}
bool DispatchBrowserExtensionRequest(ArcBrowser* wrapper,
                                     void (^request)(id delegate)) {
  auto* bridge = Bridge(wrapper);
  return bridge && bridge->DispatchRequest(request);
}
id BrowserExtensionDelegate(ArcBrowser* wrapper) {
  auto* bridge = Bridge(wrapper);
  return bridge ? bridge->GetDelegate() : nil;
}
ArcBrowser* BrowserForHostedExtensions(BrowserWindowInterface* browser) {
  auto* handle = browser ? BrowserExtensionsHandle::Get(browser->GetUnownedUserDataHost()) : nullptr;
  return handle ? handle->owner().GetWrapper() : nil;
}
}  // namespace arc

@implementation ArcBrowser (Extensions)
- (void)executeExtensionAction:(NSString*)identifier {
  if (auto* bridge = arc::Bridge(self))
    if (auto* action = bridge->GetActionForId(ArcUTF8(identifier)))
      action->ExecuteUserAction(ToolbarActionViewModel::InvocationSource::kToolbarButton);
}
- (void)pinExtension:(NSString*)identifier {
  if (auto* browser = [self browser]; browser && !browser->GetProfile()->IsOffTheRecord())
    if (auto* model = ToolbarActionsModel::Get(browser->GetProfile()))
      if (model->HasAction(ArcUTF8(identifier)) && !model->IsActionPinned(ArcUTF8(identifier)) && !model->IsActionForcePinned(ArcUTF8(identifier)))
        model->SetActionVisibility(ArcUTF8(identifier), true);
}
- (void)unpinExtension:(NSString*)identifier {
  if (auto* browser = [self browser]; browser && !browser->GetProfile()->IsOffTheRecord())
    if (auto* model = ToolbarActionsModel::Get(browser->GetProfile()))
      if (model->IsActionPinned(ArcUTF8(identifier)) && !model->IsActionForcePinned(ArcUTF8(identifier)))
        model->SetActionVisibility(ArcUTF8(identifier), false);
}
- (void)moveExtension:(NSString*)identifier targetIndex:(unsigned long long)index {
  if (auto* browser = [self browser]; browser && !browser->GetProfile()->IsOffTheRecord())
    if (auto* model = ToolbarActionsModel::Get(browser->GetProfile()))
      if (model->IsActionPinned(ArcUTF8(identifier)) && index < model->pinned_action_ids().size())
        model->MovePinnedAction(ArcUTF8(identifier), static_cast<size_t>(index));
}
- (void)showExtensionContextMenu:(NSString*)identifier {
  if (auto* bridge = arc::Bridge(self))
    if (auto* action = bridge->GetActionForId(ArcUTF8(identifier)))
      static_cast<arc::ActionDelegate*>(static_cast<ExtensionActionViewModel*>(action)->delegate())->ShowContextMenu();
}
- (void)triggerExtensionOmniboxInput:(NSString*)identifier inputText:(NSString*)input disposition:(long long)disposition {
  // Native compares the public q value as unsigned before browser liveness.
  CHECK_LT(static_cast<unsigned long long>(disposition), 12ULL);
  if (auto* browser = [self browser]) {
    auto* contents = browser->GetTabStripModel()->GetActiveWebContents();
    if (contents) extensions::ExtensionOmniboxEventRouter::OnInputEntered(
        contents, ArcUTF8(identifier), ArcUTF8(input), arc::ExtensionOmniboxDisposition(disposition));
  }
}
@end
