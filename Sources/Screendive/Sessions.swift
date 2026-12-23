import AppKit
import Core
import WebKit

/// Recorded sessions, played back with what was heard and done at each moment.
@MainActor final class SessionsWindow: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow?
    private(set) var web: WKWebView!

    func make() -> WKWebView {
        let c = WKWebViewConfiguration()
        c.userContentController.add(self, name: "app")
        c.mediaTypesRequiringUserActionForPlayback = []
        web = WKWebView(frame: .init(x: 0, y: 0, width: 1240, height: 760), configuration: c)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        // The page has to lie next to the recordings to be allowed to play them.
        let page = Recorder.folder.appendingPathComponent(".viewer.html")
        try? FileManager.default.createDirectory(at: Recorder.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(viewerPage.utf8).write(to: page)
        web.loadFileURL(page, allowingReadAccessTo: Recorder.folder)
        return web
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 1240, height: 760), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Sessions"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.minSize = .init(width: 900, height: 560)
            w.contentView = make()
            w.center()
            window = w
        } else { list() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func call(_ f: String, _ value: Any) {
        guard let d = try? JSONSerialization.data(withJSONObject: value) else { return }
        web.evaluateJavaScript("\(f)(\(String(decoding: d, as: UTF8.self)))")
    }
    private func list() {
        Task.detached {
            let all = Session.all().prefix(200).map { Session($0).summary }
            guard let d = try? JSONSerialization.data(withJSONObject: Array(all)) else { return }
            await MainActor.run { self.web.evaluateJavaScript("list(\(String(decoding: d, as: UTF8.self)))") }
        }
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { list() }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let o = m.body as? [String: Any], let id = o["id"] as? String, !id.contains("/"), !id.hasPrefix(".") else { return }
        let folder = Recorder.folder.appendingPathComponent(id)
        switch o["do"] as? String {
        case "open": call("show", Session(folder).view())
        case "mark":
            let s = Session(folder)
            s.mark(o["kind"] as? String ?? "", at: o["t"] as? Double ?? 0)
            call("marks", s.view()["moments"] ?? [])
        case "folder": NSWorkspace.shared.activateFileViewerSelecting([folder])
        default: break
        }
    }
}

