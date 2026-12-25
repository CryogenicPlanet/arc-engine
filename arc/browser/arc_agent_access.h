// Copyright 2026 ArcMod.
#ifndef ARC_BROWSER_ARC_AGENT_ACCESS_H_
#define ARC_BROWSER_ARC_AGENT_ACCESS_H_

#include <string_view>
#include <vector>

#include "arc/browser/arc_agent_identity.h"

namespace arc {

// The agent apps that may debug the browser without being asked about. UI thread.
std::vector<const AgentApp*> AllowedAgentApps();

// Asks again from now on, and ends the connections the app has.
void RemoveAllowedAgentApp(std::string_view id);

}  // namespace arc

#endif  // ARC_BROWSER_ARC_AGENT_ACCESS_H_
