# Market.lua v2: medians, daily sales, trend/day, hourly sales profile, evening price, capture rate c and batch factor k
import json,gzip,glob,os,time,datetime,statistics as S,re,math
from collections import defaultdict,Counter
RAW='/mnt/user-data/uploads/_forever_/ForeverPlanData/api/raw/'
SV='/home/claude/fp/sv_latest.json'
d=json.load(open(SV))['ForeverPlanDB']; IT=d['items']; CH=d['chars']['Evan-CAMWOW EU5 Realm 5 PvE']
N=lambda i:(IT.get(str(i)) or {}).get('n') or str(i)
def loadp(p):
    a={}
    for x in json.load(gzip.open(p))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],(x['buyout']/x['quantity']) if x.get('buyout') else None,x['time_left'])
    cp=p.replace('items_','commodities_')
    if not os.path.exists(cp):
        m=glob.glob(cp[:-len('SS.json.gz')]+'*.json.gz'); cp=m[0] if m else cp
    for x in json.load(gzip.open(cp))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],x['unit_price'],x['time_left'])
    return a
files=sorted(f for f in glob.glob(RAW+'*/items_*.json.gz') if glob.glob(f.replace('items_','commodities_')[:-len('SS.json.gz')]+'*.json.gz'))[-48:]
T=[datetime.datetime.strptime(f.split('items_')[1][:15],'%Y%m%d-%H%M%S').replace(tzinfo=datetime.timezone.utc).timestamp() for f in files]
sn=[loadp(f) for f in files]
def ladder(a):
    L=defaultdict(list)
    for i,q,u,t in a.values():
        if u: L[i].append((u,q))
    for k in L: L[k].sort()
    return L
lads=[ladder(a) for a in sn]
def pN(l,n=10):
    c=0
    for u,q in l:
        c+=q
        if c>=n: return u
    return l[-1][0] if l else None
# sales with ID tracking + duration model (2h / 8h / 24h by first band)
first={}
for j,a in enumerate(sn):
    for k in a:
        if k not in first: first[k]=j
DUR={'SHORT':0.5,'MEDIUM':2,'LONG':8,'VERY_LONG':24}
SAL=[]
for j in range(1,len(sn)):
    A,B=sn[j-1],sn[j]; s=defaultdict(int)
    newpool=Counter((B[k][0],B[k][1]) for k in B if k not in A)
    for k,(i,q,u,t) in A.items():
        if k in B:
            dq=q-B[k][1]
            if dq>0 and u: s[i]+=dq
            continue
        if u is None: continue
        if newpool[(i,q)]>0: newpool[(i,q)]-=1; continue
        f=first[k]
        if f==0:
            if t in ('LONG','VERY_LONG'): s[i]+=q
            continue
        lo=T[f-1]+DUR[sn[f][k][3]]*3600
        if T[j] < lo-60: s[i]+=q
    SAL.append(s)
hours_total=(T[-1]-T[0])/3600
# work products & their ingredients get an hourly profile
R={}
work=[int(x) for x in re.search(r'work = \{([^}]*)\}',open('/mnt/user-data/outputs/ForeverPlan/Plan.lua').read()).group(1).split(',') if x.strip()]
ing=set()
for p in CH['recipes'].values():
    for r in p.get('list',{}).values():
        if r.get('learned') and r.get('out') in work: ing.update(r['reag'][0::2])
