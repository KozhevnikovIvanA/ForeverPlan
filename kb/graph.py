"""ForeverPlan recipe/item graph + opportunity engine.

Nodes: items. Edges: recipes (reagents -> output). Prices from the latest full AH scan,
vendor buy prices from merchant exports, vendor sell prices from item info.
Demand: units that disappeared between two scans (excluding auctions that could have expired).

usage: python3 graph.py OLD_SV.json NEW_SV.json out_prefix
"""
import json, sys, math
from collections import Counter, defaultdict

AH_CUT = 0.05
DEPTH = 5          # sell price = ask at which 5 units of competition sit (ignores 1-unit vanity lows)

def load(p):
    return json.load(open(p))['ForeverPlanDB']

class Market:
    def __init__(self, old, new):
        self.old = list(old['scans'].values())[0]
        self.new = list(new['scans'].values())[0]
        self.items = new['items']
        self.vendor_buy = {int(k): v for k, v in (new.get('vendor') or {}).items()}
        self.hours = (self.new['time'] - self.old['time']) / 3600
        self.stride_old = self.old.get('stride', 4)
        self._lad = {}
        self._dem = {}

    def name(self, i):
        return (self.items.get(str(i)) or {}).get('n') or f"item {i}"

    def vendor_sell(self, i):
        return (self.items.get(str(i)) or {}).get('s') or 0

    def ladder(self, i):
        if i not in self._lad:
            e = self.new['items'].get(str(i))
            r = []
            if e:
                a = e['a']
                r = sorted((a[j + 1] / a[j], a[j]) for j in range(0, len(a), 5) if a[j + 1] > 0 and a[j + 3] == 0)
            self._lad[i] = r
        return self._lad[i]

    def listed(self, i):
        return sum(c for _, c in self.ladder(i))

    def ask(self, i, depth=DEPTH):
        cum = 0
        for u, c in self.ladder(i):
            cum += c
            if cum >= depth:
                return u
        return None

    def ah_buy(self, i, n):
        got = cost = 0
        for u, c in self.ladder(i):
            k = min(c, n - got); got += k; cost += k * u
            if got >= n:
                return cost / n
        return None

    def buy(self, i, n=10):
        """cheapest per-unit price to acquire n by purchase (AH or known vendor)"""
        opts = [x for x in (self.ah_buy(i, n), self.vendor_buy.get(i)) if x]
        return min(opts) if opts else None

    def demand(self, i):
        """units per hour that disappeared (not counting auctions that could have expired)"""
        if i in self._dem:
            return self._dem[i]
        ca = Counter(); cb = Counter()
        so = self.stride_old
        eo = self.old['items'].get(str(i))
        en = self.new['items'].get(str(i))
        if eo:
            a = eo['a']
            for j in range(0, len(a), so):
                tl = a[j + 4] if so == 5 else 3
                ca[(a[j], a[j + 1], tl)] += 1
        if en:
            a = en['a']
            for j in range(0, len(a), 5):
                cb[(a[j], a[j + 1])] += 1
        gone = 0
        for (cnt, b, tl), v in ca.items():
            k = min(v, cb[(cnt, b)]); cb[(cnt, b)] -= k
            left = v - k
            if left > 0 and tl not in (1, 2):
                gone += left * cnt
        self._dem[i] = gone / self.hours if self.hours > 0 else 0
        return self._dem[i]


