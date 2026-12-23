// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/browser/webkit_player_page.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <optional>
#include <string_view>
#include <utility>

#include "base/functional/bind.h"
#include "base/location.h"
#include "base/logging.h"
#include "base/strings/sys_string_conversions.h"
#include "base/task/sequenced_task_runner.h"
#include "arc/third_party/compass/media/webkit/browser/webkit_player_page_html.h"
#include "arc/third_party/compass/ui/external_layer/external_layer_constants.h"
#include "ui/base/cocoa/remote_layer_api.h"

namespace {

NSString* const kScheme = @"compass-webkit-player";
NSString* const kMessageHandler = @"player";

// Calls a private `-(void)name:(BOOL)` setter if `object` has it.
bool CallBoolSetter(id object, const char* name, BOOL value) {
  SEL selector = sel_registerName(name);
  if (![object respondsToSelector:selector]) {
    return false;
  }
  reinterpret_cast<void (*)(id, SEL, BOOL)>(objc_msgSend)(object, selector,
                                                         value);
  return true;
}

// Whether `object` has a private `-(BOOL)name`, and it says YES.
bool CallBoolGetter(id object, const char* name) {
  SEL selector = sel_registerName(name);
  return [object respondsToSelector:selector] &&
         reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(object, selector);
}

// The hidden window the pages' WKWebViews live in. WebKit renders only
// views in a window; with occlusion detection off it keeps rendering one
// that's offscreen. Their layers are moved out to CAContexts anyway.
NSWindow* HiddenWindow() {
  static NSWindow* window = [] {
    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(-20000, -20000,
                                       compass::kExternalLayerWidth,
                                       compass::kExternalLayerHeight)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.releasedWhenClosed = NO;
    w.ignoresMouseEvents = YES;
    w.excludedFromWindowsMenu = YES;
    w.hasShadow = NO;
    w.collectionBehavior = NSWindowCollectionBehaviorTransient |
                           NSWindowCollectionBehaviorIgnoresCycle |
                           NSWindowCollectionBehaviorFullScreenNone;
    w.contentView = [[NSView alloc]
        initWithFrame:NSMakeRect(0, 0, compass::kExternalLayerWidth,
                                 compass::kExternalLayerHeight)];
    w.contentView.wantsLayer = YES;
    [w orderFrontRegardless];
    return w;
  }();
  return window;
}

id ToObjC(const base::Value& value) {
  switch (value.type()) {
    case base::Value::Type::BOOLEAN:
      return @(value.GetBool());
    case base::Value::Type::INTEGER:
      return @(value.GetInt());
    case base::Value::Type::DOUBLE:
      return @(value.GetDouble());
    case base::Value::Type::STRING:
      return base::SysUTF8ToNSString(value.GetString());
    case base::Value::Type::LIST: {
      NSMutableArray* array = [NSMutableArray array];
      for (const base::Value& item : value.GetList()) {
        [array addObject:ToObjC(item)];
      }
      return array;
    }
    default:
      return [NSNull null];
  }
}

std::optional<base::Value> FromObjC(id object) {
  if ([object isKindOfClass:[NSString class]]) {
    return base::Value(base::SysNSStringToUTF8(object));
  }
  if ([object isKindOfClass:[NSNumber class]]) {
    NSNumber* number = object;
    if (number == (id)kCFBooleanTrue || number == (id)kCFBooleanFalse) {
      return base::Value(number.boolValue);
    }
    return base::Value(number.doubleValue);
  }
  if ([object isKindOfClass:[NSArray class]]) {
    base::ListValue list;
    for (id item in (NSArray*)object) {
      if (std::optional<base::Value> value = FromObjC(item)) {
        list.Append(std::move(*value));
      }
    }
    return base::Value(std::move(list));
  }
  if ([object isKindOfClass:[NSDictionary class]]) {
    base::DictValue dict;
    for (id key in (NSDictionary*)object) {
      if (![key isKindOfClass:[NSString class]]) {
        continue;
      }
      if (std::optional<base::Value> value =
              FromObjC(((NSDictionary*)object)[key])) {
        dict.Set(base::SysNSStringToUTF8(key), std::move(*value));
      }
    }
    return base::Value(std::move(dict));
  }
  return std::nullopt;
}

}  // namespace

// The WKWebView's delegate, message handler and scheme handler, for one
// page.
@interface CompassWebKitPlayerBridge
    : NSObject <WKScriptMessageHandler, WKURLSchemeHandler, WKNavigationDelegate>
