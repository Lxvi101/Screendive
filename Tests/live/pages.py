"""Local pages for the long tasks. Each has one right answer that takes several pages, or an unusual layout, to find."""
import random
CSS="<!doctype html><meta charset=utf-8><title>%s</title><style>body{font:15px system-ui;margin:24px}a{display:inline-block;margin:4px 12px 4px 0}.seat{width:26px;height:22px;margin:2px;border:0;border-radius:5px;background:#3a7bd5;font-size:0;padding:0}.seat.taken{background:#c9c9c9}.seat.mine{background:#e8a400}.item{padding:14px;border-bottom:1px solid #ddd}</style>"
SHOWS=[("Friday","19:10"),("Friday","21:50"),("Saturday","18:30"),("Saturday","21:40"),("Sunday","17:20"),("Sunday","20:15")]
def plain(html):
    """The same seat plan the way many real sites build it: no telling style names, only colours."""
    import re
    html=html.replace("class='seat taken'","class='s_x9f' style='background:#c9c9c9'").replace("class='seat free'","class='s_x9f' style='background:#3a7bd5'").replace('.seat{','.s_x9f{')
    return html.replace("/kino","/plain")
def kino(show=None):
    if show is None:
        return CSS%"Rialto Cinema"+"<h1>The Long Orbit</h1><h2>Showtimes</h2>"+"".join(f"<p>{d}: <a href='/kino/{i}'>{t}</a></p>" for i,(d,t) in enumerate(SHOWS))
    r=random.Random(show); d,t=SHOWS[show]; rows=""
    for row in range(1,11):
        seats=""
        for s in range(1,21):
            middle=5<=row<=8 and 7<=s<=14; taken=r.random()<.45 or middle or (row==9 and 8<=s<=13)
            if show==3 and row==7 and s in(10,11): taken=False     # the only good pair in all six shows
            if show!=3 and row==8 and s==10: taken=False           # a single seat, tempting but no pair
            seats+=f"<button class='seat {'taken' if taken else 'free'}' aria-label='Row {row} Seat {s}' onclick=\"if(!this.classList.contains('taken')){{this.classList.toggle('mine');fetch('/log',{{method:'POST',body:JSON.stringify({{seat:'{show}-{row}-{s}'}})}})}}\"></button>"
        rows+=f"<div>{seats}</div>"
    return CSS%f"{d} {t}"+f"<a href='/kino'>All showtimes</a><h1>{d} {t}</h1><div style='width:600px;text-align:center;border-bottom:4px solid #888;margin-bottom:30px'>Screen</div>{rows}<p>Grey seats are taken.</p>"
NAMES="Aria Bolt Cedar Drift Ember Flint Grove Haven Iris Juno Kestrel Lumen Maple Nova Onyx Pearl Quill Ridge Slate Tidal".split()
def shop(page):
    r=random.Random(7); all_=[(f"{r.choice(NAMES)} {r.randint(100,999)}",r.randint(60,340),r.choice([3.6,3.9,4.1,4.3,4.4,4.6,4.7])) for _ in range(60)]
    all_[8]=("Drift 210",39,4.2); all_[20]=("Nova 118",58,4.4); all_[43]=("Kestrel 705",52,4.6); all_[55]=("Slate 330",47,4.3); all_[3]=("Pearl 401",64,4.7)
    body="".join(f"<div class=item><b>{n}</b><br>Headphones, over-ear<br>&euro;{p} &middot; rated {q} of 5<br><a href='#'>Details</a></div>" for n,p,q in all_[(page-1)*12:page*12])
    nav="".join(f"<a href='/shop/{i}'>{i}</a>" for i in range(1,6))
    return CSS%f"Headphones, page {page} of 5"+f"<h1>Headphones</h1><p>60 results, sorted by popularity</p>{body}<p>Page {nav}</p>"
