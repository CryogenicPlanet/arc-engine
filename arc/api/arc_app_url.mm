// Copyright 2026 ArcMod. Application URL loads use Chromium's system network context.
#include "arc/api/arc_internal.h"
#include <array>
#include <cmath>
#include <map>
#include <optional>
#include "base/functional/bind.h"
#include "base/files/file_path.h"
#include "base/no_destructor.h"
#include "base/uuid.h"
#include "base/task/sequenced_task_runner.h"
#include "chrome/browser/profiles/profile.h"
#include "content/public/browser/storage_partition.h"
#include "net/http/http_util.h"
#include "net/base/net_errors.h"
#include "net/base/registry_controlled_domains/registry_controlled_domain.h"
#include "net/base/url_util.h"
#include "components/url_formatter/url_formatter.h"
#include "url/url_canon.h"
#include "chrome/browser/net/system_network_context_manager.h"
#include "net/base/load_flags.h"
#include "net/http/http_response_headers.h"
#include "net/traffic_annotation/network_traffic_annotation.h"
#include "services/network/public/cpp/resource_request.h"
#include "services/network/public/cpp/simple_url_loader.h"
#include "services/network/public/cpp/simple_url_loader_stream_consumer.h"
#include "services/network/public/mojom/url_loader_factory.mojom.h"
#include "services/network/public/cpp/shared_url_loader_factory.h"
#include "services/network/public/mojom/url_response_head.mojom.h"

@protocol ArcURLLoadDelegate <NSObject>
- (void)didProgress:(NSString*)token withProgress:(int)progress;
- (void)didReceiveHeaders:(NSString*)token withFinalURL:(NSString*)url withCode:(int)code withHeaders:(NSDictionary*)headers;
- (void)didReceiveData:(NSString*)token withData:(NSData*)data;
- (void)didFinish:(NSString*)token;
- (void)didFail:(NSString*)token withError:(int)error;
@end

ARC_EXPORT @interface ArcURLUtilities : NSObject
+ (NSString*)effectiveTopLevelDomainFromHost:(NSString*)host
                  includePrivateRegistries:(BOOL)includePrivate;
+ (NSString*)formatHostForDisplay:(NSString*)host;
@end
@implementation ArcURLUtilities
+ (NSString*)effectiveTopLevelDomainFromHost:(NSString*)host
                  includePrivateRegistries:(BOOL)includePrivate {
  std::string raw = ArcUTF8(host);
  url::RawCanonOutput<128> output;
  url::CanonHostInfo info;
  url::CanonicalizeIPAddress(raw, &output, &info);
  if (info.IsIPAddress()) return nil;
  namespace domains = net::registry_controlled_domains;
  auto suffix = domains::PermissiveGetHostRegistry(
      raw, domains::EXCLUDE_UNKNOWN_REGISTRIES,
      includePrivate ? domains::INCLUDE_PRIVATE_REGISTRIES
                     : domains::EXCLUDE_PRIVATE_REGISTRIES);
  return suffix && !suffix->empty() ? ArcNSString(*suffix) : nil;
}
+ (NSString*)formatHostForDisplay:(NSString*)host {
  std::string raw = ArcUTF8(host);
  url::CanonHostInfo info;
  std::string canonical = net::CanonicalizeHost(raw, &info);
  if (canonical.empty()) return ArcNSString(raw);
  if (info.IsIPAddress()) return ArcNSString(canonical);
  if (!net::IsCanonicalizedHostCompliant(canonical)) return ArcNSString(raw);
  return ArcNSString(url_formatter::IDNToUnicode(canonical));
}
@end

// Internal request state is copied directly, matching the native config bridge.
// Defaults preserve the old loader's Objective-C nil-message behavior.
struct ArcAppURLLoadSnapshot {
  GURL url;
  NSUInteger method = 0;
  std::map<std::string, std::string> headers;
  NSUInteger cache_policy = 0;
  bool follow_redirects = false;
  std::string payload_data;
  std::string payload_content_type;
  base::FilePath payload_file;
  double timeout = 0;
  bool block_local_request = false;
  bool stream_response_data = false;
};

