"""Write the addon's Market.lua from the database (replaces mkmarket2.py, which read raw files).

m median price (p10) over the last 48h, v est. daily sales, vl certain daily sales (partial buys only),
tr price change per day, and for your products and their ingredients: h sales per UTC hour, ev evening price,
plus lo / q25 / ph (48h low, 25th percentile, typical price per UTC hour) for ingredients.
usage: python3 market_lua.py DB PLAN_LUA OUT
"""
import collections, re, sqlite3, statistics as S, sys, time


def build(db, plan_lua, out):
    obs = db.execute("SELECT obs_id, taken_at FROM observation WHERE source='api_commodities' ORDER BY taken_at DESC LIMIT 48").fetchall()[::-1]
    obs_i = db.execute("SELECT obs_id, taken_at FROM observation WHERE source='api_items' ORDER BY taken_at DESC LIMIT 48").fetchall()[::-1]
    t0, t1 = obs[0][1], obs[-1][1]
    hours = (t1 - t0) / 3600
    work = [int(x) for x in re.search(r'work = \{([^}]*)\}', open(plan_lua).read()).group(1).split(',') if x.strip()]
    ing = {r[0] for r in db.execute('SELECT rr.item_id FROM recipe r JOIN recipe_reagent rr USING(spell_id) WHERE r.learned=1 AND r.out_item IN (%s)'
                                    % ','.join(map(str, work)))}
    ser = collections.defaultdict(list)
    lo_id = min(obs[0][0], obs_i[0][0]) if obs_i else obs[0][0]
    keep = {o for o, _ in obs} | {o for o, _ in obs_i}
    for o, t, i, p, se in db.execute('SELECT obs_id, taken_at, item_id, p10, sold_est FROM item_hour WHERE obs_id>=?', (lo_id,)):
        if o in keep:
            ser[i].append((t, p, se or 0))
    # certain sales: units bought out of listings that stayed up (quantity went down)
    certain = collections.Counter()
    for i, aid, q0 in db.execute('SELECT a.item_id, a.auction_id, a.qty FROM auction a WHERE a.auction_id IN '
                                 '(SELECT auction_id FROM auction_change WHERE obs_id>=?)', (obs[0][0],)):
        last = q0
        for o, q in db.execute('SELECT obs_id, qty FROM auction_change WHERE auction_id=? ORDER BY obs_id', (aid,)):
            if q < last and o >= obs[0][0]:
                certain[i] += last - q
            last = q
    lines = []
    for i, s in ser.items():
        s.sort()
        v = [p for _, p, _ in s if p]
        if len(v) < 3:
            continue
        m = int(S.median(v))
        day = int(sum(x[2] for x in s) * 24 / hours)
        rec = [p for t, p, _ in s if t >= t1 - 6 * 3600]
        old = [p for t, p, _ in s if t1 - 30 * 3600 <= t <= t1 - 18 * 3600]
        trd = (S.median(rec) / S.median(old) - 1) if len(rec) >= 2 and len(old) >= 2 else 0
        trd = round(max(-0.5, min(0.5, trd)), 3)
        extra = ''
        if i in work or i in ing:
            prof = collections.defaultdict(list)
            for t, _, se in s:
                prof[time.gmtime(t).tm_hour].append(se)
            hp = [round(S.mean(prof[h])) if prof[h] else round(day / 24) for h in range(24)]
            evp = [p for t, p, _ in s if time.gmtime(t).tm_hour in (19, 20, 21, 22, 23)]
            extra = ',h={' + ','.join(map(str, hp)) + '}' + (f',ev={int(S.median(evp))}' if evp else '')
            if i in ing:
                vv = sorted(v)
                byh = collections.defaultdict(list)
                for t, p, _ in s:
                    byh[time.gmtime(t).tm_hour].append(p)
                ph = [int(S.median(byh[h])) if byh[h] else 0 for h in range(24)]
                extra += f',lo={int(vv[0])},q25={int(vv[len(vv) // 4])},ph={{' + ','.join(map(str, ph)) + '}'
        vl = int(certain.get(i, 0) * 24 / hours)
        lines.append(f'[{i}]={{m={m},v={day},vl={vl},tr={trd}{extra}}},')
    # capture rate per product: your sales / market sales while you had stock listed
    cap = {}
    names = dict(db.execute('SELECT item_id, name FROM item'))
    for i in work:
        ps = db.execute('SELECT MIN(t), COUNT(*) FROM my_post WHERE item_id=? AND t>=?', (i, t0)).fetchone()
        if not ps[0]:
            continue
        start, nb = ps
        mine = db.execute("SELECT COALESCE(SUM(qty),0) FROM my_sale WHERE kind='seller' AND money>0 AND item_name=? AND t>=?",
                          (names.get(i), start)).fetchone()[0]
        mkt = sum(x[2] for x in ser.get(i, []) if x[0] > start)
        c = (mine + 25) / (mkt + 500)
        c = min(c, 0.10) if nb < 3 else c
        cap[i] = (round(c, 4), mine, mkt, nb)
    src = '-- Market.lua v3: written by Claude from the ForeverPlan database (hourly Blizzard API data and your own sales).\n'
    src += '-- m median price, v est. daily sales, tr price change per day, h sales per UTC hour, ev evening (19-23 UTC) price,\n'
    src += '-- c your capture rate (your sales / market sales while listed).\n'
    src += (f'ForeverPlan_Market = {{ t = {int(time.time())}, hours = {round(hours)}, src = "'
            f'{time.strftime("%Y%m%d-%H%M", time.gmtime(t0))}..{time.strftime("%Y%m%d-%H%M", time.gmtime(t1))} UTC",\n')
    src += '  capture = {' + ','.join(f'[{i}]={{c={c},sold={s},mkt={mk},n={nb}}}' for i, (c, s, mk, nb) in cap.items()) + '},\n'
    src += '  items = {\n' + '\n'.join(lines) + '\n} }\n'
    open(out, 'w').write(src)
    return len(lines), cap


if __name__ == '__main__':
    n, cap = build(sqlite3.connect(sys.argv[1]), sys.argv[2], sys.argv[3])
    print(n, 'items;', 'capture', {k: v[0] for k, v in cap.items()})
