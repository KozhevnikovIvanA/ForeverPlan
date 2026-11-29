# ForeverPlan monitor: reads all staged hourly API snapshots + latest SavedVariables json, prints actionable opportunities.
import json,gzip,glob,os,sys,statistics as S
from collections import defaultdict,Counter
RAW='/mnt/user-data/uploads/_forever_/ForeverPlanData/api/raw/'
SV=sys.argv[1] if len(sys.argv)>1 else '/home/claude/fp/sv_latest.json'
d=json.load(open(SV))['ForeverPlanDB']; IT=d['items']; CH=d['chars']['Evan-CAMWOW EU5 Realm 5 PvE']
N=lambda i:(IT.get(str(i)) or {}).get('n') or str(i)
VEND={3372:36,3371:4,2692:36}
def load(p):
    a={}
    for x in json.load(gzip.open(p))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],(x['buyout']/x['quantity']) if x.get('buyout') else None,x['time_left'])
    c=p.replace('items_','commodities_')
    if not os.path.exists(c):
        m=glob.glob(c[:-len('SS.json.gz')]+'*.json.gz'); c=m[0] if m else c
    for x in json.load(gzip.open(c))['auctions']:
        a[x['id']]=(x['item']['id'],x['quantity'],x['unit_price'],x['time_left'])
    return a
files=sorted(glob.glob(RAW+'*/items_*.json.gz'))
files=[f for f in files if glob.glob(f.replace('items_','commodities_')[:-len('SS.json.gz')]+'*.json.gz')][-30:]
snaps=[load(f) for f in files]; stamps=[f.split('items_')[1][:13] for f in files]
def ladder(a):
    L=defaultdict(list)
    for i,q,u,t in a.values():
        if u: L[i].append((u,q))
    for k in L: L[k].sort()
    return L
lads=[ladder(a) for a in snaps]
def pN(l,n=10):
    c=0
    for u,q in l:
        c+=q
        if c>=n: return u
    return l[-1][0] if l else None
def sales(A,B):
    newpool=Counter((B[k][0],B[k][1]) for k in B if k not in A); sold=defaultdict(int)
    for k,(i,q,u,t) in A.items():
        if k in B:
            dq=q-B[k][1]
            if dq>0 and u: sold[i]+=dq
            continue
        if u is None or t in ('SHORT','MEDIUM'): continue
        if newpool[(i,q)]>0: newpool[(i,q)]-=1; continue
        sold[i]+=q
    return sold
SAL=[sales(snaps[j-1],snaps[j]) for j in range(1,len(snaps))]
L=lads[-1]
def med(i): 
    v=[pN(x.get(i,[])) for x in lads]; v=[x for x in v if x]; return S.median(v) if v else None
def vol24(i): return sum(s.get(i,0) for s in SAL[-24:])
def cost(i,n):
    v=VEND.get(i); got=c=0
    for u,q in L.get(i,[]):
        if v and u>=v: break
        t=min(q,n-got); got+=t; c+=t*u
        if got>=n: return c/n
    if v: return (c+(n-got)*v)/n
    return None
print(f"snapshots {len(files)}: {stamps[0]} .. {stamps[-1]} UTC; listings {len(snaps[-1])}")
# 1. craft opportunities at live prices
rows=[]
for prof in ('Alchemy','First Aid','Cooking'):
    for sid,r in CH['recipes'].get(prof,{}).get('list',{}).items():
        if not r.get('learned'): continue
        o=r['out']; rg=r['reag']; per=(r.get('outMin',1)+r.get('outMax',1))/2; c=0; ok=True; dip=[]
        for j in range(0,len(rg),2):
            x=cost(rg[j],rg[j+1]*40)
            if x is None: ok=False;break
            c+=x*rg[j+1]; m=med(rg[j])
            if m and pN(L.get(rg[j],[]))<0.8*m and rg[j] not in VEND: dip.append(f"{N(rg[j])} {pN(L[rg[j]])/100:.2f} vs med {m/100:.2f}")
        sp=pN(L.get(o,[])); ms=med(o)
        if not ok or not sp: continue
        unit=c/per; net=sp*0.95-unit; netm=(min(sp,ms or sp))*0.95-unit
        rows.append((net,r['name'],unit,sp,ms,netm,vol24(o),sum(q for _,q in L.get(o,[])),dip))
rows.sort(key=lambda x:-x[0])
print("\nCRAFTS (cost/sell now, net now, net if price reverts to median, sold last ~24 snapshots, listed):")
for net,n,u,sp,ms,netm,v,t,dip in rows[:10]:
    flag=' <-- spike, sell price above median' if ms and sp>1.25*ms else ''
    print(f"  {n[:26]:26s} cost {u/100:5.2f} sell {sp/100:6.2f} (med {ms/100 if ms else 0:5.2f}) net {net/100:+5.2f} / {netm/100:+5.2f}  sold {v:5d} listed {t:5d}{flag}{'  DIP: '+'; '.join(dip) if dip else ''}")
