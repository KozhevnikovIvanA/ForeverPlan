#!/usr/bin/env python3
"""ForeverPlan vendor-flip research (run by Claude once a day).

Inputs (staged from the PC):
  --sv     ForeverPlan.lua SavedVariables (recipes, item vendor prices, vendor reagents, your known recipes)
  --comm   commodities_*.json.gz snapshots (the last 24 hours)
  --flips  current Flips.lua (keeps the recipe sources and rules)
Outputs:
  --out    new Flips.lua (rules + sources kept, research list replaced)
  --report report.json (ranked recipes, what changed)

A flip = craft from AH/vendor ingredients and sell the output to a vendor. For each recipe the script walks the
cheapest-first AH ladder (median over the snapshots of the cheapest-N price, plus the latest full ladder) and counts
how many crafts stay profitable (>= minProfit copper each). Cooldown recipes (transmutes etc.) count as 1 craft a day.
"""
import argparse, glob, gzip, json, re, statistics as st, collections, sys

def load_sv(path):
    from lupa.lua51 import LuaRuntime
    L = LuaRuntime(unpack_returned_tuples=True)
    L.execute(open(path, encoding='utf-8', errors='replace').read())
    def conv(t, depth=0):
        if depth > 12: return None
        if L.eval('type')(t) != 'table': return t
        d = {}
        for k, v in t.items(): d[k] = conv(v, depth + 1)
        return d
    db = L.globals().ForeverPlanDB
    out = {}
    for key in ('items', 'vendor', 'vendorAt', 'recipeDB', 'chars'):
        out[key] = conv(db[key]) if db[key] is not None else {}
    return out

def load_flips(path):
    from lupa.lua51 import LuaRuntime
    L = LuaRuntime(unpack_returned_tuples=True)
    L.execute(open(path, encoding='utf-8').read())
    f = L.globals().ForeverPlan_Flips
    def conv(t):
        if L.eval('type')(t) != 'table': return t
        return {k: conv(v) for k, v in t.items()}
    return conv(f) if f is not None else {}

COOLDOWN = re.compile(r'^Transmute|^Salt Shaker$|^Mooncloth$|^Refined Deeprock Salt$')

