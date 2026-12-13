
(function () {
  var seq = 0;
  var pending = {};
  var handler = null;

  function bridge() { return window.AndroidBridge || null; }

  function rep(o) {
    try { var b = bridge(); if (b) b.onAlert(JSON.stringify(o)); } catch (e) {}
  }
  window.__dgrep = rep;

  // 兼容层：globalThis 在 Chrome 71 以下不存在，老 WebView 会让插件脚本首行直接报错
  if (typeof window.globalThis === 'undefined') { window.globalThis = window; }

  window.onerror = function (msg, src, line, col, err) {
    rep({ k: 'js-error', msg: String(msg), line: line, col: col,
          stack: (err && err.stack) ? String(err.stack).slice(0, 300) : '' });
    return false;
  };
  window.addEventListener('unhandledrejection', function (e) {
    var r = e && e.reason;
    rep({ k: 'js-reject', msg: String(r && (r.message || r)) });
  });

  window.__resp = function (id, ok, status, headersJson, body) {
    var p = pending[id];
    if (!p) return;
    delete pending[id];
    if (!ok) { p.reject(new Error('network_error')); return; }
    var headers = {};
    try { headers = JSON.parse(headersJson || '{}'); } catch (e) {}
    p.resolve({ statusCode: status, headers: headers, body: body == null ? '' : body, raw: body });
  };

  function md5(s) {
    var b = bridge();
    try { return b ? b.md5(String(s)) : ''; } catch (e) { return ''; }
  }

  window.lx = {
    EVENT_NAMES: { request: 'request', inited: 'inited', updateAlert: 'updateAlert' },
    version: '2.6.0',
    env: 'desktop',
    on: function (name, fn) { if (name === 'request') handler = fn; },
    send: function (name, data) {
      var b = bridge();
      if (!b) return;
      try {
        if (name === 'inited') b.onInited(JSON.stringify(data || {}));
        else if (name === 'updateAlert') b.onAlert(JSON.stringify(data || {}));
      } catch (e) {}
    },
    request: function (url, options, callback) {
      if (typeof options === 'function') { callback = options; options = {}; }
      var opts = options || {};
      var p = new Promise(function (resolve, reject) {
        var id = ++seq;
        var timer = setTimeout(function () {
          if (pending[id]) { delete pending[id]; reject(new Error('timeout')); }
        }, (opts.timeout || 15000) + 2000);
        pending[id] = {
          resolve: function (v) { clearTimeout(timer); resolve(v); },
          reject: function (e) { clearTimeout(timer); reject(e); }
        };
        var b = bridge();
        if (!b) { delete pending[id]; clearTimeout(timer); reject(new Error('no_bridge')); return; }
        try { b.http(id, String(url), JSON.stringify(opts)); }
        catch (e) { delete pending[id]; clearTimeout(timer); reject(e); }
      });
      if (typeof callback === 'function') {
        p.then(function (r) { callback(null, r); }, function (e) { callback(e, null); });
        return undefined;
      }
      return p;
    },
    utils: {
      crypto: {
        md5: md5,
        aesEncrypt: function () { return ''; },
        aesDecrypt: function () { return ''; },
        rsaEncrypt: function () { return ''; },
        randomBytes: function (n) {
          var a = new Uint8Array(n || 16);
          if (window.crypto && window.crypto.getRandomValues) window.crypto.getRandomValues(a);
          return a;
        }
      },
      buffer: {
        bufToRaw: function (b) { return b; },
        bufToString: function (b) { return String(b); },
        rawToBuf: function (b) { return b; }
      }
    }
  };

  // ---- 跨源接力：插件取不到链时（多为收费/版权歌），按「歌名+歌手」去酷我捞同款 ----
  function dgNorm(s) {
    return String(s || '')
      .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
      .toLowerCase()
      .replace(/\s+/g, '')
      .replace(/[（(【\[].*?[)）\]】]/g, '')
      .replace(/[·・~～_\-]/g, '');
  }

  // 命中结果若带「伴奏/纯音乐/翻唱」等标记，而用户要的歌名里没有，则丢弃，避免放错音频
  var DG_BAD = ['伴奏', '纯音乐', 'ktv', '铃声', '片段', '试听', 'cover', '翻唱', 'demo'];
  function dgBad(matched, wanted) {
    var m = String(matched || '').toLowerCase();
    var w = String(wanted || '').toLowerCase();
    for (var i = 0; i < DG_BAD.length; i++) {
      if (m.indexOf(DG_BAD[i]) >= 0 && w.indexOf(DG_BAD[i]) < 0) return true;
    }
    return false;
  }

  function dgRelay(info) {
    var name = info && (info.name || info.songname || info.title);
    var singer = info && (info.singer || info.artist || '');
    if (!name) return Promise.resolve('');
    var kw = encodeURIComponent((name + ' ' + singer).replace(/\s+/g, ' ').trim());
    var HDR = { 'Referer': 'https://www.kuwo.cn/', 'Accept': '*/*' };
    var nName = dgNorm(name), nSinger = dgNorm(singer);

    return lx.request('https://search.kuwo.cn/r.s?all=' + kw +
      '&ft=music&itemset=web_2013&client=kt&pn=0&rn=20&rformat=json&encoding=utf8',
      { timeout: 5000, headers: HDR }).then(function (r) {
      var body = String((r && r.body) || '');
      var recs = body.split(/,\{'AARTIST':/);
      var best = null;
      for (var i = 0; i < recs.length; i++) {
        var rec = i === 0 ? recs[i] : "{'AARTIST':" + recs[i];
        var rid = /'MUSICRID':'MUSIC_(\d+)'/.exec(rec);
        var nm = /'NAME':'([^']*)'/.exec(rec);
        var ar = /'ARTIST':'([^']*)'/.exec(rec);
        if (!rid || !nm) continue;
        // 从严：歌名归一化后必须完全一致，歌手也要对得上
        if (dgNorm(nm[1]) !== nName) continue;
        if (nSinger && (!ar || dgNorm(ar[1]).indexOf(nSinger) < 0)) continue;
        if (dgBad(nm[1], name)) continue;
        best = { rid: rid[1], nm: nm[1], ar: ar ? ar[1] : '' };
        break;
      }
      if (!best) return '';
      var ts = Date.now();
      return lx.request('https://mobi.kuwo.cn/mobi.s?f=web&type=convert_url_with_sign&br=128kmp3&rid=' +
        best.rid + '&user=C_APK_guanwang_' + ts +
        '&source=kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk&prod=kwplayerhd_ar_4.3.0.8&corp=kuwo&vipver=4.3.0.8',
        { timeout: 5000, headers: HDR }).then(function (r2) {
        var d = {};
        try { d = JSON.parse(String((r2 && r2.body) || '{}')); } catch (e) { return ''; }
        var u = d && d.data && d.data.url;
        return (typeof u === 'string' && u.indexOf('http') === 0) ? u : '';
      });
    }).catch(function () { return ''; });
  }

  // ---- QQ 付费/版权歌接力：songmid -> vkeys / xunhuisi / tang 三接口竞速 ----
  // 这三个接口来自 musicdl 仍可用的第三方解析通道，只取合法 http 直链。
  var QQ_HDR = { 'Referer': 'https://y.qq.com/', 'Accept': '*/*' };

  function dgQQApiResult(r, field) {
    var body = String((r && r.body) || '');
    // 兼容 jsonpCallback(...) 包裹
    body = body.replace(/^\s*[A-Za-z_$][\w$]*\(/, '').replace(/\)\s*;?\s*$/, '');
    var d = {};
    try { d = JSON.parse(body); } catch (e) { return ''; }
    var u = field(d);
    return (typeof u === 'string' && u.indexOf('http') === 0) ? u : '';
  }

  function dgQQApis(mid) {
    if (!mid || !/^[0-9A-Za-z]{8,}$/.test(String(mid))) return Promise.resolve('');
    var tasks = [
      lx.request('https://api.vkeys.cn/music/tencent/song/link?mid=' + mid + '&quality=6',
        { timeout: 5000, headers: QQ_HDR }).then(function (r) {
          return dgQQApiResult(r, function (d) { return d && d.data && d.data.url; });
        }),
      lx.request('https://api.xunhuisi.store/API/QQMusic/Song.php?mid=' + mid + '&type=json',
        { timeout: 5000, headers: QQ_HDR }).then(function (r) {
          return dgQQApiResult(r, function (d) { return d && d.music_url; });
        }),
      lx.request('https://tang.api.s01s.cn/music_open_api.php?mid=' + mid,
        { timeout: 7000, headers: QQ_HDR }).then(function (r) {
          return dgQQApiResult(r, function (d) {
            return d && (d.song_play_url_sq || d.song_play_url_hq || d.song_play_url ||
              d.song_play_url_pq || d.song_play_url_standard || d.song_play_url_fq);
          });
        })
    ];
    var safe = tasks.map(function (p) { return Promise.resolve(p).catch(function () { return ''; }); });
    return new Promise(function (resolve) {
      var done = false;
      function ok(u) {
        if (!done && typeof u === 'string' && u.indexOf('http') === 0) { done = true; resolve(u); }
      }
      safe.forEach(function (p) { p.then(ok); });
      Promise.all(safe).then(function (arr) {
        for (var i = 0; i < arr.length; i++) {
          if (typeof arr[i] === 'string' && arr[i].indexOf('http') === 0) { ok(arr[i]); break; }
        }
        if (!done) { done = true; resolve(''); }
      });
    });
  }

  function dgQQSearchMid(name, singer) {
    var kw = encodeURIComponent((String(name || '') + ' ' + String(singer || '')).replace(/\s+/g, ' ').trim());
    return lx.request('https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp?p=1&n=20&w=' + kw + '&format=json',
      { timeout: 5000, headers: QQ_HDR }).then(function (r) {
        var body = String((r && r.body) || '');
        body = body.replace(/^\s*[A-Za-z_$][\w$]*\(/, '').replace(/\)\s*;?\s*$/, '');
        var d = {};
        try { d = JSON.parse(body); } catch (e) { return ''; }
        var list = (((d.data || {}).song || {}).list) || [];
        var nName = dgNorm(name), nSinger = dgNorm(singer);
        for (var i = 0; i < list.length; i++) {
          var s = list[i] || {};
          var ar = (s.singer || []).map(function (x) { return x && x.name; }).join('/');
          if (dgNorm(s.songname) !== nName) continue;
          if (nSinger && dgNorm(ar).indexOf(nSinger) < 0) continue;
          if (dgBad(s.songname, name)) continue;
          return String(s.songmid || '');
        }
        return '';
      }).catch(function () { return ''; });
  }

  function dgQQRelay(info, source) {
    var name = info && (info.name || info.songname || info.title);
    var singer = info && (info.singer || info.artist || '');
    if (!name) return Promise.resolve('');
    // 只有 QQ 源的 songmid 是真正的 QQ mid；其它源的同名字段（如网易云 ID）不能直接用
    var mid = (source === 'tx') ? (info.songmid || info.mid || '') : '';
    return dgQQApis(mid).then(function (u) {
      if (u) return u;
      return dgQQSearchMid(name, singer).then(function (m) { return m ? dgQQApis(m) : ''; });
    }).catch(function () { return ''; });
  }

  // ---- 酷狗 VIP 接力：yy.kxwa.top 聚合接口（来自 hebijunge/musicfree-plugins 的 zddyr 通道）----
  // 用酷狗 hash 直取 kugou CDN 直链，VIP(privilege=10) 歌曲同样有效
  function dgKugouRelay(info, source) {
    if (source !== 'kg') return Promise.resolve('');
    var hash = String((info && (info.songId || info.songmid || info.id || info.hash)) || '');
    if (!/^[0-9A-Fa-f]{32}$/.test(hash)) return Promise.resolve('');
    var hdr = { 'Referer': 'https://www.kugou.com/', 'Accept': '*/*' };
    var base = 'https://yy.kxwa.top/lx/api/?source=kg&songmid=' + hash + '&quality=';
    function one(q) {
      return lx.request(base + q, { timeout: 6000, headers: hdr }).then(function (r) {
        var d = {};
        try { d = JSON.parse(String((r && r.body) || '{}')); } catch (e) { return ''; }
        var u = d && d.url;
        return (typeof u === 'string' && u.indexOf('http') === 0) ? u : '';
      }).catch(function () { return ''; });
    }
    // 320k 与 128k 竞速，先到先用
    return new Promise(function (resolve) {
      var a = one('320kmp3'), b = one('128kmp3'), done = false;
      function ok(u) { if (!done && u) { done = true; resolve(u); } }
      a.then(ok); b.then(ok);
      Promise.all([a, b]).then(function (arr) { ok(arr[0] || arr[1] || ''); if (!done) { done = true; resolve(''); } });
    });
  }

  // ---- B 站：bvid -> cid -> playurl(dash) 取最高码率音轨 ----
  var BILI_HDR = {
    'Referer': 'https://www.bilibili.com/',
    'Accept': '*/*',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
  };

  function dgJson(r) {
    var b = String((r && r.body) || '');
    try { return JSON.parse(b); } catch (e) { return {}; }
  }

  function dgBiliResolve(info) {
    var bvid = String(info.bvid || info.songmid || info.id || '');
    if (!/^BV[0-9A-Za-z]{8,}$/.test(bvid)) { rep({ k: 'bili-badbvid', v: bvid }); return Promise.resolve(''); }
    return lx.request('https://api.bilibili.com/x/web-interface/view?bvid=' + bvid,
      { timeout: 6000, headers: BILI_HDR }).then(function (r) {
      var d = dgJson(r);
      var cid = d && d.data && d.data.cid;
      if (!cid) {
        rep({ k: 'bili-nocid', bvid: bvid, code: d && d.code, st: r && r.statusCode,
              body: String((r && r.body) || '').slice(0, 160) });
        // view 被限流时用 pagelist 兜底
        return lx.request('https://api.bilibili.com/x/player/pagelist?bvid=' + bvid,
          { timeout: 6000, headers: BILI_HDR }).then(function (r3) {
          var d3 = dgJson(r3);
          var p0 = d3 && d3.data && d3.data[0];
          if (!p0 || !p0.cid) { rep({ k: 'bili-nocid2', bvid: bvid, code: d3 && d3.code }); return ''; }
          return dgBiliPlay(bvid, p0.cid);
        });
      }
      return dgBiliPlay(bvid, cid);
    }).catch(function (e) { rep({ k: 'bili-err', msg: String(e && e.message) }); return ''; });
  }

  function dgBiliPlay(bvid, cid) {
    // durl 是完整 mp4（含 moov），MediaPlayer 兼容性最好；dash 的 .m4s 分段在部分机型上会秒退
    function ask(qn) {
      return lx.request('https://api.bilibili.com/x/player/playurl?bvid=' + bvid + '&cid=' + cid
        + '&fnval=0&qn=' + qn + '&platform=html5&high_quality=1',
        { timeout: 9000, headers: BILI_HDR }).then(function (r) {
        var j = dgJson(r);
        var data = j && j.data;
        var dl = (data && data.durl) || [];
        var u = dl[0] && (dl[0].url || (dl[0].backup_url && dl[0].backup_url[0]));
        if (typeof u === 'string' && u.indexOf('http') === 0) {
          rep({ k: 'bili-ok', bvid: bvid, q: data.quality, sz: dl[0].size });
          return u;
        }
        return '';
      }).catch(function () { return ''; });
    }
    // 720p 单曲要 30MB+，太重；统一用 360p（约 5MB，音频 64k AAC），换取起播快、不断流
    return ask(16).then(function (u) {
      if (!u) rep({ k: 'bili-nourl', bvid: bvid });
      return u;
    });
  }

  function dgAnyRelay(info, source) {
    // 酷狗源优先用酷狗自家 CDN 通道（VIP 歌命中率高），其次 QQ，最后酷我
    var order = (source === 'kg')
      ? [dgKugouRelay(info, source), dgQQRelay(info, source), dgRelay(info)]
      : [dgQQRelay(info, source), dgKugouRelay(info, source), dgRelay(info)];
    return Promise.all(order.map(function (p) { return Promise.resolve(p).catch(function () { return ''; }); }))
      .then(function (a) { return a[0] || a[1] || a[2] || ''; });
  }

  window.__invoke = function (callId, source, quality, infoJson) {
    var done = function (url) {
      var b = bridge();
      try { b.onResult(callId, url == null ? '' : String(url)); } catch (e) {}
    };
    if (typeof handler !== 'function') { rep({ k: 'no-handler', callId: callId }); done(''); return; }
    var info;
    try { info = JSON.parse(infoJson || '{}'); } catch (e) { info = {}; }

    // B 站走独立链路，不进插件引擎（插件里没有 bili 源）
    if (source === 'bili') {
      dgBiliResolve(info).then(function (u) { done(u || ''); }, function () { done(''); });
      return;
    }

    function finish(v) {
      var u = '';
      if (typeof v === 'string') u = v;
      else if (v && (v.url || v.data)) u = v.url || v.data;
      if (typeof u === 'string' && u.indexOf('http') === 0) { done(u); return; }
      // 插件所有通道都没拿到 → QQ VIP / 酷我跨源接力并行竞速
      dgAnyRelay(info, source).then(function (ru) {
        if (ru) rep({ k: 'relay-ok', src: source, url: String(ru).slice(0, 70) });
        else rep({ k: 'relay-miss', src: source, name: String(info.name || '') });
        done(ru || '');
      }, function () { done(''); });
    }

    try {
      var r = handler({ source: source, action: 'musicUrl', info: { type: quality, musicInfo: info } });
      Promise.resolve(r).then(finish, function () { finish(''); });
    } catch (e) { finish(''); }
  };

  window.__engineReady = false;
  window.__markReady = function () {
    window.__engineReady = true;
    var b = bridge();
    if (b) { try { b.onLoaded(); } catch (e) {} }
  };
})();
