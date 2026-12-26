// Copyright 2026 ArcMod. Browser identity, creation parameters and Arc-owned windows.

#import "arc/api/arc_internal.h"

#include "arc/browser/arc_browser_window.h"
#include "arc/browser/extensions_bridge.h"
#include "arc/browser/link_opening.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include "base/auto_reset.h"
#include "base/check.h"
#include "base/memory/weak_ptr.h"
#include "base/functional/bind.h"
#include "base/functional/callback.h"
#include "base/location.h"
#include "base/logging.h"
#include "base/task/single_thread_task_runner.h"
#include "base/time/time.h"
#include <algorithm>
#include <memory>
#include <string>
#include <tuple>
#include <utility>
#include <vector>
#include "base/scoped_observation.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/browser_process.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "chrome/browser/ui/tabs/tab_enums.h"
#include "chrome/browser/ui/tabs/tab_model.h"
#include "chrome/browser/ui/tabs/tab_strip_model_observer.h"
#include "base/supports_user_data.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/profiles/profile_manager.h"
#include "chrome/browser/ui/browser_web_contents_delegate/browser_web_contents_delegate.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/web_modal/browser_window_modal_dialog_delegate.h"
#include "chrome/browser/media/router/media_router_feature.h"
#include "chrome/common/pref_names.h"
#include "components/prefs/pref_service.h"
#include "components/web_modal/web_contents_modal_dialog_manager.h"
#include "chrome/browser/ui/browser_init_state.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface_iterator.h"
#include "chrome/browser/ui/browser_window/public/desktop_browser_window_capabilities.h"
#include "chrome/browser/ui/browser_window/public/create_browser_window.h"
#include "components/sessions/core/session_id.h"
#include "components/tabs/public/tab_interface.h"
#include "content/public/browser/browser_task_traits.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/web_contents.h"
#include "ui/gfx/geometry/rect.h"
#include <optional>

@implementation ArcSessionID {
  std::optional<int32_t> _identifier;
}
- (instancetype)initWithID:(NSInteger)identifier {
  if ((self = [super init])) {
    _identifier = static_cast<int32_t>(identifier);
  }
  return self;
}
- (instancetype)initWithSessionId:(const SessionID*)identifier {
  if ((self = [super init])) {
    _identifier = identifier->id();
  }
  return self;
}
- (NSInteger)identifier {
  CHECK(_identifier);
  return *_identifier;
}
- (NSUInteger)hash {
  CHECK(_identifier);
  return static_cast<NSUInteger>(static_cast<NSInteger>(*_identifier));
}
- (BOOL)isEqual:(id)other {
  return self == other || ([other isKindOfClass:[ArcSessionID class]] &&
                           _identifier == ((ArcSessionID*)other)->_identifier);
}
@end

ARC_EXPORT @interface ArcBrowserCreateParams : NSObject
- (instancetype)initWithBrowserCreateParams:(const void*)params;
@property(nonatomic, readonly) NSString* userTitle;
@property(nonatomic, readonly) BOOL canResize;
@property(nonatomic, readonly) BOOL canMaximize;
@property(nonatomic, readonly) BOOL canFullscreen;
@property(nonatomic, readonly) CGRect initialBounds;
@property(nonatomic, readonly) BOOL initialOriginSpecified;
@property(nonatomic, readonly) CGSize pipSize;
@end

@implementation ArcBrowserCreateParams {
  NSString* _userTitle;
  BOOL _canResize;
  BOOL _canMaximize;
  BOOL _canFullscreen;
  CGRect _initialBounds;
  BOOL _initialOriginSpecified;
  CGSize _pipSize;
}
- (instancetype)initWithBrowserCreateParams:(const void*)params {
  if ((self = [super init])) {
    const auto& native = *static_cast<const BrowserWindowCreateParams*>(params);
    _userTitle = ArcNSString(native.user_title);
    _canResize = native.can_resize;
    _canMaximize = native.can_maximize;
    _canFullscreen = native.can_fullscreen;
    _initialBounds = CGRectMake(native.initial_bounds.x(), native.initial_bounds.y(),
                                native.initial_bounds.width(), native.initial_bounds.height());
    _initialOriginSpecified = native.initial_origin_specified ==
                             BrowserWindowCreateParams::ValueSpecified::kSpecified;
    if (native.pip_options) {
      _pipSize = CGSizeMake(native.pip_options->width, native.pip_options->height);
    }
  }
  return self;
}
- (NSString*)userTitle { return _userTitle; }
- (BOOL)canResize { return _canResize; }
- (BOOL)canMaximize { return _canMaximize; }
- (BOOL)canFullscreen { return _canFullscreen; }
- (CGRect)initialBounds { return _initialBounds; }
- (BOOL)initialOriginSpecified { return _initialOriginSpecified; }
- (CGSize)pipSize { return _pipSize; }
@end

@protocol ArcCoreBrowserDelegate <NSObject>
- (void)browser:(ArcBrowser*)browser didCreateNewWebContents:(ArcWebContents*)contents isActive:(BOOL)isActive;
@end

namespace arc {
// Core-only marker query; implemented after the WebContents weak defaults.
// Presence is queried without constructing or retaining an ObjC wrapper.
bool HasCoreWebContentsData(content::WebContents* contents);

// Whether the app holds this page. One in a window Chrome drew can have a wrapper without the app knowing it.
bool AppKnowsPage(content::WebContents* contents);

// Arc's engine (recorded 2026-12-16): when an extension moves a tab to another window, the app hears that the tab
// closed, and gets the same page as a new one from the window it moved to. This does the first half and drops the
// page's wrapper, so that its insertion does the second.
void ReleaseMovedPage(content::WebContents* contents);
}  // namespace arc

@interface ArcBrowser ()
- (BOOL)isInitialized;
- (BOOL)hasCoreDelegateBridge __attribute__((objc_direct));
- (id<ArcCoreBrowserDelegate>)coreDelegate __attribute__((objc_direct));
- (void)didInsertWebContents:(content::WebContents*)contents active:(BOOL)active
              notifyCreated:(BOOL)notifyCreated __attribute__((objc_direct));
