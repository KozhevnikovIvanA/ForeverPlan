"""ForeverPlan database: ingest raw Blizzard API snapshots, in-game saved data and the recipe list
into one SQLite file, and verify that every API snapshot can be rebuilt exactly.

usage:  python3 fpdb.py DB [--raw DIR] [--sv FILE] [--recipes FILE] [--verify N|all]
Incremental: files and in-game records already in the database are skipped.
"""
import argparse, calendar, collections, glob, gzip, json, math, os, re, sqlite3, statistics, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
TL = {'SHORT': 0, 'MEDIUM': 1, 'LONG': 2, 'VERY_LONG': 3}
TL_NAME = {v: k for k, v in TL.items()}
DUR_H = {0: 0.5, 1: 2, 2: 12, 3: 48}          # upper bound of each time-left band, hours
SOLD_METHOD = 'v1: qty drops + vanished listings that could not have expired; commodity listings priced above an untouched cheaper one count as cancelled'
CHAR = 'Evan'          # character; the part after "-" is the realm name, which is empty on Forever since late November


def char_key(d):
    """the saved-data key of CHAR: the one saved last, if the realm name changed"""
    ks = [k for k in (d.get('chars') or {}) if k.split('-')[0] == CHAR]
    return max(ks, key=lambda k: d['chars'][k].get('time') or 0) if ks else CHAR


def connect(path):
    db = sqlite3.connect(path, timeout=60)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('PRAGMA synchronous=NORMAL')
    db.executescript(open(os.path.join(HERE, 'schema.sql')).read())
    db.execute("INSERT OR REPLACE INTO meta VALUES ('sold_method', ?)", (SOLD_METHOD,))
    db.commit()                                           # an open write would lock out every other process
    return db


def p10(levels):
    """levels: [(unit, qty)] sorted by unit; price at which 10% of the listed quantity can be bought"""
    tot = sum(q for _, q in levels)
    need, got = max(1, tot * 0.10), 0
    for u, q in levels:
        got += q
        if got >= need:
            return int(u)
    return int(levels[-1][0]) if levels else None


# ------------------------------------------------------------------------------------------ API
def file_time(path):
    m = re.search(r'(\d{8})-(\d{6})', os.path.basename(path))
    return calendar.timegm(time.strptime(m.group(1) + m.group(2), '%Y%m%d%H%M%S'))


def canon(item):
    return json.dumps(item, sort_keys=True, separators=(',', ':'))


class Variants:
    def __init__(self, db):
        self.db = db
        self.map = {spec: vid for vid, spec in db.execute('SELECT variant_id, spec FROM variant')}

    def get(self, item):
        spec = canon(item)
        vid = self.map.get(spec)
        if vid is None:
            cur = self.db.execute('INSERT INTO variant (item_id, spec) VALUES (?, ?)', (item['id'], spec))
            vid = cur.lastrowid
            self.map[spec] = vid
        return vid


BAND_COL = {2: 'obs_long', 1: 'obs_medium', 0: 'obs_short'}


def apply_events(state, drops, changes, upto=None):
    """state: [qty, bid, tl]; drops: [(obs, band)], changes: [(obs, qty, bid, tl)] -> state at observation upto"""
    ev = [(o, 1, (b,)) for o, b in drops if o is not None] + [(o, 0, c) for o, *c in changes]
    for o, k, v in sorted(ev):
        if upto is not None and o > upto:
            break
        if k == 1:
            state[2] = v[0]
        else:
            state[0], state[1], state[2] = v
    return state


