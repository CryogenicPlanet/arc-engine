// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_SAFARI_PAGE_H_
#define ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_SAFARI_PAGE_H_

namespace blink {
class WebLocalFrame;
}

namespace compass::webkit {

// Whether `frame`'s page presents as Safari: its navigation committed with
// kSafariUserAgent, which the browser gives WebKit player sites.
bool IsSafariPage(blink::WebLocalFrame* frame);

// Runs safari_page.js in `frame`'s main world if its page presents as
// Safari (its navigation committed with kSafariUserAgent: a WebKit player
// site): Safari's navigator.vendor and legacy EME. Called by
// ChromeContentRendererClient::RunScriptsAtDocumentStart()
// (chrome/renderer/chrome_content_renderer_client.cc), before
// the page's scripts.
void MaybeInjectSafariPage(blink::WebLocalFrame* frame);

}  // namespace compass::webkit

#endif  // ARC_THIRD_PARTY_COMPASS_MEDIA_WEBKIT_RENDERER_SAFARI_PAGE_H_
