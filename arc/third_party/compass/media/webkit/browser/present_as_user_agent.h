// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_PRESENT_AS_USER_AGENT_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_PRESENT_AS_USER_AGENT_H_

namespace content {
class NavigationThrottleRegistry;
class RenderFrameHost;
class WebContents;
}  // namespace content

namespace compass::webkit {

// Sites in IsSafariSite() present as Safari, so their players pick FairPlay
// and their license servers accept it: Safari's user agent and no client
// hints, for the whole tab while it's on such a site. Every other site sees
// Chromium's own identity. Does nothing while the feature is off.
void AttachPresentAsUserAgent(content::WebContents* web_contents);

// Whether the page in `main_frame` loaded as Safari, on a site in the list.
bool IsSafariPage(content::RenderFrameHost* main_frame);

// A navigation's identity is settled when it starts, so a redirect between
// such a site and another starts the navigation over at its new address.
// Added after the embedder's own throttles; does nothing while the feature is
// off.
void MaybeAddPresentAsThrottle(content::NavigationThrottleRegistry& registry);

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_BROWSER_PRESENT_AS_USER_AGENT_H_