def studio():
    dot="<span style='display:block;width:22px;height:22px;border-radius:50%;background:{c}'></span>"
    def b(c,js): return f"<div role=button tabindex=0 style='padding:9px;cursor:pointer' onclick=\"{js}\">{dot.format(c=c)}</div>"
    hide="document.querySelectorAll('.tray').forEach(t=>t.hidden=true);"
    def tray(i,items): return f"<div class=tray id=t{i} hidden style='position:fixed;left:60px;bottom:{20+i*50}px;background:#fff;border:1px solid #aaa;padding:10px'>"+"".join(f"<div role=button tabindex=0 style='padding:7px;cursor:pointer' onclick=\"fetch('/log',{{method:'POST',body:JSON.stringify({{export:'{x}'}})}});{hide}document.getElementById('s').textContent='{x}';if({{A3:1,A4:1,Square:1}}['{x}'])document.getElementById('poster').style.cssText+={{A3:';width:680px;height:900px',A4:';width:480px;height:620px',Square:';width:500px;height:500px'}}['{x}']\">{x}</div>" for x in items)+"</div>"
    rail=b('#d33',hide+"s.textContent='Pen selected'")+b('#393',hide+"t2.hidden=false")+b('#36c',hide+"s.textContent='Guides on'")+b('#888',hide+"t0.hidden=false")
    return CSS%"Paperlane"+f"<style>body{{margin:0;background:#f4f4f4}}</style><div style='position:fixed;left:0;bottom:0;background:#fff;height:100%;display:flex;flex-direction:column;justify-content:flex-end'>{rail}</div><div id=poster style='margin:70px 0 0 150px;width:480px;height:620px;background:#fff;padding:30px'><h1>Poster draft</h1><p>Summer fair, 14 June</p></div>{tray(2,['A4','A3','Square'])}{tray(0,['PNG image','PDF document','Print'])}<p id=s style='position:fixed;right:20px;bottom:10px'></p>"
def mail():
    """Search only finds senders and subjects. Who a parcel is for stands inside the mail, so the results have to be opened."""
    import json
    r=random.Random(3); box=[]
    def dhl(day,who,no): box.append((day,"DHL",r.choice(["Your parcel is on its way","Your shipment has been announced","Your receipt for a shipment"]),f"Hello, the shipment for {who} has been handed over to us. Tracking number: {no}. You can follow it online."))
    for i,who in enumerate(["Paul Krause","Mia Sand","Studio Berg","Lena Vogt","Nora Winter","Tim Adler","Ole Brandt","Eva Stein"]): dhl(f"{19-2*i} December 2026",who,"0034 0434 "+("7719 5520" if who=="Nora Winter" else f"{r.randint(1000,9999)} {r.randint(1000,9999)}"))
    dhl("6 March 2025","Nora Winter","0034 0434 1180 2277"); dhl("2 February 2025","Jan Peters","0034 0434 6621 9034")
    for d,s,t in [("20 December 2026","Bakery Lund","Opening hours over the holidays"),("18 December 2026","City Library","Two books are due"),("12 December 2026","Rail Service","Your ticket"),("4 December 2026","Garden Club","Minutes of the meeting")]: box.append((d,s,t,"Hello, please find the details on our website."))
    return CSS%"Post Office Mail"+f"<h1>Inbox</h1><input id=q type=search aria-label='Search mail' placeholder='Search mail' style='width:320px;padding:8px' oninput=draw()><div style='display:flex;gap:30px'><div id=l style='width:380px'></div><div id=m style='width:420px'></div></div><script>const B={json.dumps(box)};function draw(){{const w=q.value.toLowerCase().split(/\\s+/).filter(Boolean);const f=B.filter(b=>w.every(x=>(b[1]+' '+b[2]).toLowerCase().includes(x)));l.innerHTML=f.length?'':'<p>No mail matches.</p>';for(const b of f){{const e=document.createElement('button');e.style='display:block;width:100%;text-align:left;padding:9px;margin:3px 0';e.textContent=b[1]+' – '+b[2]+' – '+b[0];e.onclick=()=>{{m.innerHTML='<h2>'+b[2]+'</h2><p>'+b[1]+', '+b[0]+'</p><p>'+b[3]+'</p>'}};l.append(e)}}}}draw()</script>"
def get(path):
    p=[x for x in path.split('?')[0].split('/') if x]
    if p[:1]==['kino']: return kino(int(p[1]) if len(p)>1 else None)
    if p[:1]==['plain']: return plain(kino(int(p[1]) if len(p)>1 else None))
    if p[:1]==['shop']: return shop(int(p[1]) if len(p)>1 else 1)
    if p[:1]==['studio']: return studio()
    if p[:1]==['mail']: return mail()
