"""The shared play database: what you did on each machine, merged into one history.

Every machine's records are kept as that machine reported them (table rec). The merged view is worked out from them,
so a rule can be improved later without losing anything.

The same auction mail can be read on both machines. Its arrival time is worked out from "days left", so the copies are
a few seconds apart (up to 9 s in real data), and the gold is 0 if it had already been taken. So copies are grouped by
subject and bid within MAIL_TOL seconds, and a group counts as many mails as one machine saw at most with one gold value.
"""
import calendar, collections, json, re, sqlite3, time

import luasv

MAIL_TOL = 45
EXPORT_DAYS = 45
SETTINGS = ('trade', 'mixw', 'prod', 'builder', 'watch')      # stamped in the addon (Sync.lua)
SCHEMA = """
CREATE TABLE IF NOT EXISTS rec (           -- one record from one machine
  client TEXT NOT NULL, kind TEXT NOT NULL, k TEXT NOT NULL, t INTEGER NOT NULL, body TEXT NOT NULL,
  PRIMARY KEY (client, kind, k)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS rec_kind ON rec (kind, t);
CREATE TABLE IF NOT EXISTS state (         -- latest value of things that are replaced, not added to
  client TEXT NOT NULL, k TEXT NOT NULL, t INTEGER NOT NULL, body TEXT NOT NULL, PRIMARY KEY (client, k)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS push (client TEXT NOT NULL, t INTEGER NOT NULL, bytes INTEGER, sha TEXT, added INTEGER, version TEXT);
CREATE TABLE IF NOT EXISTS client (client TEXT PRIMARY KEY, seen INTEGER, info TEXT);
"""


def connect(path):
    db = sqlite3.connect(path, timeout=60)
    db.execute('PRAGMA journal_mode=WAL')
    db.executescript(SCHEMA)
    return db


def J(x):
    return json.dumps(x, sort_keys=True, separators=(',', ':'), ensure_ascii=False)


def first_name(char):
    return str(char or '?').split('-')[0]


def tape(d, k):
    """a tape as a list, whether it is packed for saving ("_pk_log") or not"""
    s = d.get('_pk_' + k)
    if isinstance(s, str):
        return s.split('\x01')
    v = d.get(k)
    return v if isinstance(v, list) else []


# ------------------------------------------------------------------------------------------ in: one machine's saved data
def ingest(db, client, d, now=None, tz=0):
    """add what is new in one ForeverPlanDB; returns how many records were new.
    tz: that machine's UTC offset in seconds (the addon log has local times)"""
    now = int(now or time.time())
    rows = []

    def add(kind, key, t, body):
        if isinstance(t, (int, float)) and t > 0:
            rows.append((client, kind, key, int(t), J(body)))

    own = lambda L: [x for x in (v for _, v in luasv.items(L)) if isinstance(x, dict) and not x.get('src')]
    seen = collections.Counter()
    for s in own(d.get('sales')):
        body = {k: s.get(k) for k in ('t', 'subj', 'type', 'item', 'money', 'bid', 'buyout', 'cut', 'dep') if s.get(k) is not None}
        body['char'] = first_name(s.get('char'))
        base = '%s|%s|%s|%s' % (s.get('t'), s.get('subj'), s.get('bid'), s.get('money'))
        seen[base] += 1
        add('mail', '%s|%d' % (base, seen[base]), s.get('t'), body)
    for p in own(d.get('posts')):
        base = '%s|%s|%s|%s' % (p.get('t'), p.get('id'), p.get('q'), p.get('p'))
        seen['p' + base] += 1
        add('post', '%s|%d' % (base, seen['p' + base]), p.get('t'), p)
    for c in own(d.get('crafts')):
        add('craft', '%s|%s' % (c.get('t'), c.get('sid')), c.get('t'), c)
    for _, w in luasv.items(d.get('wealth')):
        t = str(w).split('|')[0]
        if t.isdigit():
            add('wealth', t, int(t), w)
    for line in tape(d, 'log'):
        m = re.match(r'(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) ', str(line))
        if m:
            add('log', line, calendar.timegm(time.strptime(m.group(1), '%Y-%m-%d %H:%M:%S')) - tz, line)
    before = db.total_changes
    # a craft batch grows and a post gets its deposit a moment later, so an existing record is updated when it changed
    db.executemany('INSERT INTO rec VALUES (?,?,?,?,?) ON CONFLICT(client, kind, k) DO UPDATE SET body=excluded.body '
                   'WHERE body<>excluded.body', rows)
    added = db.total_changes - before

    def state(k, t, body):
        db.execute('INSERT INTO state VALUES (?,?,?,?) ON CONFLICT(client, k) DO UPDATE SET t=excluded.t, body=excluded.body '
                   'WHERE excluded.t>=t', (client, k, int(t or 0), J(luasv_keys(body))))

    for key, c in luasv.items(d.get('chars')):
        if not isinstance(c, dict):
            continue
        nm = first_name(key)
        for prof, p in luasv.items(c.get('recipes')):
            if isinstance(p, dict) and p.get('list') and p.get('time'):
                state('recipes|%s|%s' % (nm, prof), p['time'], p)
        if c.get('bank') and c.get('bankTime'):
            state('bank|%s' % nm, c['bankTime'], c['bank'])
        if c.get('time') and c.get('money'):
            state('char|%s' % nm, c['time'], {k: c.get(k) for k in ('money', 'level', 'skills', 'stats', 'equip', 'favor')})
    for key in ('dep', 'postTie'):
        for i, v in luasv.items(d.get(key)):
            if isinstance(v, dict) and v.get('t'):
                state('%s|%s' % (key, i), v['t'], v)
    sy = d.get('sync') if isinstance(d.get('sync'), dict) else {}
    for k in SETTINGS:
        v = (sy.get('out') or {}).get(k) if isinstance(sy.get('out'), dict) else None
        t = (sy.get('t') or {}).get(k) if isinstance(sy.get('t'), dict) else None
        if v is not None and t:
            state('set|' + k, t, v)
    db.commit()
    return added


