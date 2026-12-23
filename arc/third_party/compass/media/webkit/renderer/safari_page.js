// Copyright 2026 The Compass Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// Pages of WebKit player sites, which present as Safari
//: what their players
// look for in Safari besides the user agent. Runs in the main world at
// document start, before the page's scripts.
//
// - navigator.vendor is Apple's, and window.chrome isn't there: players
//   that check them would take Compass for Chrome with a Safari user agent.
// - Safari's legacy, prefixed EME (WebKitMediaKeys), on top of the standard
//   com.apple.fps (Compass's FairPlay, which plays in WebKit). Players that
//   find it take that path in Safari (Prime Video); others only check it's
//   there (Netflix). As WebKit's legacy CDM sessions:
//     <video> "webkitneedkey" with the init data
//     new WebKitMediaKeys('com.apple.fps.1_0'); video.webkitSetMediaKeys(keys)
//     keys.createSession(type, initData or [u32][initData][u32][content id]
//                                          [u32][certificate])
//     session "webkitkeymessage" (the SPC) -> session.update(ckc)
//     session "webkitkeyadded" or "webkitkeyerror"
// - ManagedMediaSource, Safari's MediaSource for players that let the
//   browser say when to fetch (Shaka, discovery+'s player, takes it and the
//   streams Safari gets): here a MediaSource that's always streaming, whose
//   SourceBuffers report "bufferedchange", and that srcObject takes.
(() => {
  'use strict';
  // document.open() keeps the window, and what is defined below.
  if (navigator.vendor === 'Apple Computer, Inc.') {
    return;
  }
  const defineProperty = Object.defineProperty;
  const addListener = EventTarget.prototype.addEventListener;

  // --- Safari's navigator.vendor, no window.chrome ---
  try {
    defineProperty(Navigator.prototype, 'vendor', {
      configurable: true,
      enumerable: true,
      get() { return 'Apple Computer, Inc.'; },
    });
  } catch (e) {}
  try {
    delete window.chrome;
  } catch (e) {}
  // Safari has no client hints API either.
  try {
    delete Navigator.prototype.userAgentData;
  } catch (e) {}

  // --- ManagedMediaSource ---
  if (window.MediaSource && window.SourceBuffer &&
      !('ManagedMediaSource' in window)) {
    try {
      installManagedMediaSource();
    } catch (e) {}
  }

  // --- HLS playlists that a page writes ---
  // Spotify writes each track's playlist and gives it to a media element as a
  // blob: URL, which only this page can read. As a data: URL it can go on to
  // WebKit. A Blob can't be read at once, so what it's made from is kept.
  const PLAYLIST = /^(application\/(vnd\.apple\.|x-)|audio\/(x-)?)mpegurl$/i;
  const playlistOf = new WeakMap();
  const NativeBlob = window.Blob;
  const createObjectURL = URL.createObjectURL;
  window.Blob = new Proxy(NativeBlob, {
    construct(target, args, newTarget) {
      const blob = Reflect.construct(
          target, args, newTarget === window.Blob ? target : newTarget);
      if (PLAYLIST.test(blob.type) && Array.isArray(args[0]) &&
          args[0].every((part) => typeof part === 'string')) {
        playlistOf.set(blob, args[0].join(''));
      }
      return blob;
    },
  });
  defineProperty(NativeBlob.prototype, 'constructor', {
    configurable: true,
    writable: true,
    value: window.Blob,
  });
  URL.createObjectURL = function(object) {
    const playlist = playlistOf.get(object);
    if (playlist === undefined) {
      return createObjectURL.call(URL, object);
    }
    let bytes = '';
    for (const byte of new TextEncoder().encode(playlist)) {
      bytes += String.fromCharCode(byte);
    }
    return `data:application/vnd.apple.mpegurl;base64,${btoa(bytes)}`;
  };

  // --- Safari's media element methods ---
  // Prime Video's player calls getStartDate() as it seeks (it throws without
  // it, and the seek never happens). Safari's is the date of the HLS
  // stream's first EXT-X-PROGRAM-DATE-TIME, and an invalid date without one,
  // as for video on demand: given as that. fastSeek() is a seek.
  if (!HTMLMediaElement.prototype.getStartDate) {
    defineProperty(HTMLMediaElement.prototype, 'getStartDate', {
      configurable: true,
      writable: true,
      value: function getStartDate() { return new Date(NaN); },
    });
  }
  if (!HTMLMediaElement.prototype.fastSeek) {
    defineProperty(HTMLMediaElement.prototype, 'fastSeek', {
      configurable: true,
      writable: true,
      value: function fastSeek(time) { this.currentTime = time; },
    });
  }

  // --- Legacy EME ---
  if ('WebKitMediaKeys' in window || !navigator.requestMediaKeySystemAccess) {
    return;
  }

  // The page's own scripts may replace these later; keep the originals.
  const requestAccess = Navigator.prototype.requestMediaKeySystemAccess;
  const setMediaKeys = HTMLMediaElement.prototype.setMediaKeys;

  const CONFIG = [{
    initDataTypes: ['cenc', 'sinf', 'skd'],
    videoCapabilities: [{contentType: 'video/mp4; codecs="avc1.640028"'}],
    audioCapabilities: [{contentType: 'audio/mp4; codecs="mp4a.40.2"'}],
  }];
  // MP4 for MSE; HLS (FairPlay HLS plays natively, in a URL player).
  const TYPES = new Set(['', 'video/mp4', 'audio/mp4',
                         'application/vnd.apple.mpegurl',
                         'application/x-mpegurl', 'audio/mpegurl',
                         'video/mp2t']);

  const isKeySystem = (ks) =>
      typeof ks === 'string' && (ks === 'com.apple.fps' ||
                                 ks.startsWith('com.apple.fps.'));
  const domError = (name, message) => new DOMException(message, name);

  // Attributes Safari has, as on* properties that hold one listener.
  function eventHandlerProperty(proto, type, onInstall) {
    const key = Symbol(type);
    const installed = Symbol(type + ' listener');
    defineProperty(proto, 'on' + type, {
      configurable: true,
      enumerable: true,
      get() { return this[key] || null; },
      set(handler) {
        if (!this[installed]) {
          this[installed] = true;
          if (onInstall) onInstall(this);
          addListener.call(this, type, (e) => {
            if (typeof this[key] === 'function') this[key].call(this, e);
          });
        }
        this[key] = typeof handler === 'function' ? handler : null;
      },
    });
  }

  function event(type, props) {
    const e = new Event(type);
    for (const [name, value] of Object.entries(props)) {
      defineProperty(e, name, {value, enumerable: true});
    }
    return e;
  }

  function bytesOf(data) {
    if (data instanceof ArrayBuffer) return new Uint8Array(data);
    if (ArrayBuffer.isView(data)) {
      return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    }
    return null;
  }

  // The init data the needkey event carried, by its bytes, with its EME
  // type: createSession() gets it back (alone, or Apple's way, followed by
  // the content id and the application certificate).
  const needKeyTypes = new Map();
  const keyOf = (bytes) => Array.prototype.join.call(bytes, ',');

  // createSession()'s initData: [u32 LE length][needkey initData][u32][content
  // id][u32][certificate], as Apple's samples build it; or just the needkey
  // initData. Returns the needkey initData and the certificate, if any.
  function parseSessionInitData(bytes) {
    if (needKeyTypes.has(keyOf(bytes))) {
      return {initData: bytes, certificate: null};
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const parts = [];
    let offset = 0;
    while (offset + 4 <= bytes.byteLength && parts.length < 3) {
      const length = view.getUint32(offset, true);
      offset += 4;
      if (offset + length > bytes.byteLength) break;
      parts.push(bytes.subarray(offset, offset + length));
      offset += length;
    }
    if (parts.length === 3 && offset === bytes.byteLength &&
        parts[2].byteLength) {
      return {initData: parts[0].slice(), certificate: parts[2].slice()};
    }
    return {initData: bytes, certificate: null};
  }

  class WebKitMediaKeyError {
    constructor(code, systemCode) {
      defineProperty(this, 'code', {value: code, enumerable: true});
      defineProperty(this, 'systemCode', {value: systemCode, enumerable: true});
    }
  }
  const ERRORS = {MEDIA_KEYERR_UNKNOWN: 1, MEDIA_KEYERR_CLIENT: 2,
                  MEDIA_KEYERR_SERVICE: 3, MEDIA_KEYERR_OUTPUT: 4,
                  MEDIA_KEYERR_HARDWARECHANGE: 5, MEDIA_KEYERR_DOMAIN: 6};
  for (const [name, value] of Object.entries(ERRORS)) {
    defineProperty(WebKitMediaKeyError, name, {value, enumerable: true});
    defineProperty(WebKitMediaKeyError.prototype, name,
                   {value, enumerable: true});
  }

  const internals = new WeakMap();

  class WebKitMediaKeySession extends EventTarget {
    constructor() {
      throw new TypeError('Illegal constructor');
    }
    get keySystem() { return internals.get(this).keySystem; }
    get sessionId() { return internals.get(this).sessionId; }
    get error() { return internals.get(this).error; }

    update(key) {
      const self = internals.get(this);
      const bytes = bytesOf(key);
      if (!bytes || !bytes.byteLength) {
        throw domError('InvalidAccessError', 'The key is empty.');
      }
      const ckc = bytes.slice();
      self.ready
          .then((session) => session && session.update(ckc))
          .catch(() => self.fail(ERRORS.MEDIA_KEYERR_CLIENT));
    }

    close() {
      const self = internals.get(this);
      self.closed = true;
      self.ready.then((session) => session && session.close()).catch(() => {});
    }
  }
  for (const type of ['webkitkeymessage', 'webkitkeyadded', 'webkitkeyerror']) {
    eventHandlerProperty(WebKitMediaKeySession.prototype, type);
  }

  // After an "skd" key request (an HLS playlist's, never MSE's),
  // createSession()'s data goes to WebKit's own session as it is, since players
  // pack it their own way: "cpsk", then [u32 BE length][string] for the key
  // system and the type, then the data (webkit_player.html unpacks it).
  function packSkdRequest(keySystem, type, bytes) {
    const encoder = new TextEncoder();
    const parts = [encoder.encode('cpsk')];
    for (const text of [keySystem, type || 'video/mp4']) {
      const encoded = encoder.encode(text);
      const length = new Uint8Array(4);
      new DataView(length.buffer).setUint32(0, encoded.byteLength);
      parts.push(length, encoded);
    }
    parts.push(bytes);
    const out = new Uint8Array(parts.reduce((n, p) => n + p.byteLength, 0));
    let offset = 0;
    for (const p of parts) {
      out.set(p, offset);
      offset += p.byteLength;
    }
    return out;
  }
  let lastNeedKeyType = null;

  function createSession(keys, bytes, type) {
    const skd = lastNeedKeyType === 'skd';
    const parsed = skd ?
        {initData: packSkdRequest(keys.keySystem, type, bytes),
         certificate: null} :
        parseSessionInitData(bytes);
    const initDataType = skd ? 'skd' :
                               needKeyTypes.get(keyOf(parsed.initData)) || 'cenc';
    const target = new EventTarget();
    Object.setPrototypeOf(target, WebKitMediaKeySession.prototype);
    const self = {keySystem: keys.keySystem, sessionId: '', error: null,
                  closed: false};
    self.fail = (code) => {
      if (self.closed) return;
      self.error = new WebKitMediaKeyError(code, 0);
      target.dispatchEvent(event('webkitkeyerror', {}));
    };
    internals.set(target, self);
    if (skd) {
      internals.get(keys).skdSessions.add(target);
    }

    self.ready = (async () => {
      const mediaKeys = await internals.get(keys).mediaKeys;
      if (parsed.certificate) {
        await mediaKeys.setServerCertificate(parsed.certificate);
      }
      const session = mediaKeys.createSession('temporary');
      addListener.call(session, 'message', (e) => {
        if (self.closed) return;
        target.dispatchEvent(event('webkitkeymessage', {
          message: new Uint8Array(e.message),
          destinationURL: '',
        }));
      });
      addListener.call(session, 'keystatuseschange', () => {
        if (self.closed) return;
        for (const [, status] of session.keyStatuses) {
          if (status === 'usable') {
            target.dispatchEvent(event('webkitkeyadded', {}));
          } else if (status === 'internal-error') {
            self.fail(ERRORS.MEDIA_KEYERR_UNKNOWN);
          } else if (status === 'output-restricted' ||
                     status === 'output-downscaled') {
            self.fail(ERRORS.MEDIA_KEYERR_OUTPUT);
          }
        }
      });
      await session.generateRequest(initDataType, parsed.initData);
      self.sessionId = session.sessionId;
      return session;
    })();
    self.ready.catch(() => {
      // As Safari, asynchronously, after createSession() returned.
      self.fail(ERRORS.MEDIA_KEYERR_CLIENT);
    });
    return target;
  }

  class WebKitMediaKeys {
    constructor(keySystem) {
      if (!isKeySystem(keySystem)) {
        throw domError('NotSupportedError',
                       'Unsupported key system: ' + keySystem);
      }
      const mediaKeys = requestAccess.call(navigator, 'com.apple.fps', CONFIG)
                            .then((access) => access.createMediaKeys());
      mediaKeys.catch(() => {});
      internals.set(this, {keySystem, mediaKeys, skdSessions: new Set()});
    }
    get keySystem() { return internals.get(this).keySystem; }

    createSession(type, initData) {
      if (typeof type === 'string' && !TYPES.has(type.toLowerCase())) {
        throw domError('NotSupportedError', 'Unsupported type: ' + type);
      }
      const bytes = bytesOf(initData);
      if (!bytes || !bytes.byteLength) {
        throw domError('InvalidAccessError', 'The initData is empty.');
      }
      return createSession(this, bytes.slice(), type);
    }

    static isTypeSupported(keySystem, type) {
      return isKeySystem(keySystem) &&
             (type === undefined || type === null ||
              TYPES.has(String(type).split(';')[0].trim().toLowerCase()));
    }
  }

  const elementKeys = new WeakMap();
  defineProperty(HTMLMediaElement.prototype, 'webkitKeys', {
    configurable: true,
    enumerable: true,
    get() { return elementKeys.get(this) || null; },
  });
  defineProperty(HTMLMediaElement.prototype, 'webkitSetMediaKeys', {
    configurable: true,
    writable: true,
    value: function webkitSetMediaKeys(keys) {
      if (keys !== null && !(keys instanceof WebKitMediaKeys)) {
        throw new TypeError('Not a WebKitMediaKeys.');
      }
      // Spotify takes new keys for each track and leaves the last track's
      // sessions open, so they would pile up.
      const before = elementKeys.get(this);
      if (before && before !== keys) {
        for (const session of internals.get(before).skdSessions) {
          session.close();
        }
        internals.get(before).skdSessions.clear();
      }
      if (keys) {
        elementKeys.set(this, keys);
      } else {
        elementKeys.delete(this);
      }
      const media = keys ? internals.get(keys).mediaKeys : Promise.resolve(null);
      media.then((mediaKeys) => setMediaKeys.call(this, mediaKeys))
          .catch(() => {});
    },
  });
  // Chromium's "encrypted" events (the init data its MP4 parser finds, or an
  // HLS playlist's key requests) are Safari's "webkitneedkey" too, for elements
  // using the legacy API. Only Chromium's own (trusted) events: Spotify's
  // "webkitneedkey" handler dispatches an "encrypted" of its own, which
  // would come back here.
  const forwarded = new WeakSet();
  function forwardNeedKey(e) {
    if (!e.isTrusted || forwarded.has(e) ||
        !(e.target instanceof HTMLMediaElement) || !e.initData) {
      return;
    }
    forwarded.add(e);
    const initData = new Uint8Array(e.initData);
    lastNeedKeyType = e.initDataType;
    if (e.initDataType !== 'skd') {
      needKeyTypes.set(keyOf(initData), e.initDataType);
    }
    e.target.dispatchEvent(event('webkitneedkey', {initData}));
  }
  // Capturing at the window sees media elements in the document; an
  // element that listens for "webkitneedkey" gets its own listener, as
  // players' elements often stay out of the document (Spotify's).
  addListener.call(window, 'encrypted', forwardNeedKey, true);
  const forwarding = new WeakSet();
  function forwardNeedKeyFrom(element) {
    if (!forwarding.has(element)) {
      forwarding.add(element);
      addListener.call(element, 'encrypted', forwardNeedKey);
    }
  }
  eventHandlerProperty(HTMLMediaElement.prototype, 'webkitneedkey',
                       forwardNeedKeyFrom);
  defineProperty(HTMLMediaElement.prototype, 'addEventListener', {
    configurable: true,
    writable: true,
    value: function addEventListener(type, ...rest) {
      if (type === 'webkitneedkey') forwardNeedKeyFrom(this);
      return addListener.call(this, type, ...rest);
    },
  });

  for (const [name, value] of Object.entries({
         WebKitMediaKeys, WebKitMediaKeySession, WebKitMediaKeyError})) {
    defineProperty(window, name, {configurable: true, writable: true, value});
  }

  function installManagedMediaSource() {
    const NativeMediaSource = window.MediaSource;
    const addSourceBuffer = NativeMediaSource.prototype.addSourceBuffer;
    const bufferedOf = Object.getOwnPropertyDescriptor(
        SourceBuffer.prototype, 'buffered').get;
    const streaming = Symbol('streaming');

    // TimeRanges as plain objects (pages can't make real ones).
    const ranges = (list) => ({
      length: list.length,
      start(i) { return list[i][0]; },
      end(i) { return list[i][1]; },
    });
    const listOf = (timeRanges) => {
      const list = [];
      for (let i = 0; i < timeRanges.length; i++) {
        list.push([timeRanges.start(i), timeRanges.end(i)]);
      }
      return list;
    };
    // What `a` covers that `b` doesn't.
    const minus = (a, b) => {
      const out = [];
      for (let [start, end] of a) {
        for (const [bStart, bEnd] of b) {
          if (bEnd <= start || bStart >= end) continue;
          if (bStart > start) out.push([start, bStart]);
          start = Math.max(start, bEnd);
          if (start >= end) break;
        }
        if (start < end) out.push([start, end]);
      }
      return out;
    };

    class ManagedSourceBuffer extends SourceBuffer {
      constructor() {
        throw new TypeError('Illegal constructor');
      }
    }
    eventHandlerProperty(ManagedSourceBuffer.prototype, 'bufferedchange');

    class ManagedMediaSource extends NativeMediaSource {
      constructor() {
        super();
        this[streaming] = false;
        // Compass doesn't hold fetches back: streaming from the start.
        addListener.call(this, 'sourceopen', () => {
          if (!this[streaming]) {
            this[streaming] = true;
            this.dispatchEvent(new Event('startstreaming'));
          }
        });
      }
      get streaming() { return !!this[streaming]; }
      addSourceBuffer(type) {
        const buffer = addSourceBuffer.call(this, type);
        Object.setPrototypeOf(buffer, ManagedSourceBuffer.prototype);
        let before = [];
        const changed = () => {
          let after;
          try {
            after = listOf(bufferedOf.call(buffer));
          } catch (e) {
            return;  // Removed from its MediaSource.
          }
          const added = minus(after, before);
          const removed = minus(before, after);
          before = after;
          if (added.length || removed.length) {
            buffer.dispatchEvent(event('bufferedchange', {
              addedRanges: ranges(added),
              removedRanges: ranges(removed),
            }));
          }
        };
        addListener.call(buffer, 'updateend', changed);
        return buffer;
      }
      static isTypeSupported(type) {
        return NativeMediaSource.isTypeSupported(type);
      }
    }
    for (const type of ['startstreaming', 'endstreaming']) {
      eventHandlerProperty(ManagedMediaSource.prototype, type);
    }

    // Safari plays a ManagedMediaSource given as srcObject; Chromium's
    // srcObject takes MediaStreams only, so it becomes an object URL.
    const srcObject = Object.getOwnPropertyDescriptor(
        HTMLMediaElement.prototype, 'srcObject');
    const srcOf = Object.getOwnPropertyDescriptor(
        HTMLMediaElement.prototype, 'src');
    const attached = new WeakMap();  // element -> {source, url}
    defineProperty(HTMLMediaElement.prototype, 'srcObject', {
      configurable: true,
      enumerable: true,
      get() {
        const a = attached.get(this);
        if (a && srcOf.get.call(this) === a.url) return a.source;
        return srcObject.get.call(this);
      },
      set(value) {
        if (value instanceof NativeMediaSource) {
          const url = URL.createObjectURL(value);
          addListener.call(value, 'sourceopen',
                           () => URL.revokeObjectURL(url), {once: true});
          attached.set(this, {source: value, url});
          srcObject.set.call(this, null);
          srcOf.set.call(this, url);
          return;
        }
        attached.delete(this);
        srcObject.set.call(this, value);
      },
    });

    for (const [name, value] of Object.entries({
           ManagedMediaSource, ManagedSourceBuffer})) {
      defineProperty(window, name, {configurable: true, writable: true, value});
    }
  }
})();
