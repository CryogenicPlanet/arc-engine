// Copyright 2026 ArcMod. Links and pop-ups that open a new page: Arc's app decides where, then receives the page.
#ifndef ARC_BROWSER_LINK_OPENING_H_
#define ARC_BROWSER_LINK_OPENING_H_

#include <cstdint>

namespace content {
class NavigationHandle;
class WebContents;
}
class GURL;

namespace arc {
// True while a page the app already decided on is being inserted. Its source's UI delegate receives it, so the
// browser delegate isn't told about it as well.
bool IsOpeningLink();

// Tells the app's browser delegate about a page in one of its windows whose source the app doesn't manage, such as
// an extension's own pop-up window.
void ReportPageFromUnmanagedSource(content::WebContents* contents);

// The app answered a same-tab navigation with another destination (Arc's numbering). Opens it there after the
// navigation is cancelled. Opens nothing for 0, which means the app refused or handled it. Returns false for an
// answer it doesn't know, so that the navigation can go on where it is.
bool OpenNavigationElsewhere(content::NavigationHandle* handle, int64_t arc_disposition);

// True for a link to another app from an agent's tab, or from a page opened by one, unless the person has just clicked
// or pressed a key there (arc_web_contents.mm).
bool AgentMayNotOpen(content::WebContents* source, const GURL& url);

// Whether an agent made this tab in the background.
bool AgentWantsBackground(content::WebContents* contents);
// Whether an agent made the tab, or it was opened from one that an agent made.
bool IsAgentPage(content::WebContents* contents);

// The same then goes for `opened`. For a page Chromium doesn't report as opened from `source`, such as a link the app
// sent elsewhere.
void MarkOpenedFrom(content::WebContents* source, content::WebContents* opened);
}  // namespace arc

#endif  // ARC_BROWSER_LINK_OPENING_H_