def load_active(db, kind, src):
    """state of auctions that may still be live: {auction_id: [item, variant, unit, buyout, bid, qty, tl, first, last]}"""
    obs = [r[0] for r in db.execute('SELECT obs_id FROM observation WHERE source=? ORDER BY taken_at DESC LIMIT 60', (src,))]
    if not obs:
        return {}, None
    lo = min(obs)
    st, drops = {}, {}
    for r in db.execute('SELECT auction_id, item_id, variant_id, unit_price, buyout, bid, qty, time_left, first_obs, last_obs, '
                        'obs_long, obs_medium, obs_short FROM auction WHERE kind=? AND last_obs>=?', (kind, lo)):
        st[r[0]] = list(r[1:10])
        drops[r[0]] = [(r[10], 2), (r[11], 1), (r[12], 0)]
    ch = collections.defaultdict(list)
    for aid, o, q, b, t in db.execute('SELECT auction_id, obs_id, qty, bid, time_left FROM auction_change WHERE auction_id IN '
                                      '(SELECT auction_id FROM auction WHERE kind=? AND last_obs>=?)', (kind, lo)):
        ch[aid].append((o, q, b, t))
    for aid, s in st.items():
        q, b, t = apply_events([s[5], s[4], s[6]], drops[aid], ch.get(aid, []))
        s[5], s[4], s[6] = q, b, t
    return st, max(obs)


def ingest_api(db, raw_dir, log=print, prefix=''):
    """prefix 'neutral_': the neutral house, which has a database of its own"""
    V = Variants(db)
    done = {r[0] for r in db.execute('SELECT file FROM observation WHERE file IS NOT NULL')}
    commodity_items = set()
    for kind, src in (('c', 'api_commodities'), ('i', 'api_items')):
        pat = prefix + ('commodities_*.json.gz' if kind == 'c' else 'items_*.json.gz')
        files = sorted((file_time(f), f) for f in glob.glob(os.path.join(raw_dir, '*', pat)))
        # snapshots go in by time; one that turns up late would break the auctions' first and last times
        last = db.execute('SELECT MAX(taken_at) FROM observation WHERE source=?', (src,)).fetchone()[0] or 0
        files = [(t, f) for t, f in files if t > last and os.path.relpath(f, raw_dir) not in done]
        if not files:
            continue
        active, prev_obs = load_active(db, kind, src)
        obs_order = [r[0] for r in db.execute('SELECT obs_id FROM observation WHERE source=? ORDER BY taken_at', (src,))]
        pos = {o: k for k, o in enumerate(obs_order)}
        obs_time = dict(db.execute('SELECT obs_id, taken_at FROM observation WHERE source=?', (src,)))
        prev_rows = {a: tuple(s) for a, s in active.items() if s[8] == prev_obs} if prev_obs else {}
        for t, f in files:
            t0 = time.time()
            data = json.load(gzip.open(f))['auctions']
            rel = os.path.relpath(f, raw_dir)
            obs = db.execute('INSERT INTO observation (taken_at, source, scope, file, n_listings) VALUES (?,?,?,?,?)',
                             (t, src, 'full_ah', rel, len(data))).lastrowid
            new_a, changes, drops, gaps, dups, seen = [], [], [], [], [], {}
            for a in data:
                aid, it = a['id'], a['item']
                q, tl = a['quantity'], TL[a['time_left']]
                unit = a.get('unit_price'); buy = a.get('buyout'); bid = a.get('bid')
                if kind == 'c':
                    commodity_items.add(it['id'])
                s = active.get(aid)
                if s is not None and s[8] == obs:
                    dups.append((obs, aid, canon(a)))
                    continue
                if s is None:
                    vid = V.get(it)
                    s = [it['id'], vid, unit, buy, bid, q, tl, obs, obs]
                    active[aid] = s
                    new_a.append((aid, kind, it['id'], vid, unit, buy, bid, q, tl, obs, obs))
                else:
                    if prev_obs is not None and s[8] != prev_obs:          # it was missing from some observations
                        for o in obs_order[pos[s[8]] + 1:]:
                            gaps.append((aid, o))
                    if q != s[5] or bid != s[4] or tl > s[6]:
                        changes.append((aid, obs, q, bid, tl))
                    elif tl < s[6]:
                        drops.append((obs, aid, tl))
                    s[4], s[5], s[6] = bid, q, tl
                    s[8] = obs
                seen[aid] = s
            db.executemany('INSERT INTO auction (auction_id, kind, item_id, variant_id, unit_price, buyout, bid, qty, time_left, '
                           'first_obs, last_obs) VALUES (?,?,?,?,?,?,?,?,?,?,?)', new_a)
            db.executemany('INSERT INTO auction_change VALUES (?,?,?,?,?)', changes)
            for band, col in BAND_COL.items():
                db.executemany(f'UPDATE auction SET {col}=? WHERE auction_id=?', [(o, aid) for o, aid, b in drops if b == band])
            db.executemany('INSERT OR IGNORE INTO auction_gap VALUES (?,?)', gaps)
            db.executemany('INSERT INTO auction_dup VALUES (?,?,?)', dups)
            db.executemany('UPDATE auction SET last_obs=? WHERE auction_id=?', [(obs, aid) for aid, s in seen.items() if s[7] != obs])
            item_hour(db, kind, obs, t, prev_rows, obs_time.get(prev_obs), seen, obs_time, log)
            prev_rows = {a: tuple(s) for a, s in seen.items()}
            pos[obs] = len(obs_order); obs_order.append(obs); obs_time[obs] = t; prev_obs = obs
            if len(active) > 3 * len(seen):                                   # forget auctions not seen for 60 observations
                cut = obs_order[-60] if len(obs_order) >= 60 else obs_order[0]
                active = {a: s for a, s in active.items() if s[8] >= cut}
            db.commit()
            log(f'{rel}: {len(data)} listings, {len(new_a)} new, {len(changes)} changes, {len(drops)} time drops, {len(gaps)} gaps, {len(dups)} dups, {time.time()-t0:.1f}s')
    if commodity_items:
        db.executemany('INSERT INTO item (item_id, is_commodity) VALUES (?,1) ON CONFLICT(item_id) DO UPDATE SET is_commodity=1',
                       [(i,) for i in commodity_items])
        db.commit()