def luasv_keys(v):
    """JSON turns number keys into text: mark them so that untag() can turn them back"""
    if isinstance(v, dict):
        return {('#%d' % k if type(k) is int else k): luasv_keys(x) for k, x in v.items()}
    if isinstance(v, list):
        return [luasv_keys(x) for x in v]
    return v


def untag(v):
    if isinstance(v, dict):
        return {(int(k[1:]) if re.fullmatch(r'#-?\d+', k) else k): untag(x) for k, x in v.items()}
    if isinstance(v, list):
        return [untag(x) for x in v]
    return v


# ------------------------------------------------------------------------------------------ merged view
def mails(db, since=0):
    """merged auction mails: [{t, subj, ..., c = how many identical mails, have = {client: count}}] oldest first"""
    groups = collections.defaultdict(list)
    for client, body in db.execute("SELECT client, body FROM rec WHERE kind='mail' AND t>=? ORDER BY t", (since,)):
        b = json.loads(body)
        groups[(b.get('subj'), b.get('bid'), b.get('char'))].append((b['t'], client, b))
    out = []
    for g in groups.values():
        g.sort(key=lambda x: x[0])
        cl = []
        for r in g + [None]:
            if cl and (r is None or r[0] - cl[0][0] > MAIL_TOL):
                per = collections.Counter((c, b.get('money') or 0) for _, c, b in cl)
                have = collections.defaultdict(int)
                for (c, _), n in per.items():
                    have[c] = max(have[c], n)
                best = dict(max((b for _, _, b in cl), key=lambda b: b.get('money') or 0))
                best['c'], best['have'] = max(have.values()), dict(have)
                out.append(best)
                cl = []
            if r:
                cl.append(r)
    out.sort(key=lambda b: (b['t'], b.get('subj') or ''))
    return out


def others(db, client, kind, since):
    """records of one kind that only other machines have (posts and crafts happen on one machine)"""
    return [dict(json.loads(body), src=c) for c, body in
            db.execute('SELECT client, body FROM rec WHERE kind=? AND client<>? AND t>=? ORDER BY t', (kind, client, since))]


def newest(db, client, prefix):
    """{key: (t, value)} for state that another machine has newer than this one"""
    best, mine = {}, {}
    for c, k, t, body in db.execute('SELECT client, k, t, body FROM state WHERE k>=? AND k<?', (prefix, prefix + '\uffff')):
        if c == client:
            mine[k] = t
        elif k not in best or t > best[k][0]:
            best[k] = (t, body)
    return {k[len(prefix):]: (t, untag(json.loads(b))) for k, (t, b) in best.items() if t > mine.get(k, 0)}


