# ArcCore on Chromium: architecture contract

Goal: Arc's app (1.168.0) runs on an `ArcCore.framework` built from Chromium source, **feature complete and
behaving 1-1 with Arc's own engine at the app↔engine boundary**, so Arc can follow Chromium releases.
This file is binding for everyone writing code under `arc/`. If a rule stops fitting, change it here in its own
commit rather than working around it.

## Acceptance: the boundary diff, not compilation

- `tests/recorder/ArcEngineRecorder.dylib` logs every call across the boundary (app→engine for the 146 Arc
  classes, engine→app for the 270 app callbacks): arguments, returns, thread, nesting.
- Golden transcripts come from Arc's own engine (`../arc/build/ArcModAgent-trace156.app`, Arc 1.170 engine):
  `bun tests/launch-slice/run.ts --app <app> --out results/golden/<scenario> --record [--scenario <name>]`.
- A method is done when `python3 tests/recorder/diff.py <golden>/launch-N/record.jsonl <ours>/launch-N/record.jsonl`
  shows no missing call, return mismatch or callback mismatch for it, in every scenario that exercises it.
  Allowed differences (timing, object counts from caches) must be listed in `arc/DIFF-ALLOWLIST.md` with a reason.
- Specs: `specs/<Class>.md` (reviewed static research) say what each method does and which Chromium code the real
  engine calls. Use them; the transcript decides when they disagree.

## Layout and ownership

- `arc/api/<area>.mm`: ObjC classes. One primary `@implementation` per class, in exactly one file. Extra
  surface on a class owned by someone else goes in a category in your own file (`@implementation ArcWebContents
  (DevTools)`), never by editing their file.
- `arc/api/arc_internal.h`: shared internal declarations (native accessors, conversions). Keep additions
  grouped by area, in a clearly labeled section.
- `arc/browser/`: C++ (observers, the BrowserWindow implementation, helpers).
- Unimplemented methods are stubs installed at load (`arc/api/arc_api_stubs.mm`, table from
  `arc/tools/gen_api_table.py`). After adding or removing a primary `@implementation`, rerun the generator.
- Declare every class you implement with `ARC_EXPORT` (default visibility) and subclass `NSObject`, exactly like
  the real metadata (`arc/tools/arccore-1.170.0-objc.tsv`: superclass, selectors, type encodings, properties).
  Selectors and type encodings must match the metadata exactly. Methods with C++ types in their encoding are
  ArcCore-internal; you don't need to reproduce them (use your own internal accessors instead).

## Object model

- **Identity.** One ObjC wrapper per native object for its lifetime. Get-or-create it through the native object's
  user data (`content::WebContentsUserData`, `Profile::SetUserData`, `base::SupportsUserData`), never by
  allocating a new wrapper per call. The app compares and caches these objects.
- **Ownership.** Native objects are owned by Chromium (or by the wrapper where Arc's API makes the app the
  owner, e.g. a WebContents not yet given to a browser). Wrappers hold `base::WeakPtr`/`raw_ptr`-safe references
  and must tolerate the native object going away (return the documented empty value, never crash).
- **Threads.** Everything on the UI (main) thread. Hop with `content::GetUIThreadTaskRunner({})` before
  touching wrappers or calling the app. Completion blocks are invoked on the main thread unless the golden
  transcript shows otherwise.
- **Delegates/observers.** Held weakly (`__weak`) like Arc's engine. Call optional protocol methods only after
  `respondsToSelector:`. Observer lists: `NSHashTable weakObjectsHashTable`, or an equivalent weak registration (e.g. weak
  registration tokens) where deferred/cancellable delivery needs it; observers are never retained.
- **Observable state.** Where the golden shows the engine calling its own setters (`-[ArcWebContents setTitle:]`,
  `setIsLoading:`, ...), state changes must go through those ObjC setters (the app observes them with KVO).
  Declare them as `@property (nonatomic)` so KVO works.