- (BOOL)isGone __attribute__((objc_direct));
- (BOOL)canTake:(ArcWebContents*)page __attribute__((objc_direct));
- (void)keepWaiting:(ArcWebContents*)page __attribute__((objc_direct));
- (void)placeWaitingPages __attribute__((objc_direct));
- (void)placeWaitingPagesSoon __attribute__((objc_direct));
- (void)letWaitingPagesGo __attribute__((objc_direct));
@end
@interface ArcWebContents (CoreTabClosing)
- (void)nativeContentsClosing __attribute__((objc_direct));
- (void)nativeContentsClosingWithRestorationID:(ArcSessionID*)identifier __attribute__((objc_direct));
@end

namespace {
// True while the app itself puts a page in one of its windows. It already knows, and keeps the same wrapper.
bool g_app_is_placing_page = false;
// True while the app itself selects a tab.
bool g_app_is_selecting_tab = false;
// For every new tab, also one in the background, the app brings its window to the front and then itself in front of other
// apps. Not while it hears of a tab that an agent opened in the background.
bool g_windows_stay_put = false;
// True while the app opens a window for an agent: it's on the screen, but behind the app's window in front, and the
// keyboard stays where it is.
bool g_keyboard_stays_put = false;

// Does |work| the next time that |name| is posted for |sender|, unless |window| closes first.
void DoLater(NSWindow* window, NSNotificationName name, id sender, void (^work)()) {
  NSMutableArray* observers = [NSMutableArray array];
  for (NSNotificationName event in @[ name, NSWindowWillCloseNotification ]) {
    const bool closes = event == NSWindowWillCloseNotification;
    [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:event object:closes ? window : sender
                             queue:nil usingBlock:^(NSNotification*) {
      void (^now)() = nil;
      if (!closes) { now = work; }
      for (id observer in observers) { [NSNotificationCenter.defaultCenter removeObserver:observer]; }
      [observers removeAllObjects];
      if (now) { now(); }
    }]];
  }
}

// macOS would put it in a full-screen Space of its own and go there. This way it's on the ordinary desktop. It can be made
// full screen again once the person goes to it.
void StayOutOfFullScreen(NSWindow* window) {
  constexpr NSWindowCollectionBehavior kFullScreen = NSWindowCollectionBehaviorFullScreenPrimary |
      NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorFullScreenNone;
  const NSWindowCollectionBehavior before = window.collectionBehavior & kFullScreen;
  if (before & NSWindowCollectionBehaviorFullScreenNone) { return; }
  window.collectionBehavior = (window.collectionBehavior & ~kFullScreen) | NSWindowCollectionBehaviorFullScreenNone;
  __weak NSWindow* weak = window;
  DoLater(window, NSWindowDidBecomeKeyNotification, window, ^{
    NSWindow* visited = weak;
    visited.collectionBehavior = (visited.collectionBehavior & ~kFullScreen) | before;
  });
}

void ShowBehindFrontWindow(NSWindow* window) {
  NSWindow* front = nil;
  for (const auto& [browser, identifier] : arc::BrowsersInOrder()) {
    NSWindow* other = browser->GetWindow()->GetNativeWindow().GetNativeNSWindow();
    // A hidden app's windows aren't visible.
    if (other == window || !(other.visible || NSApp.hidden)) { continue; }
    front = front ?: other;
    // Little Arc can be in front of the one in full screen.
    if (other.styleMask & NSWindowStyleMaskFullScreen) { StayOutOfFullScreen(window); }
  }
  if (NSApp.hidden) {
    // macOS would show all of the app's windows with one that can hide. But the app only makes the window's browser when the
    // window is ordered in.
    const BOOL can_hide = window.canHide;
    window.canHide = NO;
    [window orderBack:nil];
    [window orderOut:nil];
    window.canHide = can_hide;
    __weak NSWindow* weak = window;
    DoLater(window, NSApplicationDidUnhideNotification, NSApp, ^{
      if (weak && g_browser_process && !g_browser_process->IsShuttingDown()) { ShowBehindFrontWindow(weak); }
    });
  } else if (front) {
    [window orderWindow:NSWindowBelow relativeTo:front.windowNumber];
  } else {
    [window orderFront:nil];
  }
}

void LetWindowsStayPut(Class cls, SEL selector) {
  Method method = class_getInstanceMethod(cls, selector);
  auto original = reinterpret_cast<void (*)(id, SEL, uintptr_t)>(method_getImplementation(method));
  method_setImplementation(method, imp_implementationWithBlock(^(id target, uintptr_t argument) {
    if (g_keyboard_stays_put) {
      if ([target isKindOfClass:NSWindow.class]) { ShowBehindFrontWindow(target); }
    } else if (!g_windows_stay_put) {
      original(target, selector, argument);
    }
  }));
}

// The native BrowserWindowCreateParams constructor and GetType bridge use
// these exact Chrome ordinals; fail compilation if a later Chromium changes it.
static_assert(BrowserWindowInterface::TYPE_NORMAL == 0);
static_assert(BrowserWindowInterface::TYPE_POPUP == 1);
static_assert(BrowserWindowInterface::TYPE_APP_POPUP == 4);
static_assert(BrowserWindowInterface::TYPE_FLOATING == 5);

void NotifyTabChange(ArcBrowser* browser, ArcWebContents* contents, NSString* change) {
  if (browser && contents) {
    [NSNotificationCenter.defaultCenter postNotificationName:kArcBrowserTabsChangedNotification
        object:browser userInfo:@{@"webContents": contents, @"change": change}];
  }
}

// The last tab in one of the browsers of a window for an agent closed. If the others have none either, the window goes too.
void CloseAgentsWindowSoon(ArcBrowser* agents) {
  __weak ArcBrowser* weak = agents;
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(^{
    ArcBrowser* wrapper = weak;
    if (![wrapper browser] || arc::IsClosing([wrapper browser])) { return; }
    for (const auto& [browser, window] : arc::BrowsersInOrder()) {
      if (window == ArcUTF8(wrapper.windowIdentifier) && !browser->GetTabStripModel()->empty()) { return; }
    }
    arcmod::GetLinkOpenHost()->CloseWindow([wrapper browser]);
  }));
}