def item_hour(db, kind, obs, t, prev, prev_t, cur, obs_time, log):
    """per item: price levels, quantity, and estimated units sold since the previous observation"""
    lv = collections.defaultdict(list)
    for aid, s in cur.items():
        q = s[5]
        u = s[2] if kind == 'c' else (s[3] / q if s[3] else None)
        if u:
            lv[s[0]].append((u, q))
    sold = collections.defaultdict(int)
    newq = collections.defaultdict(int)
    if prev:
        # untouched cheaper listings: a buyer always takes the cheapest commodity units first
        floor = {}
        if kind == 'c':
            for aid, s in prev.items():
                c = cur.get(aid)
                if c and c[5] == s[5]:
                    if s[0] not in floor or s[2] < floor[s[0]]:
                        floor[s[0]] = s[2]
        relist = collections.Counter((s[0], s[5]) for a, s in cur.items() if a not in prev)
        for aid, s in prev.items():
            c = cur.get(aid)
            if c:
                d = s[5] - c[5]
                if d > 0 and (s[2] or s[3]):
                    sold[s[0]] += d
                continue
            if not (s[2] or s[3]):
                continue                                  # bid-only: cannot be bought out
            if relist[(s[0], s[5])] > 0:                  # same item and quantity reappeared: cancel + repost
                relist[(s[0], s[5])] -= 1
                continue
            if kind == 'c' and s[0] in floor and s[2] > floor[s[0]] + 0.5:
                continue                                  # cancelled: a cheaper untouched listing is still there
            if s[6] == 0:
                continue                                  # SHORT: may simply have expired
            if s[6] == 1 and t - prev_t > 1800:
                continue                                  # MEDIUM and more than 30 min passed: may have expired
            sold[s[0]] += s[5]
        for aid, s in cur.items():
            if aid not in prev:
                newq[s[0]] += s[5]
    rows = []
    for i, L in lv.items():
        L.sort()
        rows.append((obs, t, i, int(L[0][0]), p10(L), sum(q for _, q in L), len(L), newq.get(i, 0), sold.get(i, 0) if prev else None))
    db.executemany('INSERT OR REPLACE INTO item_hour VALUES (?,?,?,?,?,?,?,?,?)', rows)


