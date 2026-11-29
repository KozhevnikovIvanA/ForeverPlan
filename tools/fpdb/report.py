"""Market report from the ForeverPlan database. Every number comes from SQL on fp.sqlite.

usage: python3 report.py DB [--out report.md] [--hours 24]
"""
import argparse, collections, json, math, re, sqlite3, statistics as S, time

CHAR_SKILL = {}     # filled from the saved data (profession -> skill); falls back to the recipe table


def money(c):
    if c is None:
        return '-'
    c = int(round(c))
    neg = c < 0
    c = abs(c)
    g, s, cc = c // 10000, (c // 100) % 100, c % 100
    txt = f'{g}g {s:02d}s' if g else (f'{s}.{cc:02d}s' if s else f'{cc}c')
    return ('-' if neg else '') + txt


def pct(a, b):
    return '' if not a or not b else f'{(a / b - 1) * 100:+.0f}%'


CATS = [  # (name, class_id, subclass ids or None)
    ('Potions & elixirs', 0, (1, 2, 3)), ('Food & drink', 0, (5,)), ('Oils & other consumables', 0, (6, 8)),
    ('Herbs', 7, (9,)), ('Ore, bars & stone', 7, (7,)), ('Cloth', 7, (5,)), ('Leather', 7, (6,)),
    ('Cooking ingredients', 7, (8,)), ('Enchanting materials', 7, (12,)), ('Elemental', 7, (10,)),
]


def cat_of(cls, sub):
    for name, c, subs in CATS:
        if cls == c and (subs is None or sub in subs):
            return name
    return 'Other'