class ArcBrowserTabsObserver : public TabStripModelObserver {
 public:
  ArcBrowserTabsObserver(BrowserWindowInterface* browser, ArcBrowser* wrapper) : wrapper_(wrapper) {
    browser->GetTabStripModel()->AddObserver(this);
    __weak ArcBrowser* weak_wrapper = wrapper;
    close_subscription_ = browser->RegisterBrowserDidClose(base::BindRepeating(
        [](ArcBrowser* __weak wrapper, BrowserWindowInterface*) {
          ArcBrowser* retained = wrapper;
          if (retained) {
            [NSNotificationCenter.defaultCenter postNotificationName:kArcBrowserWillCloseNotification
                object:retained];
            [retained letWaitingPagesGo];
          }
        }, weak_wrapper));
    cancel_subscription_ = browser->RegisterBrowserCloseCancelled(base::BindRepeating(
        [](ArcBrowser* __weak wrapper, BrowserWindowInterface*, BrowserWindowInterface::ClosingStatus) {
          ArcBrowser* retained = wrapper;
          [retained placeWaitingPagesSoon];
        }, weak_wrapper));
  }
  void OnTabStripModelChanged(TabStripModel* tabs, const TabStripModelChange& change,
                             const TabStripSelectionChange& selection) override {
    // Snapshot native identities before calling out: app delegates and notification
    // observers can synchronously change the tab strip again.
    ArcBrowser* wrapper = wrapper_;
    // Native 4306358 checks the FIRST inserted contents' canonical marker for
    // the whole change, before adopting any new contents. Transfers and public
    // createWebContents returns are already managed and do not emit DidCreate.
    const auto* inserted = change.type() == TabStripModelChange::kInserted
        ? change.GetInsert() : nullptr;
    const bool notify_created = inserted && !inserted->contents.empty() &&
        !g_app_is_placing_page && !arc::AppKnowsPage(inserted->contents.front().contents.get()) &&
        !arc::IsOpeningLink() &&
        [wrapper hasCoreDelegateBridge];
    // Native 43065dc compares each insertion to the current active contents,
    // independently of selection.active_tab_changed(). Popup and app-popup
    // browser types force true (4306614/430663c). Capture before any callout.
    std::vector<bool> inserted_active;
    if (inserted) {
      const content::WebContents* active_at_receipt = tabs->GetActiveWebContents();
      BrowserWindowInterface* native_browser = [wrapper browser];
      const bool popup_active = native_browser &&
          (native_browser->GetType() == BrowserWindowInterface::TYPE_POPUP ||
           native_browser->GetType() == BrowserWindowInterface::TYPE_APP_POPUP);
      inserted_active.reserve(inserted->contents.size());
      for (const auto& entry : inserted->contents) {
        inserted_active.push_back(popup_active || entry.contents.get() == active_at_receipt);
      }
    }
    NSMutableArray<NSDictionary*>* changes = [NSMutableArray array];
    NSMutableArray<NSArray*>* closing = [NSMutableArray array];
    std::vector<base::WeakPtr<content::WebContents>> moved_away;
    auto append = [&](content::WebContents* contents, NSString* kind, bool active = false) {
      ArcWebContents* tab = [ArcWebContents wrapperForWebContents:contents];
      if (tab) { [changes addObject:@{@"webContents": tab, @"change": kind, @"active": @(active)}]; }
    };
    if (change.type() == TabStripModelChange::kInserted) {
      size_t index = 0;
      for (const auto& entry : change.GetInsert()->contents) {
        append(entry.contents.get(), @"inserted", inserted_active[index++]);
      }
    } else if (change.type() == TabStripModelChange::kRemoved) {
      for (const auto& entry : change.GetRemove()->contents) {
        append(entry.contents.get(), @"removed");
        // A page moving to another window is not closing, even when its tab model can't move with it.
        if (entry.tab_detach_reason == tabs::TabInterface::DetachReason::kDelete &&
            entry.remove_reason != TabRemovedReason::kInsertedIntoOtherTabStrip) {
          ArcSessionID* identifier = entry.session_id
              ? [[ArcSessionID alloc] initWithSessionId:&*entry.session_id] : nil;
          if (ArcWebContents* page = [ArcWebContents wrapperForWebContents:entry.contents.get()]) {
            [closing addObject:@[page, identifier ?: NSNull.null]];
          }
        }
        if (entry.remove_reason == TabRemovedReason::kInsertedIntoOtherTabStrip && !g_app_is_placing_page) {
          moved_away.push_back(entry.contents->GetWeakPtr());
        }
      }
    } else if (change.type() == TabStripModelChange::kReplaced) {
      append(change.GetReplace()->new_contents.get(), @"replaced");
    } else if (change.type() == TabStripModelChange::kMoved) {
      append(change.GetMove()->contents.get(), @"moved");
    }
    ArcWebContents* activated = selection.active_tab_changed()
        ? [ArcWebContents wrapperForWebContents:selection.new_contents.get()] : nil;
    for (NSArray* entry in closing) {
      ArcSessionID* identifier = entry[1] == NSNull.null ? nil : entry[1];
      [(ArcWebContents*)entry[0] nativeContentsClosingWithRestorationID:identifier];
    }
    if (change.type() == TabStripModelChange::kRemoved && tabs->empty() && wrapper.openedForAgent &&
        arc::IsAgentPage(change.GetRemove()->contents.front().contents.get())) {
      CloseAgentsWindowSoon(wrapper);
    }
    for (NSDictionary* entry in changes) {
      ArcWebContents* tab = entry[@"webContents"];
      if ([entry[@"change"] isEqual:@"inserted"]) {
        content::WebContents* native = [tab webContents];
        BrowserWindowInterface* browser = [wrapper browser];
        if (browser && !browser->IsDeleteScheduled() && native) {
          [wrapper didInsertWebContents:native
                                active:[entry[@"active"] boolValue]
                         notifyCreated:notify_created];
        }
      }
      NotifyTabChange(wrapper, tab, entry[@"change"]);
    }
    if (activated) { NotifyTabChange(wrapper, activated, @"activated"); }
    [wrapper placeWaitingPagesSoon];
    for (const auto& contents : moved_away) { arc::ReleaseMovedPage(contents.get()); }
    // Something else selected a tab, such as an extension. Arc's engine tells the app (webContentsActivate:, recorded
    // 2026-12-16); otherwise the window keeps showing the old one. In a new task, because the tab strip can't change
    // during this call, and after the one that reports a page inserted just before.
    if (change.type() == TabStripModelChange::kSelectionOnly && activated && !g_app_is_selecting_tab) {
      content::GetUIThreadTaskRunner({})->PostTask(
          FROM_HERE, base::BindOnce(
                         [](base::WeakPtr<content::WebContents> contents) {
                           auto* tab = contents ? tabs::TabInterface::MaybeGetFromContents(contents.get()) : nullptr;
                           const auto& show = arcmod::GetActivateContentsHook();
                           if (tab && tab->IsActivated() && show) { show.Run(contents.get()); }
                         },
                         selection.new_contents->GetWeakPtr()));
    }
  }
  void OnTabChangedAt(tabs::TabInterface* tab, TabChangeType) override {
    NotifyTabChange(wrapper_, [ArcWebContents wrapperForWebContents:tab->GetContents()], @"updated");
  }
  void CloseAllTabsStopped(TabStripModel*, CloseAllStoppedReason) override {
    ArcBrowser* wrapper = wrapper_;
    [wrapper placeWaitingPagesSoon];
  }
 private:
  __weak ArcBrowser* wrapper_;
  base::CallbackListSubscription close_subscription_;
  base::CallbackListSubscription cancel_subscription_;
};
// The native API reports cancellation, rather than whether closure succeeded.
// Keep transport independent of the Objective-C wrapper: already queued
// completions survive wrapper/native teardown.
class CoreBrowserCloseState
    : public std::enable_shared_from_this<CoreBrowserCloseState> {
 public:
  using Callback = void (^)(BOOL canceled);
  using Completion = base::OnceCallback<void(bool)>;
  using Batch = std::vector<Completion>;

  explicit CoreBrowserCloseState(BrowserWindowInterface* browser)
      : browser_(browser->GetWeakPtr()) {}

  static std::shared_ptr<CoreBrowserCloseState> Create(
      BrowserWindowInterface* browser) {
    auto state = std::make_shared<CoreBrowserCloseState>(browser);
    state->close_subscription_ = browser->RegisterBrowserDidClose(
        base::BindRepeating(
            [](std::weak_ptr<CoreBrowserCloseState> weak_state,
               BrowserWindowInterface*) {
              if (auto state = weak_state.lock()) {
                state->NativeDidClose();
              }
            },
            std::weak_ptr<CoreBrowserCloseState>(state)));
    return state;
  }

  ~CoreBrowserCloseState() {
    native_closed_ = true;
    finishing_ = true;
    RunBatch(TakePending(), false);
  }

  void Request(bool skip_beforeunload, Callback callback) {
    auto keep_alive = shared_from_this();
    Completion completion = base::BindOnce(
        [](Callback callback, bool canceled) {
          if (callback) {
            callback(canceled);
          }
        },
        [callback copy]);
    if (native_closed_ || !browser_ || browser_->IsDeleteScheduled() ||
        finishing_) {
      std::move(completion).Run(false);
      return;
    }

    const bool already_pending = !pending_.empty();
    pending_.push_back(std::move(completion));
    // A force/skip request may escalate an existing confirmation. Ordinary
    // additional callers share its eventual result in insertion order.
    if (already_pending && !skip_beforeunload) {
      return;
    }

    UnloadController* unload = UnloadController::From(browser_.get());
    const bool awaiting_confirmation = unload->RunBeforeUnloadForShutdown(
        skip_beforeunload,
        base::BindRepeating(
            [](std::weak_ptr<CoreBrowserCloseState> weak_state,
               bool confirmed) {
              if (auto state = weak_state.lock()) {
                state->Complete(confirmed);
              }
            },
            weak_from_this()));
    // This API does not invoke its confirmation callback when it returns
    // false (including skip-beforeunload and no-handlers paths).
    if (!awaiting_confirmation) {
      Complete(true);
    }
  }

 private:
  Batch TakePending() {
    Batch batch;
    batch.swap(pending_);
    return batch;
  }

  static void RunBatch(Batch batch, bool canceled) {
    for (auto& completion : batch) {
      std::move(completion).Run(canceled);
    }
  }

  void NativeDidClose() {
    auto keep_alive = shared_from_this();
    native_closed_ = true;
    finishing_ = true;
    RunBatch(TakePending(), false);
  }

  void Complete(bool confirmed) {
    auto keep_alive = shared_from_this();
    if (pending_.empty()) {
      return;
    }
    Batch batch = TakePending();
    const bool permitted = confirmed || native_closed_ || !browser_ ||
                           browser_->IsDeleteScheduled() || finishing_;
    if (permitted) {
      // Reentrant requests during these callbacks complete inline with NO,
      // as in the original native finishing/already-closing branch.
      finishing_ = true;
      RunBatch(std::move(batch), false);
      auto browser = browser_;
      if (!native_closed_ && browser && !browser->IsDeleteScheduled()) {
        browser->GetWindow()->Close();
      }
      if (!native_closed_ && browser_) {
        finishing_ = false;
      }
      return;
    }

    // Reset first. It may invoke the native repeating callback again; the
    // detached batch cannot be delivered a second time. The posted task owns
    // its callbacks and does not depend on this state or an Objective-C owner.
    UnloadController::From(browser_.get())->ResetBeforeUnloadForShutdown();
    base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&CoreBrowserCloseState::RunBatch,
                                  std::move(batch), true));
  }

  base::WeakPtr<BrowserWindowInterface> browser_;
  Batch pending_;
  bool native_closed_ = false;
  bool finishing_ = false;
  base::CallbackListSubscription close_subscription_;
};

