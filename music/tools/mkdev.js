/* 生成 web/_dev.html：index.html + 一个浏览器端的 AndroidBridge（走 /http 代理），
 * 这样在桌面 Chrome 里能真实跑通「搜索 -> 取链 -> 播放」链路。
 */
const fs = require('fs');
const path = require('path');

const WEB = path.join(__dirname, '..', 'web');
const which = process.argv[2] || 'index.html';
let h = fs.readFileSync(path.join(WEB, which), 'utf8');

const dev = `
<script>
(function(){
  window.__devBridge = function (o) {
    if (o.op === 'http') {
      var opt = {}; try { opt = JSON.parse(o.opts || '{}'); } catch (e) {}
      var hdr = opt.headers || {};
      fetch('/http?u=' + encodeURIComponent(o.url) + '&ref=' + encodeURIComponent(hdr.Referer || hdr.referer || ''))
        .then(function (r) { return r.json(); })
        .then(function (j) {
          if (window.__resp) window.__resp(o.id, j.ok, j.status, '{}', j.body);
        })
        .catch(function () { if (window.__resp) window.__resp(o.id, false, 0, '{}', ''); });
      return;
    }
    if (o.op === 'result') { if (window.__onUrl) window.__onUrl(o.id, o.url); return; }
    if (o.op === 'loaded') { window.__engineLoadedByDev = true; return; }
    if (o.op === 'log') { console.log('[dev]', o.msg); return; }
    if (o.op === 'store') { try { localStorage.setItem('dg_state', o.json); } catch (e) {} return; }
    if (o.op === 'play') { window.__devPlay && window.__devPlay(o.url); return; }
    if (o.op === 'pause') { window.__devPlay && window.__devPlay('pause'); return; }
    if (o.op === 'resume') { window.__devPlay && window.__devPlay('resume'); return; }
    if (o.op === 'seek') { window.__devPlay && window.__devPlay('seek', o.t); return; }
    if (o.op === 'stop') { window.__devPlay && window.__devPlay('stop'); return; }
    if (o.op === 'settimer') { return; }
  };
})();
</script>
`;

/* index.html 自带 shim.js；dg_plist.html 没有（iOS 上是 WKUserScript 注入的），
   所以统一注入到 <head> 最前面，保证在页面自己的脚本之前执行。 */
if (h.indexOf('<script src="shim.js"></script>') >= 0) {
  h = h.replace('<script src="shim.js"></script>', function () {
    return dev + '<script src="shim.js"></script>';
  });
} else {
  h = h.replace('<head>', function () { return '<head>' + dev + '<script src="shim.js"></script>'; });
}
fs.writeFileSync(path.join(WEB, '_dev_' + which), h);
console.log('wrote _dev_' + which);
