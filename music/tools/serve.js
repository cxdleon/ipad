/* 本地预览服务器：静态文件 + /proxy（同步用）+ /http（异步用）
 * 用法: node tools/serve.js [port]
 */
const http = require('http');
const fs = require('fs');
const path = require('path');
const { URL } = require('url');

const ROOT = path.join(__dirname, '..', 'web');
const PORT = Number(process.argv[2] || 8101);

const MIME = {
  '.html': 'text/html; charset=utf-8', '.js': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8', '.json': 'application/json; charset=utf-8',
  '.png': 'image/png', '.jpg': 'image/jpeg', '.svg': 'image/svg+xml'
};

const UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 13_5 like Mac OS X) AppleWebKit/605.1.15 ' +
           '(KHTML, like Gecko) Version/13.1 Mobile/15E148 Safari/604.1';

async function fetchText(u, ref) {
  const h = { 'User-Agent': UA, 'Accept': '*/*' };
  if (ref) h['Referer'] = ref;
  const r = await fetch(u, { headers: h, redirect: 'follow' });
  const buf = Buffer.from(await r.arrayBuffer());
  // charset 判断（QQ 歌单是 GBK）
  const ct = r.headers.get('content-type') || '';
  if (/gbk|gb2312|gb18030/i.test(ct)) {
    return { status: r.status, body: buf.toString('latin1'), ctype: ct };
  }
  return { status: r.status, body: buf.toString('utf8'), ctype: ct };
}

http.createServer(async (req, res) => {
  const u = new URL(req.url, 'http://127.0.0.1');
  const p = u.pathname;

  if (p === '/proxy' || p === '/http') {
    const target = u.searchParams.get('u') || '';
    const ref = u.searchParams.get('ref') || '';
    try {
      const r = await fetchText(target, ref);
      if (p === '/proxy') {
        res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end(r.body);
      } else {
        res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: true, status: r.status, headers: {}, body: r.body }));
      }
    } catch (e) {
      if (p === '/proxy') { res.writeHead(502); res.end(''); }
      else { res.writeHead(200, { 'Content-Type': 'application/json' }); res.end(JSON.stringify({ ok: false, status: 0, body: '' })); }
    }
    return;
  }

  let file = p === '/' ? '/index.html' : p;
  const full = path.join(ROOT, decodeURIComponent(file));
  if (!full.startsWith(ROOT) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
    res.writeHead(404); res.end('not found'); return;
  }
  res.writeHead(200, { 'Content-Type': MIME[path.extname(full)] || 'application/octet-stream' });
  fs.createReadStream(full).pipe(res);
}).listen(PORT, '127.0.0.1', () => console.log('serving', ROOT, 'on', PORT));