lines=[]
now=time.time()
for i in set(k for x in lads for k in x):
    v=[pN(x.get(i,[])) for x in lads]; v=[p for p in v if p]
    if len(v)<3: continue
    m=int(S.median(v)); sold=sum(s.get(i,0) for s in SAL)
    day=int(sold*24/hours_total)
    # trend per day, day over day: last 6h vs the same UTC hours 24h earlier (cancels the daily price cycle);
    # falls back to a log-linear fit when there is no day-old data yet
    pts=[(T[j],pN(lads[j].get(i,[]))) for j in range(len(lads))]; pts=[(t,p) for t,p in pts if p]
    rec=[p for t,p in pts if t>=T[-1]-6*3600]
    old=[p for t,p in pts if T[-1]-30*3600<=t<=T[-1]-18*3600]
    if len(rec)>=2 and len(old)>=2:
        trd=S.median(rec)/S.median(old)-1
    else:
        xs=[(t-T[0])/86400 for t,p in pts]; ys=[math.log(p) for t,p in pts]
        mx,my=S.mean(xs),S.mean(ys); vx=sum((x-mx)**2 for x in xs)
        trd=(math.exp(sum((x-mx)*(y-my) for x,y in zip(xs,ys))/vx)-1) if vx>0 else 0
    trd=round(max(-0.5,min(0.5,trd)),3)
    extra=''
    if i in work or i in ing:
        prof=defaultdict(list)
        for j,s in enumerate(SAL):
            h=datetime.datetime.fromtimestamp(T[j],datetime.timezone.utc).hour
            span=max(1,round((T[j+1]-T[j])/3600))
            for k2 in range(span): prof[(h+k2)%24].append(s.get(i,0)/span)
        hp=[round(S.mean(prof[h])) if prof[h] else round(day/24) for h in range(24)]
        evp=[pN(lads[j].get(i,[])) for j in range(len(lads)) if datetime.datetime.fromtimestamp(T[j],datetime.timezone.utc).hour in (19,20,21,22,23)]
        evp=[x for x in evp if x]
        extra=",h={"+",".join(map(str,hp))+"}"+(f",ev={int(S.median(evp))}" if evp else "")
    lines.append(f"[{i}]={{m={m},v={day},tr={trd}{extra}}},")
# capture rate per product from your own results: sold (mail) vs market sales while you had stock listed
post_re=re.compile(r'^(\S+ \S+) post (\d+) x(\d+)')
posts=defaultdict(list)
for l in d['log']:
    mm=post_re.match(l)
    if mm:
        t=datetime.datetime.strptime(mm.group(1),'%Y-%m-%d %H:%M:%S')   # addon log is local time (Berlin, UTC+1)
        posts[int(mm.group(2))].append((t.timestamp()-3600,int(mm.group(3))))
cap={}
for i in work:
    nm=N(i); ps=[p for p in posts.get(i,[]) if p[0]>=T[0]]
    if not ps: continue
    start=min(p[0] for p in ps)
    soldmine=sum(int(re.search(r'\((\d+)\)',m['subj']).group(1)) if re.search(r'\((\d+)\)',m['subj']) else 1
                 for m in d['sales'] if m.get('subj','').startswith('Auction successful: '+nm) and m.get('money',0)>0 and m['t']>=start)
    mkt=sum(SAL[j].get(i,0) for j in range(len(SAL)) if T[j+1]>start)
    c=(soldmine+25)/(mkt+500)
    nb=len(ps)
    c=min(c,0.10) if nb<3 else c
    cap[i]=(round(c,4),soldmine,mkt,nb)
src="-- Market.lua v2: written by Claude from the hourly Blizzard API data and your own sales.\n"
src+="-- m median price, v est. daily sales, tr price change per day, h sales per UTC hour, ev evening (19-23 UTC) price,\n"
src+="-- c your capture rate (your sales / market sales while listed), k batch factor from sell-through.\n"
src+=f"ForeverPlan_Market = {{ t = {int(now)}, hours = {round(hours_total)}, src = \"{os.path.basename(files[0])[6:19]}..{os.path.basename(files[-1])[6:19]} UTC\",\n"
src+="  capture = {"+",".join(f"[{i}]={{c={c},sold={s},mkt={mk},n={nb}}}" for i,(c,s,mk,nb) in cap.items())+"},\n"
src+="  items = {\n"+"\n".join(lines)+"\n} }\n"
open('/mnt/user-data/outputs/ForeverPlan/Market.lua','w').write(src)
print(len(lines),'items',len(src)//1024,'KB'); print({N(i):v for i,v in cap.items()})
print(re.search(r'\[6662\]=\{[^}]*\}[^}]*\}',src).group(0)[:300])
