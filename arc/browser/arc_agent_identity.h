// Copyright 2026 ArcMod.
#ifndef ARC_BROWSER_ARC_AGENT_IDENTITY_H_
#define ARC_BROWSER_ARC_AGENT_IDENTITY_H_

#include <string_view>

#include "base/containers/span.h"

namespace net {
class IPEndPoint;
}  // namespace net

namespace arc {

// A coding agent's app that ArcMod can recognize by its signature.
struct AgentApp {
  std::string_view id;           // in Local State; never reuse one for another app
  std::string_view name;         // as people know it
  std::string_view requirement;  // in Apple's code signing requirement language
};
base::span<const AgentApp> KnownAgentApps();

// ArcMod's test app: its own bundle identifier, and Chromium's public test key instead of the Keychain.
bool IsValidationBuild();

// The known app that made the connection from |peer| to |server| on this Mac: the program at the other end, or else the
// nearest of the programs that started it, that's running code with such an app's signature. Null if there's none, or any
// doubt about who has the connection. Blocks for some milliseconds, or about a second in doubt; not for the UI thread.
const AgentApp* FindAgentApp(const net::IPEndPoint& peer, const net::IPEndPoint& server);

}  // namespace arc

#endif  // ARC_BROWSER_ARC_AGENT_IDENTITY_H_
