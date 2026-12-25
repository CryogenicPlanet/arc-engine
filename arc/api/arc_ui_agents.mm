// Copyright 2026 ArcMod. For Settings → ArcMod: the agent apps that may debug the browser without asking. The app can
// take one off the list, but it can't add one.
#import "arc/api/arc_internal.h"

#include "arc/browser/arc_agent_access.h"
#include "base/strings/sys_string_conversions.h"
#include "chrome/browser/browser_process.h"

@implementation ArcWebContents (AllowedAgents)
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
@end