class Graph:
    def __init__(self, sv, market):
        self.m = market
        c = list(sv['chars'].values())[0]
        self.skills = {k: v[0] for k, v in (c.get('skills') or {}).items()}
        self.recipes = []      # dicts: id, prof, name, learned, out, outN, reag[(item, qty)]
        self.makes = defaultdict(list)   # output item -> recipes
        self.uses = defaultdict(list)    # reagent item -> recipes
        for prof, p in c['recipes'].items():
            for rid, r in p['list'].items():
                reag = r.get('reag') or []
                pairs = [(int(reag[j]), reag[j + 1]) for j in range(0, len(reag), 2)]
                if not r.get('out') or not pairs:
                    continue
                rec = dict(id=int(rid), prof=prof, name=r['name'], learned=bool(r.get('learned')),
                           out=int(r['out']), outN=r.get('outMin') or 1, reag=pairs, diff=r.get('diff'))
                self.recipes.append(rec)
                self.makes[rec['out']].append(rec)
                for it, _ in pairs:
                    self.uses[it].append(rec)
        # recipe items on the AH ("Recipe: X", "Manual: X") -> price, by taught recipe name
        self.recipe_item = {}
        for k, v in market.items.items():
            n = v.get('n') or ''
            if v.get('c') == 9 and ':' in n:
                taught = n.split(':', 1)[1].strip()
                p = market.ask(int(k), 1)
                if p:
                    old = self.recipe_item.get(taught)
                    if not old or p < old[1]:
                        self.recipe_item[taught] = (int(k), p, market.listed(int(k)))
        self._cost = {}

    def cost(self, i, depth=0, stack=()):
        """cheapest unit cost: buy, or craft from parts (any recipe we have data for). returns (cost, how)"""
        if i in self._cost:
            return self._cost[i]
        best = (self.m.buy(i), 'buy')
        if depth < 3:
            for r in self.makes.get(i, []):
                if r['id'] in stack:
                    continue
                total = 0
                for it, q in r['reag']:
                    c, _ = self.cost(it, depth + 1, stack + (r['id'],))
                    if c is None:
                        total = None; break
                    total += c * q
                if total is not None:
                    unit = total / r['outN']
                    if best[0] is None or unit < best[0] * 0.98:
                        best = (unit, 'craft:' + r['name'])
        if depth == 0:
            self._cost[i] = best
        return best

    def source(self, r):
        if r['learned']:
            return 'learned', 0
        ri = self.recipe_item.get(r['name'])
        if ri:
            return 'AH recipe', ri[1]
        return 'unknown', None

    def evaluate(self):
        rows = []
        for r in self.recipes:
            inp = 0; how = []
            ok = True
            for it, q in r['reag']:
                c, h = self.cost(it)
                if c is None:
                    ok = False; break
                inp += c * q
                if h != 'buy':
                    how.append(f"{self.m.name(it)} via {h}")
            if not ok:
                continue
            out = r['out']; n = r['outN']
            ask = self.m.ask(out)
            vs = self.m.vendor_sell(out)
            sale = (ask * (1 - AH_CUT) * n) if ask else 0
            best_sale = max(sale, vs * n)
            dem = self.m.demand(out)
            src, rcost = self.source(r)
            profit = best_sale - inp
            rows.append(dict(
                recipe=r['name'], prof=r['prof'], id=r['id'], out=out, src=src, recipe_cost=rcost,
                cost=inp, ask=ask, sale=best_sale, profit=profit, margin=(profit / inp if inp else 0),
                vendor_floor=vs * n - inp,          # >0: can never lose (vendor the output)
                demand_h=dem, listed=self.m.listed(out),
                profit_h=profit * min(dem, 30) if profit > 0 else 0,   # cap: one crafter can't take a whole market
                via='; '.join(how), diff=r['diff']))
        return rows


def main(old_p, new_p, prefix):
    old, new = load(old_p), load(new_p)
    m = Market(old, new)
    g = Graph(new, m)
    rows = g.evaluate()
    json.dump(rows, open(prefix + '_opps.json', 'w'))
    # compact graph export for reuse
    graph = dict(
        scan_time=m.new['time'], hours=m.hours,
        items={i: dict(n=m.name(i), ask=m.ask(i), buy=m.buy(i), vbuy=m.vendor_buy.get(i), vsell=m.vendor_sell(i),
                       listed=m.listed(i), demand_h=round(m.demand(i), 1))
               for i in set([r['out'] for r in g.recipes] + [it for r in g.recipes for it, _ in r['reag']])},
        recipes=g.recipes)
    json.dump(graph, open(prefix + '_graph.json', 'w'), default=str)
    return m, g, rows

if __name__ == '__main__':
    main(*sys.argv[1:4])