const char kArcBrowserKey[] = "ArcBrowser";
struct ArcBrowserHolder : base::SupportsUserData::Data {
  ArcBrowser* __strong wrapper;
};
}  // namespace

@interface ArcBrowser ()
- (instancetype)initWithChromeBrowser:(BrowserWindowInterface*)browser;
- (void)takeOwnershipOfWebContents:(ArcWebContents*)contents;
- (void)initializeWindowIdentifier:(NSString*)identifier __attribute__((objc_direct));
@end

@implementation ArcBrowser {
  base::WeakPtr<BrowserWindowInterface> _browser;
  ArcBrowserContext* _context;
  ArcBrowserCreateParams* _browserCreateParams;
  id _sidePanel;
  __weak id<ArcCoreBrowserDelegate> _delegate;
  // Native registration outlives a weak app delegate. Only setDelegate:nil
  // clears it; any later nonnil delegate reuses/reestablishes registration.
  BOOL _hasDelegateBridge;
  std::unique_ptr<ArcBrowserTabsObserver> _tabsObserver;
  std::shared_ptr<CoreBrowserCloseState> _closeState;
  // Pages the app gave this browser while it couldn't take them. A page in another window stays there until it moves.
  NSMutableArray<ArcWebContents*>* _waitingPages;
}
@synthesize windowIdentifier = _windowIdentifier;
@synthesize takesNewTabs = _takesNewTabs;
@synthesize openedForAgent = _openedForAgent;

