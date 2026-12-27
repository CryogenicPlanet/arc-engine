// Copyright 2026 ArcMod. For the ArcMod app side: the agent apps that may debug the browser without asking (it can take
// one off the list, but it can't add one), and ArcMod's own actions, that an allowed connection asks for (ArcMod.call).
#import "arc/api/arc_internal.h"

#include <algorithm>
#include <cmath>
#include <optional>
#include <string>
#include <utility>

#include "arc/browser/arc_agent_access.h"
#include "base/functional/bind.h"
#include "base/json/json_writer.h"
#include "base/logging.h"
#include "base/no_destructor.h"
#include "base/strings/sys_string_conversions.h"
#include "base/strings/utf_string_conversions.h"
#include "base/values.h"
#include "chrome/browser/arcmod/arcmod_hooks.h"
#include "chrome/browser/browser_process.h"
#include "content/public/browser/browser_task_traits.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/devtools_agent_host.h"

// Either a result or an error, from any thread. Only the first answer counts.
typedef void (^ArcModReply)(NSDictionary* result, NSString* error);
// Whether the caller still waits: NO once its connection ended, for example because the user took the access back. Only
// on the main thread.
typedef BOOL (^ArcModWanted)(void);
typedef void (^ArcModCallHandler)(NSString* name, NSDictionary* arguments, ArcModReply reply, ArcModWanted wanted);
typedef void (^ArcModEventsWantedHandler)(BOOL wanted);

namespace arc {
bool AppKnowsPage(content::WebContents* contents);  // arc_web_contents.mm
}

namespace {

// Half a character pair, that JSON can't have, becomes U+FFFD.
std::string ToUTF8(NSString* text) {
  return base::UTF16ToUTF8(base::SysNSStringToUTF16(text));
}

// Nullopt for what JSON doesn't have: dates, NaN and other objects. Whole numbers that a page couldn't tell from the next
// one count too, and what's nested so deeply that it may contain itself. `left` is how much JSON may still come, at least a
// byte for each value and character, and 0 if that wasn't enough: a list can hold the same one many times over.
std::optional<base::Value> ToValue(id object, size_t& left, int depth = 0) {
  const size_t least = 1 + ([object isKindOfClass:NSString.class] ? static_cast<NSString*>(object).length : 0);
  left -= std::min(least, left);
  if (left == 0 || depth > 100) {
    return std::nullopt;
  }
  if (object == NSNull.null) {
    return base::Value();
  }
  if ([object isKindOfClass:NSString.class]) {
    return base::Value(ToUTF8(object));
  }
  if ([object isKindOfClass:NSNumber.class]) {
    NSNumber* number = object;
    if (CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()) {
      return base::Value(static_cast<bool>(number.boolValue));
    }
    const double value = number.doubleValue;
    if (!std::isfinite(value) || (!CFNumberIsFloatType((__bridge CFNumberRef)number) && std::abs(value) >= 0x1p53)) {
      return std::nullopt;
    }
    return base::Value(value);
  }
  if ([object isKindOfClass:NSArray.class]) {
    base::ListValue list;
    for (id item in static_cast<NSArray*>(object)) {
      std::optional<base::Value> value = ToValue(item, left, depth + 1);
      if (!value) {
        return std::nullopt;
      }
      list.Append(std::move(*value));
    }
    return base::Value(std::move(list));
  }
  if ([object isKindOfClass:NSDictionary.class]) {
    base::DictValue dict;
    for (id key in static_cast<NSDictionary*>(object)) {
      std::optional<base::Value> name = ToValue(key, left, depth + 1);
      std::optional<base::Value> value = ToValue(static_cast<NSDictionary*>(object)[key], left, depth + 1);
      if (!value || !name || !name->is_string()) {
        return std::nullopt;
      }
      dict.Set(name->GetString(), std::move(*value));
    }
    return base::Value(std::move(dict));
  }
  return std::nullopt;
}

// What ArcMod gave, as plain data, or what's wrong with it.
arcmod::AgentAnswer ToDict(NSDictionary* data) {
  size_t left = arcmod::kMaxAgentMessage;
  std::optional<base::Value> value = ToValue(data, left);
  if (left == 0) {
    return base::unexpected("Too large");
  }
  if (!value || !value->is_dict()) {
    return base::unexpected("ArcMod's answer isn't plain data");
  }
  std::optional<std::string> json = base::WriteJson(*value);
  if (!json || json->size() > arcmod::kMaxAgentMessage) {
    return base::unexpected("Too large");
  }
  return std::move(*value).TakeDict();
}

}  // namespace

// Passes one answer on, in a task of its own. If ArcMod lets go of `reply` without one, it says so.
@interface CoreAgentReply : NSObject
@end
@implementation CoreAgentReply {
  base::OnceCallback<void(arcmod::AgentAnswer)> _done;
}
- (instancetype)initWithCallback:(base::OnceCallback<void(arcmod::AgentAnswer)>)done {
  if ((self = [super init])) {
    _done = std::move(done);
  }
  return self;
}
- (void)answer:(arcmod::AgentAnswer)answer {
  @synchronized(self) {
    if (_done) {
      content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(std::move(_done), std::move(answer)));
    }
  }
}
- (void)dealloc {
  [self answer:base::unexpected("ArcMod didn't answer")];
}
@end

