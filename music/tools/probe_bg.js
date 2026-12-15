/* 验证后台播放相关的 JS 侧改动：
 * 1) index.html: 原生 sync/track 事件能更新 UI；DG.setQueue 会把队列发给原生
 * 2) dg_plist.html: shim 的 sync/track 事件能更新 DGNative.state() 与队列
 * 运行：node tools/probe_bg.js && 用 headless Chrome 打开两个页面读 title
 */
const fs = require('fs');
const path = require('path');
const WEB = path.join(__dirname, '..', 'web');

const dev = `
<script>
window.__ops = [];
window.__errs = [];
window.addEventListener('error', function (e) { window.__errs.push(String(e.message || e)); });
window.__devBridge = function (o) {
  window.__ops.push(o);
  if (o.op === 'http') { if (window.__resp) window.__resp(o.id, false, 0, '{}', ''); return; }
  if (o.op === 'result') { if (window.__onUrl) window.__onUrl(o.id, o.url); return; }
  if (o.op === 'log') { return; }
  if (o.op === 'store') { try { localStorage.setItem('dg_state', o.json); } catch (e) {} return; }
};
</script>`;

/* ---------- index.html ---------- */
let h = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
h = h.replace('<script src="shim.js"></script>', function () {
  return dev + '<script src="shim.js"></script>';
});
const probeIdx = `
<script>
setTimeout(function () {
  var L = [];
  try {
    window.__player({ ev: 'sync', list: '[]', idx: 0, mode: 'LOOP', has: true,
      title: '同步歌', artist: '同步歌手', cover: '', durMs: 200000, pos: 12,
      playing: true, timer: 120, endstop: false });
    L.push('miniTitle=' + (document.getElementById('miniTitle') || {}).textContent);
    L.push('fullTitle=' + (document.getElementById('fullTitle') || {}).textContent);
    L.push('miniHidden=' + document.getElementById('mini').classList.contains('hidden'));
    L.push('timerText=' + (document.getElementById('btnTimer') || {}).textContent);
    window.DG.setQueue([{ source: 'wy', mid: '1', name: 'A', singer: 'B', dur: 200 }], 0, 'list');
    var q = window.__ops.filter(function (o) { return o.op === 'queue'; });
    L.push('queueOps=' + q.length);
    if (q.length) {
      var last = q[q.length - 1];
      var arr = JSON.parse(last.list);
      L.push('queueList=' + arr.length + ':' + (arr[0] && arr[0].name) + '|idx=' + last.idx + '|mode=' + last.mode);
    }
    window.__player({ ev: 'track', idx: 0, title: '下一首', artist: '歌手2', cover: '', durMs: 210000 });
    L.push('afterTrack=' + (document.getElementById('miniTitle') || {}).textContent);
    window.__player({ ev: 'resolving', idx: 0, title: '解析中', artist: '歌手3' });
    L.push('afterResolving=' + (document.getElementById('miniTitle') || {}).textContent);
    window.__player({ ev: 'timerfired' });
    L.push('timerAfterFire=' + (document.getElementById('btnTimer') || {}).textContent);
    L.push('errs=' + window.__errs.length + ':' + window.__errs.join(';').slice(0, 120));
  } catch (e) { L.push('THROW=' + e.message); }
  document.title = 'B ' + encodeURIComponent(JSON.stringify(L));
}, 1800);
</script>`;
fs.writeFileSync(path.join(WEB, '_bg_index.html'), h.replace('</body>', () => probeIdx + '</body>'));

/* ---------- dg_plist.html ---------- */
let p = fs.readFileSync(path.join(WEB, 'dg_plist.html'), 'utf8');
p = p.replace('<head>', function () {
  return '<head>' + dev + '<script>' +
    'try{localStorage.setItem("dg_queue", JSON.stringify({list:[' +
    '{id:"1",source:"wy",title:"T1",artist:"A1",duration:180000},' +
    '{id:"2",source:"wy",title:"T2",artist:"A2",duration:190000}],idx:0,mode:"LOOP"}));' +
    'localStorage.removeItem("dg_lyric");}catch(e){}' +
    '</script><script src="shim.js"></script>';
});
const probePlist = `
<script>
setTimeout(function () {
  var L = [];
  try {
    window.__player({ ev: 'track', idx: 1, title: 'T2', artist: 'A2', cover: '', durMs: 190000 });
    var s = JSON.parse(window.DGNative.state());
    L.push('trackTitle=' + s.title + '|artist=' + s.artist + '|playing=' + s.playing + '|dur=' + s.dur);
    var q = JSON.parse(localStorage.getItem('dg_queue') || '{}');
    L.push('queueIdx=' + q.idx);
    window.__player({ ev: 'sync',
      list: JSON.stringify([{ id: '9', source: 'wy', title: 'S9', artist: 'A9', duration: 99999 }]),
      idx: 0, mode: 'SINGLE', has: true, title: 'S9', artist: 'A9', cover: '',
      durMs: 99999, pos: 5, playing: false, timer: 60, endstop: false });
    var s2 = JSON.parse(window.DGNative.state());
    L.push('syncTitle=' + s2.title + '|playing=' + s2.playing + '|mode=' + s2.mode + '|timer=' + s2.timer);
    q = JSON.parse(localStorage.getItem('dg_queue') || '{}');
    L.push('syncQueue=' + q.list.length + ':' + q.list[0].title + '|idx=' + q.idx + '|mode=' + q.mode);
    window.DG.setQueue(q.list, 0, 'SHUFFLE');
    var ops = window.__ops.filter(function (o) { return o.op === 'queue'; });
    L.push('queueOps=' + ops.length + (ops.length ? '|mode=' + ops[ops.length - 1].mode : ''));
    L.push('errs=' + window.__errs.length + ':' + window.__errs.join(';').slice(0, 120));
  } catch (e) { L.push('THROW=' + e.message); }
  document.title = 'B ' + encodeURIComponent(JSON.stringify(L));
}, 1800);
</script>`;
fs.writeFileSync(path.join(WEB, '_bg_plist.html'), p.replace('</body>', () => probePlist + '</body>'));
console.log('ok');