+ (instancetype)wrapperForBrowser:(BrowserWindowInterface*)browser {
  // Chrome draws extension pop-ups itself; those aren't Arc windows.
  if (!browser || BrowserWindow::FromBrowser(browser)->AsBrowserView()) {
    return nil;
  }
  auto* window = static_cast<arc::ArcBrowserWindow*>(browser->GetWindow());
  auto* holder = static_cast<ArcBrowserHolder*>(window->GetUserData(kArcBrowserKey));
  if (!holder) {
    auto owned = std::make_unique<ArcBrowserHolder>();
    owned->wrapper = [[self alloc] initWithChromeBrowser:browser];
    holder = owned.get();
    window->SetUserData(kArcBrowserKey, std::move(owned));
  }
  return holder->wrapper;
}
- (instancetype)initWithChromeBrowser:(BrowserWindowInterface*)browser {
  if ((self = [super init])) {
    _browser = browser->GetWeakPtr();
    _context = [ArcBrowserContext wrapperForProfile:browser->GetProfile()];
    _browserCreateParams = [[ArcBrowserCreateParams alloc]
        initWithBrowserCreateParams:&BrowserInitState::From(browser)->create_params()];
    Class sidePanelClass = NSClassFromString(@"ArcBrowserSidePanel");
    SEL withBrowser = NSSelectorFromString(@"initWithArcBrowser:");
    _sidePanel = [sidePanelClass instancesRespondToSelector:withBrowser]
                     ? ((id (*)(id, SEL, id))objc_msgSend)([sidePanelClass alloc], withBrowser, self)
                     : [[sidePanelClass alloc] init];
    _tabsObserver = std::make_unique<ArcBrowserTabsObserver>(browser, self);
    _closeState = CoreBrowserCloseState::Create(browser);
    ArcSessionsBrowserCreated(self);
  }
  return self;
}
- (void)setWindowIdentifier:(NSString*)identifier { _windowIdentifier = [identifier copy]; }
- (void)initializeWindowIdentifier:(NSString*)identifier { _windowIdentifier = [identifier copy]; }
- (BrowserWindowInterface*)browser { return _browser.get(); }
- (BOOL)isInitialized { return _browser && !_browser->IsDeleteScheduled(); }
- (NSInteger)type {
  if (!_browser) { return 0; }
  switch (_browser->GetType()) {
    case BrowserWindowInterface::TYPE_NORMAL: return 0;
    case BrowserWindowInterface::TYPE_POPUP: return 1;
    case BrowserWindowInterface::TYPE_APP_POPUP: return 2;
    case BrowserWindowInterface::TYPE_FLOATING: return 3;
    // Original 42fad78 accepts only Chrome 0/1/4/5 (mask 0x33), trapping
    // unsupported live browser types rather than reporting normal/default.
    // Not worth quitting the browser for: a restored web app's window gets here.
    default: LOG(ERROR) << "Arc: unsupported browser type"; return 0;
  }
}
- (void)tryToCloseSkipBeforeUnloadHandlers:(BOOL)skipBeforeUnloadHandlers
                                 callback:(void (^)(BOOL canceled))callback {
  auto state = _closeState;
  if (state) {
    state->Request(skipBeforeUnloadHandlers, callback);
  } else if (callback) {
    callback(NO);
  }
}
- (BOOL)isJavaScriptFromAppleEventsAllowed {
  return _browser && _browser->GetProfile()->GetPrefs()->GetBoolean(
                         prefs::kAllowJavascriptAppleEvents);
}
- (BOOL)isCastEnabled {
  if (!_browser || !media_router::MediaRouterEnabled(_browser->GetProfile())) {
    return NO;
  }
  content::WebContents* active =
      _browser->GetTabStripModel()->GetActiveWebContents();
  auto* manager = active
      ? web_modal::WebContentsModalDialogManager::FromWebContents(active)
      : nullptr;
  // Arc's original getter requires an active contents and its modal manager;
  // chrome::CanRouteMedia also permits the missing-manager case.
  return manager && !manager->IsDialogActive();
}
- (ArcBrowserContext*)context { return _context; }
- (ArcBrowserCreateParams*)browserCreateParams { return _browserCreateParams; }
- (id)sidePanel { return _sidePanel; }
- (ArcSessionID*)sessionId {
  return _browser ? [[ArcSessionID alloc] initWithSessionId:&_browser->GetSessionID()] : nil;
}
- (void)setDelegate:(id)delegate {
  _delegate = delegate;
  _hasDelegateBridge = delegate != nil;
  arc::InstallBrowserExtensions(self, delegate);
  if (delegate) {
    [NSNotificationCenter.defaultCenter postNotificationName:kArcBrowserDidSetDelegateNotification object:self];
  }
}
- (id)delegate { return _delegate; }
- (BOOL)hasCoreDelegateBridge { return _hasDelegateBridge; }
- (id<ArcCoreBrowserDelegate>)coreDelegate { return _delegate; }
- (void)setWindow:(NSWindow*)window {
  if (_browser) {
    static_cast<arc::ArcBrowserWindow*>(_browser->GetWindow())->SetNativeWindow(gfx::NativeWindow(window));
    // A page shown in this window before it had a browser may have none.
    if (window) { [_context returnOwnedContentsToBrowsers]; }
  }
}
- (BOOL)isEqual:(id)other { return self == other; }
- (void)didInsertWebContents:(content::WebContents*)contents active:(BOOL)active
              notifyCreated:(BOOL)notifyCreated {
  ArcWebContents* wrapper = [ArcWebContents wrapperForWebContents:contents];
  const auto native = contents->GetWeakPtr();
  const auto browser = _browser;
  if (ArcSessionsDidInsertWebContents(self, contents)) {
    return;  // reported as a restore by the sessions package
  }
  if (!notifyCreated) { return; }
  __weak ArcBrowser* weak_owner = self;
  __weak ArcWebContents* weak_wrapper = wrapper;
  // Native 43065b0 first posts a weak Browser task with copied contents/active
  // state. Its 42fcf40 receiver checks native contents and chooses the CURRENT
  // delegate bridge at delivery, then invokes the ObjC bridge synchronously.
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(
      [](void (^work)()) { work(); }, ^{
    if (!browser || !native) { return; }
    ArcBrowser* owner __attribute__((objc_precise_lifetime)) = weak_owner;
    ArcWebContents* current __attribute__((objc_precise_lifetime)) = weak_wrapper;
    if (!owner || [owner browser] != browser.get() || !current ||
        [current webContents] != native.get()) { return; }
    id<ArcCoreBrowserDelegate> delegate = [owner coreDelegate];
    if ([delegate respondsToSelector:@selector(browser:didCreateNewWebContents:isActive:)]) {
      // Chromium selects a browser's first tab, and then the app would show it, even from another Space. The first one in
      // a window for an agent is shown, or the window would have nothing but the command bar.
      const bool in_background = arc::AgentWantsBackground(native.get());
      const bool shown = active && (!in_background || owner.openedForAgent);
      const base::AutoReset<bool> staying(&g_windows_stay_put, in_background);
      [delegate browser:owner didCreateNewWebContents:current isActive:shown];
    }
  }));
}
- (ArcWebContents*)createWebContents:(id)configuration {
  if (!_browser) {
    return nil;
  }
  ArcWebContents* wrapper = [ArcWebContents createWithProfile:_browser->GetProfile() configuration:configuration];
  [self takeOwnershipOfWebContents:wrapper];
  return wrapper;
}
- (void)takeOwnershipOfWebContents:(ArcWebContents*)contents {
  [contents setIntendedBrowser:self];
  [contents setCopyPlace:std::nullopt];
  [self takePage:contents active:[contents foregroundForInsertion]];
}
- (BOOL)isGone { return !_browser || _browser->IsDeleteScheduled(); }
// Chromium quits if a page is added or taken away while the tab strip is changing, such as when the app answers a
// closing page by opening another. A page added while the window closes would be closed with it.
- (BOOL)canTake:(ArcWebContents*)page {
  if ([self isGone]) { return NO; }
  const TabStripModel* tabs = _browser->GetTabStripModel();
  content::WebContents* native = [page webContents];
  tabs::TabInterface* tab = native ? tabs::TabInterface::MaybeGetFromContents(native) : nullptr;
  BrowserWindowInterface* source = tab ? tab->GetBrowserWindowInterface() : nullptr;
  return !arc::IsClosing(_browser.get()) && !tabs->IsChanging() && !(source && source->GetTabStripModel()->IsChanging());
}
// Adds or moves a page to this browser. If that isn't possible now, the page waits, because the app doesn't ask again:
// a page without a browser stays on screen, but its links, shortcuts and full screen do nothing.
- (void)takePage:(ArcWebContents*)contents active:(BOOL)active {
  if ([self isGone]) {
    LOG(ERROR) << "Arc: a page was given to a window that is gone";
    [contents returnToBrowserSoon];
    return;
  }
  // Every page the app gives a browser comes through here, so this is where an incognito page is kept out of an ordinary
  // window, which would write its address to the history of open tabs.
  content::WebContents* native = [contents webContents];
  if (!native) { return; }
  if (Profile::FromBrowserContext(native->GetBrowserContext()) != _browser->GetProfile()) {
    LOG(ERROR) << "Arc: a page was given to a window of another profile; not added";
    [contents returnToBrowserSoon];
    return;
  }
  tabs::TabInterface* tab = tabs::TabInterface::MaybeGetFromContents(native);
  BrowserWindowInterface* source = tab ? tab->GetBrowserWindowInterface() : nullptr;
  if (source == _browser.get()) {
    LOG(ERROR) << "Arc: can't move a page to this browser: it's already there";
    return;
  }
  if (![self canTake:contents]) {
    LOG(ERROR) << "Arc: a page waits for a window that is closing or changing";
    [self keepWaiting:contents];
    [self placeWaitingPagesSoon];
    return;
  }
  TabStripModel* target = _browser->GetTabStripModel();
  const base::AutoReset<bool> placing(&g_app_is_placing_page, true);
  const auto copy = [contents copyPlace];
  [contents setCopyPlace:std::nullopt];
  [contents setWantsToBeActive:NO];
  if (auto created = [contents takeOwnedWebContents]) {
    if (!copy) {
      target->InsertWebContentsAt(-1, std::move(created), active ? ADD_ACTIVE : 0);
      return;
    }
    const int source_index = copy->source ? target->GetIndexOfWebContents(copy->source.get()) : TabStripModel::kNoTab;
    const bool beside = source_index != TabStripModel::kNoTab;
    const gfx::Size size = native->GetSize();
    const base::WeakPtr<content::WebContents> inserted = native->GetWeakPtr();
    target->InsertWebContentsAt(beside ? source_index + 1 : -1, std::move(created), ADD_INHERIT_OPENER,
                                beside ? target->GetTabGroupForTab(source_index) : std::nullopt);
    if (!inserted) { return; }
    inserted->Resize(gfx::Rect(size));
    // The tab that was active when the app asked, if it waited.
    const int index = target->GetIndexOfWebContents(inserted.get());
    if (index == TabStripModel::kNoTab) { return; }
    const int opener = copy->opener ? target->GetIndexOfWebContents(copy->opener.get()) : TabStripModel::kNoTab;
    if (opener != TabStripModel::kNoTab && opener != index) {
      target->SetOpenerOfTabAt(index, target->GetTabAtIndex(opener));
    }
    // Not with ADD_ACTIVE, which makes every tab forget its opener.
    if (active) {
      const auto selecting = arc::AppSelectsTab();
      target->ActivateTabAt(index);
    }
    return;
  }
  // A page that is already in a window moves here, still running: Little Arc's "Open in Space", for example.
  // Native 437b014 makes the same checks, appends it, and activates it only in an empty browser.
  if (!source) {
    LOG(ERROR) << "Arc: can't move a page to this browser: it isn't in a browser";
    return;
  }
  TabStripModel* from = source->GetTabStripModel();
  const int index = from->GetIndexOfWebContents(native);
  if (index == TabStripModel::kNoTab) { return; }
  const int add_types = target->empty() ? ADD_ACTIVE | ADD_INHERIT_OPENER : ADD_NONE;
  if (source->GetType() == _browser->GetType()) {
    auto moved = from->DetachTabAtForInsertion(index);
    target->InsertDetachedTabAt(target->count(), std::move(moved), add_types);
  } else {
    // Chromium doesn't let a tab model change window type, only its page (chrome::ConvertPopupToTabbedBrowser).
    auto moved = from->DetachWebContentsAtForInsertion(index);
    target->InsertWebContentsAt(target->count(), std::move(moved), add_types);
  }
}
// In a new task, because the tab strip can't change while it reports a change.
- (void)placeWaitingPagesSoon {
  if (!_waitingPages.count) { return; }
  __weak ArcBrowser* weak_self = self;
  content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(^{
    ArcBrowser* browser __attribute__((objc_precise_lifetime)) = weak_self;
    [browser placeWaitingPages];
  }));
}
- (void)placeWaitingPages {
  if ([self isGone]) {
    [self letWaitingPagesGo];
    return;
  }
  NSArray<ArcWebContents*>* pages = _waitingPages;
  _waitingPages = nil;
  for (ArcWebContents* page in pages) {
    // The app may have closed the page since, or given it to another browser.
    if (![page needsBrowser] || [page intendedBrowser] != self) { continue; }
    if ([self canTake:page]) {
      [self takeLatePage:page];
    } else {
      [self keepWaiting:page];
    }
  }
  // The end of a close is reported, but the end of a change that shows a dialog isn't.
  if (_waitingPages.count && ![self isGone] && !arc::IsClosing(_browser.get())) {
    __weak ArcBrowser* weak_self = self;
    content::GetUIThreadTaskRunner({})->PostDelayedTask(FROM_HERE, base::BindOnce(^{
      ArcBrowser* browser __attribute__((objc_precise_lifetime)) = weak_self;
      [browser placeWaitingPages];
    }), base::Milliseconds(100));
  }
}
- (void)keepWaiting:(ArcWebContents*)page {
  if (!_waitingPages) { _waitingPages = [NSMutableArray array]; }
  if (![_waitingPages containsObject:page]) { [_waitingPages addObject:page]; }
}
- (BOOL)isKeeping:(ArcWebContents*)page { return ![self isGone] && [_waitingPages containsObject:page]; }
// This window closed after all. A page that is on screen goes to the window that shows it.
- (void)letWaitingPagesGo {
  NSArray<ArcWebContents*>* pages = _waitingPages;
  _waitingPages = nil;
  for (ArcWebContents* page in pages) { [page returnToBrowserSoon]; }
}
// For a page that comes later than the app asked. The person may have selected another tab since, so it becomes the
// active one only if it's on screen and the active one isn't. A copy starts out behind its page, so the app also has to
// have selected it.
- (void)takeLatePage:(ArcWebContents*)page {
  content::WebContents* active = [self isGone] ? nullptr : _browser->GetTabStripModel()->GetActiveWebContents();
  const BOOL shows_active = active && [[ArcWebContents wrapperForWebContents:active] isOnScreen];
  const BOOL selected = ![page copyPlace] || [page wantsToBeActive];
  [self takePage:page active:selected && [page isOnScreen] && !shows_active];
  [page fitPageToView];
}
// The browser of the window that shows a page, or |intended| if no window does.
+ (ArcBrowser*)browserForWindow:(NSWindow*)window profile:(Profile*)profile intended:(ArcBrowser*)intended {
  const auto fits = [&](BrowserWindowInterface* browser) {
    return browser && !browser->IsDeleteScheduled() && browser->GetProfile() == profile &&
           !BrowserWindow::FromBrowser(browser)->AsBrowserView() &&
           (!window || browser->GetWindow()->GetNativeWindow().GetNativeNSWindow() == window);
  };
  if (fits([intended browser])) { return intended; }
  BrowserWindowInterface* found = nullptr;
  if (window) {
    GlobalBrowserCollection::GetInstance()->ForEach(
        [&](BrowserWindowInterface* browser) {
          if (fits(browser)) { found = browser; }
          return !found;
        }, BrowserCollection::Order::kActivation);
  }
  if (found) { return [ArcBrowser wrapperForBrowser:found]; }
  window = nil;
  return fits([intended browser]) ? intended : nil;
}
@end

