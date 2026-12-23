// What the WebKit player's page does when WebKit asks for a playlist's key again. WebKit does that after a bad license,
// and then waits without an error. Runs the page's own script with a stand-in for WebKit and a clock that the test moves.
//   bun test ./tests/player-page
// PLAYER_PAGE=<webkit_player.html> tests another version of the page.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const file = process.env["PLAYER_PAGE"] ?? join(import.meta.dir, "../../arc/third_party/compass/media/webkit/browser/webkit_player.html");
const script = /<script>([\s\S]*)<\/script>/.exec(readFileSync(file, "utf8"))?.[1] ?? "";

const segment = (seconds: number): string => `#EXTINF:${seconds},\nhttps://media.example/a.mp4\n`;
const key = (name: string): string => `#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://${name}",KEYFORMAT="com.apple.streamingkeydelivery"\n`;
const url = (playlist: string): string => `data:application/vnd.apple.mpegurl;base64,${btoa(`#EXTM3U\n${playlist}#EXT-X-ENDLIST`)}`;
// 12 seconds that aren't protected, then the part with the key "a".
const openStart = segment(6) + segment(6) + key("a") + segment(100);
// As Spotify's web player writes them: one key before everything. If something isn't protected, it comes after its line.
const spotify = key("a") + segment(10).repeat(20);

class Video extends EventTarget {
  readyState = 4;
  currentTime = 0;
  seeking = false;
  ended = false;
  src = "";
  webkitKeys: unknown = null;
  audioTracks = Object.assign(new EventTarget(), { length: 0 });
  getVideoPlaybackQuality(): object { return {}; }
  webkitSetMediaKeys(keys: unknown): void { this.webkitKeys = keys; }
}
class Session extends EventTarget {
  update(): void { this.dispatchEvent(new Event("webkitkeyadded")); }
  close(): void {}
}

const open = (playlist: string) => {
  const video = new Video();
  const errors: string[] = [], sessions: string[] = [];
  const timers = new Map<number, () => void>();
  let ids = 0;
  const window: { relay?: (message: object) => void; [name: string]: unknown } = {
    isSecureContext: true, addEventListener: () => undefined, requestAnimationFrame: () => 0,
    webkit: { messageHandlers: { player: { postMessage: (m: { op: string; message?: string; session?: string }) => {
      if (m.op === "error") errors.push(m.message ?? "");
      if (m.op === "cdm.reply" && m.session !== undefined) sessions.push(m.session);
    } } } },
  };
  class MediaSource extends EventTarget {}
  class WebKitMediaKeys { createSession(): Session { return new Session(); } }
  const run = new Function("window", "document", "MediaSource", "URL", "HTMLMediaElement", "WebKitMediaKeys", "setInterval", "clearInterval", "navigator", script);
  run(window, { getElementById: () => video, addEventListener: () => undefined }, MediaSource, { createObjectURL: () => "blob:x", revokeObjectURL: () => undefined },
    { HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4 }, WebKitMediaKeys,
    (each: () => void, ms: number) => { if (ms === 1000) timers.set(++ids, each); return ids; }, (id: number) => { timers.delete(id); }, {});
  const relay = async (message: object): Promise<void> => { window.relay?.(message); await Bun.sleep(1); };
  const initData = (name: string): Uint8Array => {
    const uri = new Uint8Array(Uint16Array.from(`skd://${name}`, (c) => c.charCodeAt(0)).buffer);
    return new Uint8Array([uri.length, 0, 0, 0, ...uri]);
  };
  const ask = (name: string): void => { video.dispatchEvent(Object.assign(new Event("webkitneedkey"), { initData: initData(name) })); };
  // As safari_page.js packs the page's createSession().
  const text = (s: string): number[] => [0, 0, 0, s.length, ...new TextEncoder().encode(s)];
  const request = async (name: string): Promise<string> => {
    const data = new Uint8Array([...new TextEncoder().encode("cpsk"), ...text("com.apple.fps.1_0"), ...text("audio/mp4"), ...initData(name), 1, 2, 3]);
    await relay({ op: "cdm.create", cdm: "c", seq: 1, initDataType: "skd", data: btoa(String.fromCharCode(...data)) });
    return sessions.at(-1) ?? "";
  };
  const license = async (session: string): Promise<void> => await relay({ op: "cdm.update", cdm: "c", session, seq: 2, data: btoa("license") });
  const seconds = (count: number, state: "plays" | "waits"): void => {
    for (let i = 0; i < count; i++) {
      video.readyState = state === "plays" ? 4 : 1;
      if (state === "plays") video.currentTime += 1;
      for (const each of [...timers.values()]) each();
    }
  };
  // The first request, its license, and WebKit asking once more.
  const start = async (): Promise<string> => {
    await relay({ op: "load", url: url(playlist) });
    ask("a"); const session = await request("a"); await license(session); ask("a");
    return session;
  };
  return { video, errors, timers, start, ask, request, license, seconds };
};

