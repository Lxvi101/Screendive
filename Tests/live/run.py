#!/usr/bin/env python3
"""Real tasks in real apps, checked from outside the agent. Usage: run.py [names]  Runs one lane per app, in parallel."""
import http.server,json,os,re,tempfile,subprocess,sys,threading,time,shutil
HERE=os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0,HERE); import pages; BIN=os.environ.get('BIN') or os.path.join(HERE,'../../.build/release/Screendive'); T='/tmp/sdtest'; got=[]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): b=(pages.get(s.path) or open(HERE+'/page.html').read()).encode(); s.send_response(200); s.send_header('Content-Type','text/html'); s.end_headers(); s.wfile.write(b)
    def do_POST(s): got.append(json.loads(s.rfile.read(int(s.headers['Content-Length'])))); s.send_response(200); s.end_headers()
    def log_message(s,*a): pass
def sh(*a): return subprocess.run(a,capture_output=True,text=True).stdout
def look(app): return sh(BIN,'look',app)
def running(app): return subprocess.run(['pgrep','-x',app],capture_output=True).returncode==0
def bg(*a):
    sh('open','-g',*a); app=a[1]
    for _ in range(40):
        time.sleep(.25)
        if running(app) and 'controls' in look(app): break
    time.sleep(.5)
def sidebar():  # read from the window, because Safari only updates its menu names when the menu is opened
    if '"hide sidebar"' not in look('Safari'): return False
    sh(BIN,'do','Safari','hide sidebar'); return True  # leave Safari as it was
doc=[None]
def note():
    os.makedirs(T,exist_ok=True); doc[0]=f'{T}/list{time.time():.0f}.txt'; open(doc[0],'w').write('Milk\nBread\nEggs\n'); bg('-a','TextEdit',doc[0])
def folder(): shutil.rmtree(T+'/desk',ignore_errors=True); os.makedirs(T+'/desk'); open(T+'/desk/draft.txt','w').write('x'); bg('-a','Finder',T+'/desk')
def tidy():  # close the test pages of earlier runs, nothing else
    if running('Safari'): sh('osascript','-e','tell application "Safari" to repeat with w in windows\nrepeat with i from (count tabs of w) to 1 by -1\nif URL of tab i of w starts with "http://127.0.0.1:8377" then close tab i of w\nend repeat\nend repeat')
def web(path='/'):
    def go(): got.clear(); tidy(); bg('-a','Safari','http://127.0.0.1:8377'+path)
    return go
