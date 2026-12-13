/* 生成 web/_probe.html 并跑一条端到端链路：搜索 -> 取链 -> 播放
 * 结果写进 document.title（URL 编码的 JSON），用 headless Chrome --dump-dom 读。
 */
const fs = require('fs');
const path = require('path');

const WEB = path.join(__dirname, '..', 'web');
let h = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');

const dev = `
<script>
window.__devLast = '';
window.__devPlay = function (u, t) {
  if (u === 'pause' || u === 'resume' || u === 'seek' || u === 'stop') return;
  window.__devLast = String(u);
};
window.__devBridge = function (o) {
  if (o.op === 'http') {
    var opt = {}; try { opt = JSON.parse(o.opts || '{}'); } catch (e) {}
    var hdr = opt.headers || {};
    fetch('/http?u=' + encodeURIComponent(o.url) + '&ref=' + encodeURIComponent(hdr.Referer || hdr.referer || ''))
      .then(function (r) { return r.json(); })
      .then(function (j) { if (window.__resp) window.__resp(o.id, j.ok, j.status, '{}', j.body); })
      .catch(function () { if (window.__resp) window.__resp(o.id, false, 0, '{}', ''); });
    return;
  }
  if (o.op === 'result') { if (window.__onUrl) window.__onUrl(o.id, o.url); return; }
  if (o.op === 'play') { window.__devPlay(o.url); return; }
  if (o.op === 'log') { (window.__logs = window.__logs || []).push(String(o.msg).slice(0, 160)); return; }
  if (o.op === 'store') { try { localStorage.setItem('dg_state', o.json); } catch (e) {} return; }
};
</script>
`;

const probe = `
<script>
var L = [];
function step(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }
function q(s) { return document.querySelector(s); }
function qa(s) { return document.querySelectorAll(s); }
setTimeout(function () {
  (async function () {
    L.push('engineReady=' + !!window.__engineReady);
    L.push('handler=' + (window.__engineHandlerType ? window.__engineHandlerType() : '?'));
    L.push('nav=' + qa('.tabbar .tab').length + ':' +
      Array.prototype.map.call(qa('.tabbar .tab'), function (b) { return b.textContent.trim(); }).join('/'));

    var _orig = window.__onUrl;
    window.__onUrl = function (id, url) {
      if (url) { window.__devLast = String(url); L.push('resolve=' + String(url).slice(0, 60)); }
      return _orig(id, url);
    };
    var inp = document.getElementById('q');
    inp.value = '晴天';
    document.getElementById('btnSearch').click();
    await step(6000);
    var rows = qa('#searchResults .song-row');
    L.push('results=' + rows.length);
    L.push('first=' + (rows[0] ? rows[0].textContent.replace(/\\s+/g, ' ').trim().slice(0, 40) : '-'));

    if (rows[0]) {
      rows[0].click();
      await step(9000);
      L.push('url=' + (window.__devLast ? window.__devLast.slice(0, 70) : 'EMPTY'));
    }
    var st = document.getElementById('engineState');
    L.push('state=' + (st ? st.textContent.slice(0, 60) : '-'));
    L.push('logs=' + (window.__logs || []).slice(-6).join(' | '));
    document.title = 'P ' + encodeURIComponent(JSON.stringify(L));
  })().catch(function (e) { document.title = 'P ERR ' + encodeURIComponent(e.message); });
}, 1500);
</script>
`;

h = h.replace('<script src="shim.js"></script>', () => '<script src="shim.js"></script>' + dev);
h = h.replace('</body>', () => probe + '</body>');
fs.writeFileSync(path.join(WEB, '_probe.html'), h);
console.log('ok');
