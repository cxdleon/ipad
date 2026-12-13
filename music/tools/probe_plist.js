const fs=require('fs'),path=require('path');
const WEB=path.join(__dirname,'..','web');
let h=fs.readFileSync(path.join(WEB,'dg_plist.html'),'utf8');
const probe=`
<script>
var L=[];
function step(ms){return new Promise(function(r){setTimeout(r,ms);});}
function qa(s){return document.querySelectorAll(s);}
setTimeout(function(){(async function(){
  L.push('mode='+(/[?&]mode=(\\w+)/.exec(location.search)||[])[1]);
  L.push('cards='+qa('#body .card').length);
  L.push('src='+qa('#sbar .chip, .bar .chip').length);
  L.push('title='+(document.getElementById('title')||{}).textContent);
  L.push('first='+(document.querySelector('#body .card .tt')||{}).textContent);
  var c=document.querySelectorAll('#body .card');
  if(c[0]){ c[0].click(); await step(4000);
    L.push('detail='+qa('#body .row').length);
    L.push('dtitle='+(document.getElementById('dname')||{}).textContent);
  }
  document.title='Q '+encodeURIComponent(JSON.stringify(L));
})().catch(function(e){document.title='Q ERR '+encodeURIComponent(e.message);});},2500);
</script>`;
const dev=`
<script>
window.__devPlay=function(){};
window.__devBridge=function(o){
  if(o.op==='http'){
    var opt={};try{opt=JSON.parse(o.opts||'{}');}catch(e){}
    var hdr=opt.headers||{};
    fetch('/http?u='+encodeURIComponent(o.url)+'&ref='+encodeURIComponent(hdr.Referer||hdr.referer||''))
      .then(function(r){return r.json();})
      .then(function(j){if(window.__resp)window.__resp(o.id,j.ok,j.status,'{}',j.body);})
      .catch(function(){if(window.__resp)window.__resp(o.id,false,0,'{}','');});
    return;
  }
  if(o.op==='result'){if(window.__onUrl)window.__onUrl(o.id,o.url);return;}
  if(o.op==='log'){return;}
};
</script>`;
h=h.replace('<head>', function(){ return '<head>' + dev + '<script src="shim.js"></script>'; });
h=h.replace('</body>',()=>probe+'</body>');
fs.writeFileSync(path.join(WEB,'_probe_plist.html'),h);
console.log('ok');
