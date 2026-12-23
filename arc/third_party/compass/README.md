# Compass's WebKit player

From [Compass](https://github.com/Compass-Browser/Compass) at commit `a21f32ae0bdd`, under the BSD license in `LICENSE`.

It plays FairPlay video in Chromium pages. The bytes a page appends to its `MediaSource` are passed to a hidden `WKWebView`,
which gets the keys and decodes in WebKit's own processes. The GPU process then shows that view's layer where the page's
`<video>` is. Pages can't read the picture, and neither can we.

What ArcMod changed:

- One feature, `ArcFairPlay`, off by default. Its site list is fixed: Netflix and Spotify.
- Only H.264 with AAC. HEVC, Dolby and the option to play every video this way are gone, and so is everything for Windows.
- HLS plays in WebKit only from a playlist that the page wrote itself, never from an address, and the browser process checks
  it first (`webkit_playlist.h`). Audio tracks can't be picked.
- Redirects between a listed site and another start over, so each site sees one identity from its first request.
- A playlist's player waits while another one in the page plays. Clearing browsing data, and deleting a profile, clear
  what the player keeps in WebKit.
- Logs name each step and never include license messages.

Chromium's side is in `patches/0020-fairplay-layer.patch`, `patches/0021-fairplay-media.patch` and `patches/0005-arcmod-renderer-agent.patch`.