namespace {

// Runs what ArcMod gave. Chromium ends the browser if an exception leaves a task. False if there was one.
bool RunGuarded(void (^block)()) {
  @try {
    block();
    return true;
  } @catch (NSException* exception) {
    // Not its reason, which can hold a title or an address.
    LOG(ERROR) << "ArcMod failed: " << base::SysNSStringToUTF8(exception.name);
  } @catch (...) {  // Another object, or a C++ exception.
    LOG(ERROR) << "ArcMod failed";
  }
  return false;
}

void CallArcMod(ArcModCallHandler handler, const std::string& name, const std::string& json,
                base::RepeatingCallback<bool()> wanted, base::OnceCallback<void(arcmod::AgentAnswer)> done) {
  NSDictionary* arguments =
      [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json.data() length:json.size()] options:0 error:nil];
  CoreAgentReply* once = [[CoreAgentReply alloc] initWithCallback:std::move(done)];
  ArcModReply reply = ^(NSDictionary* result, NSString* error) {
    if (error) {
      [once answer:base::unexpected(ToUTF8(error))];
    } else if (result) {
      [once answer:ToDict(result)];
    } else {
      [once answer:base::unexpected("ArcMod didn't answer")];
    }
  };
  NSString* action = base::SysUTF8ToNSString(name);
  if (!RunGuarded(^{ handler(action, arguments, reply, ^BOOL { return wanted.Run(); }); })) {
    [once answer:base::unexpected("ArcMod failed")];
  }
}

struct EventsWanted {
  ArcModEventsWantedHandler __strong handler;
  bool told = false;
};
EventsWanted& GetEventsWanted() {
  static base::NoDestructor<EventsWanted> events;
  return *events;
}
// ArcMod hears of a change only, not of every connection.
void TellEventsWanted() {
  EventsWanted& events = GetEventsWanted();
  const bool wanted = !arcmod::GetAgentEventListeners().empty();
  if (events.handler && events.told != wanted) {
    events.told = wanted;
    ArcModEventsWantedHandler handler = events.handler;
    RunGuarded(^{ handler(wanted); });
  }
}

}  // namespace

@implementation ArcWebContents (Agents)
// [{"id": "claude-code", "name": "Claude Code"}]
+ (NSArray<NSDictionary<NSString*, NSString*>*>*)arcmodAllowedAgents {
  NSMutableArray* agents = [NSMutableArray array];
  if (g_browser_process && g_browser_process->local_state()) {
    for (const arc::AgentApp* app : arc::AllowedAgentApps()) {
      [agents addObject:@{@"id" : base::SysUTF8ToNSString(app->id), @"name" : base::SysUTF8ToNSString(app->name)}];
    }
  }
  return agents;
}
+ (void)arcmodRemoveAllowedAgent:(NSString*)identifier {
  if (g_browser_process && g_browser_process->local_state()) {
    arc::RemoveAllowedAgentApp(base::SysNSStringToUTF8(identifier));
  }
}

// One handler, called on the main thread for each ArcMod.call. Setting it again replaces it, nil takes it away.
+ (void)arcmodSetCallHandler:(ArcModCallHandler)handler {
  arcmod::GetAgentCallHook() = handler ? base::BindRepeating(&CallArcMod, handler) : arcmod::AgentCallHook();
}
// Called with YES when a connection asks for ArcMod.changed and none did before, also right away, and with NO after the
// last one stopped or ended.
+ (void)arcmodSetEventsWantedHandler:(ArcModEventsWantedHandler)handler {
  GetEventsWanted() = {.handler = handler};
  // In a task of its own: a connection can end in the middle of anything.
  arcmod::GetAgentEventListenersChangedHook() = base::BindRepeating(
      [] { content::GetUIThreadTaskRunner({})->PostTask(FROM_HERE, base::BindOnce(&TellEventsWanted)); });
  TellEventsWanted();
}
// Sends ArcMod.changed to the connections that asked for it.
+ (void)arcmodSendEvent:(NSString*)name data:(NSDictionary*)data {
  if (arcmod::GetAgentEventListeners().empty()) {
    return;
  }
  arcmod::AgentAnswer dict = ToDict(data);
  if (!dict.has_value()) {
    LOG(ERROR) << "ArcMod.changed not sent: not plain data, or too large";
    return;
  }
  arcmod::GetAgentEventListeners().Notify(ToUTF8(name), *dict);
}

// The page with this DevTools target ID. Nil for a frame, a worker and a page that the app doesn't have.
+ (ArcWebContents*)arcmodPageWithTargetID:(NSString*)targetID {
  auto host = content::DevToolsAgentHost::GetForId(base::SysNSStringToUTF8(targetID));
  content::WebContents* contents =
      host && host->GetType() == content::DevToolsAgentHost::kTypePage ? host->GetWebContents() : nullptr;
  return arc::AppKnowsPage(contents) ? [self wrapperForWebContents:contents] : nil;
}
// The one that Target.getTargets gives.
- (NSString*)arcmodTargetID {
  content::WebContents* contents = [self webContents];
  return contents ? base::SysUTF8ToNSString(content::DevToolsAgentHost::GetOrCreateFor(contents)->GetId()) : nil;
}
@end