def rebuild(db, obs):
    """the listings of one API observation (as a list of canonical records), rebuilt from the lifecycle tables"""
    kind = 'c' if db.execute('SELECT source FROM observation WHERE obs_id=?', (obs,)).fetchone()[0] == 'api_commodities' else 'i'
    rows, drops = {}, {}
    q = ('SELECT a.auction_id, v.spec, a.unit_price, a.buyout, a.bid, a.qty, a.time_left, a.obs_long, a.obs_medium, a.obs_short '
         'FROM auction a JOIN variant v ON v.variant_id=a.variant_id WHERE a.kind=? AND a.first_obs<=? AND a.last_obs>=?')
    for aid, spec, u, b, bid, qty, tl, ol, om, osh in db.execute(q, (kind, obs, obs)):
        rows[aid] = [spec, u, b, bid, qty, tl]
        drops[aid] = [(ol, 2), (om, 1), (osh, 0)]
    ch = collections.defaultdict(list)
    for aid, o, q2, bid, tl in db.execute('SELECT c.auction_id, c.obs_id, c.qty, c.bid, c.time_left FROM auction_change c '
                                          'JOIN auction a ON a.auction_id=c.auction_id WHERE a.kind=? AND a.first_obs<=? '
                                          'AND a.last_obs>=? AND c.obs_id<=?', (kind, obs, obs, obs)):
        ch[aid].append((o, q2, bid, tl))
    for (aid,) in db.execute('SELECT auction_id FROM auction_gap WHERE obs_id=?', (obs,)):
        rows.pop(aid, None)
    out = []
    for aid, r in rows.items():
        r[4], r[3], r[5] = apply_events([r[4], r[3], r[5]], drops[aid], ch.get(aid, []), upto=obs)
        out.append(record(aid, *r))
    out += [raw for (raw,) in db.execute('SELECT raw FROM auction_dup WHERE obs_id=?', (obs,))]
    return sorted(out)


def record(aid, spec, unit, buyout, bid, qty, tl):
    a = {'id': aid, 'item': json.loads(spec), 'quantity': qty, 'time_left': TL_NAME[tl]}
    if unit is not None: a['unit_price'] = unit
    if buyout is not None: a['buyout'] = buyout
    if bid is not None: a['bid'] = bid
    return canon(a)


def verify(db, raw_dir, which='all', log=print):
    q = "SELECT obs_id, file FROM observation WHERE source LIKE 'api_%' AND verified=0 ORDER BY taken_at"
    todo = list(db.execute(q))
    if which != 'all':
        todo = todo[-int(which):]
    bad = 0
    for obs, rel in todo:
        f = os.path.join(raw_dir, rel)
        if not os.path.exists(f):
            continue
        want = sorted(canon(a) for a in json.load(gzip.open(f))['auctions'])
        got = rebuild(db, obs)
        if got == want:
            db.execute('UPDATE observation SET verified=1 WHERE obs_id=?', (obs,))
        else:
            bad += 1
            w, g = collections.Counter(want), collections.Counter(got)
            log(f'VERIFY FAIL {rel}: {sum((w - g).values())} missing or different, {sum((g - w).values())} extra; e.g. {list((w - g))[:1]} vs {list((g - w))[:1]}')
    db.commit()
    return len(todo), bad