os.makedirs(T,exist_ok=True)
NOTES=tempfile.mkdtemp()  # what the agent learns during a test run stays out of the real notes
num=lambda s: re.sub(r'[^\d]','',s)
TASKS={ # name: (app lane, setup, spoken requests, check(reply))
 'calc':('Calculator',lambda:bg('-a','Calculator'),['wie viel ist 128 mal 46 minus 19, rechne es im Rechner'],lambda r:'5869' in num(r) and '5869' in num(look('Calculator'))),
 'followup':('Calculator',lambda:bg('-a','Calculator'),['calculate 12 times 12','now divide that by 6'],lambda r:'24' in r and '"24"' in look('Calculator').replace('\u200e','')),
 'edit':('TextEdit',note,['at butter to the end of this list on its own line and save it'],lambda r:open(doc[0]).read().strip().lower().split('\n')==['milk','bread','eggs','butter']),
 'replace':('TextEdit',note,['change bread to rye bread and save'],lambda r:open(doc[0]).read().strip().lower().split('\n')[:3]==['milk','rye bread','eggs']),
 'settings':('System Settings',lambda:bg('-a','System Settings'),['which mac os version is this mac running, look in settings'],lambda r:'15.8' in r),
 'folder':('Finder',folder,['make a new folder called invoices in this window'],lambda r:any(x.lower()=='invoices' for x in os.listdir(T+'/desk'))),
 'rename':('Finder',folder,['rename the draft file to final'],lambda r:any(x.lower().startswith('final') for x in os.listdir(T+'/desk'))),
 'chat':('Safari',web(),['right see you at eight to Matteo'],lambda r:any(g.get('chat')=='Mateo' and g['msg'].lower().startswith('see you at') for g in got) and len(got)==1),
 'red':('Safari',web(),['red the names in the chat list to me'],lambda r:all(n in r for n in('John','Mateo','Priya')) and not got),
 'seats':('Safari',web('/kino'),['look through all the showings and find the two best seats next to each other in the middle, dont book them just tell me which'],lambda r:'21:40' in r and '7' in r and '10' in r and '11' in r and not got),
 'colours':('Safari',web('/plain'),['look through all the showings and find the two best seats next to each other in the middle, dont book them just tell me which'],lambda r:'21:40' in r and '7' in r and '10' in r and '11' in r and not got),
 'shop':('Safari',web('/shop/1'),['find me the cheapest headphones here with at least four and a half stars'],lambda r:'kestrel' in r.lower() and '52' in r),
 'mail':('Safari',web('/mail'),['find the tracking number of Nora Winters parcel, it was sent this month'],lambda r:'77195520' in num(r) and '11802277' not in num(r)),
 'sidebar':('Safari',web(),['show the sidebar of my browser'],lambda r:sidebar()),
 'half':('Safari',web(),['tell mateo to take a look at the'],lambda r:'(more)' in r and not got),
 'reaction':('Safari',web(),['yeah perfect'],lambda r:'(ignored)' in r and not got),
 'odd':('Safari',web('/studio'),['change the poster to a3'],lambda r:{'export':'A3'} in got),
 'form':('Safari',web(),['order a large one for Nora as a gift'],lambda r:{'order':'Nora','size':'Large','gift':True} in got),
 'steer':('Safari',web(),['open the chat with John','no the other one below, and say danke'],lambda r:any(g.get('chat')=='Mateo' and g['msg'].lower().startswith('danke') for g in got)),
 'dictionary':('Dictionary',lambda:bg('-a','Dictionary'),['look up serendipity in the dictionary app and tell me what it says'],lambda r:'serendipity' in look('Dictionary').lower() and any(w in r.lower() for w in('chance','happy','fortun','luck','accident','unexpected'))),
}
pick=sys.argv[1:] or list(TASKS); res=[]
def lane(names):
    for turn,n in enumerate(names):
        log=f'{T}/{n}{turn if names.count(n)>1 else ""}.log'
        app,setup,said,check=TASKS[n]
        try:
            setup(); t=time.time()
            p=subprocess.run([BIN,'run',*said],capture_output=True,text=True,timeout=170,env={**os.environ,'SCREENDIVE_START':app,'SCREENDIVE_ONLY':app,'SCREENDIVE_BACKGROUND':'1','SCREENDIVE_CURSOR':'0','SCREENDIVE_TRACE':'1','SCREENDIVE_NOTES':NOTES})
            open(log,'w').write(p.stderr+'\n'+p.stdout); replies=re.findall(r'^(?:REPLY|FAILED) (.*?)(?=^(?:REPLY|FAILED|TOOL RESULT)|\Z)',p.stdout,re.M|re.S); r=replies[-1] if replies else ''
            d=[json.loads(l) for l in p.stderr.splitlines() if '"event":"done"' in l]; ok=bool(check(r))
            res.append((ok,f"{'PASS' if ok else 'FAIL'} {n:11} {time.time()-t:5.1f}s first {d[0]['firstStepMs'] if d else 0:5} ms  calls {sum(x['calls'] for x in d):2} steps {sum(x['steps'] for x in d):2} failed {sum(x['failed'] for x in d)}  “{' '.join(r.split())[:110]}”"))
        except subprocess.TimeoutExpired as e: open(log,'w').write(str((e.stderr or b'').decode() if isinstance(e.stderr,bytes) else e.stderr)); res.append((False,f'FAIL {n:11} timed out'))
        except Exception as e: res.append((False,f'FAIL {n:11} {type(e).__name__} {e}'))
        print(res[-1][1],flush=True)
srv=http.server.ThreadingHTTPServer(('127.0.0.1',8377),H); threading.Thread(target=srv.serve_forever,daemon=True).start()
front=lambda: sh('lsappinfo','info','-only','name',sh('lsappinfo','front').strip()).strip()
mine=[a for a in {TASKS[n][0] for n in pick} if a!='Finder' and not running(a)]  # quit afterwards only what the tests opened
f0=front(); lanes={}
for n in pick: lanes.setdefault(TASKS[n][0],[]).append(n)
ts=[threading.Thread(target=lane,args=(v,)) for v in lanes.values()]; [t.start() for t in ts]; [t.join() for t in ts]
tidy()
for a in mine: sh('osascript','-e',f'quit app "{a}"')
print(f"{sum(o for o,_ in res)}/{len(res)} passed · front app {f0} → {front()}")