@interface ArcBrowserApplication : NSObject
@end

@implementation ArcBrowserApplication (Core)
- (ArcBrowser*)createBrowser:(ArcBrowserContext*)context withDelegate:(id)delegate forWindow:(NSString*)identifier {
  Profile* profile = [context profileForNewBrowser];
  if (!profile || GetBrowserWindowCreationStatusForProfile(*profile) !=
                      BrowserWindowInterface::CreationStatus::kOk) {
    return nil;
  }
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    LetWindowsStayPut(NSWindow.class, @selector(makeKeyAndOrderFront:));
    LetWindowsStayPut(NSApplication.class, @selector(activateIgnoringOtherApps:));
    if (@available(macOS 14, *)) { LetWindowsStayPut(NSApplication.class, @selector(activate)); }
  });
  BrowserWindowCreateParams params(profile, false);
  params.should_trigger_session_restore = false;
  params.window = new arc::ArcBrowserWindow();
  BrowserWindowInterface* native = CreateBrowserWindow(std::move(params));
  ArcBrowser* browser = [ArcBrowser wrapperForBrowser:native];
  [browser initializeWindowIdentifier:identifier];
  // An incognito window has a browser for each profile too. Its new tabs go to the one of the Space that was shown.
  browser.takesNewTabs = profile->IsOffTheRecord() &&
                         profile->GetOriginalProfile() == ProfileManager::GetLastUsedProfileIfLoaded();
  [browser setDelegate:delegate];
  return browser;
}
- (ArcBrowser*)createPopupBrowser:(ArcBrowserContext*)context withDelegate:(id)delegate {
  Profile* profile = [context profileForNewBrowser];
  if (!profile || GetBrowserWindowCreationStatusForProfile(*profile) !=
                      BrowserWindowInterface::CreationStatus::kOk) {
    return nil;
  }
  BrowserWindowCreateParams params(BrowserWindowInterface::TYPE_POPUP, profile, false);
  params.should_trigger_session_restore = false;
  params.window = new arc::ArcBrowserWindow();
  ArcBrowser* browser = [ArcBrowser wrapperForBrowser:CreateBrowserWindow(std::move(params))];
  [browser setDelegate:delegate];
  return browser;
}
@end