def export(db, client, now=None):
    """SyncData.lua for one machine: what the other machines know and this one does not"""
    since = int(now or time.time()) - EXPORT_DAYS * 86400
    sales = []
    for m in mails(db, since):
        have = m.pop('have')
        if have.get(client, 0) < m['c']:
            m['src'] = next(c for c in sorted(have, key=lambda c: -have[c]) if c != client)
            sales.append(m)
    made = db.execute('SELECT MAX(t) FROM push WHERE client<>?', (client,)).fetchone()[0]
    data = {'v': 1, 'to': client, 't': made, 'sales': sales, 'posts': others(db, client, 'post', since), 'crafts': others(db, client, 'craft', since)}
    for key in ('dep', 'postTie'):
        data[key] = {int(i): v for i, (t, v) in newest(db, client, key + '|').items() if i.lstrip('-').isdigit()}
    data['set'] = {k: {'t': t, 'v': v} for k, (t, v) in newest(db, client, 'set|').items()}
    chars = collections.defaultdict(lambda: {'recipes': {}})
    for k, (t, v) in newest(db, client, 'recipes|').items():
        nm, prof = k.split('|', 1)
        chars[nm]['recipes'][prof] = v
    for nm, (t, v) in newest(db, client, 'bank|').items():
        chars[nm]['bank'], chars[nm]['bankTime'] = v, t
    data['chars'] = dict(chars)
    head = '-- Written by the ForeverPlan sync (sync/README.md): what your other machine recorded. Do not edit.\n'
    return head + 'ForeverPlan_Sync = ' + luasv.dumps(data) + '\n'


def fill_activity(db, fp):
    """rebuild the my_* tables of the auction database from the merged history"""
    names = dict(fp.execute('SELECT name, MIN(item_id) FROM item WHERE name IS NOT NULL GROUP BY name'))
    for t in ('my_sale', 'my_post', 'my_craft', 'my_money', 'my_inventory', 'my_buy', 'addon_log'):
        fp.execute('DELETE FROM ' + t)
    n = collections.Counter()
    for m in mails(db):
        subj = m.get('subj') or ''
        if m.get('type') not in ('seller', 'buyer'):
            continue
        q = re.search(r'\((\d+)\)$', subj)
        money = m.get('money') or 0
        if m['type'] == 'seller' and not money:       # gold already taken when the mail was read
            money = max(0, (m.get('bid') or 0) - (m.get('cut') or 0) + (m.get('dep') or 0))
        for i in range(m['c']):                        # identical mails: one second apart, so that each one is kept
            t = m['t'] + i
            while not fp.execute('INSERT OR IGNORE INTO my_sale VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                                 (t, m['type'], m.get('item'), names.get(m.get('item')), int(q.group(1)) if q else 1, money,
                                  m.get('bid'), m.get('buyout'), m.get('cut'), m.get('dep'), subj)).rowcount:
                t += 1
            n['my_sale'] += 1
    for kind, t, body in db.execute("SELECT kind, t, body FROM rec WHERE kind IN ('post','craft','wealth','log')"):
        b = json.loads(body)
        if kind == 'log':
            fp.execute('INSERT OR IGNORE INTO addon_log VALUES (?,?)', (t, b[20:]))
            m = re.match(r'buy (\d+) x(\d+) @(\d+)', b[20:])
            if m:
                fp.execute('INSERT OR IGNORE INTO my_buy VALUES (?,?,?,?,?)', (t, int(m.group(1)), int(m.group(2)), int(m.group(3)), b))
        elif kind == 'post':
            fp.execute('INSERT OR IGNORE INTO my_post VALUES (?,?,?,?,?,?)', (b.get('t'), b.get('id'), b.get('q'), b.get('p'), b.get('dep'), b.get('d')))
        elif kind == 'craft':
            fp.execute('INSERT OR IGNORE INTO my_craft VALUES (?,?,?,?,?)', (b.get('t'), b.get('t2'), b.get('sid'), b.get('out'), b.get('n')))
        else:
            p = b.split('|')
            fp.execute('INSERT OR IGNORE INTO my_money VALUES (?,?)', (int(p[0]), int(p[1])))
            if len(p) > 3:
                fp.executemany('INSERT OR IGNORE INTO my_inventory VALUES (?,?,?)',
                               [(int(p[0]), int(x), int(y)) for x, y in (z.split(':') for z in p[3].split(',') if ':' in z)])
        n[kind] += 1
    fp.commit()
    return dict(n)
