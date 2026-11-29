# RECIPE WATCH: blueprints (Fermenter, Alchemy Laboratory) + any recipe on the AH that pays back fast.
# Run standalone (python3 recipewatch.py [sv.json]) or from monitor.py. Uses the hourly API snapshots.
import json,sys,datetime,statistics as S
SVP=sys.argv[1] if len(sys.argv)>1 and sys.argv[1].endswith('.json') else '/home/claude/fp/sv_latest.json'
exec(open('/home/claude/fp/mkmarket2.py').read().split('# work products & their ingredients')[0].replace("SV='/home/claude/fp/sv_latest.json'","SV=%r"%SVP))
D=json.load(open(SVP))['ForeverPlanDB']; ITM=D['items']; RDB=D['recipeDB']; VEND={int(k):v for k,v in D['vendor'].items()}
RI=D['recipeItems']; CHR=D['chars']['Evan-CAMWOW EU5 Realm 5 PvE']
NM=lambda i:(ITM.get(str(i)) or {}).get('n') or f"item {i}"
skill={p:(v[0] if isinstance(v,list) else v) for p,v in (CHR.get('skills') or {}).items()}
known=set()
for p,v in CHR['recipes'].items():
    for sid,r in v.get('list',{}).items():
        if r.get('learned'): known.add(r.get('name'))
L=lads[-1]; nS=len(SAL); last24=range(max(0,nS-24),nS)
def vol24(i): return sum(SAL[j].get(i,0) for j in last24)*24/max(1,len(last24))
def buy(i):
    a=VEND.get(i); b=pN(L.get(i,[]),10)
    return a if a and (not b or a<=b) else b
alerts=[]
print("\nRECIPE WATCH:")
# 1) blueprints
WATCH={273085:('Blueprint: Fermenter',20000)}
for k,v in ITM.items():
    if (v.get('n') or '')=='Blueprint: Alchemy Laboratory': WATCH[int(k)]=('Blueprint: Alchemy Laboratory',None)
for i,(n,lim) in WATCH.items():
    l=sorted(L.get(i,[])); p=l[0][0] if l else None
    seen=[min(x[0] for x in lad[i]) for lad in lads if lad.get(i)]
    txt=f"  {n:30} now {p/10000:.2f}g ({sum(q for u,q in l)} listed)" if p else f"  {n:30} not listed"
    if seen: txt+=f", low in data {min(seen)/10000:.2f}g"
    if p and (lim is None or p<=lim): txt+="   <-- BUY WINDOW"; alerts.append(n)
    print(txt)
if not any(v[0]=='Blueprint: Alchemy Laboratory' for v in WATCH.values()):
    unk=[i for i in L if 273080<=i<=273130 and str(i) not in ITM]
    print("  Blueprint: Alchemy Laboratory  never seen yet" + (f"; unknown blueprint IDs listed: {unk} (check in game)" if unk else ""))
# 2) any recipe item listed now that pays back fast
byname={}
for sid,r in RDB.items(): byname.setdefault(r.get('n'),r)
rows=[]
for i in L:
    n=NM(i)
    if not n.startswith(('Recipe: ','Blueprint: ')): continue
    tn=n.split(': ',1)[1]
    if tn in known: continue
    r=byname.get(tn)
    if not r or r.get('l') not in ('Alchemy','Cooking','First Aid') or not r.get('o'): continue
    req=(RI.get(str(i)) or {}).get('req')
    rp=sorted(L[i])[0][0]
    o=r['o']; mn=(r.get('mn',1)+r.get('mx',1))/2
    cost=0; ok=True
    for j in range(0,len(r['r']),2):
        u=buy(r['r'][j])
        if u is None: ok=False;break
        cost+=u*r['r'][j+1]
    sell=pN(L.get(o,[]),5)
    if not ok or not sell: continue
    p=[pN(x.get(o,[]),5) for x in lads[-24:]]; p=[x for x in p if x]
    cv=S.pstdev(p)/S.mean(p) if len(p)>3 else 1
    net=sell*0.95-cost/mn; v=vol24(o)
    if net<50 or v<100: continue
    perday=net*0.10*v; pay=rp/perday if perday>0 else 99
    can=req is not None and req<=skill.get(r['l'],0)
    rows.append((pay,tn,r['l'],req,rp,net,v,cv,can))
rows.sort()
good=[x for x in rows if x[0]<=3 and x[7]<0.25]
for pay,tn,prof,req,rp,net,v,cv,can in good[:10]:
    flag="" if can else ("  (skill unknown: check tooltip)" if req is None else "  (skill too low)")
    print(f"  {tn[:30]:30} {prof[:7]:7} req {req or '?':>3} recipe {rp/10000:5.2f}g  profit {net/100:+.2f} each, {v:.0f}/day, price swing {cv*100:.0f}% -> pays back in {pay:.1f} days{flag}")
    if can: alerts.append(tn)
if not good: print("  no recipe on the AH pays back within 3 days")
print("  ALERTS:", ", ".join(alerts) if alerts else "none")