- **Errors.** `NSError` with domain `ArcErrorDomain` (`company.thebrowser.Arc`).
- **Values.** Convert with the helpers in `arc_internal.h` (strings, URLs, colors, images, times).

## Browser, windows, web contents, views

- `ArcBrowser` wraps a Chrome `Browser` (`Browser::Create`) whose `BrowserWindow` is `arc::ArcBrowserWindow`
  (`arc/browser/arc_browser_window.{h,cc}`). That window draws nothing: Arc's Swift UI is the UI. It reports to
  the `ArcBrowserDelegate` (tab creation, fullscreen, extension popups/toolbar) and answers Chrome's queries
  (bounds from the app's NSWindow given via `setWindow:`, active state, etc.). Start from the no-op behavior of
  `chrome/test/base/test_browser_window.*` and route what Arc's delegate protocol covers.
- Chrome's tab strip holds the browser's WebContents so extensions (`chrome.tabs`, tab groups API forwarded to
  the app) and Chrome services see real tabs.
- `ArcWebContents` wraps `content::WebContents`. Tab helpers are attached like Chrome's tabs
  (`TabHelpers::AttachTabHelpers`) for WebContents created by Arc. Its `content::WebContentsDelegate` and
  `WebContentsObserver` translate to Arc's navigation/UI/top-band-color delegates and to its observable setters.
- `nativeView` is the WebContents' NSView (`GetNativeView().GetNativeNSView()`), placed by the app in its own
  views. `createPaneHostView` returns an NSView container (`WebContentsPaneHostView`, ArcCore-internal class)
  that `attachToPaneHostView:`/`detachFromPaneHostView:` move the web contents view into and out of.

## Chrome UI that expects a BrowserView

Arc's windows aren't views `BrowserView`s, so Chrome code that looks one up gets null. Every such path a page
or the app can reach must do what Arc's engine does, found with a CDP scenario recorded on Arc's engine first:
- forward it to the app's callback (save offers: `webContents:didSubmitCredentials:`/`AddressEntry`/
  `CreditCardInfo`; tab-modal dialogs: `webContents:showsAuxiliaryWindow:` with the dialog's window), or
- give Chrome a host object from `ArcBrowserWindow` (`GetAutofillBubbleHandler`, `GetWebContentsModalDialogHost*`;
  `BrowserWindow::FindBrowserWindowWithWebContents` returns our window in host mode), or
- keep the web feature disabled when Arc's engine had it off (FedCM; see the `web-features` golden).
Never leave a lookup returning null where Chrome dereferences it: that's a crash on an ordinary page.

Dialogs that belong to a window (`CreateBrowserModalDialogViews`) are sheets on Chrome's own windows. On Arc's,
`WindowDialog` in `arc_modal_dialog_host.mm` places them over the window, keeps them on the screen, and closes them with it.

## Who may debug the browser (`arc/browser/arc_agent_access.mm`, `arc_agent_identity.mm`)

With remote debugging on in `chrome://inspect`, ArcMod asks about every connection. For an app in the list in
`arc_agent_identity.mm` the question also has "Always Allow", and then that app connects without it.

- **Where it asks.** Over the ArcMod window in front, whichever profile it has, or in a window of its own if there's
  none that can take it (Little Arc can't). If every window is minimized, it waits on the screen for the one used last.
  Chrome's own dialog needs a window of the profile used last. With only an incognito window it refused every connection
  without asking.
- **Who it is.** From the connection's port to the one process that has its other end open, then up its parents. Each
  one's running code is checked against the known apps' signatures by audit token, so a process ID that's used again
  doesn't matter. Names and paths don't count. The nearest known app is the one that's asking, also when another one
  started it. The ordinary question, without a name, comes if two processes have the connection open, or if macOS can't
  check one of the programs on the way up. An update that replaces or deletes a running program's file does that, and
  that program could be a nearer agent. A copy of the socket that's on its way to another process (`SCM_RIGHTS`) is in
  no process's list, but the kernel marks the socket as shared. Only if the owner has a second copy itself, as a shell
  does, can't that be told apart. To add an app, read its requirement from an official release (`codesign -d -r-`), with
  both the team and the exact identifier: "codex" alone could be anyone's.
- **arcmod** (`Contents/Helpers/arcmod`) has no Developer ID, so it's recognized by its hash. The kernel knows ArcMod's
  own hash, that covers the seal (`CodeResources`), and the seal has arcmod's hash. The file itself proves nothing: any
  program of this user can replace it. The running program must have that hash, the hardened runtime, no entitlements,
  no debugger (also not earlier) and no code from other files, and must have opened the connection itself. A copy
  elsewhere is the same program and counts. What arcmod starts isn't arcmod, and arcmod isn't the agent that started it.
  An arcmod with another hash, such as one from before an update, is a program like any other: the app that started it can
  be the one that's asking. If macOS can't check it, because its file was replaced, it's the ordinary question.
- **What's saved.** The app's ID in Local State (`arcmod.allowed_agents`), with an HMAC. The key comes from the Keychain
  password through HKDF (`KeychainKeyProvider::GetArcModSigningKey()`). OSCrypt's own encryption isn't proof of who wrote
  something: it falls back to a public key, and pages can have text of their choice encrypted with the real one. Only the
  dialog adds an app. ArcMod's Settings can read the list and remove from it (`+arcmodAllowedAgents`,
  `+arcmodRemoveAllowedAgent:`), which also ends the app's connections.
- **Pages with the protocol.** `Target.exposeDevToolsProtocol` gives a page what the connection has. In Chrome the page keeps
  it until it closes. Here it's taken back when the session that gave it ends, so also after Remove.
- **The command line.** `--remote-debugging-port` and `--remote-debugging-pipe` ask nobody, so they're ignored on the app's
  own data folder, however `--user-data-dir` names it, with a line in the log. Chrome does the same since 136. They're also
  ignored wherever this process can read v10 logins, such as on a copy with that protection switched off
  (`remote_debugging_server.cc`). `--enable-ui-devtools` could click Allow, so it's ignored on every folder. With the test
  Keychain's key, all three work.
- **What it doesn't stop.** A program that runs as the same user can start the real agent's app and connect from it, or
  put back an older copy of Local State from when the app was allowed. The signature isn't tied to a data folder either: a
  signed list counts in any folder that ArcMod is started with.
- **What arcmod's permission means.** Every program can run arcmod, so it's a permission for all of them, and for the whole
  browser. ArcMod itself doesn't have the hardened runtime, so a program of this user could also change ArcMod in memory.
- **Doubts that pass.** A program that starts another one shares the connection with it for a moment. So a look-up that
  can't tell is done again from the start, five times, usually within a second. The test app logs why ("can't tell who
  connects"). macOS can't read a process that's quitting. With many of those, each try would meet another one, so a try
  waits for them to go, up to 0.2 seconds in all.
- **Tests.** The app "Test Agent" is signed by anyone, so it only exists when the bundle identifier is ArcMod's validation
  app *and* the test Keychain is in use. The test Keychain's key is public, so a list signed with it counts nowhere else.

## Without the Keychain's key (`0013-keep-logins-without-the-key.patch`)

Chromium takes a key that it can't have at this start (a refused question, a locked Keychain) for one that's gone: it
deletes the cookies and resets the protected settings, and with developer mode the loaded extensions go off. Here:

- **Cookies** that it can't read stay in the database, and the store remembers them without their values. The person is
  signed out for that session, and cookies set in it are only in memory. The next start with the key has the old ones back,
  also if the site signed the person out in between. Deleting cookies, by a site or by the person, deletes the unread ones too.
- **An upgrade of the cookie database** that changes the values waits for a start with the key.
- **Protected settings** keep their older check, the HMAC, which needs no key.
- **Websites' push** stays off, because Chromium's push client would delete every subscription that it can't read. Requests
  from pages wait, also `getSubscription()`, since an answer would make Chromium drop the subscription.
- **Payment cards and IBANs** can be removed, but not added or changed: Chromium would write them with an empty number, even
  when a card is only used.
- Chromium asks the Keychain once per start, so a key that's there later counts from the next start.
- **The person is told** by ArcMod, on the notification `ArcModKeyUnavailable`: `error` (0 if there was no key and a new one
  couldn't be saved) and `locked`. ArcMod says that the logins are still there, so only an engine that keeps them may post it.

## ArcMod's own actions for agents (`arc_mod_handler.cc`, `arc_ui_agents.mm`)

The DevTools domain `ArcMod` (`arcmod_protocol.pdl`) lets an agent ask ArcMod for something: `ArcMod.call` with a name and
arguments, and `ArcMod.changed` after `ArcMod.enable`. The engine only passes them on. The actions, their results, events
and wording are in ArcMod.dylib, so a new one needs no engine build.

- **Who.** Only a connection the person allowed when it asked, at the browser itself, and the browser sessions in it
  (`IsAllowedDebuggingConnection()`). For everyone else the domain doesn't exist: a session in a page, a page with the
  exposed protocol, an extension, and a port from the command line, where nobody is asked. `getArcModWindows` has the
  same rule.
- **How long.** The handler belongs to the session. When that ends, nothing waits for its calls any more, its late
  answers go nowhere and its events stop. An action that takes several turns asks `wanted()` before it changes something.
- **When.** Each call starts in a task of its own, in order, because an action can end the connection it came from.
- **The answer** comes once, in a task of its own, from any thread. Letting go of `reply` counts as "ArcMod didn't
  answer", and so do 30 seconds without one.
- **Exceptions.** An action catches its own, as close as it can, and in its later turns nobody else does: Chromium ends the
  browser if one leaves a task. The engine's catch around the handler ("ArcMod failed") is only the last resort, because
  Chromium's code doesn't clean up when an exception passes through it.
- **Data.** At most 1 MiB of JSON each way. A date, NaN, a whole number from 2^53 on or another object fails the call
  instead of being changed. Only half a character pair, which JSON can't have, becomes U+FFFD.
- **Events.** ArcMod hears when the first session wants them and when the last one stops, so it has nothing to watch in
  between.

## Floating windows from an agent's page (`page_handler.cc`, `render_frame_host_impl.cc`)

Chromium brings the browser to the front for a document picture-in-picture window, whichever page asks. So a session can
refuse them for its page with `Page.setDocumentPictureInPictureAllowed`, before there's a window, and the page's request
fails. The pages the person uses keep theirs: nothing is refused unless a session says so, and it ends with that session.

## Where an agent's tab opens (`target_handler.cc`, `arc_browser.mm`)

`Target.getArcModWindows` lists the windows and the loaded profiles, and `Target.createTarget` takes a `windowId`. They're
for the same connections as the domain above: only those the person allowed. For every new tab, also one from a test's port,
the engine passes over pop-ups and Little Arc, and leaves the window of a background tab where it is.

- **Windows.** Arc has one Chromium browser per profile in each window, so a window is listed once for each profile, with
  the same `arcWindowId`. Pop-ups and Little Arc can't take a tab and aren't listed. `BrowsersInOrder()` puts the window in
  front first, from macOS and not from Chromium, which never hears that a new incognito window is in front. In each window
  the browser whose page it shows comes first. An incognito window without a tab has none, so it starts with the profile of
  the Space that was shown when it opened: Arc puts new tabs there, and each profile has cookies of its own.
  `activeTargetId` is the page it shows, or empty if it shows none, as when it's minimized.
- **The page in front.** `frontTargetId` is the page that the app's frontmost window shows, also while another app is in
  front: a person usually asks from a terminal. The window can be one that isn't listed, such as Little Arc, and then no
  entry is `front`. It's empty if that window shows no page. macOS gives no order for windows on different Spaces, so if
  the person's are all on others, as behind a terminal in full screen, it's the window that last had the keyboard. An
  agent's window that stayed out of the person's full screen doesn't count.
- **No second choice.** If the window is gone or can't take the tab, it's an error, never another window. A profile that
  isn't loaded stays that way. An incognito window also needs `incognito: true`, so an agent can't end up there by mistake.
- **In the background.** Chromium selects a browser's first tab, and Arc shows a tab that's selected, even from another
  Space. For every new tab Arc also brings its window and then itself to the front. While Arc hears of an agent's
  background tab, `arc_browser.mm` says it isn't selected and holds both calls back. A tab that isn't shown yet has the
  size of the page that is, or of the window if there's none: without a size, an agent's click hits nothing.
- **A window for an agent.** `createTarget` with `newWindow`, `background` and `incognito: true` calls the method behind
  File > New Incognito Window. The window goes behind the one in front, without the keyboard. If one of the app's windows
  is in full screen, it goes on the ordinary desktop, and macOS stays where it is. If the app is hidden, it waits until the
  person shows the app again: macOS would show all windows with it. Its first tab is shown, because the window opens with
  the command bar and nothing else. It closes when its last tab does, if that one is an agent's or was opened from one.
- **Focus.** Input over DevTools makes a page believe that it has the focus, also in the background. When the last session
  that sent it input ends, `InputHandler::EndFocusForInput()` tells it the truth.
- **Not known here.** Which Space a window shows. If it shows no page, `front` can name the wrong one of its profiles. A tab
  for a profile whose Space isn't shown goes to the Space that is.

## FairPlay (`arc/third_party/compass/`)

Off unless `--enable-features=ArcFairPlay` is given (ArcMod adds it unless its switch is off); macOS 14 or later. The code comes from
Compass. ArcMod's app reads the list of sites (`+arcmodFairPlayServices`) and can take services off it
(`+arcmodSetFairPlayOff:`) when they play another way, but it can't add one. That's for pages that load later: a page
keeps the identity it loaded with (`IsSafariPage()`), so one that plays isn't cut off. On the sites in `IsSafariSite()`
(`common/webkit_player_features.cc`: Netflix and Spotify), and nowhere else:

- **Identity.** The tab sees Safari's user agent, sends no client hints, and has Safari's `navigator.vendor` and
  `WebKitMediaKeys`. A throttle restarts a navigation that a redirect takes on or off the list, so the first request
  a site gets already has the right identity. A frame from another site inside a listed page is Chrome, in its request
  and in its scripts. Three gaps: service and shared workers still say Chrome; a POST that is redirected on or
  off the list keeps the identity it started with, because its body can't be sent again; and so does the request of a
  frame that is redirected.
- **Playback.** The page's MediaSource and MediaKeys calls go over Mojo to a hidden WKWebView, one per document, that
  plays them with Apple's FairPlay. Decryption stays in WebKit's processes. The GPU process shows its layer where the
  page draws its video, so the page's own controls and captions are on top.
- **Playlists.** Spotify writes an HLS playlist for each track and gives it to a media element. Chromium can't decrypt
  those, so the hidden WKWebView plays them, for https pages only. The browser process first writes the playlist again
  from a copy of its own (`webkit_playlist.h`), and refuses one with anything but media on the hosts where that site keeps
  its media (`IsPlaylistMedia()`) and FairPlay's own keys. A tag that it doesn't know is left out, and the
  log has its name. The log also names a refused host, and the site moves to the Safari view as soon as it's that track's
  turn. What's left: macOS's player
  follows redirects, also from https to http and to a private address (tested; Arc's Info.plist has
  `NSAllowsArbitraryLoads`). So one of the site's own media hosts could still send it there. Playlists from the network
  still play in Chromium. The sound of a playlist doesn't go through the page's Web Audio, so Spotify's loudness levelling
  has no effect, as in Safari.
- **One player at a time.** A document's players share one hidden page. A new player takes it over, but one for a playlist
  waits until the player before it has loaded, and has stopped for a second, ended or gone. The newest goes first. An
  element that loses the page while it loads or plays gets an error, and so does one that took the page back to play and
  hasn't loaded after 30 seconds. A song's first load has no such limit, but no longer keeps the page after 30 seconds.
  One that is paused or at its end takes the page back when it plays: it loads its playlist again and seeks to where it
  was. Its key session asks for the license once more, by a message on the session that the site already
  has, because a site's player can stop listening for key requests after the first.
- **Now Playing.** On macOS 15 Chromium's entry is the only one: a private WebKit setting keeps the hidden page from
  adding its own. On macOS 26 (WebKit 21624.5.1.11.3) that setting does nothing, so there are two, and media keys can go to
  the hidden page's. The log says so.
- **Data.** The hidden pages of a profile share a WebKit data store, where FairPlay keeps what makes this Mac the same
  device to a service each time. Clear Browsing Data (cookies and site data) clears it, and deleting the profile removes
  it. Netflix and Spotify share it. Sites can't read it.
- **Failure.** `ArcModProtectedMediaFailed` is posted with key system `com.apple.fps`, and ArcMod shows the site in
  its own Safari view instead. A player that closes three sessions without answering them may be skipping, so then
  ArcMod asks (`gaveUp`). It also asks when no license comes for 10 seconds, or when three playlists fail and none
  played for 30 seconds in between: WebKit accepts any license, and only fails where a track's protected part starts.
  There it asks for the key again and waits. If the site's player doesn't answer and nothing plays for 5 seconds, the
  hidden page reports the track as failed. Once something has played that needs the key, a later wait isn't a failure
  (`bun test ./tests/player-page`). What needs it: the parts the key is for, but for their first 30 seconds.
  The site writes the playlist. Spotify's public player script (read signed out in 2026-12) puts one key line before
  everything. Compass's authors found that its tracks play about 10 seconds in the clear with Widevine. With our test
  streams in that shape, WebKit played nothing without the key, not even the segments that aren't protected, and the
  track failed after 5 seconds. The 30 seconds are for a file where it does play them. Open: we haven't seen a real
  playlist or track of Spotify's.
  When Chromium's GPU process dies, the page may need a reload to show the picture again.

License messages and keys are never logged. For tests, `ArcFairPlay:test_site/127.0.0.1` adds one more host.

## Host mode (patches)

Chromium changes live only in `patches/*.patch` (applied by `sync-chromium.sh`). Keep them minimal and gated on
`--arcmod-host-app` where behavior differs from Chrome. Add a new patch only when `arc/` can't do the job, and regenerate patches with `arc/tools/regen-patches.sh`.

## Build, run, check (shared machine, one `out/Base`)

- Builds and app runs are serialized: `arc/tools/locked.sh <command>` (one lock for build + run).
  Typical: `arc/tools/locked.sh sh -c './build-babysit.sh && ./try-engine.sh 30'`.
- Fast syntax check of one file without the lock: `arc/tools/check-file.sh arc/api/<file>.mm`.
- Never touch `/Applications/Arc.app`, the real Arc profile, `~/Library/Application Support/Arc`, or ArcMod's
  normal data. Agent apps and their data under `ArcModAgent-*` are disposable. Don't use the exe.dev VM
  without Rahul's approval.
- Chromium style: `-Werror`, ARC, `base::NoDestructor` for statics, no raw `strcmp`-style buffer calls,
  `std::string_view`, `base::SysNSStringToUTF8` etc.
