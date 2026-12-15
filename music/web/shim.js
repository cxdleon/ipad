/*
 * Injected at document start. Re-implements the Android WebView JavascriptInterface
 * ("AndroidBridge") on top of WKWebView message handlers, so the original
 * bridge.html + plugin.js from the APK can run unchanged.
 *
 *   b.http(id, url, optsJson)  -> native NSURLSession -> window.__resp(...)
 *   b.md5(s)                   -> synchronous, pure JS MD5
 *   b.onResult(callId, url)    -> native -> window.__onUrl(callId, url)
 *   b.onLoaded()               -> engine ready
 */
(function () {
  'use strict';

  /* The native host injects this file at document start; a plain browser also
     loads it via <script>. Make the second run a no-op. */
  if (window.__dgShimReady) return;
  window.__dgShimReady = true;

  /* ---------- compact, dependency-free MD5 ---------- */
  function md5(str) {
    var utf8 = unescape(encodeURIComponent(String(str)));
    var n = utf8.length, words = [], i;
    for (i = 0; i < n; i++) {
      words[i >> 2] = (words[i >> 2] || 0) | ((utf8.charCodeAt(i) & 0xff) << ((i % 4) * 8));
    }
    words[n >> 2] = (words[n >> 2] || 0) | (0x80 << ((n % 4) * 8));
    var totalWords = (((n + 8) >> 6) + 1) * 16;
    var bits = n * 8;
    words[totalWords - 2] = bits & 0xffffffff;
    words[totalWords - 1] = Math.floor(bits / 0x100000000);
    for (i = 0; i < totalWords; i++) if (words[i] === undefined) words[i] = 0;

    var S = [7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
             5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
             4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
             6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21];
    var a = 0x67452301, b = 0xefcdab89, c = 0x98badcfe, d = 0x10325476;

    for (var off = 0; off < totalWords; off += 16) {
      var A = a, B = b, C = c, D = d;
      for (i = 0; i < 64; i++) {
        var f, g;
        if (i < 16)      { f = (B & C) | (~B & D); g = i; }
        else if (i < 32) { f = (B & D) | (C & ~D); g = (5 * i + 1) % 16; }
        else if (i < 48) { f = B ^ C ^ D;           g = (3 * i + 5) % 16; }
        else             { f = C ^ (B | ~D);        g = (7 * i) % 16; }
        var K = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296);
        var sum = (A + f + K + (words[off + g] | 0)) | 0;
        var rot = (sum << S[i]) | (sum >>> (32 - S[i]));
        var tmp = D; D = C; C = B;
        B = (B + rot) | 0;
        A = tmp;
      }
      a = (a + A) | 0; b = (b + B) | 0; c = (c + C) | 0; d = (d + D) | 0;
    }
    function hexLE(v) {
      var s = '';
      for (var k = 0; k < 4; k++) {
        var byte = (v >>> (k * 8)) & 0xff;
        s += (byte < 16 ? '0' : '') + byte.toString(16);
      }
      return s;
    }
    return hexLE(a) + hexLE(b) + hexLE(c) + hexLE(d);
  }

  /* ---------- early error capture (script parse/runtime errors) ---------- */
  window.__dgEarly = [];
  if (window.addEventListener) window.addEventListener('error', function (e) {
    var msg = (e && (e.message || (e.error && e.error.message))) || 'script error';
    var where = ((e && e.filename) || '').split('/').pop() + ':' + ((e && e.lineno) || 0);
    var line = msg + ' @' + where;
    if (typeof window.__dgLog === 'function') window.__dgLog('jserr', line);
    else if (window.__dgEarly.length < 20) window.__dgEarly.push(line);
  }, true);

  function post(obj) {
    var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.iosBridge;
    if (h) { h.postMessage(obj); return; }
    /* desktop preview harness (never present inside the app bundle) */
    if (typeof window.__devBridge === 'function') { window.__devBridge(obj); return; }
    if (window.parent && window.parent !== window &&
        typeof window.parent.__dgMockBridge === 'function') {
      window.parent.__dgMockBridge(obj, window);
      return;
    }
    /* preview race: the harness attaches after the iframe boots */
    obj.__tries = (obj.__tries || 0) + 1;
    if (obj.__tries <= 25) {
      setTimeout(function () { post(obj); }, 100);
    }
  }

  window.AndroidBridge = {
    http: function (id, url, optsJson) {
      post({ op: 'http', id: id, url: String(url), opts: String(optsJson || '{}') });
    },
    md5: function (s) { return md5(s); },
    onInited: function (data) { post({ op: 'log', msg: 'engine: ' + String(data).slice(0, 400) }); },
    onAlert: function (data) { post({ op: 'log', msg: 'alert: ' + String(data).slice(0, 400) }); },
    onLoaded: function () { post({ op: 'loaded' }); },
    onResult: function (callId, url) {
      post({ op: 'result', id: String(callId), url: String(url == null ? '' : url) });
    }
  };

  /* Extra helpers used by the iOS UI layer. */
  window.DG = {
    /* Persist the whole app state (favourites / playlists / history / downloads). */
    store: function (json) { post({ op: 'store', json: String(json || '{}') }); },
    download: function (url, name, id) {
      post({ op: 'download', url: String(url), name: String(name), id: String(id || '') });
    },
    /* Native AVPlayer transport (see main.m). Preferred over <audio> inside the
       app: WKWebView's media element mis-reports duration on these CDN streams. */
    play: function (url) { post({ op: 'play', url: String(url) }); },
    pause: function () { post({ op: 'pause' }); },
    resume: function () { post({ op: 'resume' }); },
    seek: function (t) { post({ op: 'seek', t: Number(t) || 0 }); },
    stop: function () { post({ op: 'stop' }); },
    /* Sleep timer is armed in the native layer (NSTimer), because WKWebView's
       JS timers stop firing when the app is backgrounded or the screen locks.
       until = absolute epoch milliseconds (0 = cancel); endstop = stop when
       the current AVPlayerItem reaches its end. */
    setTimer: function (until, endstop) {
      post({ op: 'settimer', until: Number(until) || 0, endstop: !!endstop });
    },
    /* Hand the playback queue to the native layer. While the app is in the
       background / screen locked, WKWebView's JS is suspended, so the native
       AVPlayer advances the queue itself (resolving URLs via JSContext). */
    setQueue: function (list, idx, mode) {
      try {
        post({ op: 'queue', list: JSON.stringify(list || []),
               idx: Number(idx) || 0, mode: String(mode || 'LOOP') });
      } catch (e) {}
    },
    log: function (msg) { post({ op: 'log', msg: String(msg).slice(0, 400) }); }
  };

  /* ================================================================
   *  DGNative — the APK's @JavascriptInterface, re-implemented in JS.
   *
   *  assets/dg_plist.html (榜单 / 歌单) calls this synchronously, so it
   *  cannot round-trip through postMessage. Two things make it work:
   *    1. the page is served over http://127.0.0.1:PORT, so a *synchronous*
   *       XMLHttpRequest to /proxy is same-origin (no CORS, no async gap);
   *    2. the player state is cached locally and kept fresh by the native
   *       player's __player events, so state()/lyric() can answer instantly.
   * ================================================================ */

  /* ---------- synchronous http (loopback proxy -> NSURLSession) ---------- */
  var PROXY_OK = false;
  function proxyGet(url, ref) {
    try {
      var x = new XMLHttpRequest();
      /* 注意：同步请求上设置 timeout 会抛 InvalidAccessError（规范禁止），
         一旦被 catch 吞掉就表现为「接口永远返回空」。这里绝对不要设。 */
      x.open('GET', 'proxy?u=' + encodeURIComponent(url) +
             '&ref=' + encodeURIComponent(ref || '') + '&_=' + Date.now(), false);
      x.send(null);
      if (x.status === 200) { PROXY_OK = true; return x.responseText || ''; }
      return '';
    } catch (e) {
      if (window.__dgLog) window.__dgLog('proxy', String(e && e.message));
      return '';
    }
  }

  /* ---------- queue (shared with index.html through localStorage) ---------- */
  var QK = 'dg_queue';
  var STK = 'dg_pstate';

  function readJSON(k, d) {
    try {
      var v = localStorage.getItem(k);
      if (!v) return d;
      var o = JSON.parse(v);
      return o === null || o === undefined ? d : o;
    } catch (e) { return d; }
  }
  function writeJSON(k, o) {
    try { localStorage.setItem(k, JSON.stringify(o)); } catch (e) {}
  }

  var P = readJSON(QK, { list: [], idx: 0, mode: 'LOOP' });
  if (!P.list) P.list = [];

  var ST = {
    has: false, playing: false, pos: 0, dur: 0,
    title: '', artist: '', cover: '', mode: P.mode || 'LOOP', timer: 0
  };
  var TIMER_AT = 0;          /* absolute epoch ms, 0 = off */
  var resolveSeq = 0;
  var resolveMap = {};       /* id -> {song, onUrl} */
  var QUALITY = '320k';

  function curSong() { return P.list[P.idx] || null; }

  function dgInfo(s) {
    var sec = Math.round((Number(s.duration) || 0) / 1000);
    return {
      source: s.source, songmid: s.id, id: s.id, rid: s.id, hash: s.id,
      name: s.title, title: s.title, singer: s.artist, artist: s.artist,
      interval: sec, contentId: s.id, copyrightId: s.id, songId: s.id,
      album: s.album || '', albumName: s.album || '', cover: s.cover || '',
      types: [{ type: QUALITY, size: '0' }],
      _types: { '128k': { size: '0' }, '320k': { size: '0' }, 'flac': { size: '0' } }
    };
  }

  function resolveUrl(song, cb) {
    if (typeof window.__invoke !== 'function') { cb(''); return; }
    var id = 'dg' + (++resolveSeq);
    var done = false;
    resolveMap[id] = function (url) {
      if (done) return;
      done = true;
      delete resolveMap[id];
      cb(url || '');
    };
    try {
      window.__invoke(id, song.source, QUALITY, JSON.stringify(dgInfo(song)));
    } catch (e) { resolveMap[id] && resolveMap[id](''); }
    setTimeout(function () {
      if (resolveMap[id]) { delete resolveMap[id]; if (!done) { done = true; cb(''); } }
    }, 16000);
  }

  function startSong(song, autoplay) {
    ST.has = true;
    ST.title = song.title || '';
    ST.artist = song.artist || '';
    ST.cover = song.cover || '';
    ST.pos = 0;
    ST.dur = Number(song.duration) || 0;
    ST.mode = P.mode;
    writeJSON(STK, { title: ST.title, artist: ST.artist, cover: ST.cover, dur: ST.dur });
    try { if (window.DG && window.DG.setQueue) window.DG.setQueue(P.list, P.idx, P.mode); } catch (e) {}
    try { fetchLyric(song); } catch (e) {}
    resolveUrl(song, function (url) {
      if (!url) {
        window.DG.log('dg: resolve empty ' + song.source + ' ' + song.title);
        if (dgToast) dgToast('暂时取不到「' + song.title + '」');
        ST.playing = false;
        return;
      }
      window.DG.play(url);
      if (!autoplay) window.DG.pause();
    });
  }

  function step(dir) {
    if (!P.list.length) return;
    if (P.mode === 'SHUFFLE') {
      var n = P.list.length;
      var r = P.idx;
      if (n > 1) { while (r === P.idx) r = Math.floor(Math.random() * n); }
      P.idx = r;
    } else {
      P.idx = (P.idx + dir + P.list.length) % P.list.length;
    }
    writeJSON(QK, P);
    startSong(curSong(), true);
  }

  /* ---------- lyrics ---------- */
  var LYRIC = { key: '', lines: [] };

  /* Same-origin fetch through the loopback proxy (avoids CORS on lrclib /
     music.163.com and works in the desktop preview harness too). */
  function http(url, opts) {
    opts = opts || {};
    var hdr = opts.headers || {};
    var ref = hdr.Referer || hdr.referer || '';
    var u = 'proxy?u=' + encodeURIComponent(String(url)) +
            '&ref=' + encodeURIComponent(String(ref)) + '&_=' + Date.now();
    return fetch(u).then(function (r) {
      return r.text().then(function (t) {
        if (!r.ok) throw new Error('http ' + r.status);
        return { status: r.status, body: t };
      });
    });
  }

  function fetchLyric(song) {
    var key = (song.title || '') + '|' + (song.artist || '');
    LYRIC.key = key;
    LYRIC.lines = [];
    writeJSON('dg_lyric', { key: key, lines: [] });
    var q = encodeURIComponent(((song.title || '') + ' ' + (song.artist || '')).trim());
    /* lrclib first (no key, generous limits), netease as fallback */
    http('https://lrclib.net/api/search?q=' + q, { timeout: 8000 }).then(function (r) {
      if (!r || !r.body) throw new Error('empty');
      var arr = JSON.parse(r.body);
      if (!arr || !arr.length) throw new Error('none');
      var best = null;
      for (var i = 0; i < arr.length; i++) {
        if (arr[i] && arr[i].syncedLyrics) { best = arr[i]; break; }
      }
      if (!best) throw new Error('no-sync');
      return best.syncedLyrics;
    }).catch(function () {
      return http('https://music.163.com/api/search/get?s=' + q + '&type=1&limit=1',
        { timeout: 8000 }).then(function (r) {
        var j = JSON.parse(r.body);
        var id = j && j.result && j.result.songs && j.result.songs[0] && j.result.songs[0].id;
        if (!id) return '';
        return http('https://music.163.com/api/song/lyric?id=' + id + '&lv=1&kv=1&tv=-1',
          { timeout: 8000 }).then(function (r2) {
          var o = JSON.parse(r2.body);
          return (o && o.lrc && o.lrc.lyric) || '';
        });
      });
    }).then(function (lrc) {
      if (!lrc || LYRIC.key !== key) return;
      var out = parseLrc(lrc);
      LYRIC.lines = out;
      writeJSON('dg_lyric', { key: key, lines: out });
    }).catch(function () {});
  }

  function parseLrc(txt) {
    var out = [], lines = String(txt).split(/\r?\n/);
    for (var i = 0; i < lines.length; i++) {
      var m = /^\[(\d+):(\d+(?:[.:]\d+)?)\](.*)$/.exec(lines[i]);
      if (!m) continue;
      var t = (Number(m[1]) * 60 + Number(String(m[2]).replace(':', '.'))) * 1000;
      var s = m[3].replace(/\[[^\]]*\]/g, '').trim();
      if (s) out.push([Math.round(t), s]);
    }
    out.sort(function (a, b) { return a[0] - b[0]; });
    return out;
  }

  /* ---------- favourites (same store index.html uses) ---------- */
  function readState() { return readJSON('dg_state', {}) || {}; }
  function writeState(o) { writeJSON('dg_state', o); try { window.DG.store(JSON.stringify(o)); } catch (e) {} }

  var dgToast = null;

  window.DGNative = {
    http: proxyGet,

    play: function (json) {
      var s;
      try { s = JSON.parse(json); } catch (e) { return; }
      if (!s) return;
      P.list = [s]; P.idx = 0;
      writeJSON(QK, P);
      startSong(s, true);
    },

    playList: function (json, index) {
      var arr;
      try { arr = JSON.parse(json); } catch (e) { return; }
      if (!arr || !arr.length) return;
      P.list = arr;
      P.idx = Math.max(0, Math.min(arr.length - 1, Number(index) || 0));
      writeJSON(QK, P);
      startSong(curSong(), true);
    },

    toggle: function () {
      if (ST.playing) { window.DG.pause(); ST.playing = false; }
      else { window.DG.resume(); ST.playing = true; }
    },
    next: function () { step(1); },
    prev: function () { step(-1); },
    queueSize: function () { return P.list.length; },

    state: function () {
      if (TIMER_AT > 0) {
        var left = Math.round((TIMER_AT - Date.now()) / 1000);
        ST.timer = left > 0 ? left : 0;
        if (left <= 0) { TIMER_AT = 0; window.DG.setTimer(0, false); }
      } else {
        ST.timer = 0;
      }
      ST.mode = P.mode;
      return JSON.stringify(ST);
    },

    seek: function (ms) { window.DG.seek((Number(ms) || 0) / 1000); ST.pos = Number(ms) || 0; },

    timerSet: function (min) {
      var m = Number(min) || 0;
      if (m <= 0) { TIMER_AT = 0; ST.timer = 0; window.DG.setTimer(0, false); return; }
      TIMER_AT = Date.now() + m * 60000;
      ST.timer = m * 60;
      window.DG.setTimer(TIMER_AT, false);
    },

    cycleMode: function () {
      P.mode = P.mode === 'LOOP' ? 'SINGLE' : (P.mode === 'SINGLE' ? 'SHUFFLE' : 'LOOP');
      ST.mode = P.mode;
      writeJSON(QK, P);
      try { if (window.DG && window.DG.setQueue) window.DG.setQueue(P.list, P.idx, P.mode); } catch (e) {}
      return P.mode;
    },

    lyric: function () {
      var c = readJSON('dg_lyric', null);
      if (!c || !c.lines || !c.lines.length) return '{"l":[]}';
      return JSON.stringify({ l: c.lines });
    },

    favAll: function (json) {
      var arr;
      try { arr = JSON.parse(json); } catch (e) { return 0; }
      if (!arr || !arr.length) return 0;
      var st = readState();
      var fav = st.fav || [];
      var have = {};
      for (var i = 0; i < fav.length; i++) {
        if (fav[i]) have[(fav[i].name || '') + '|' + (fav[i].singer || '')] = 1;
      }
      var added = 0;
      for (var j = 0; j < arr.length; j++) {
        var s = arr[j];
        if (!s) continue;
        var k = (s.title || '') + '|' + (s.artist || '');
        if (have[k]) continue;
        have[k] = 1;
        fav.push({
          source: s.source, mid: s.id, name: s.title, singer: s.artist,
          album: s.album || '', pic: s.cover || '', dur: s.duration || 0, at: Date.now()
        });
        added++;
      }
      st.fav = fav;
      writeState(st);
      return added;
    },

    nav: function (tab) {
      var map = { HOME: 'home', DISCOVER: 'home', SEARCH: 'search', MINE: 'mine' };
      location.href = 'index.html?tab=' + (map[tab] || 'home');
    },

    close: function () {
      if (history.length > 1) history.back();
      else location.href = 'index.html';
    },

    toast: function (m) {
      if (dgToast) { dgToast(m); return; }
      try { if (window.appToast) window.appToast(m); } catch (e) {}
    },

    /* 主界面底部播放条点进完整播放器时用（dg_plist 自己会轮询 LAST） */
    openPlayer: function () {}
  };

  /* dg_plist 用 window.DGToast 接管 toast，若没有就用一个浮层兜底 */
  Object.defineProperty(window, 'DGToast', {
    configurable: true,
    set: function (fn) { dgToast = fn; },
    get: function () { return dgToast; }
  });

  /* ---------- native -> JS dispatchers ----------
   * app.js (index.html) installs its own __player / __onUrl. Keep both: the
   * shim updates the cached state, then forwards to the page handler. */
  window.__onUrl = function (id, url) {
    var cb = resolveMap[id];
    if (cb) { cb(url); return; }
    if (typeof window.__appOnUrl === 'function') window.__appOnUrl(id, url);
  };

  /* 只有榜单/歌单页（dg_plist.html）用 shim 里的队列 P / 状态 ST；
     index.html 有自己的队列与状态，不能被这里的 localStorage 写入干扰。 */
  function isPlistPage() {
    try {
      if (window.__dgPlistPage) return true;
      if (/dg_plist\.html/.test(String(location.pathname || ''))) return true;
      return !!document.getElementById('pbHit');
    } catch (e) { return false; }
  }

  window.__player = function (ev) {
    if (ev) {
      var k = ev.ev;
      if (k === 'time') {
        ST.pos = Math.round((Number(ev.t) || 0) * 1000);
        if (Number(ev.dur) > 0) ST.dur = Math.round(Number(ev.dur) * 1000);
      } else if (k === 'playing') { ST.playing = true; }
      else if (k === 'paused') { ST.playing = false; }
      else if (k === 'ended') {
        ST.playing = false;
        /* 原生有队列时会自己续播下一首，不再发 ended；这里只是兜底
           （没有队列 / 原生取链失败时，前台由页面再试一次）。 */
        if (isPlistPage()) {
          if (P.mode === 'SINGLE') { startSong(curSong(), true); }
          else { step(1); }
        }
      } else if (k === 'track' && isPlistPage()) {
        if (typeof ev.idx === 'number' && ev.idx >= 0 && ev.idx < P.list.length) P.idx = ev.idx;
        ST.has = true;
        ST.playing = true;
        ST.title = ev.title || '';
        ST.artist = ev.artist || '';
        ST.cover = ev.cover || '';
        ST.pos = 0;
        if (Number(ev.durMs) > 0) ST.dur = Number(ev.durMs);
        ST.mode = P.mode;
        writeJSON(QK, P);
        writeJSON(STK, { title: ST.title, artist: ST.artist, cover: ST.cover, dur: ST.dur });
        var ts = P.list[P.idx];
        if (ts) { try { fetchLyric(ts); } catch (e) {} }
      } else if (k === 'resolving' && isPlistPage()) {
        if (typeof ev.idx === 'number' && ev.idx >= 0 && ev.idx < P.list.length) {
          P.idx = ev.idx;
          var rs = P.list[ev.idx];
          ST.title = (rs && rs.title) || ev.title || ST.title;
          ST.artist = (rs && rs.artist) || ev.artist || '';
          ST.cover = (rs && rs.cover) || '';
          ST.pos = 0;
          writeJSON(QK, P);
          writeJSON(STK, { title: ST.title, artist: ST.artist, cover: ST.cover, dur: ST.dur });
        }
      } else if (k === 'sync' && isPlistPage()) {
        try {
          var arr = JSON.parse(ev.list || '[]');
          if (arr && arr.length) P.list = arr;
        } catch (e) {}
        if (typeof ev.idx === 'number') P.idx = ev.idx;
        if (ev.mode) P.mode = ev.mode;
        ST.has = !!ev.has;
        if (ev.has) {
          var prevTitle = ST.title;
          ST.title = ev.title || '';
          ST.artist = ev.artist || '';
          ST.cover = ev.cover || '';
          ST.dur = Number(ev.durMs) || 0;
          ST.pos = Math.round((Number(ev.pos) || 0) * 1000);
          ST.playing = !!ev.playing;
          ST.mode = P.mode;
          TIMER_AT = Number(ev.timer) > 0 ? (Date.now() + Number(ev.timer) * 1000) : 0;
          ST.timer = Number(ev.timer) || 0;
          writeJSON(QK, P);
          writeJSON(STK, { title: ST.title, artist: ST.artist, cover: ST.cover, dur: ST.dur });
          var cs = P.list[P.idx];
          if (cs && (cs.title !== prevTitle || !LYRIC.lines.length)) { try { fetchLyric(cs); } catch (e) {} }
        }
      } else if (k === 'error') { ST.playing = false; }
    }
    if (typeof window.__appPlayer === 'function') window.__appPlayer(ev);
  };
})();