# 2. our listings vs market (owned list is from last /reload)
print("\nOUR LISTINGS (as of last /reload) vs latest snapshot:")
own=defaultdict(lambda:[0,0])
for o in d.get('owned',{}).get('Evan-CAMWOW EU5 Realm 5 PvE',{}).get('list',[]):
    if o.get('st',0)==0: own[(o['id'],o['b'])][0]+=o['q']
for (i,p),(q,_) in sorted(own.items()):
    l=L.get(i,[]); below=sum(qq for u,qq in l if u<p); ch=l[0][0] if l else 0
    print(f"  {N(i)[:30]:30s} x{q:3d} @{p/100:6.2f}  cheapest now {ch/100:6.2f}  units below you {below}")
# 3. spikes/crashes on watched items vs median
watch=set()
for _,n,*_ in rows[:10]: pass
for prof in ('Alchemy',):
    for r in CH['recipes'][prof]['list'].values():
        if r.get('learned'): watch.add(r['out']); watch.update(r['reag'][0::2])
print("\nMOVES on our inputs/outputs (cheapest-10 now vs median of all snapshots):")
for i in sorted(watch,key=N):
    m=med(i); p=pN(L.get(i,[]))
    if m and p and m>=10 and (p>1.3*m or p<0.75*m): print(f"  {N(i)[:28]:28s} {p/100:6.2f} vs median {m/100:6.2f} ({(p/m-1)*100:+.0f}%)")
# 4. recipes he could buy now (on AH, skill allows) that would rank among the crafts
print("\nBUYABLE RECIPES (on AH, your skill allows, profitable at median):")
ri=d.get('recipeItems',{}); sk=CH.get('skills',{})
learnedOut={r.get('out') for p in CH['recipes'].values() for r in p.get('list',{}).values() if r.get('learned')}
R=d.get('recipeDB',{}); byname={}
for r in R.values():
    if 'o' in r: byname.setdefault(r['n'],r)
cand=[]
for rid,v in ri.items():
    prof=v.get('prof'); req=v.get('req') or 0
    if prof not in sk or req>sk[prof][0]: continue
    nm=v['n'].split(': ',1)[-1]; r=byname.get(nm)
    if not r or r['o'] in learnedOut: continue
    rp=pN(L.get(int(rid),[]),1)
    if not rp: continue
    o=r['o']; rg=r['r']; per=(r.get('mn',1)+r.get('mx',1))/2; c=0; ok=True
    for j in range(0,len(rg),2):
        x=cost(rg[j],rg[j+1]*40)
        if x is None: ok=False;break
        c+=x*rg[j+1]
    sp=pN(L.get(o,[])); m=med(o)
    if not ok or not sp or not m: continue
    net=min(sp,m)*0.95-c/per; v24=vol24(o)
    if net>20 and v24>=100: cand.append((net*v24,nm,prof,req,rp,c/per,min(sp,m),net,v24))
for pot,nm,prof,req,rp,u,s,net,v in sorted(cand,reverse=True)[:8]:
    print(f"  {nm[:26]:26s} {prof} {req}: recipe {rp/100:.2f}s, cost {u/100:.2f} sell {s/100:.2f} net {net/100:+.2f}, sold {v}, pays back after {max(1,int(rp/net)+1)}")
# 5. vendor -> AH flips (vendors you've opened; price must hold vs median, ROI >= 20%)
print("\nVENDOR FLIPS (vendor price -> AH, net after 5% cut):")
DV={int(k):v for k,v in d.get('vendor',{}).items() if v}; VA=d.get('vendorAt',{})
fl=[]
for i,v in DV.items():
    l=L.get(i); m=med(i)
    if not l or not m: continue
    sell=min(l[0][0],m); net=sell*0.95-v; vv=vol24(i)
    if net>0 and net/v>=0.2 and vv>=50: fl.append((net*vv*0.15,i,v,sell,net,vv))
for pot,i,v,sell,net,vv in sorted(fl,reverse=True)[:8]:
    at=VA.get(str(i)) or {}
    print(f"  {N(i)[:24]:24s} vendor {v/100:.2f} -> AH {sell/100:.2f}, net {net/100:+.2f} ({net/v*100:.0f}%), sold {vv}  {at.get('npc','?')} {at.get('sub','')} {at.get('zone','')}")

# recipe & blueprint watch
try:
    import subprocess
    print(subprocess.run(['python3','/home/claude/fp/recipewatch.py',SV],capture_output=True,text=True).stdout)
except Exception as e: print('recipe watch failed',e)
