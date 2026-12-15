/*
 * 验证「用同步 AndroidBridge.http 在纯 JS 引擎里取链」是否可行 ——
 * 这决定了原生 JSContext 解析下一首 URL 的方案能不能成。
 * 运行：node tools/test_resolver.js [source] [songmid] [title] [singer]
 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const crypto = require('crypto');
const { spawnSync } = require('child_process');

const WEB = path.join(__dirname, '..', 'web');
const engine = fs.readFileSync(path.join(WEB, 'engine.js'), 'utf8');
const plugin = fs.readFileSync(path.join(WEB, 'plugin.js'), 'utf8');

const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

function syncGet(url, opts) {
  const o = opts || {};
  const args = ['-sL', '-D', '-', '--max-time', String(Math.min(8, (o.timeout || 8000) / 1000)), '-A', UA];
  const hdrs = o.headers || {};
  for (const k of Object.keys(hdrs)) args.push('-H', k + ': ' + hdrs[k]);
  if (o.method && String(o.method).toUpperCase() !== 'GET') args.push('-X', String(o.method).toUpperCase());
  if (o.body !== undefined && o.body !== null) {
    args.push('--data-binary', typeof o.body === 'string' ? o.body : JSON.stringify(o.body));
  }
  args.push(url);
  const r = spawnSync('curl', args, { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  const raw = r.stdout || '';
  // curl -D - 把每个响应的头都打在前面；取最后一个响应头块
  const blocks = raw.split(/\r?\n\r?\n/);
  let status = 0, headers = {}, bodyStart = 0;
  for (let i = 0; i < blocks.length; i++) {
    const m = /^HTTP\/[\d.]+\s+(\d+)/.exec(blocks[i]);
    if (m && /^HTTP\//.test(blocks[i])) {
      status = Number(m[1]);
      headers = {};
      const lines = blocks[i].split(/\r?\n/).slice(1);
      for (const ln of lines) {
        const p = ln.indexOf(':');
        if (p > 0) headers[ln.slice(0, p).trim().toLowerCase()] = ln.slice(p + 1).trim();
      }
      bodyStart = i + 1;
    }
  }
  const body = blocks.slice(bodyStart).join('\n\n');
  return { ok: !!status, status, headers: JSON.stringify(headers), body };
}

let nHttp = 0;
const sandbox = { console, Promise, Date, Math, JSON, setTimeout: function () { return 0; }, clearTimeout: function () {} };
sandbox.globalThis = sandbox;
sandbox.window = sandbox;
sandbox.crypto = { getRandomValues: function (a) { for (let i = 0; i < a.length; i++) a[i] = Math.floor(Math.random() * 256); return a; } };
sandbox.addEventListener = function () {};
sandbox.AndroidBridge = {
  http: function (id, url, optsJson) {
    nHttp++;
    let opts = {};
    try { opts = JSON.parse(optsJson || '{}'); } catch (e) {}
    const r = syncGet(url, opts);
    if (process.env.DBG) console.error('HTTP', r.status, String(r.body || '').length, (o.method||'GET'), url.slice(0, 110), o.body ? String(o.body).slice(0,160) : '');
    if (window.__resp) window.__resp(id, r.ok, r.status, r.headers, r.body);
  },
  md5: function (s) { return crypto.createHash('md5').update(String(s)).digest('hex'); },
  onInited: function () {},
  onAlert: function (d) { if (process.env.DBG) console.error('ALERT', String(d).slice(0, 200)); },
  onLoaded: function () {},
  onResult: function (id, url) { sandbox.__got = { id: id, url: url }; }
};
const ctx = vm.createContext(sandbox);
const eng2 = engine.replace("Promise.resolve(r).then(finish, function () { finish(''); });", "Promise.resolve(r).then(finish, function (e) { console.error('HANDLER ERR', e && e.message); finish(''); });");
vm.runInContext(eng2, ctx, { filename: 'engine.js' });
vm.runInContext(plugin, ctx, { filename: 'plugin.js' });

const source = process.argv[2] || 'wy';
const mid = process.argv[3] || '186016';
const title = process.argv[4] || '晴天';
const singer = process.argv[5] || '周杰伦';
const quality = process.argv[6] || '320k';
const info = {
  source: source, songmid: mid, id: mid, rid: mid, hash: mid,
  name: title, title: title, singer: singer, artist: singer, interval: 269,
  contentId: mid, copyrightId: mid, songId: mid,
  album: '', albumName: '', cover: '',
  types: [{ type: quality, size: '0' }, { type: '128k', size: '0' }, { type: '320k', size: '0' }, { type: 'flac', size: '0' }],
  _types: { '128k': { size: '0' }, '320k': { size: '0' }, flac: { size: '0' } }
};

const t0 = Date.now();
vm.runInContext("window.__invoke('t1', " + JSON.stringify(source) + ", " + JSON.stringify(quality) + ", " +
  JSON.stringify(JSON.stringify(info)) + ");", ctx);
// 若 Promise 链没有在 evaluateScript 内跑完，这里用 setImmediate 兜底观察
setImmediate(function () {
  console.log('source=', source, 'mid=', mid, 'title=', title, 'quality=', quality);
  console.log('http requests =', nHttp, 'elapsed =', (Date.now() - t0) + 'ms');
  console.log('result =', sandbox.__got ? sandbox.__got.url : '(none)');
  process.exit(0);
});