- (instancetype)initWithPage:
    (base::WeakPtr<compass::webkit::WebKitPlayerPage>)page;
- (int)addChunk:(NSData*)data;
- (void)dropChunks;
@end

@implementation CompassWebKitPlayerBridge {
  base::WeakPtr<compass::webkit::WebKitPlayerPage> _page;
  NSMutableDictionary<NSNumber*, NSData*>* _chunks;
  int _nextChunk;
}

- (instancetype)initWithPage:
    (base::WeakPtr<compass::webkit::WebKitPlayerPage>)page {
  if ((self = [super init])) {
    _page = std::move(page);
    _chunks = [NSMutableDictionary dictionary];
  }
  return self;
}

- (int)addChunk:(NSData*)data {
  int chunk = _nextChunk++;
  _chunks[@(chunk)] = data;
  return chunk;
}

- (void)dropChunks {
  [_chunks removeAllObjects];
}

// WKScriptMessageHandler:
- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message {
  if (!_page || ![message.body isKindOfClass:[NSDictionary class]]) {
    return;
  }
  NSDictionary* body = message.body;
  base::DictValue dict;
  for (NSString* key in body) {
    if (std::optional<base::Value> value = FromObjC(body[key])) {
      dict.Set(base::SysNSStringToUTF8(key), std::move(*value));
    }
  }
  if (const std::string* op = dict.FindString("op")) {
    _page->OnMessage(*op, dict);
  }
}

// WKURLSchemeHandler: the page, and the bytes of each append, once.
- (void)webView:(WKWebView*)webView
    startURLSchemeTask:(id<WKURLSchemeTask>)task {
  NSURL* url = task.request.URL;
  NSString* path = url.path;
  NSData* data = nil;
  NSString* type = @"application/octet-stream";
  if ([path isEqualToString:@"/"] || [path isEqualToString:@"/index.html"]) {
    std::string_view html = compass::webkit::kPlayerPageHtml;
    data = [NSData dataWithBytes:html.data() length:html.size()];
    type = @"text/html";
  } else if ([path hasPrefix:@"/chunk/"]) {
    NSNumber* chunk = @([path substringFromIndex:7].intValue);
    data = _chunks[chunk];
    [_chunks removeObjectForKey:chunk];
  }
  if (!data) {
    [task didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                                               code:NSURLErrorFileDoesNotExist
                                           userInfo:nil]];
    return;
  }
  NSHTTPURLResponse* response = [[NSHTTPURLResponse alloc]
       initWithURL:url
        statusCode:200
       HTTPVersion:@"HTTP/1.1"
      headerFields:@{
        @"Content-Type" : type,
        @"Content-Length" : @(data.length).stringValue,
      }];
  [task didReceiveResponse:response];
  [task didReceiveData:data];
  [task didFinish];
}

- (void)webView:(WKWebView*)webView stopURLSchemeTask:(id<WKURLSchemeTask>)task {
}

// WKNavigationDelegate:
- (void)webView:(WKWebView*)webView
    didFinishNavigation:(WKNavigation*)navigation {
  if (_page) {
    _page->OnLoaded();
  }
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView*)webView {
  if (_page) {
    _page->OnGone();
  }
}

// Nothing navigates away from the player page.
- (void)webView:(WKWebView*)webView
    decidePolicyForNavigationAction:(WKNavigationAction*)action
                    decisionHandler:
                        (void (^)(WKNavigationActionPolicy))decisionHandler {
  decisionHandler([action.request.URL.scheme isEqualToString:kScheme]
                      ? WKNavigationActionPolicyAllow
                      : WKNavigationActionPolicyCancel);
}

@end