test("a license without the key is an error after five seconds of nothing", async () => {
  const page = open(key("a") + segment(100)); await page.start();
  page.seconds(4, "waits"); expect(page.errors).toHaveLength(0);
  page.seconds(1, "waits"); expect(page.errors).toHaveLength(1);
  page.seconds(20, "waits"); expect(page.errors).toHaveLength(1);
});
test("after a start that isn't protected too", async () => {
  const page = open(openStart); await page.start();
  page.seconds(12, "plays"); expect(page.errors).toHaveLength(0);
  page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
});
test("a slow connection in that start doesn't hide it", async () => {
  const page = open(openStart); await page.start();
  page.seconds(5, "plays"); page.seconds(3, "waits"); page.seconds(7, "plays"); page.seconds(5, "waits");
  expect(page.errors).toHaveLength(1);
});
test("a seek into the protected part isn't playing there", async () => {
  const page = open(openStart); await page.start();
  page.seconds(3, "plays"); page.video.currentTime = 60; page.video.seeking = true; page.seconds(1, "plays"); page.video.seeking = false;
  page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
});
test("once the protected part has played, a later wait is no error", async () => {
  const page = open(openStart); await page.start();
  page.seconds(46, "plays"); page.seconds(30, "waits");
  expect(page.errors).toHaveLength(0); expect(page.timers.size).toBe(0);
});
test("also when it's reached with a seek", async () => {
  const page = open(openStart); await page.start();
  page.seconds(3, "plays"); page.video.currentTime = 60; page.seconds(3, "plays"); page.seconds(30, "waits");
  expect(page.errors).toHaveLength(0);
});
test("ten seconds that play behind the key's line, but may not be protected, don't mean that the key is good", async () => {
  const page = open(spotify); await page.start();
  page.seconds(10, "plays"); page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
});
for (const [name, next] of [["with another key", key("b")], ["without protection", "#EXT-X-KEY:METHOD=NONE\n"]] as const) {
  test(`a later part ${name} that plays doesn't mean that the key is good`, async () => {
    const page = open(openStart + next + segment(100)); await page.start();
    page.seconds(3, "plays"); page.video.currentTime = 160; page.seconds(3, "plays");
    page.video.currentTime = 20; page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
  });
}
test("a line for another system doesn't end the key's part, and the key can come back", async () => {
  const other = `#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://x",KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"\n`;
  for (const [playlist, at] of [[key("a") + other + segment(100), 50], [key("a") + segment(100) + key("b") + segment(100) + key("a") + segment(100), 250]] as const) {
    const page = open(playlist); await page.start();
    page.video.currentTime = at; page.seconds(3, "plays"); page.seconds(30, "waits"); expect(page.errors).toHaveLength(0);
  }
});
test("the same in a playlist of variants", async () => {
  const page = open(`#EXT-X-STREAM-INF:BANDWIDTH=128000\n${url(openStart)}\n`); await page.start();
  page.seconds(12, "plays"); page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
  const good = open(`#EXT-X-STREAM-INF:BANDWIDTH=128000\n${url(openStart)}\n`); await good.start();
  good.seconds(46, "plays"); good.seconds(30, "waits"); expect(good.errors).toHaveLength(0);
});
test("a page that answers on the session it has isn't silent", async () => {
  const page = open(key("a") + segment(100)), session = await page.start();
  await page.license(session); page.seconds(20, "waits");
  expect(page.errors).toHaveLength(0);
});
test("one that answers with a new session isn't either", async () => {
  const page = open(key("a") + segment(100)); await page.start();
  await page.request("a"); page.seconds(20, "waits");
  expect(page.errors).toHaveLength(0);
});
test("an answer about another key doesn't count", async () => {
  const page = open(key("a") + segment(100) + key("b") + segment(100)); await page.start();
  page.ask("b"); await page.license(await page.request("b"));
  page.seconds(5, "waits"); expect(page.errors).toHaveLength(1);
});
test("asked for more than once, it's one error", async () => {
  const page = open(key("a") + segment(100)); await page.start();
  page.seconds(2, "waits"); page.ask("a"); page.seconds(20, "waits");
  expect(page.errors).toHaveLength(1);
});