class Report:
    def __init__(self, db):
        self.db = db
        self.db.row_factory = None
        self.lines = []
        last = db.execute("SELECT MAX(obs_id), MAX(taken_at) FROM observation WHERE source='api_commodities'").fetchone()
        self.last_c, self.now = last
        self.last_i = db.execute("SELECT MAX(obs_id) FROM observation WHERE source='api_items'").fetchone()[0]
        self.names = dict(db.execute('SELECT item_id, name FROM item'))

    def h(self, t):
        self.lines += ['', f'## {t}', '']

    def p(self, t=''):
        self.lines.append(t)

    def table(self, head, rows):
        self.p('| ' + ' | '.join(head) + ' |')
        self.p('|' + '|'.join('---' for _ in head) + '|')
        for r in rows:
            self.p('| ' + ' | '.join(str(x) for x in r) + ' |')

    def name(self, i):
        return self.names.get(i) or str(i)

    # ------------------------------------------------------------------ helpers
    def series(self, item, since):
        """[(taken_at, p10, qty, sold_est)] for one item"""
        return self.db.execute('SELECT taken_at, p10, qty, sold_est FROM item_hour WHERE item_id=? AND taken_at>=? ORDER BY taken_at',
                               (item, since)).fetchall()

    def ladder(self, item):
        """current price levels of a commodity from the latest API observation: [(unit, qty)]"""
        if not hasattr(self, '_lad'):
            lad = collections.defaultdict(list)
            q = {a: q for a, q in self.db.execute('SELECT auction_id, qty FROM auction_change WHERE obs_id<=? ORDER BY obs_id', (self.last_c,))}
            gone = {a for (a,) in self.db.execute('SELECT auction_id FROM auction_gap WHERE obs_id=?', (self.last_c,))}
            for a, i, u, qty in self.db.execute("SELECT auction_id, item_id, unit_price, qty FROM auction WHERE kind='c' AND last_obs=?", (self.last_c,)):
                if a not in gone:
                    lad[i].append((u, q.get(a, qty)))
            self._lad = {i: sorted(v) for i, v in lad.items()}
        return self._lad.get(item, [])

    def buy_cost(self, item, n):
        """average unit price of the cheapest n units listed now (None if fewer listed)"""
        got = cost = 0
        for u, q in self.ladder(item):
            k = min(q, n - got)
            got += k
            cost += k * u
            if got >= n:
                return cost / n
        return None

    def products(self):
        """items you craft (a known recipe makes them) and posted in the last 7 days, by value posted"""
        return [r[0] for r in self.db.execute(
            'SELECT p.item_id FROM my_post p WHERE p.t>=? AND p.item_id IN (SELECT out_item FROM recipe WHERE learned=1) '
            'GROUP BY p.item_id ORDER BY SUM(p.qty*p.unit_price) DESC', (self.now - 7 * 86400,))]

    # ------------------------------------------------------------------ sections
    def coverage(self):
        r = self.db.execute("SELECT COUNT(*), MIN(taken_at), MAX(taken_at), SUM(verified) FROM observation WHERE source LIKE 'api_%'").fetchone()
        a = self.db.execute('SELECT COUNT(*) FROM auction').fetchone()[0]
        self.p(f'Data: {r[0]} hourly API snapshots ({time.strftime("%d %b %H:%M", time.gmtime(r[1]))} to '
               f'{time.strftime("%d %b %H:%M", time.gmtime(r[2]))} UTC), {a:,} auctions tracked, {r[3]} snapshots verified byte-for-byte.')

    def market(self, days=5):
        """daily index per category: median of item price vs the first day, same UTC hours each day"""
        self.h('Market by category')
        end = self.now
        hrs = time.gmtime(end).tm_hour + 1                           # hours 0..now of each day
        day0 = end - end % 86400
        first = self.db.execute("SELECT MIN(taken_at) FROM observation WHERE source='api_commodities'").fetchone()[0]
        dstarts = [day0 - k * 86400 for k in range(days, -1, -1) if day0 - k * 86400 >= first - first % 86400 + 86400 or k == 0]
        dstarts = [d for d in dstarts if d >= first]
        meta = {i: (c, s) for i, c, s in self.db.execute('SELECT item_id, class_id, subclass_id FROM item')}
        per = collections.defaultdict(lambda: collections.defaultdict(list))
        sold = collections.defaultdict(lambda: collections.defaultdict(int))
        for d in dstarts:
            for i, p, se in self.db.execute('SELECT item_id, p10, sold_est FROM item_hour WHERE taken_at>=? AND taken_at<?', (d, d + hrs * 3600)):
                per[i][d].append(p)
                sold[i][d] += se or 0
        liquid = [i for i in per if len(per[i]) == len(dstarts) and sum(sold[i].values()) / len(dstarts) >= 50 * hrs / 24]
        groups = collections.defaultdict(list)
        for i in liquid:
            groups[cat_of(*meta.get(i, (None, None)))].append(i)
        head = ['Group', 'items'] + [time.strftime('%a %d', time.gmtime(d)) for d in dstarts[1:]]
        rows = []
        for g in ['All'] + sorted(groups, key=lambda g: -len(groups[g])):
            items = liquid if g == 'All' else groups[g]
            if len(items) < 5:
                continue
            row = [g, len(items)]
            for d in dstarts[1:]:
                rel = [S.median(per[i][d]) / S.median(per[i][dstarts[0]]) for i in items]
                vol = sum(sold[i][d] for i in items) / max(1, sum(sold[i][dstarts[0]] for i in items))
                row.append(f'{(S.median(rel) - 1) * 100:+.0f}% / vol {vol * 100 - 100:+.0f}%')
            rows.append(row)
        self.p(f'Price change vs {time.strftime("%a %d %b", time.gmtime(dstarts[0]))} (median item) / units sold change, '
               f'00:00-{hrs:02d}:00 UTC each day. Liquid items only.')
        self.p()
        self.table(head, rows)

    def my_products(self):
        self.h('Your products')
        ids = self.products()
        rows = []
        for i in ids:
            s = self.series(i, self.now - 72 * 3600)
            if not s:
                continue
            now = s[-1]
            def at(h):
                c = [x for x in s if x[0] <= self.now - h * 3600]
                return c[-1] if c else None
            d1, d3 = at(24), at(71)
            sold24 = sum(x[3] or 0 for x in s if x[0] > self.now - 86400)
            rows.append([self.name(i), money(now[1]), pct(now[1], d1 and d1[1]), pct(now[1], d3 and d3[1]),
                         f'{d1[2] if d1 else "-"} → {now[2]}', sold24])
        self.table(['Item', 'Price now', 'vs 24h', 'vs 3 days', 'Listed 24h ago → now', 'Sold last 24h (est.)'], rows)

    def my_sales(self, hours=24):
        self.h(f'Your sales, last {hours}h')
        rows = self.db.execute("SELECT item_name, SUM(qty), SUM(money) FROM my_sale WHERE kind='seller' AND money>0 AND t>=? "
                               'GROUP BY item_name ORDER BY 3 DESC', (self.now - hours * 3600,)).fetchall()
        tot = sum(r[2] for r in rows)
        self.table(['Item', 'Units', 'Net'], [[n, q, money(m)] for n, q, m in rows] + [['**Total**', '', f'**{money(tot)}**']])

    def alerts(self):
        self.h('Alerts')
        out = []
        last24 = self.now - 86400
        mine = set(self.products())
        ing = {r[0] for r in self.db.execute('SELECT rr.item_id FROM recipe r JOIN recipe_reagent rr USING(spell_id) '
                                             'WHERE r.learned=1 AND r.out_item IN (%s)' % ','.join(map(str, mine or {0})))}
        watch = mine | ing
        for i in watch:
            s = self.series(i, self.now - 48 * 3600)
            if len(s) < 10:
                continue
            now, base = s[-1], s[:-3]
            mp, mq = S.median(x[1] for x in base), S.median(x[2] for x in base)
            mn = self.db.execute('SELECT min_price FROM item_hour WHERE item_id=? ORDER BY obs_id DESC LIMIT 1', (i,)).fetchone()[0]
            if mn >= 2.5 * mp:
                out.append(f'**Buyout: {self.name(i)}** — cheapest now {money(mn)} vs usual {money(mp)}. Don\'t buy; wait for it to fail.')
            elif now[1] <= 0.7 * mp:
                out.append(f'**Price drop: {self.name(i)}** — {money(now[1])} vs usual {money(mp)} ({pct(now[1], mp)}).')
            if i in mine and now[2] >= 3 * max(mq, 10):
                out.append(f'**Flooded: {self.name(i)}** — {now[2]} listed vs usual {int(mq)}. Pause crafting it.')
        if not out:
            out = ['Nothing unusual on your products and their ingredients.']
        for o in out:
            self.p('- ' + o)

    def opportunities(self, skills, limit=15):
        self.h('Craft opportunities')
        rec = self.db.execute('SELECT spell_id, profession, name, out_item, yield_min, yield_max, skill_needed, learned, source, source_check '
                              "FROM recipe WHERE profession IN ('Alchemy','Cooking','First Aid')").fetchall()
        vend = dict(self.db.execute('SELECT item_id, price FROM vendor_offer'))
        rows = []
        for sid, prof, nm, out, y0, y1, skill, learned, src, chk in rec:
            if not out:
                continue
            reag = self.db.execute('SELECT item_id, qty FROM recipe_reagent WHERE spell_id=?', (sid,)).fetchall()
            sell = self.db.execute('SELECT p10, qty FROM item_hour WHERE item_id=? AND obs_id IN (?,?) ORDER BY obs_id DESC LIMIT 1',
                                   (out, self.last_c, self.last_i)).fetchone()
            if not sell or not reag:
                continue
            y = ((y0 or 1) + (y1 or y0 or 1)) / 2
            cost, how = 0, []
            for i, q in reag:
                c = self.buy_cost(i, q * 20)
                v = vend.get(i)
                best = min(x for x in (c, v) if x) if (c or v) else None
                if best is None:
                    cost = None
                    break
                cost += best * q
            if cost is None:
                continue
            margin = sell[0] * y * 0.95 - cost
            hist = [r[0] for r in self.db.execute('SELECT sold_est FROM item_hour WHERE item_id=? AND taken_at>=?', (out, self.now - 86400))]
            daily = sum(x or 0 for x in hist)
            can = learned == 1 or (skill is not None and skill <= skills.get(prof, 0))
            if margin > 300 and daily >= 50 and can:
                rows.append((margin * min(daily, 400), [nm, prof, 'known' if learned == 1 else (src or '?') + (' (check)' if chk else ''),
                                                       money(margin), money(sell[0]), money(cost), daily, sell[1]]))
        rows.sort(key=lambda r: -r[0])
        self.p('Recipes you know or can learn at your skill; inputs priced at the cost of 20 crafts from current listings (or vendor).')
        self.p()
        self.table(['Recipe', 'Prof.', 'Where', 'Profit/craft', 'Sells at', 'Inputs', 'Sold 24h (est.)', 'Listed'], [r[1] for r in rows[:limit]])

    def render(self, skills):
        self.p(f'# Market report — {time.strftime("%a %d %b %Y %H:%M", time.gmtime(self.now))} UTC')
        self.coverage()
        for f in (self.alerts, self.my_products, self.my_sales, self.market):
            f()
        self.opportunities(skills)
        return '\n'.join(self.lines) + '\n'


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('db')
    ap.add_argument('--out')
    ap.add_argument('--skills', default='{"Alchemy":225,"Cooking":225,"First Aid":215}')
    a = ap.parse_args()
    db = sqlite3.connect(a.db)
    txt = Report(db).render(json.loads(a.skills))
    if a.out:
        open(a.out, 'w').write(txt)
    print(txt)
