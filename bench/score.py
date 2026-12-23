# Fair scoring: numbers, abbreviations and joined/split words (Zugticket = Zug Ticket, a.m. = am) don't count as errors.
import json,sys,re,statistics as st
from num2words import num2words
AB={'en':{'feb':'february','jan':'january','aug':'august','sept':'september','oct':'october','nov':'november','dec':'december','dr':'doctor','mr':'mister','st':'saint','vs':'versus','%':' percent ','&':' and ','$':' dollar ',"how's":'how is',"what's":'what is',"it's":'it is',"that's":'that is',"i'm":'i am',"don't":'do not','ok':'okay','colour':'color','centre':'center'},'de':{'%':' prozent ','&':' und ','z b':'zum beispiel','ca':'circa','email':'e mail','bzw':'beziehungsweise'}}
def norm(s,l):
    s=s.lower().replace('ß','ss').replace('’',"'"); s=re.sub(r"<[^>]+>|\[[^\]]+\]",' ',s)
    s=re.sub(r'(?<=\d)[.,](?=\d{3}\b)','',s); s=re.sub(r'\b([a-z])\.\s?(?=[a-z]\b)',r'\1',s)
    s=re.sub(r'(\d+)(st|nd|rd|th)\b',lambda m:num2words(int(m[1]),lang=l,to='ordinal'),s) if l=='en' else s
    def n(m):
        v=m[0].replace(',','.'); 
        if len(v)==4 and '.' not in v and 1100<=int(v)<2000: return ' '+num2words(int(v),lang=l,to='year')+' '
        return ' '+num2words(float(v) if '.' in v else int(v),lang=l)+' '
    for k,v in AB[l].items(): s=s.replace(k,v) if not k[0].isalpha() else re.sub(r'\b'+re.escape(k)+r'\b',v,s)
    s=re.sub(r'\d+(?:[.,]\d+)?',n,s); s=re.sub(r"[^\w\s']",' ',s).replace("'",''); return s.split()
def ops(r,h):
    I=10**9; n,m=len(r),len(h); d=[[I]*(m+1) for _ in range(n+1)]; d[0][0]=0
    for i in range(n+1):
        for j in range(m+1):
            b=d[i][j]
            if i: b=min(b,d[i-1][j]+1)
            if j: b=min(b,d[i][j-1]+1)
            if i and j: b=min(b,d[i-1][j-1]+(r[i-1]!=h[j-1]))
            for a in range(1,7):
                for c in range(1,7):
                    if a+c>2 and i>=a and j>=c and ''.join(r[i-a:i])==''.join(h[j-c:j]): b=min(b,d[i-a][j-c])
            d[i][j]=b
    return d[n][m]
for f in sys.argv[1:]:
    rows=[json.loads(x) for x in open(f) if x[0]=='{']
    for k in sorted({x['set'] for x in rows}):
        l='de' if 'de' in k else 'en'; R=[x for x in rows if x['set']==k]; e=[(ops(norm(x['ref'],l),norm(x['hyp'],l)),len(norm(x['ref'],l)),x) for x in R]
        print(f"{f:32} {k:12} {len(R)} clips  word errors {100*sum(a for a,_,_ in e)/sum(b for _,b,_ in e):.1f}%  perfect {sum(a==0 for a,_,_ in e)}/{len(R)}  {st.median(x['ms'] for x in R):.0f} ms")
        if 'fl_' in k: [print('     ',a,'|',x['ref'][:150],'\n        |',x['hyp'][:150]) for a,_,x in sorted(e,key=lambda z:-z[0])[:3]]