namespace compass::webkit {

struct WebKitPlayerPage::Platform {
  WKWebView* __strong web_view;
  CAContext* __strong context;
  CompassWebKitPlayerBridge* __strong bridge;
};

// static
scoped_refptr<WebKitPlayerPage> WebKitPlayerPage::Create(
    const std::optional<std::string>& data_store_id) {
  scoped_refptr<WebKitPlayerPage> page(new WebKitPlayerPage());
  if (!page->Init(data_store_id)) {
    return nullptr;
  }
  return page;
}

WebKitPlayerPage::WebKitPlayerPage()
    : platform_(std::make_unique<Platform>()) {}

WebKitPlayerPage::~WebKitPlayerPage() {
  if (platform_->web_view) {
    [platform_->web_view.configuration.userContentController
        removeScriptMessageHandlerForName:kMessageHandler];
    platform_->web_view.navigationDelegate = nil;
    [platform_->web_view stopLoading];
    [platform_->web_view removeFromSuperview];
  }
  platform_->context.layer = nil;
}

bool WebKitPlayerPage::Init(const std::optional<std::string>& data_store_id) {
  if (!ui::RemoteLayerAPISupported()) {
    return false;
  }
  Platform& p = *platform_;
  p.bridge =
      [[CompassWebKitPlayerBridge alloc] initWithPage:weak_factory_.GetWeakPtr()];

  WKWebViewConfiguration* config = [[WKWebViewConfiguration alloc] init];
  // The site, in Chromium, makes its own requests, license requests
  // included; the store is for FairPlay's device identity, kept per profile.
  config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
  if (data_store_id) {
    NSUUID* uuid = [[NSUUID alloc]
        initWithUUIDString:base::SysUTF8ToNSString(*data_store_id)];
    if (@available(macOS 14.0, *)) {
      if (uuid) {
        config.websiteDataStore =
            [WKWebsiteDataStore dataStoreForIdentifier:uuid];
      }
    }
  }
  config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
  // Chromium tells macOS what the tab plays, and handles the media keys. WebKit
  // would add an entry of its own, which can become the active one. macOS 15's
  // can be told not to; in macOS 26's the setter does nothing.
  CallBoolSetter(config.preferences,
                 "_setRequiresPageVisibilityForVideoToBeNowPlayingForTesting:",
                 YES);
  if (!CallBoolGetter(
          config.preferences,
          "_requiresPageVisibilityForVideoToBeNowPlayingForTesting")) {
    LOG(WARNING) << "WebKit player: it shows up in Now Playing itself";
  }
  [config setURLSchemeHandler:p.bridge forURLScheme:kScheme];
  // EME needs a secure context, which a custom scheme isn't unless WebKit
  // is told so (WKProcessPoolPrivate.h).
  SEL secure = sel_registerName("_registerURLSchemeAsSecure:");
  // (processPool is deprecated API, hence KVC.)
  id pool = [config valueForKey:@"processPool"];
  if ([pool respondsToSelector:secure]) {
    reinterpret_cast<void (*)(id, SEL, NSString*)>(objc_msgSend)(pool, secure,
                                                                 kScheme);
  } else {
    LOG(ERROR) << "WebKit player: no _registerURLSchemeAsSecure:";
  }
  [config.userContentController addScriptMessageHandler:p.bridge
                                                    name:kMessageHandler];

  p.web_view = [[WKWebView alloc]
      initWithFrame:NSMakeRect(0, 0, compass::kExternalLayerWidth,
                               compass::kExternalLayerHeight)
      configuration:config];
  p.web_view.navigationDelegate = p.bridge;
  // Without this WebKit pauses the video of a view it thinks is hidden.
  if (!CallBoolSetter(p.web_view, "_setWindowOcclusionDetectionEnabled:",
                      NO)) {
    LOG(ERROR) << "WebKit player: no _setWindowOcclusionDetectionEnabled:";
    return false;
  }
  [HiddenWindow().contentView addSubview:p.web_view];

  p.context = [CAContext contextWithCGSConnection:CGSMainConnectionID()
                                          options:@{}];
  if (!p.context) {
    return false;
  }
  [p.web_view
      loadRequest:[NSURLRequest
                      requestWithURL:[NSURL URLWithString:
                                                @"compass-webkit-player://"
                                                @"player/index.html"]]];
  return true;
}

uint32_t WebKitPlayerPage::ca_context_id() const {
  return platform_->context.contextId;
}

int WebKitPlayerPage::AddChunk(base::span<const uint8_t> data) {
  return [platform_->bridge
      addChunk:[NSData dataWithBytes:data.data() length:data.size()]];
}

void WebKitPlayerPage::Reset() {
  // Appends that wait in the page's queue are never run.
  [platform_->bridge dropChunks];
  Relay(base::DictValue().Set("op", "reset").Set("generation", ++generation_));
}

void WebKitPlayerPage::Offer() {
  if (gone_ || waiting_.empty() || (player_ && player_->IsBusy())) {
    return;
  }
  // The newest: after a skip, that's the track the person chose, not the one
  // that was ready before.
  Client* next = waiting_.back();
  waiting_.pop_back();
  next->OnPageFree();
}

void WebKitPlayerPage::OfferIn(base::TimeDelta delay) {
  base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
      FROM_HERE,
      base::BindOnce(&WebKitPlayerPage::Offer, weak_factory_.GetWeakPtr()),
      delay);
}

