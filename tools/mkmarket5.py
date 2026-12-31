# Market.lua v5: streaming version of v4 (one snapshot pair in memory at a time)
# usage: mkmarket5.py [--raw DIR] [--sv sv.json] [--plan Plan.lua] [--out Market.lua]
import argparse,json,gzip,glob,os,time,datetime,statistics as S,re,math,gc
from collections import defaultdict,Counter
ap=argparse.ArgumentParser()
ap.add_argument('--raw',default='/mnt/user-data/uploads/_forever_/ForeverPlanData/api/raw/')
ap.add_argument('--sv',default='/home/claude/fp/sv_now.json')
ap.add_argument('--plan',default='/home/claude/fp/Plan.lua')
ap.add_argument('--out',default='/mnt/user-data/outputs/fpm/Market.lua')
ARGS=ap.parse_args()
RAW=os.path.join(ARGS.raw,'')
d=json.load(open(ARGS.sv))['ForeverPlanDB']; IT=d['items']; CH=d['chars'].get('Evan-')
N=lambda i:(IT.get(str(i)) or {}).get('n') or str(i)
COMM=set()
TLC={'SHORT':0,'MEDIUM':1,'LONG':2,'VERY_LONG':3}; DURC=[0.5,2,8,24]
def loadp(p):
    a={}
    for x in json.load(gzip.open(p))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],(x['buyout']/x['quantity']) if x.get('buyout') else None,TLC.get(x['time_left'],3))
    cp=p.replace('items_','commodities_')
    if not os.path.exists(cp):
        m=glob.glob(cp[:-len('SS.json.gz')]+'*.json.gz'); cp=m[0] if m else cp
    for x in json.load(gzip.open(cp))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],x['unit_price'],TLC.get(x['time_left'],3))
        COMM.add(x['item']['id'])
    return a
files=sorted(f for f in glob.glob(RAW+'*/items_*.json.gz') if glob.glob(f.replace('items_','commodities_')[:-len('SS.json.gz')]+'*.json.gz'))[-72:]
T=[datetime.datetime.strptime(f.split('items_')[1][:15],'%Y%m%d-%H%M%S').replace(tzinfo=datetime.timezone.utc).timestamp() for f in files]
def pN(l,n=10):
    c=0
    for u,q in l:
        c+=q
        if c>=n: return u
    return l[-1][0] if l else None
P10=defaultdict(dict); P1=defaultdict(dict)   # item -> {j: price}
first={}   # auction id -> j*4+tlcode at first sight
SAL=[]; LOS=[]
prev=None
for j,f in enumerate(files):
    B=loadp(f)
    L=defaultdict(list)
    for k,(i,q,u,t) in B.items():
        if u: L[i].append((u,q))
        if k not in first: first[k]=j*4+t
    for i,l in L.items():
        l.sort(); P10[i][j]=pN(l); P1[i][j]=l[0][0]
    del L
    if prev is not None:
        A=prev; s=defaultdict(int); s2=defaultdict(int)
        newpool=Counter((B[k][0],B[k][1]) for k in B if k not in A)
        floor={}
        for k,(i,q,u,t) in A.items():
            if u and k in B and B[k][1]==q and i in COMM:
                if i not in floor or u<floor[i]: floor[i]=u
        for k,(i,q,u,t) in A.items():
            if k in B:
                dq=q-B[k][1]
                if dq>0 and u: s[i]+=dq; s2[i]+=dq
                continue
            if u is None: continue
            if newpool[(i,q)]>0: newpool[(i,q)]-=1; continue
            if i in COMM and i in floor and u>floor[i]+0.5: continue
            fj,ft=divmod(first[k],4)
            if fj==0:
                if ft in (2,3): s[i]+=q
                continue
            lo=T[fj-1]+DURC[ft]*3600
            if T[j] < lo-60: s[i]+=q
        SAL.append(dict(s)); LOS.append(dict(s2))
    prev=B; gc.collect()
    print('loaded',j,os.path.basename(f),flush=True) if j%12==0 else None
hours_total=(T[-1]-T[0])/3600
work=[int(x) for x in re.search(r'work = \{([^}]*)\}',open(ARGS.plan).read()).group(1).split(',') if x.strip()]
ing=set()
for p in CH['recipes'].values():
    for r in p.get('list',{}).values():
        if r.get('learned') and r.get('out') in work: ing.update(r['reag'][0::2])
lines=[]; now=time.time(); nJ=len(files)
for i in P10:
    v=[P10[i][j] for j in sorted(P10[i]) if P10[i][j]]
    if len(v)<3: continue
    m=int(S.median(v)); m1=int(S.median([P1[i][j] for j in P1[i]]))
    sold=sum(s.get(i,0) for s in SAL); day=int(sold*24/hours_total)
    pts=[(T[j],P10[i][j]) for j in sorted(P10[i])]
    rec=[p for t,p in pts if t>=T[-1]-6*3600]
    old=[p for t,p in pts if T[-1]-30*3600<=t<=T[-1]-18*3600]
    if len(rec)>=2 and len(old)>=2: trd=S.median(rec)/S.median(old)-1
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
        evp=[P10[i][j] for j in P10[i] if datetime.datetime.fromtimestamp(T[j],datetime.timezone.utc).hour in (19,20,21,22,23)]
        extra=",h={"+",".join(map(str,hp))+"}"+(f",ev={int(S.median(evp))}" if evp else "")
        if i in ing:
            vv=sorted(v); q25=vv[len(vv)//4]
            byh=defaultdict(list)
            for j in P10[i]: byh[datetime.datetime.fromtimestamp(T[j],datetime.timezone.utc).hour].append(P10[i][j])
            ph=[int(S.median(byh[h])) if byh[h] else 0 for h in range(24)]
            extra+=f",lo={int(vv[0])},q25={int(q25)},ph={{"+",".join(map(str,ph))+"}"
    vl=int(sum(x.get(i,0) for x in LOS)*24/hours_total)
    lines.append(f"[{i}]={{m={m},m1={m1},v={day},vl={vl},tr={trd}{extra}}},")
src="-- Market.lua v5: written by Claude from the hourly Blizzard API data (last 72 snapshots).\n"
src+="-- m median price (10th unit), m1 median of the cheapest listing, v est. daily sales, vl certain daily sales (partial fills),\n"
src+="-- tr price change per day, h sales per UTC hour, ev evening (19-23 UTC) price.\n"
src+=f"ForeverPlan_Market = {{ t = {int(now)}, hours = {round(hours_total)}, src = \"{os.path.basename(files[0])[6:19]}..{os.path.basename(files[-1])[6:19]} UTC\",\n"
src+="  capture = {},\n"
src+="  items = {\n"+"\n".join(lines)+"\n} }\n"
open(ARGS.out,'w').write(src)
print(len(lines),'items',len(src)//1024,'KB',nJ,'snapshots',round(hours_total),'h')