def lua_str(s):
    return '"' + str(s).replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ') + '"'

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--sv', required=True); ap.add_argument('--comm', nargs='+', required=True)
    ap.add_argument('--flips', required=True); ap.add_argument('--out', required=True); ap.add_argument('--report', required=True)
    a = ap.parse_args()
    sv = load_sv(a.sv); F = load_flips(a.flips)
    rules = dict(maxCrafts=200, minProfit=5, minTotal=100, keepSlots=2, refresh=180)
    rules.update(F.get('rules') or {})
    items = {int(k): v for k, v in (sv['items'] or {}).items()}
    vendor = {int(k): v for k, v in (sv['vendor'] or {}).items()}
    vat = {int(k): v for k, v in (sv['vendorAt'] or {}).items()}
    def vend_buy(i):
        p = vendor.get(i)
        if not p: return None
        at = vat.get(i) or {}
        if at.get('avail') not in (None, -1): return None
        return p
    def vend_sell(i):
        m = items.get(i) or {}
        return m.get('sv') or m.get('s')
    # learned recipes (your professions)
    learned, mine = set(), set()
    for ck, c in (sv['chars'] or {}).items():
        for prof, blk in ((c or {}).get('recipes') or {}).items():
            for sid, r in ((blk or {}).get('list') or {}).items():
                if r and r.get('name'):
                    mine.add(r['name'])
                    if r.get('learned'): learned.add(r['name'])
    # ladders: latest snapshot = full ladder; median of cheapest-10 over all snapshots = typical price
    files = sorted(a.comm)
    latest = collections.defaultdict(list)
    cheap = collections.defaultdict(list)
    for f in files:
        per = collections.defaultdict(list)
        for x in json.load(gzip.open(f))['auctions']:
            per[x['item']['id']].append((x['unit_price'], x['quantity']))
        for i, l in per.items():
            l.sort(); need, got, cost = 10, 0, 0
            for u, q in l:
                k = min(q, need - got); cost += k * u; got += k
                if got >= need: break
            cheap[i].append(cost / got)
        if f == files[-1]: latest = per
    typical = {i: st.median(v) for i, v in cheap.items()}
    res = []
    for sid, r in (sv['recipeDB'] or {}).items():
        out = r.get('o'); reag = r.get('r') or {}
        reag = [reag[k] for k in sorted(reag)] if isinstance(reag, dict) else list(reag)
        if not out or not reag: continue
        V = vend_sell(int(out))
        if not V: continue
        name = r.get('n') or str(sid)
        per = ((r.get('mn') or 1) + (r.get('mx') or r.get('mn') or 1)) / 2
        value = V * per
        cap = 1 if COOLDOWN.search(name) else rules['maxCrafts']
        fixed, lads, ok, lo0 = 0, {}, True, {}
        for j in range(0, len(reag), 2):
            i, q = int(reag[j]), reag[j + 1]
            vb = vend_buy(i)
            lad = sorted(latest.get(i, []))
            if vb and (not lad or lad[0][0] >= vb): fixed += vb * q; continue
            if not lad: ok = False; break
            lads[i] = [q, [list(x) for x in lad], vb]; lo0[i] = lad[0][0]
        if not ok: continue
        crafts, profit, first, maxu = 0, 0, None, {}
        while crafts < cap:
            c = fixed; snap = {i: [list(x) for x in v[1]] for i, v in lads.items()}; used = {}
            for i, (q, lad, vb) in lads.items():
                need = q
                while need > 0:
                    if not lad:
                        if vb: c += vb * need; need = 0; break
                        c = 1e12; break
                    u, qq = lad[0]
                    if vb and u >= vb: c += vb * need; need = 0; break
                    t = min(qq, need); c += u * t; need -= t; lad[0][1] -= t
                    used[i] = max(used.get(i, 0), u)
                    if lad[0][1] <= 0: lad.pop(0)
            gain = value - c
            if gain < rules['minProfit']:
                for i in lads: lads[i][1] = snap[i]
                break
            first = gain if first is None else first
            crafts += 1; profit += gain
            for i, u in used.items(): maxu[i] = max(maxu.get(i, 0), u)
        if crafts == 0 or profit < rules['minTotal']: continue
        # typical-price check: is it profitable at the usual (median) prices too?
        tc = fixed + sum(q * (typical.get(i) or lo0[i]) for i, (q, lad, vb) in lads.items())
        res.append(dict(name=name, prof=r.get('l') or '?', out=int(out), crafts=crafts, profit=int(profit), first=int(first or 0),
                        typical=int(value - tc), learned=name in learned, mine=name in mine, cooldown=bool(COOLDOWN.search(name)),
                        maxu={str(i): int(u) for i, u in maxu.items()}))
    res.sort(key=lambda x: -x['profit'])
    old = {x.get('name') for x in (F.get('research') or {}).values()} if isinstance(F.get('research'), dict) else set()
    new = [x['name'] for x in res[:60] if x['name'] not in old]
    report = dict(recipes=res[:60], new=new, snapshots=[files[0][-23:-8], files[-1][-23:-8]],
                  unsourced=[x['name'] for x in res[:60] if x['mine'] and not x['learned'] and x['name'] not in (F.get('sources') or {})])
    json.dump(report, open(a.report, 'w'), indent=1)
    # write Flips.lua: keep rules, sources, cooldown; replace research
    src = F.get('sources') or {}
    lines = ['-- Flips.lua: vendor-flip research for the Flips window. Written by Claude; refreshed daily from the hourly API data.',
             '-- rules: maxCrafts = most crafts priced per recipe, minProfit = copper per craft below which a craft is not worth it,',
             '-- minTotal = copper of total profit for the research list, keepSlots = bag slots kept free, refresh = seconds',
             '-- between live ingredient searches while the window and the AH are open.',
             'ForeverPlan_Flips = {',
             f'  t = {lua_str(report["snapshots"][1])},',
             '  rules = { ' + ', '.join(f'{k} = {v}' for k, v in rules.items()) + ' },',
             '  sources = {']
    for n, s in sorted(src.items()):
        lines.append(f'    [{lua_str(n)}] = {{ short = {lua_str(s.get("short", ""))}, long = {lua_str(s.get("long", ""))} }},')
    lines.append('  },')
    cd = F.get('cooldown') or {}
    if cd: lines.append('  cooldown = { ' + ', '.join(f'[{lua_str(n)}] = true' for n in sorted(cd)) + ' },')
    lines.append('  -- research: top recipes over all professions (crafts/profit at the latest snapshot; typical = profit per craft at median prices)')
    lines.append('  research = {')
    for k, x in enumerate(res[:60], 1):
        lines.append(f'    [{k}] = {{ name = {lua_str(x["name"])}, prof = {lua_str(x["prof"])}, out = {x["out"]}, crafts = {x["crafts"]}, profit = {x["profit"]}, '
                     f'first = {x["first"]}, typical = {x["typical"]}, learned = {str(x["learned"]).lower()}, mine = {str(x["mine"]).lower()}, cooldown = {str(x["cooldown"]).lower()} }},')
    lines += ['  },', '}']
    open(a.out, 'w').write('\n'.join(lines) + '\n')
    print(json.dumps(dict(top=[(x['name'], x['prof'], x['crafts'], x['profit'], x['learned']) for x in res[:15]], new=new, unsourced=report['unsourced']), indent=1))

if __name__ == '__main__':
    main()