ARC_EXPORT @interface ArcURLLoadConfiguration : NSObject {
  NSURL* _url;
  NSUInteger _method;
  NSData* _payloadData;
  NSURL* _payloadFileURL;
  NSString* _payloadContentType;
  std::map<std::string, std::string> _headerValues;
  BOOL _followRedirects;
  BOOL _streamResponseData;
  double _timeout;
  NSUInteger _cachePolicy;
  BOOL _blockLocalRequest;
}
@property(nonatomic, strong) NSURL* url;
@property(nonatomic) NSUInteger method;
@property(nonatomic, strong) NSString* payload;
@property(nonatomic, strong) NSData* payloadData;
@property(nonatomic, strong) NSURL* payloadFileURL;
@property(nonatomic, strong) NSString* payloadContentType;
@property(nonatomic, strong) NSDictionary* headers;
@property(nonatomic) BOOL followRedirects;
@property(nonatomic) BOOL streamResponseData;
@property(nonatomic) double timeout;
@property(nonatomic) NSUInteger cachePolicy;
@property(nonatomic) BOOL blockLocalRequest;
// A direct method has no runtime selector entry for the boundary recorder.
- (ArcAppURLLoadSnapshot)appURLLoadSnapshot __attribute__((objc_direct));
@end
@implementation ArcURLLoadConfiguration
- (ArcAppURLLoadSnapshot)appURLLoadSnapshot {
  ArcAppURLLoadSnapshot snapshot;
  GURL url = ArcGURL(_url);
  // The public URL getter returns nil for invalid GURLs.
  snapshot.url = url.is_valid() ? std::move(url) : GURL();
  snapshot.method = _method;
  snapshot.headers = _headerValues;
  snapshot.cache_policy = _cachePolicy;
  snapshot.follow_redirects = _followRedirects;
  const NSUInteger payload_length = _payloadData.length;
  if (payload_length > 0) {
    snapshot.payload_data.assign(static_cast<const char*>(_payloadData.bytes),
                                 payload_length);
  }
  snapshot.payload_content_type = ArcUTF8(_payloadContentType);
  // Match the canonical URL exposed by payloadFileURL before decoding its path.
  NSURL* file_url = ArcNSURL(ArcGURL(_payloadFileURL));
  if (file_url.isFileURL) {
    snapshot.payload_file = base::FilePath(ArcUTF8(file_url.path));
  }
  snapshot.timeout = _timeout;
  snapshot.block_local_request = _blockLocalRequest;
  snapshot.stream_response_data = _streamResponseData;
  return snapshot;
}
- (instancetype)init {
  if ((self = [super init])) {
    _payloadData = [NSData data];
    _payloadContentType = @"";
    _followRedirects = YES;
  }
  return self;
}
- (NSURL*)url { return ArcNSURL(ArcGURL(_url)); }
- (void)setUrl:(NSURL*)url { _url = [url copy]; }
- (NSURL*)payloadFileURL { return ArcNSURL(ArcGURL(_payloadFileURL)); }
- (void)setPayloadFileURL:(NSURL*)url { _payloadFileURL = [url copy]; }
- (NSString*)payload { return [[NSString alloc] initWithData:_payloadData encoding:NSUTF8StringEncoding]; }
- (void)setPayload:(NSString*)payload {
  std::string bytes = ArcUTF8(payload);
  _payloadData = [NSData dataWithBytes:bytes.data() length:bytes.size()];
}
- (NSData*)payloadData { return [NSData dataWithBytes:_payloadData.bytes length:_payloadData.length]; }
- (void)setPayloadData:(NSData*)data { _payloadData = [data copy] ?: [NSData data]; }
- (NSDictionary*)headers {
  NSMutableDictionary* headers = [NSMutableDictionary dictionary];
  for (const auto& [name, value] : _headerValues) {
    headers[ArcNSString(name)] = ArcNSString(value);
  }
  return [headers copy];
}
- (void)setHeaders:(NSDictionary*)headers {
  _headerValues.clear();
  for (NSString* name in headers) {
    _headerValues[ArcUTF8(name)] = ArcUTF8(headers[name]);
  }
}
- (NSString*)payloadContentType { return ArcNSString(ArcUTF8(_payloadContentType)); }
- (void)setPayloadContentType:(NSString*)type { _payloadContentType = ArcNSString(ArcUTF8(type)); }
- (NSUInteger)method { return _method; }
- (void)setMethod:(NSUInteger)method { _method = method <= 3 ? method : 0; }
- (NSUInteger)cachePolicy { return _cachePolicy; }
- (void)setCachePolicy:(NSUInteger)policy { _cachePolicy = policy == 1 ? 1 : 0; }
- (BOOL)followRedirects { return _followRedirects; }
- (void)setFollowRedirects:(BOOL)value { _followRedirects = value; }
- (BOOL)streamResponseData { return _streamResponseData; }
- (void)setStreamResponseData:(BOOL)value { _streamResponseData = value; }
- (double)timeout { return _timeout; }
- (void)setTimeout:(double)value { _timeout = value; }
- (BOOL)blockLocalRequest { return _blockLocalRequest; }
- (void)setBlockLocalRequest:(BOOL)value { _blockLocalRequest = value; }
@end