private let viewerPage = #"""
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Sessions</title>
<style>
:root{--paper:#fff;--ink:#111;--soft:rgba(0,0,0,.55);--well:rgba(0,0,0,.045);--line:rgba(0,0,0,.09);--flag:#d9480f}
@media(prefers-color-scheme:dark){:root{--paper:#161616;--ink:#f2f2f2;--soft:rgba(255,255,255,.55);--well:rgba(255,255,255,.07);--line:rgba(255,255,255,.12);--flag:#ff8a4c}}
*{box-sizing:border-box;margin:0}html,body{height:100%}
body{font:14px/1.4 -apple-system,system-ui;background:var(--paper);color:var(--ink);display:grid;grid-template-columns:232px minmax(0,1fr) 320px;-webkit-user-select:none;cursor:default}
nav{overflow:auto;padding:44px 10px 20px;border-right:1px solid var(--line)}
nav h2{font-size:12px;font-weight:600;color:var(--soft);padding:14px 10px 4px}
nav button,.said,.did{display:block;width:100%;text-align:left;border:0;background:none;color:inherit;font:inherit;border-radius:10px;padding:8px 10px}
nav button b{font-weight:600;font-variant-numeric:tabular-nums}nav button span{display:block;color:var(--soft);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
nav button[aria-current=true]{background:var(--ink);color:var(--paper)}nav button[aria-current=true] span{color:inherit;opacity:.7}
nav i{display:inline-block;width:7px;height:7px;border-radius:9px;background:var(--flag);margin-left:6px;vertical-align:1px}
main{display:flex;flex-direction:column;min-width:0;padding:44px 24px 20px;gap:14px}
#screen{flex:1;min-height:0;display:grid;place-items:center;background:var(--well);border-radius:18px;overflow:hidden;position:relative}
video{width:100%;height:100%;object-fit:contain;display:block}
#novideo{color:var(--soft);font-size:40px}
#strip{position:relative;height:96px;overflow:hidden;border-radius:14px;background:var(--well);cursor:pointer}
canvas{position:absolute;inset:0;width:100%;height:100%}
#head{position:absolute;top:0;bottom:0;width:2px;background:var(--ink);pointer-events:none}
#keys{display:flex;gap:8px;align-items:center}
#keys button{height:36px;padding:0 15px;border:0;border-radius:18px;background:var(--well);color:inherit;font:500 14px -apple-system}
#keys button:active{transform:scale(.97)}#keys button[aria-pressed=true]{background:var(--flag);color:#fff}
#play{width:44px;padding:0!important;background:var(--ink)!important;color:var(--paper)!important}
#time{color:var(--soft);font-variant-numeric:tabular-nums;margin:0 auto 0 6px}
aside{overflow:auto;padding:44px 14px 24px 6px}
.said{font-weight:600;margin-top:12px}.did{color:var(--soft);padding:4px 10px}.bad{color:var(--flag)}
.said small{font-weight:400;color:var(--soft);display:block}.now{background:var(--well)}
button:focus-visible{outline:2px solid var(--ink);outline-offset:1px}
</style>
<nav id="nav" aria-label="Sessions"></nav>
<main><div id="screen"></div><div id="strip" role="slider" aria-label="Position"><canvas></canvas><div id="head"></div></div>
<div id="keys"><button id="play" aria-label="Play">▶</button><span id="time"></span><button data-k="too soon">Too soon</button><button data-k="misheard">Misheard</button><button data-k="wrong">Wrong</button><button id="folder" aria-label="Show in Finder">Finder</button></div></main>
<aside id="log" aria-label="What happened"></aside>
<script>
const $=q=>document.querySelector(q),tell=o=>window.webkit?.messageHandlers.app.postMessage({id:S?.id,...o});let S,media,rows=[],all=[];
const el=(t,c,x)=>{const e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e},clock=t=>Math.floor(t/60)+':'+String(Math.floor(t%60)).padStart(2,'0');
function list(a){all=a;const n=$('#nav');n.replaceChildren();let day;for(const s of a){const[d,h]=s.id.split(' ');if(d!==day){day=d;n.append(el('h2','',new Date(d+'T12:00').toLocaleDateString(undefined,{weekday:'long',day:'numeric',month:'long'})))}
 const b=el('button');b.append(el('b','',h.slice(0,5).replace('.',':')));if(s.bad)b.append(el('i'));b.append(el('span','',s.title||'Nothing said'));b.dataset.id=s.id;b.onclick=()=>window.webkit?.messageHandlers.app.postMessage({do:'open',id:s.id});n.append(b)}
 if(a.length&&!(S&&a.some(s=>s.id===S.id)))n.querySelector('button').click()}
const plain=t=>(t||'').replace(/\[\d+\] [^"]*"([^"]*)".*$/,'$1').replace(/\[\d+\] /g,'').replace(/\*\*|`/g,'').split('\n')[0];
function show(s){S=s;document.querySelectorAll('nav button').forEach(b=>b.setAttribute('aria-current',b.dataset.id===s.id));const dir=encodeURIComponent(s.id)+'/';
 media=document.createElement(s.film!=null?'video':'audio');media.src=dir+(s.film!=null?'screen.mp4':'voice.wav');media.playsInline=true;media.preload='auto';$('#screen').replaceChildren(media,...(s.film!=null?[]:[el('div','','🎙')]));
 media.onplay=media.onpause=()=>{$('#play').textContent=media.paused?'▶':'❚❚'};media.onclick=toggle;
 const L=$('#log');L.replaceChildren();rows=[];let from=0;const add=(t,c,x,sub)=>{const b=el('button',c,x);if(sub)b.append(el('small','',sub));b.onclick=()=>seek(t);L.append(b);rows.push({t,b})};
 for(const e of s.events){const k=e.event;if(k==='speaking')from=Math.max(0,e.t-.35);
  else if(k==='turn'){if(/[\p{L}\d]{2}/u.test(e.text)){add(from,'said',e.text,'waited '+e.waited+' s');s.said=(s.said||[]).concat([[from,e.t-e.waited,e.t]])}}
  else if(k==='resumed')add(e.t,'did bad','You went on');else if(k==='step'&&e.result!=='Waited.')add(e.t,'did'+(e.ok?'':' bad'),plain(e.result));else if(k==='plan')add(e.t,'did',e.now);
  else if(k==='meanwhile'&&e.meant!=='ignore')add(e.t,'did',{stop:'Stopped',change:'Changed course',add:'Added'}[e.meant]);
  else if(k==='answer'&&!/^\((more|ignored)\)/.test(e.text))add(e.t,'did'+(e.problem?' bad':''),'“'+plain(e.text)+'”');else if(k==='say')add(e.t,'did','“'+plain(e.text)+'”')}
 seek(0);draw()}
const off=()=>S.film??0,at=()=>S&&media?media.currentTime+off():0,seek=t=>{if(media){media.currentTime=Math.max(0,t-off());tick()}},toggle=()=>media&&(media.paused?media.play():media.pause());
function marks(m){S.moments=m;draw();tick();const b=[...document.querySelectorAll('nav button')].find(b=>b.dataset.id===S.id);if(b&&m.some(x=>x.marked)&&!b.querySelector('i'))b.querySelector('b').after(el('i'))}
function draw(){if(!S)return;const c=$('canvas'),r=c.getBoundingClientRect(),d=devicePixelRatio,W=r.width,H=r.height;c.width=W*d;c.height=H*d;const g=c.getContext('2d'),css=v=>getComputedStyle(document.documentElement).getPropertyValue(v),x=t=>t/Math.max(1,S.length)*W;g.scale(d,d);
 for(const[a,b,e]of S.said||[]){g.fillStyle=css('--line');g.beginPath();g.roundRect(x(a),14,Math.max(3,x(e)-x(a)),50,6);g.fill()}
 g.fillStyle=css('--ink');const n=S.wave.length;for(let p=0;p<W;p+=3){const a=Math.floor(p/W*S.length*20),b=Math.max(a+1,Math.floor((p+3)/W*S.length*20));let m=0;for(let i=a;i<b&&i<n;i++)m=Math.max(m,S.wave[i]);const h=Math.max(1,m/100*42);g.fillRect(p,39-h/2,2,h)}
 for(const e of S.events)if(e.event==='step'&&e.result!=='Waited.'){g.fillStyle=e.ok?css('--soft'):css('--flag');g.beginPath();g.arc(x(e.t),78,3,0,7);g.fill()}
 for(const m of S.moments){g.fillStyle=css('--flag');g.beginPath();g.arc(Math.min(W-5,Math.max(5,x(m.t))),8,m.marked?5:3,0,7);g.fill()}}
function tick(){if(!S)return;const t=at();$('#head').style.left=Math.min(100,t/Math.max(1,S.length)*100)+'%';$('#time').textContent=clock(t)+' / '+clock(S.length);
 let k;for(const r of rows)if(r.t<=t+.05)k=r;if(k&&!k.b.classList.contains('now')){rows.forEach(r=>r.b.classList.toggle('now',r===k));k.b.scrollIntoView({block:'nearest',behavior:'smooth'})}
 document.querySelectorAll('[data-k]').forEach(b=>b.setAttribute('aria-pressed',S.moments.some(m=>m.marked&&m.kind===b.dataset.k&&Math.abs(m.t-t)<.5)))}
(function loop(){if(media&&!media.paused)tick();requestAnimationFrame(loop)})();
const strip=$('#strip'),go=e=>{const r=strip.getBoundingClientRect();if(S)seek(Math.max(0,Math.min(1,(e.clientX-r.left)/r.width))*S.length)};strip.onpointerdown=e=>{strip.setPointerCapture(e.pointerId);go(e);strip.onpointermove=go};strip.onpointerup=()=>strip.onpointermove=null;
$('#play').onclick=toggle;$('#folder').onclick=()=>tell({do:'folder'});document.querySelectorAll('[data-k]').forEach(b=>b.onclick=()=>S&&tell({do:'mark',kind:b.dataset.k,t:at()}));
addEventListener('keydown',e=>{if(e.key===' '){e.preventDefault();toggle()}if(e.key==='ArrowLeft')seek(at()-2);if(e.key==='ArrowRight')seek(at()+2)});addEventListener('resize',draw);matchMedia('(prefers-color-scheme:dark)').onchange=draw;
</script>
"""#
