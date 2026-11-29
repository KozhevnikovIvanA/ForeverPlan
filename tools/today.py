import json,gzip,glob,datetime,statistics as S
from collections import defaultdict,Counter
RAW='/mnt/user-data/uploads/_forever_/ForeverPlanData/api/raw/'
src=open('mkmarket2.py').read()
# reuse loader + sales model from mkmarket2 (everything up to the hourly-profile section)
pre=src.split('# work products & their ingredients')[0]
exec(pre)
IDS={6662:'Giant Growth',3826:"Troll's Blood",250339:'Mageblood',251525:'Whimsyfin',6038:'Scorcho',3390:'Lesser Agility',1710:'Greater Heal',
     2449:'Earthroot',6522:'Deviate Fish',785:'Mageroyal',3357:'Liferoot',2453:'Bruiseweed',2450:'Briarthorn',2452:'Swiftthistle',3821:'Goldthorn',4655:'Giant Clam Meat',251524:'Whimsyfin (raw)',3355:'Wild Steelbloom'}
hrs=[datetime.datetime.fromtimestamp(t,datetime.timezone.utc) for t in T]
rows={}
for i,n in IDS.items():
    p=[pN(l.get(i,[])) for l in lads]; q=[sum(x[1] for x in l.get(i,[])) for l in lads]
    rows[i]=(p,q)
out=[]
for i,n in IDS.items():
    p,q=rows[i]
    today=[(h,pp,qq) for h,pp,qq in zip(hrs,p,q) if h.day==11 and pp]
    yday=[(h,pp,qq) for h,pp,qq in zip(hrs,p,q) if h.day==10 and pp]
    if not today: continue
    lo=min(today,key=lambda x:x[1]); hi=max(today,key=lambda x:x[1])
    now=today[-1]
    ysame=[pp for h,pp,qq in yday if h.hour==now[0].hour]
    ev=[pp for h,pp,qq in yday if h.hour>=19]
    sold_today=sum(s.get(i,0) for j,s in enumerate(SAL) if hrs[j+1].day==11)
    hrs_today=sum(1 for j in range(len(SAL)) if hrs[j+1].day==11)
    out.append((n,now[1],ysame[0] if ysame else None,S.median(ev) if ev else None,lo,hi,now[2],sold_today,hrs_today))
    print(f"{n:16} now {now[1]/100:6.2f} | same hr yday {ysame[0]/100 if ysame else float('nan'):6.2f} | yday eve {S.median(ev)/100 if ev else float('nan'):6.2f} | today low {lo[1]/100:6.2f}@{lo[0]:%H} high {hi[1]/100:6.2f}@{hi[0]:%H} | listed {now[2]:5} | sold today {sold_today:5} in {hrs_today}h")
print([f"{h:%d %H}" for h in hrs])
# hourly series for charts
ser={}
for i in (6662,3826,250339,251525,6038,2449,6522,785,3357):
    p,q=rows[i]; ser[IDS[i]]=[round(x/100,2) if x else None for x in p]
json.dump({'hours':[f"{h:%d %H}:00" for h in hrs],'ser':ser},open('/tmp/series.json','w'))