// Chromium invokes this consumer on the same sequence as the load.
class ArcURLStreamConsumer final : public network::SimpleURLLoaderStreamConsumer {
 public:
  ArcURLStreamConsumer(base::RepeatingCallback<bool(std::string_view)> data,
                       network::SimpleURLLoader::BodyAsStringCallback complete)
      : data_(std::move(data)), complete_(std::move(complete)) {}
  void OnDataReceived(std::string_view data, base::OnceClosure resume) override {
    if (data_.Run(data)) std::move(resume).Run();
  }
  void OnComplete(bool success) override { std::move(complete_).Run(std::nullopt); }
  void OnRetry(base::OnceClosure retry) override { std::move(retry).Run(); }
 private:
  base::RepeatingCallback<bool(std::string_view)> data_;
  network::SimpleURLLoader::BodyAsStringCallback complete_;
};

ARC_EXPORT @interface ArcURLLoadCancellationToken : NSObject {
 @public
  // Destroy the loader before the consumer it references.
  std::unique_ptr<ArcURLStreamConsumer> _consumer;
  std::unique_ptr<network::SimpleURLLoader> _loader;
  // Native URL-load adapters retain their delegate until the request ends.
  id<ArcURLLoadDelegate> _delegate;
  NSString* _identifier;
  BOOL _terminal;
}
- (instancetype)initWithToken:(const void*)token;
@end
@implementation ArcURLLoadCancellationToken
- (instancetype)initWithToken:(const void*)token {
  if ((self = [super init])) {
    _identifier = token ? ArcNSString(*static_cast<const std::string*>(token)) : @"";
  }
  return self;
}
@end

// Requests outlive the caller's reference to the cancellation token, until completion or cancellation.
static NSMutableSet<ArcURLLoadCancellationToken*>* PendingLoads() {
  static base::NoDestructor<NSMutableSet<ArcURLLoadCancellationToken*>*> pending(
      [NSMutableSet set]);
  return *pending;
}

