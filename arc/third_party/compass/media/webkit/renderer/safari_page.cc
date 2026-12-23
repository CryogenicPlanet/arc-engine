// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "arc/third_party/compass/media/webkit/renderer/safari_page.h"

#include "arc/third_party/compass/media/webkit/common/webkit_player_features.h"
#include "arc/third_party/compass/media/webkit/renderer/safari_page_js.h"
#include "third_party/blink/public/platform/web_string.h"
#include "third_party/blink/public/web/web_local_frame.h"
#include "third_party/blink/public/web/web_local_frame_client.h"
#include "third_party/blink/public/web/web_script_source.h"

namespace compass::webkit {

bool IsSafariPage(blink::WebLocalFrame* frame) {
  // The user agent override the frame's navigation committed with: the
  // tab's, which present_as_user_agent.cc sets for WebKit player sites.
  return frame && IsFairPlayEnabled() && frame->Client() &&
         frame->Client()->UserAgentOverride().Utf8() == kSafariUserAgent;
}

void MaybeInjectSafariPage(blink::WebLocalFrame* frame) {
  if (!IsSafariPage(frame)) {
    return;
  }
  frame->ExecuteScript(blink::WebScriptSource(
      blink::WebString::FromUtf8(assets::kSafariPageJs)));
}

}  // namespace compass::webkit