namespace arc {
bool IsClosing(BrowserWindowInterface* browser) {
  return browser->IsDeleteScheduled() || browser->GetTabStripModel()->closing_all() ||
         browser->capabilities()->IsAttemptingToCloseBrowser();
}

bool RestoreBrowserDelegate(content::WebContents* contents, BrowserWindowInterface* browser) {
  auto* expected = BrowserWebContentsDelegate::From(browser);
  content::WebContentsDelegate* current = contents->GetDelegate();
  if (browser->IsDeleteScheduled() || !expected || current == expected) { return false; }
  // Anything but a browser took this page over on purpose.
  bool from_browser = !current;
  GlobalBrowserCollection::GetInstance()->ForEach([&](BrowserWindowInterface* other) {
    from_browser |= current == BrowserWebContentsDelegate::From(other);
    return !from_browser;
  });
  if (!from_browser) { return false; }
  // As Browser::SetAsDelegate does.
  contents->SetDelegate(expected);
  if (auto* dialogs = web_modal::WebContentsModalDialogManager::FromWebContents(contents)) {
    dialogs->SetDelegate(BrowserWindowModalDialogDelegate::From(browser));
  }
  return true;
}

namespace {
content::WebContents* ShownPage(BrowserWindowInterface* browser) {
  content::WebContents* page = browser->GetTabStripModel()->GetActiveWebContents();
  return page && page->GetVisibility() != content::Visibility::HIDDEN &&
                 IsPageIn(page, browser->GetWindow()->GetNativeWindow())
             ? page
             : nullptr;
}

// Whether |window| is one that a person takes for a window of the app: one for pages, or one like Settings.
bool IsAppWindow(NSWindow* window) {
  if (!window.visible || window.parentWindow) { return false; }
  bool for_pages = false;
  GlobalBrowserCollection::GetInstance()->ForEach([&](BrowserWindowInterface* browser) {
    for_pages = browser->GetWindow()->GetNativeWindow().GetNativeNSWindow() == window;
    return !for_pages;
  });
  return for_pages || (window.canBecomeMainWindow && ![window isKindOfClass:NSPanel.class]);
}

// The last of them that had the keyboard.
__weak NSWindow* g_last_key_window = nil;

// The app's window in front, of any kind, also while another app is in front. macOS gives no order for windows on different
// Spaces. If the person's are all on others, it's the one they came from. Nil if that one is gone.
NSWindow* FrontmostWindow() {
  if (NSApp.hidden) { return nil; }
  NSMutableSet<NSWindow*>* agents = [NSMutableSet set];
  for (const auto& [browser, identifier] : BrowsersInOrder()) {
    NSWindow* window = browser->GetWindow()->GetNativeWindow().GetNativeNSWindow();
    if (window && [ArcBrowser wrapperForBrowser:browser].openedForAgent) { [agents addObject:window]; }
  }
  for (NSNumber* number in [NSWindow windowNumbersWithOptions:0]) {
    NSWindow* window = [NSApp windowWithWindowNumber:number.integerValue];
    // An agent's window can be the first one here because it stayed out of the person's full screen.
    if (IsAppWindow(window) && (window == g_last_key_window || ![agents containsObject:window])) { return window; }
  }
  return g_last_key_window.visible ? g_last_key_window : nil;
}
}  // namespace

void RememberLastKeyWindow() {
  [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:nil
      usingBlock:^(NSNotification* event) {
        if (!g_browser_process || g_browser_process->IsShuttingDown()) { return; }
        if (IsAppWindow(event.object)) { g_last_key_window = event.object; }
      }];
}

std::vector<std::pair<BrowserWindowInterface*, std::string>> BrowsersInOrder() {
  struct Entry {
    BrowserWindowInterface* browser;
    std::string window;
    std::tuple<NSUInteger, bool, bool> place;
  };
  std::vector<Entry> entries;
  NSArray<NSWindow*>* windows = NSApp.orderedWindows;
  ForEachCurrentBrowserWindowInterfaceOrderedByActivation([&](BrowserWindowInterface* browser) {
    if (ArcBrowser* wrapper = [ArcBrowser wrapperForBrowser:browser]) {
      entries.push_back({browser, ArcUTF8(wrapper.windowIdentifier),
                         {[windows indexOfObject:browser->GetWindow()->GetNativeWindow().GetNativeNSWindow()],
                          !ShownPage(browser), !wrapper.takesNewTabs}});
    }
    return true;
  });
  std::ranges::stable_sort(entries, {}, &Entry::place);
  std::vector<std::pair<BrowserWindowInterface*, std::string>> browsers;
  for (Entry& entry : entries) { browsers.emplace_back(entry.browser, std::move(entry.window)); }
  return browsers;
}

std::vector<arcmod::AppBrowser> BrowsersForAgents() {
  std::vector<arcmod::AppBrowser> browsers;
  NSWindow* front = FrontmostWindow();
  arcmod::AppBrowser* first = nullptr;
  auto ordered = BrowsersInOrder();
  browsers.reserve(ordered.size());
  for (auto& [browser, identifier] : ordered) {
    NSWindow* window = browser->GetWindow()->GetNativeWindow().GetNativeNSWindow();
    content::WebContents* page = window.visible ? ShownPage(browser) : nullptr;
    browsers.push_back({browser, std::move(identifier), page, false});
    if (!window || window != front) { continue; }
    if (!first) {
      first = &browsers.back();
      first->in_front = true;
    } else if (page) {
      // Two profiles show a page while one Space slides in for another.
      first->in_front = false;
    }
  }
  return browsers;
}

base::AutoReset<bool> KeyboardStaysPut() { return base::AutoReset<bool>(&g_keyboard_stays_put, true); }

base::AutoReset<bool> AppSelectsTab() { return base::AutoReset<bool>(&g_app_is_selecting_tab, true); }

void ReportPageFromUnmanagedSource(content::WebContents* contents) {
  tabs::TabInterface* tab = tabs::TabInterface::MaybeGetFromContents(contents);
  ArcBrowser* browser = tab ? [ArcBrowser wrapperForBrowser:tab->GetBrowserWindowInterface()] : nil;
  if ([browser hasCoreDelegateBridge]) {
    [browser didInsertWebContents:contents active:tab->IsActivated() notifyCreated:YES];
  }
}
}  // namespace arc