ARC_EXPORT @interface ArcBrowserApplication : NSObject
@end
static ArcURLLoadCancellationToken* LoadURL(const ArcAppURLLoadSnapshot& snapshot, id<ArcURLLoadDelegate> delegate, network::SharedURLLoaderFactory* factory) {
  std::string identifier = base::Uuid::GenerateRandomV4().AsLowercaseString();
  ArcURLLoadCancellationToken* token = [[ArcURLLoadCancellationToken alloc] initWithToken:&identifier];
  token->_delegate = delegate;
  auto request = std::make_unique<network::ResourceRequest>();
  request->url = snapshot.url;
  constexpr std::array<const char*, 4> methods = {"GET", "HEAD", "POST", "PUT"};
  request->method = methods[snapshot.method <= 3 ? snapshot.method : 0];
  for (const auto& [name, value] : snapshot.headers) {
    // SetHeader is fatal for a header that isn't valid.
    if (net::HttpUtil::IsValidHeaderName(name) && net::HttpUtil::IsValidHeaderValue(value)) {
      request->headers.SetHeader(name, value);
    }
  }
  if (snapshot.cache_policy == 1) request->load_flags = net::LOAD_BYPASS_CACHE;
  if (!snapshot.follow_redirects) request->redirect_mode = network::mojom::RedirectMode::kManual;
  token->_loader = network::SimpleURLLoader::Create(std::move(request), net::DefineNetworkTrafficAnnotation("arc_application_url_loader", R"(
    semantics {
      sender: "Arc application URL loader"
      description: "Fetches resources requested by the host application."
      trigger: "The host application calls its engine URL loader."
      data: "URL, request headers, and optional request body supplied by the application."
      destination: OTHER
      destination_other: "The URL selected by the application."
    }
    policy {
      cookies_allowed: YES
      cookies_store: "System network context"
      setting: "Controlled by the host application."
      policy_exception_justification: "The host application owns request policy."
    })"));
  bool has_upload = false;
  if ((snapshot.method == 2 || snapshot.method == 3) && !snapshot.payload_data.empty()) {
    has_upload = true;
    token->_loader->AttachStringForUpload(snapshot.payload_data, snapshot.payload_content_type);
  } else if ((snapshot.method == 2 || snapshot.method == 3) && !snapshot.payload_file.empty()) {
    has_upload = true;
    token->_loader->AttachFileForUpload(snapshot.payload_file, snapshot.payload_content_type);
  }
  if (std::isfinite(snapshot.timeout) && snapshot.timeout > 0) {
    token->_loader->SetTimeoutDuration(base::Seconds(snapshot.timeout));
  }
  token->_loader->SetAllowHttpErrorResults(true);
  if (snapshot.block_local_request) token->_loader->SetURLLoaderFactoryOptions(network::mojom::kURLLoadOptionBlockLocalRequest);
  // Holding only a weak token in the callbacks avoids a loader -> block -> token cycle.
  __weak ArcURLLoadCancellationToken* weakToken = token;
  if (has_upload) {
    token->_loader->SetOnUploadProgressCallback(base::BindRepeating(^(uint64_t position, uint64_t total) {
      ArcURLLoadCancellationToken* current = weakToken;
      if (!current || current->_terminal) return;
      id<ArcURLLoadDelegate> target = current->_delegate;
      int progress = total ? static_cast<int>((position * 100) / total) : 0;
      if ([target respondsToSelector:@selector(didProgress:withProgress:)])
        [target didProgress:current->_identifier withProgress:progress];
    }));
  }
  token->_loader->SetOnResponseStartedCallback(base::BindOnce(^(const GURL& url, const network::mojom::URLResponseHead& head) {
    ArcURLLoadCancellationToken* current = weakToken;
    if (!current || current->_terminal) return;
    NSMutableDictionary* headers = [NSMutableDictionary dictionary];
    int code = 0;
    if (head.headers) {
      code = head.headers->response_code();
      size_t iterator = 0;
      std::string name, value;
      while (head.headers->EnumerateHeaderLines(&iterator, &name, &value)) headers[ArcNSString(name)] = ArcNSString(value);
    }
    id<ArcURLLoadDelegate> target = current->_delegate;
    if ([target respondsToSelector:@selector(didReceiveHeaders:withFinalURL:withCode:withHeaders:)])
      [target didReceiveHeaders:current->_identifier withFinalURL:ArcNSString(url.spec()) withCode:code withHeaders:headers];
  }));
  [PendingLoads() addObject:token];
  auto complete = base::BindOnce(^(std::optional<std::string> body) {
    ArcURLLoadCancellationToken* current = weakToken;
    if (!current || current->_terminal || !current->_loader) return;
    int error = current->_loader->NetError();
    id<ArcURLLoadDelegate> target = current->_delegate;
    if (error) {
      current->_terminal = YES;
      if ([target respondsToSelector:@selector(didFail:withError:)]) [target didFail:current->_identifier withError:error];
    } else {
      if (body && [target respondsToSelector:@selector(didReceiveData:withData:)])
        [target didReceiveData:current->_identifier withData:[NSData dataWithBytes:body->data() length:body->size()]];
      // A delegate may cancel inside didReceiveData:.
      if (!current->_terminal && current->_loader) {
        current->_terminal = YES;
        if ([target respondsToSelector:@selector(didFinish:)]) [target didFinish:current->_identifier];
      }
    }
    // OnComplete may be running on the consumer itself. Keep it alive until
    // the callback stack unwinds, even if the caller discarded its token.
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE, base::BindOnce(^{
      current->_loader.reset();
      current->_consumer.reset();
      current->_delegate = nil;
    }));
    [PendingLoads() removeObject:current];
  });
  if (snapshot.stream_response_data) {
    token->_consumer = std::make_unique<ArcURLStreamConsumer>(base::BindRepeating(^(std::string_view data) {
      ArcURLLoadCancellationToken* current = weakToken;
      if (!current || current->_terminal || !current->_loader) return false;
      id<ArcURLLoadDelegate> target = current->_delegate;
      if ([target respondsToSelector:@selector(didReceiveData:withData:)])
        [target didReceiveData:current->_identifier withData:[NSData dataWithBytes:data.data() length:data.size()]];
      return !current->_terminal && current->_loader != nullptr;
    }), std::move(complete));
    token->_loader->DownloadAsStream(factory, token->_consumer.get());
  } else {
    // The native Arc loader uses an effectively unbounded response buffer.
    token->_loader->DownloadToStringOfUnboundedSizeUntilCrashAndDie(factory, std::move(complete));
  }
  return token;
}
ArcURLLoadCancellationToken* ArcStartURLLoad(Profile* profile, ArcURLLoadConfiguration* configuration, id delegate) {
  scoped_refptr<network::SharedURLLoaderFactory> factory = profile
      ? profile->GetDefaultStoragePartition()->GetURLLoaderFactoryForBrowserProcess()
      : SystemNetworkContextManager::GetInstance()->GetSharedURLLoaderFactory();
  const ArcAppURLLoadSnapshot snapshot = configuration
      ? [configuration appURLLoadSnapshot]
      : ArcAppURLLoadSnapshot{};
  return LoadURL(snapshot, delegate, factory.get());
}

void ArcCancelURLLoad(ArcURLLoadCancellationToken* token) {
  if (!token || token->_terminal || ![PendingLoads() containsObject:token] || !token->_loader) return;
  token->_terminal = YES;
  token->_loader.reset();
  [PendingLoads() removeObject:token];
  base::SequencedTaskRunner::GetCurrentDefault()->PostTask(FROM_HERE, base::BindOnce(^{
    // A delegate can cancel inside the consumer's OnDataReceived callback.
    token->_consumer.reset();
    id<ArcURLLoadDelegate> delegate = token->_delegate;
    if ([delegate respondsToSelector:@selector(didFail:withError:)])
      [delegate didFail:token->_identifier withError:net::ERR_ABORTED];
    token->_delegate = nil;
  }));
}

@implementation ArcBrowserApplication (AppURLLoading)
- (ArcURLLoadCancellationToken*)loadUrl:(ArcURLLoadConfiguration*)config withDelegate:(id<ArcURLLoadDelegate>)delegate {
  return ArcStartURLLoad(nullptr, config, delegate);
}
- (void)cancelUrlLoad:(ArcURLLoadCancellationToken*)token { ArcCancelURLLoad(token); }
@end