// static
void WebKitPlayerPage::ClearDataStore(const std::string& data_store_id,
                                      base::Time since,
                                      bool all) {
  if (@available(macOS 14.0, *)) {
    NSUUID* uuid = [[NSUUID alloc]
        initWithUUIDString:base::SysUTF8ToNSString(data_store_id)];
    NSDate* date = since.is_null() ? NSDate.distantPast : since.ToNSDate();
    // Until a process has made its first store, asking WebKit for the list
    // crashes. This one isn't kept.
    [WKWebsiteDataStore nonPersistentDataStore];
    // Asking for a store makes it.
    [WKWebsiteDataStore fetchAllDataStoreIdentifiers:^(
                            NSArray<NSUUID*>* identifiers) {
      if (!uuid || ![identifiers containsObject:uuid]) {
        return;
      }
      // Its data first: WebKit keeps a store that a page still uses.
      [[WKWebsiteDataStore dataStoreForIdentifier:uuid]
          removeDataOfTypes:[WKWebsiteDataStore allWebsiteDataTypes]
              modifiedSince:date
          completionHandler:^{
            if (all) {
              [WKWebsiteDataStore
                  removeDataStoreForIdentifier:uuid
                             completionHandler:^(NSError* error) {
                               if (error) {
                                 LOG(WARNING) << "WebKit player: an emptied "
                                                 "data store stays";
                               }
                             }];
            }
          }];
    }];
  }
}

void WebKitPlayerPage::OnLoaded() {
  Platform& p = *platform_;
  if (loaded_) {
    return;
  }
  loaded_ = true;
  // The view's layer becomes the context's root: the GPU process hosts it
  // where the page draws the video hole.
  CALayer* layer = p.web_view.layer;
  [layer removeFromSuperlayer];
  layer.frame = CGRectMake(0, 0, compass::kExternalLayerWidth,
                           compass::kExternalLayerHeight);
  p.context.layer = layer;
  std::vector<base::DictValue> pending = std::move(pending_);
  for (auto& message : pending) {
    Relay(std::move(message));
  }
}

void WebKitPlayerPage::OnGone() {
  gone_ = true;
  pending_.clear();
  [platform_->bridge dropChunks];
  // The clients may drop the page.
  scoped_refptr<WebKitPlayerPage> keep(this);
  if (player_) {
    player_->OnPageGone();
  }
  auto waiting = std::move(waiting_);
  waiting_.clear();
  for (Client* player : waiting) {
    player->OnPageGone();
  }
  auto cdms = cdms_;
  for (auto& [id, cdm] : cdms) {
    cdm->OnPageGone();
  }
}

void WebKitPlayerPage::OnMessage(const std::string& op,
                                 const base::DictValue& message) {
  // Only the operation: "cdm." messages carry the license exchange.
  VLOG(op == "state" ? 2 : 1) << "WebKit player page: " << op;
  Client* client = player_.get();
  if (op.starts_with("cdm.")) {
    const std::string* cdm = message.FindString("cdm");
    auto it = cdm ? cdms_.find(*cdm) : cdms_.end();
    client = it == cdms_.end() ? nullptr : it->second.get();
  } else if (message.FindDouble("generation").value_or(-1) != generation_) {
    return;
  }
  if (client) {
    client->OnPageMessage(op, message);
  }
}

void WebKitPlayerPage::Relay(base::DictValue message) {
  if (gone_) {
    return;
  }
  if (!loaded_) {
    pending_.push_back(std::move(message));
    return;
  }
  const std::string* op = message.FindString("op");
  VLOG(op && *op == "append" ? 2 : 1)
      << "WebKit player relay: " << (op ? *op : std::string());
  NSMutableDictionary* m = [NSMutableDictionary dictionary];
  for (auto [key, value] : message) {
    m[base::SysUTF8ToNSString(key)] = ToObjC(value);
  }
  [platform_->web_view callAsyncJavaScript:@"relay(m)"
                                 arguments:@{@"m" : m}
                                   inFrame:nil
                            inContentWorld:WKContentWorld.pageWorld
                         completionHandler:^(id result, NSError* error) {
                           if (error) {
                             LOG(ERROR) << "WebKit player: relay() failed: "
                                        << base::SysNSStringToUTF8(
                                               error.localizedDescription);
                           }
                         }];
}

}  // namespace compass::webkit