# ------------------------------------------------------------------------------------------ in-game saved data
def load_sv(path):
    try:
        import lupa  # noqa: F401
    except ImportError:                                   # same result with the standard library only
        sys.path.insert(0, os.path.join(HERE, '..', '..', 'sync'))
        import luasv
        return luasv.load(path)['ForeverPlanDB']
    from lupa import LuaRuntime
    L = LuaRuntime(register_eval=False)
    src = open(path, encoding='utf-8', errors='replace').read()
    env = L.eval('function(src) local env = {} local f, e = load(src, "sv", "t", env) if not f then error(e) end f() return env end')(src)

    def py(o):
        if type(o).__name__ == '_LuaTable':
            d = {k: py(v) for k, v in o.items()}
            ks = list(d)
            if ks and all(isinstance(k, int) for k in ks) and sorted(ks) == list(range(1, len(ks) + 1)):
                return [d[i] for i in range(1, len(ks) + 1)]
            return d
        return o
    return py(env['ForeverPlanDB'])


def ingest_sv(db, d, log=print, activity=True):
    """activity=False: only the catalog and market data (sync/play.py merges the activity of all machines)"""
    n = collections.Counter()
    if (d.get('client') or {}).get('record') is False:    # a reader client's market data must never be mixed in
        d = {k: v for k, v in d.items() if k not in ('scans', 'shist', 'sellers', 'front')}
    if not activity:
        d = {k: v for k, v in d.items() if k not in ('sales', 'posts', 'crafts', 'wealth', 'log')}
    # catalog: items
    rows = []
    for k, v in (d.get('items') or {}).items():
        if not isinstance(v, dict):
            continue
        rows.append((int(k), v.get('n'), v.get('q'), v.get('c'), v.get('sc'), v.get('il'), v.get('rl'), v.get('st'), v.get('s')))
    db.executemany('INSERT INTO item (item_id, name, quality, class_id, subclass_id, item_level, req_level, stack, vendor_sell) '
                   'VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(item_id) DO UPDATE SET name=excluded.name, quality=excluded.quality, '
                   'class_id=excluded.class_id, subclass_id=excluded.subclass_id, item_level=excluded.item_level, '
                   'req_level=excluded.req_level, stack=excluded.stack, vendor_sell=excluded.vendor_sell', rows)
    n['item'] = len(rows)
    # vendor prices and where they were seen
    at = d.get('vendorAt') or {}
    rows = []
    for k, price in (d.get('vendor') or {}).items():
        a = at.get(k) or {}
        rows.append((int(k), price, a.get('npc'), a.get('zone'), a.get('sub'), 1 if a.get('avail', -1) == -1 else 0, a.get('t')))
        db.execute('UPDATE item SET vendor_buy=? WHERE item_id=?', (price, int(k)))
    db.executemany('INSERT OR REPLACE INTO vendor_offer VALUES (?,?,?,?,?,?,?)', rows)
    n['vendor_offer'] = len(rows)
    for tr, v in (d.get('trainer') or {}).items():
        for s in v.get('list') or []:
            db.execute('INSERT OR REPLACE INTO trainer_offer VALUES (?,?,?,?,?,?)', (tr, s.get('name'), s.get('cost'), s.get('lvl'), s.get('req'), v.get('time')))
            n['trainer_offer'] += 1
    # recipes: the game's recipe data + your learned flags
    ch = (d.get('chars') or {}).get(char_key(d), {})
    learned = {}
    for prof, p in (ch.get('recipes') or {}).items():
        for sid, r in (p.get('list') or {}).items():
            learned[int(sid)] = 1 if r.get('learned') else 0
    for sid, r in (d.get('recipeDB') or {}).items():
        sid = int(sid)
        db.execute('INSERT INTO recipe (spell_id, profession, name, out_item, yield_min, yield_max, learned) VALUES (?,?,?,?,?,?,?) '
                   'ON CONFLICT(spell_id) DO UPDATE SET profession=excluded.profession, name=excluded.name, out_item=excluded.out_item, '
                   'yield_min=excluded.yield_min, yield_max=excluded.yield_max, learned=COALESCE(excluded.learned, learned)',
                   (sid, r.get('l'), r.get('n'), r.get('o'), r.get('mn'), r.get('mx'), learned.get(sid)))
        rg = r.get('r') or []
        db.execute('DELETE FROM recipe_reagent WHERE spell_id=?', (sid,))
        db.executemany('INSERT OR REPLACE INTO recipe_reagent VALUES (?,?,?)', [(sid, rg[i], rg[i + 1]) for i in range(0, len(rg) - 1, 2)])
        n['recipe'] += 1
    # skill needed, from recipe items seen in game ("Requires Alchemy (165)")
    for iid, r in (d.get('recipeItems') or {}).items():
        nm = (r.get('n') or '')
        m = re.match(r'^(?:Recipe|Formula|Pattern|Plans|Schematic|Manual|Blueprint|Design): (.+)$', nm)
        if m and r.get('req'):
            db.execute('UPDATE recipe SET skill_needed=COALESCE(skill_needed, ?) WHERE name=? AND profession=?', (r['req'], m.group(1), r.get('prof')))
    # your activity
    for s in d.get('sales') or []:
        if (s.get('char') or CHAR).split('-')[0] != CHAR:
            continue
        kind = s.get('type') or 'seller'
        if kind == 'seller' and not s.get('money'):
            continue                                       # the mail log's duplicate records carry no money
        subj = s.get('subj') or ''
        m = re.search(r'\((\d+)\)$', subj)
        qty = int(m.group(1)) if m else 1
        name = s.get('item')
        iid = db.execute('SELECT item_id FROM item WHERE name=?', (name,)).fetchone() if name else None
        cur = db.execute('INSERT OR IGNORE INTO my_sale VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                         (s.get('t'), kind, name, iid[0] if iid else None, qty, s.get('money'), s.get('bid'), s.get('buyout'), s.get('cut'), s.get('dep'), subj))
        n['my_sale'] += cur.rowcount
    for p in d.get('posts') or []:
        cur = db.execute('INSERT OR IGNORE INTO my_post VALUES (?,?,?,?,?,?)', (p.get('t'), p.get('id'), p.get('q'), p.get('p'), p.get('dep'), p.get('d')))
        n['my_post'] += cur.rowcount
    for c in d.get('crafts') or []:
        cur = db.execute('INSERT OR IGNORE INTO my_craft VALUES (?,?,?,?,?)', (c.get('t'), c.get('t2'), c.get('sid'), c.get('out'), c.get('n')))
        n['my_craft'] += cur.rowcount
    for w in d.get('wealth') or []:
        parts = w.split('|')
        t, money = int(parts[0]), int(parts[1])
        if db.execute('INSERT OR IGNORE INTO my_money VALUES (?,?)', (t, money)).rowcount:
            n['my_money'] += 1
            if len(parts) > 3 and parts[3]:
                db.executemany('INSERT OR IGNORE INTO my_inventory VALUES (?,?,?)',
                               [(t, int(a), int(b)) for a, b in (x.split(':') for x in parts[3].split(',') if ':' in x)])
    for line in d.get('log') or []:
        m = re.match(r'^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (.*)$', line)
        if not m:
            continue
        t = int(time.mktime(time.strptime(m.group(1), '%Y-%m-%d %H:%M:%S')) - time.timezone) - 3600   # addon log is Berlin time (UTC+1)
        if db.execute('INSERT OR IGNORE INTO addon_log VALUES (?,?)', (t, m.group(2))).rowcount:
            n['addon_log'] += 1
            b = re.match(r'^buy (\d+) x(\d+) @(\d+)', m.group(2))
            if b:
                db.execute('INSERT OR IGNORE INTO my_buy VALUES (?,?,?,?,?)', (t, int(b.group(1)), int(b.group(2)), int(b.group(3)), line))
                n['my_buy'] += 1
    # in-game full scans (latest per realm/faction kept in the saved data)
    for key, sc in (d.get('scans') or {}).items():
        t = sc.get('time')
        if not t or db.execute("SELECT 1 FROM observation WHERE source='ingame_scan' AND taken_at=?", (t,)).fetchone():
            continue
        stride = sc.get('stride') or 4
        owners = sc.get('owners') or []
        obs = db.execute('INSERT INTO observation (taken_at, source, scope, file, n_listings) VALUES (?,?,?,?,?)',
                         (t, 'ingame_scan', 'full_ah', 'scans:' + key, sc.get('n'))).lastrowid
        rows = []
        for iid, e in (sc.get('items') or {}).items():
            a = e.get('a') or []
            for j in range(0, len(a) - stride + 1, stride):
                c, b, bid = a[j], a[j + 1], a[j + 2]
                oi = a[j + 3] if stride >= 5 else 0
                who = owners[oi - 1] if oi and 0 < oi <= len(owners) else None
                tl = a[j + 4] if stride >= 5 else None
                rows.append((obs, int(iid), int(b / c) if b and c else None, c, c if who == sc.get('me') else 0, None, who, bid or None, tl, None))
        db.executemany('INSERT INTO listing VALUES (?,?,?,?,?,?,?,?,?,?)', rows)
        n['ingame_scan_listings'] += len(rows)
    # in-game searches of one item: top price levels
    for iid, hist in (d.get('shist') or {}).items():
        for h in hist:
            t, rest = h.split('|', 1)
            t = int(t)
            cur = db.execute('INSERT OR IGNORE INTO observation (taken_at, source, scope, item_id, file) VALUES (?,?,?,?,?)',
                             (t, 'ingame_search', 'one_item', int(iid), 'shist'))
            if not cur.rowcount:
                continue
            obs = cur.lastrowid
            rows = []
            for part in rest.split(';'):
                f = part.split(':')
                if len(f) < 4 or not f[0]:
                    continue
                rows.append((obs, int(iid), int(f[0]), int(f[1]), int(f[2]), int(f[3]), f[4] if len(f) > 4 and f[4] else None, None, None, None))
            db.executemany('INSERT INTO listing VALUES (?,?,?,?,?,?,?,?,?,?)', rows)
            n['ingame_search'] += 1
    # other sellers
    for nm, s in (d.get('sellers') or {}).items():
        for iid, it in (s.get('items') or {}).items():
            cur = db.execute('INSERT OR IGNORE INTO seller_seen VALUES (?,?,?,?,?,?,?)', (it.get('t'), nm, int(iid), it.get('p'), it.get('q'), 0, 'sellers'))
            n['seller_seen'] += cur.rowcount
    for iid, hist in (d.get('front') or {}).items():
        for h in hist:
            for nm in (h.get('w') or '?').split(','):
                if nm and nm != '?':
                    cur = db.execute('INSERT OR IGNORE INTO seller_seen VALUES (?,?,?,?,?,?,?)', (h.get('t'), nm, int(iid), h.get('p'), h.get('q'), 1, 'front'))
                    n['seller_seen'] += cur.rowcount
    db.commit()
    log('saved data: ' + ', '.join(f'{k} {v}' for k, v in n.items()))


def ingest_recipe_sources(db, path, log=print):
    src = json.load(open(path))
    k = 0
    for name, r in src.items():
        s = re.sub(r'\s*\[CHECK:[^\]]*\]', '', r['src'])
        k += db.execute('UPDATE recipe SET skill_needed=?, source=?, source_check=? WHERE name=? AND profession=?',
                        (r['skill'], s, 1 if r.get('check') else 0, name, r['prof'])).rowcount
    db.commit()
    log(f'recipe sources: {k} of {len(src)} matched')


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('db')
    ap.add_argument('--raw')
    ap.add_argument('--sv')
    ap.add_argument('--recipes')
    ap.add_argument('--verify')
    a = ap.parse_args()
    db = connect(a.db)
    if a.raw:
        ingest_api(db, a.raw)
    if a.sv:
        ingest_sv(db, load_sv(a.sv))
    if a.recipes:
        ingest_recipe_sources(db, a.recipes)
    if a.verify and a.raw:
        n, bad = verify(db, a.raw, a.verify)
        print(f'verify: {n - bad} of {n} snapshots rebuilt exactly')
