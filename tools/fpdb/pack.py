"""Packs finished auctions of fp.sqlite: the same data in about an eighth of the space, still inside SQLite.

Auctions first seen on one day are sorted by item and stored as compressed columns, 20,000 to a block. Hourly prices are
packed the same way, a month later. Every block is read back and compared before the plain rows are removed.
Changes, gaps and observations stay in their plain tables.

usage:  python3 pack.py DB                                pack every day that is due
        python3 pack.py DB --verify RAW_DIR [--max N]     rebuild the downloads of N packed days and compare them with the files
        python3 pack.py DB --item ID [--days N]           print every auction of an item, packed or not (CSV)
"""
import argparse, array, collections, gzip, itertools, json, os, sqlite3, sys, time, zlib

import fpdb

AUCTION_DAYS, HOUR_DAYS, BLOCK = 7, 30, 20000
COLS = ('auction_id', 'item_id', 'variant_id', 'unit_price', 'buyout', 'bid', 'qty', 'time_left', 'first_obs', 'last_obs',
        'obs_long', 'obs_medium', 'obs_short')
HOUR = ('item_id', 'obs_id', 'taken_at', 'min_price', 'p10', 'qty', 'n_listings', 'new_qty', 'sold_est')
SCHEMA = """
CREATE TABLE IF NOT EXISTS auction_pack (day INTEGER, kind TEXT, item_from INTEGER, item_to INTEGER, obs_from INTEGER, obs_to INTEGER, n INTEGER, data BLOB);
CREATE INDEX IF NOT EXISTS auction_pack_day ON auction_pack (day, kind, item_from);
CREATE TABLE IF NOT EXISTS hour_pack (day INTEGER, item_from INTEGER, item_to INTEGER, n INTEGER, data BLOB);
CREATE INDEX IF NOT EXISTS hour_pack_day ON hour_pack (day, item_from);
CREATE TABLE IF NOT EXISTS variant_pack (id_from INTEGER, id_to INTEGER, n INTEGER, data BLOB);
"""


# ------------------------------------------------------------------------------------------ one block
def column(v):
    """integers -> bytes: the values or their differences, whichever is smaller, split into byte planes and compressed"""
    best = None
    for tag, seq in ((0, v), (1, [b - a for a, b in zip([0] + v[:-1], v)])):
        z = array.array('Q', [x << 1 if x >= 0 else (-x << 1) - 1 for x in seq])
        if sys.byteorder == 'big':
            z.byteswap()
        w, b = max(1, (max(z).bit_length() + 7) // 8), z.tobytes()
        c = bytes([tag, w]) + zlib.compress(b''.join(b[i::8] for i in range(w)), 9)
        if best is None or len(c) < len(best):
            best = c
    return best


def uncolumn(b, n):
    tag, w, p = b[0], b[1], zlib.decompress(b[2:])
    o = bytearray(8 * n)
    for i in range(w):
        o[i::8] = p[i * n:(i + 1) * n]
    z = array.array('Q')
    z.frombytes(bytes(o))
    if sys.byteorder == 'big':
        z.byteswap()
    v = [-((x + 1) >> 1) if x & 1 else x >> 1 for x in z]
    return list(itertools.accumulate(v)) if tag else v


def encode(rows, base=None, rel=()):
    """rows of integers or None -> one blob; the columns in rel are stored relative to column base"""
    cols = []
    for i, v in enumerate(zip(*rows)):
        if i in rel:
            v = [None if x is None else x - r[base] for x, r in zip(v, rows)]
        cols.append(column([0 if x is None else x + 1 if x >= 0 else x for x in v]))
    return b''.join(len(c).to_bytes(4, 'little') + c for c in cols)


def decode(blob, n, base=None, rel=()):
    cols, k = [], 0
    while k < len(blob):
        m = int.from_bytes(blob[k:k + 4], 'little')
        cols.append([None if x == 0 else x - 1 if x > 0 else x for x in uncolumn(blob[k + 4:k + 4 + m], n)])
        k += 4 + m
    for i in rel:
        cols[i] = [None if x is None else x + b for x, b in zip(cols[i], cols[base])]
    return list(zip(*cols))


AUCTION = {'base': 8, 'rel': (9, 10, 11, 12)}


# ------------------------------------------------------------------------------------------ packing
def obs_of_day(db, day):
    return [r[0] for r in db.execute("SELECT obs_id FROM observation WHERE source LIKE 'api_%' AND taken_at>=? AND taken_at<?", (day * 86400, (day + 1) * 86400))]


def pack_auctions(db, day):
    """one day of auctions, if all of them are over. Returns how many were packed."""
    obs, total = obs_of_day(db, day), 0
    if not obs:
        return 0
    in_day = 'first_obs IN (%s)' % ','.join(map(str, obs))
    # an auction can miss from some snapshots and come back, so stay clear of what fpdb still treats as active
    for kind, src in (('c', 'api_commodities'), ('i', 'api_items')):
        recent = [r[0] for r in db.execute('SELECT obs_id FROM observation WHERE source=? ORDER BY taken_at DESC LIMIT 61', (src,))]
        last = db.execute('SELECT MAX(last_obs) FROM auction WHERE kind=? AND ' + in_day, (kind,)).fetchone()[0]
        if last is not None and recent and last >= min(recent):
            return 0
    with db:
        for kind in ('c', 'i'):
            rows = db.execute('SELECT %s FROM auction WHERE kind=? AND %s ORDER BY item_id, variant_id, first_obs, unit_price, buyout, qty, auction_id'
                              % (','.join(COLS), in_day), (kind,)).fetchall()
            for k in range(0, len(rows), BLOCK):
                r = rows[k:k + BLOCK]
                blob = encode(r, **AUCTION)
                if decode(blob, len(r), **AUCTION) != r:
                    raise RuntimeError('day %d, block %d did not read back the same' % (day, k // BLOCK))
                db.execute('INSERT INTO auction_pack VALUES (?,?,?,?,?,?,?,?)',
                           (day, kind, r[0][1], r[-1][1], min(x[8] for x in r), max(x[9] for x in r), len(r), blob))
            total += len(rows)
        gone = db.execute('DELETE FROM auction WHERE ' + in_day).rowcount
        if gone != total:
            raise RuntimeError('day %d: %d auctions packed, %d removed' % (day, total, gone))
    return total


def pack_hours(db, day):
    with db:
        rows = db.execute('SELECT %s FROM item_hour WHERE taken_at>=? AND taken_at<? ORDER BY item_id, obs_id' % ','.join(HOUR),
                          (day * 86400, (day + 1) * 86400)).fetchall()
        for k in range(0, len(rows), BLOCK):
            r = rows[k:k + BLOCK]
            blob = encode(r)
            if decode(blob, len(r)) != r:
                raise RuntimeError('hourly prices of day %d did not read back the same' % day)
            db.execute('INSERT INTO hour_pack VALUES (?,?,?,?,?)', (day, r[0][0], r[-1][0], len(r), blob))
        db.execute('DELETE FROM item_hour WHERE taken_at>=? AND taken_at<?', (day * 86400, (day + 1) * 86400))
    return len(rows)


def pack_variants(db):
    """item descriptions that no plain auction uses any more. If one comes back it simply gets a new number."""
    with db:
        # the highest number stays, because SQLite would give it out again
        rows = db.execute('SELECT variant_id, item_id, spec FROM variant WHERE variant_id NOT IN (SELECT variant_id FROM auction) '
                          'AND variant_id < (SELECT MAX(variant_id) FROM variant) ORDER BY variant_id').fetchall()
        for k in range(0, len(rows), BLOCK):
            r = rows[k:k + BLOCK]
            blob = zlib.compress(json.dumps(r, separators=(',', ':')).encode(), 9)
            if [tuple(x) for x in json.loads(zlib.decompress(blob))] != r:
                raise RuntimeError('item descriptions did not read back the same')
            db.execute('INSERT INTO variant_pack VALUES (?,?,?,?)', (r[0][0], r[-1][0], len(r), blob))
            db.executemany('DELETE FROM variant WHERE variant_id=?', [(x[0],) for x in r])
    return len(rows)


def pack(db, now=None, log=print):
    """pack every day that is due; oldest first"""
    db.executescript(SCHEMA)
    today, n, h = int(now or time.time()) // 86400, 0, 0
    first = db.execute("SELECT MIN(taken_at) FROM observation o WHERE source LIKE 'api_%' AND EXISTS (SELECT 1 FROM item_hour i WHERE i.obs_id=o.obs_id)").fetchone()[0]
    done = db.execute('SELECT MAX(day) FROM auction_pack').fetchone()[0]
    start = db.execute("SELECT MIN(taken_at) FROM observation WHERE source LIKE 'api_%'").fetchone()[0]
    if start is None:
        return 0
    for day in range(start // 86400 if done is None else done + 1, today - AUCTION_DAYS):
        t0, k = time.time(), pack_auctions(db, day)
        if not k and obs_of_day(db, day):
            break                                             # not all over yet: later days wait too
        n += k
        log('%s: %d auctions packed in %.0f s' % (time.strftime('%Y-%m-%d', time.gmtime(day * 86400)), k, time.time() - t0))
    if first is not None:
        for day in range(first // 86400, today - HOUR_DAYS):
            h += pack_hours(db, day)
    if n:
        v = pack_variants(db)
        log('%d auctions, %d hourly prices and %d item descriptions packed' % (n, h, v))
        free, pages = db.execute('PRAGMA freelist_count').fetchone()[0], db.execute('PRAGMA page_count').fetchone()[0]
        if free > pages / 2 and free > 25000:                 # give the space of the first big run back
            db.execute('VACUUM')
            db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    return n


# ------------------------------------------------------------------------------------------ reading
def has_packs(db):
    return bool(db.execute("SELECT 1 FROM sqlite_master WHERE name='auction_pack'").fetchone())


def item_auctions(db, item_id, since=0):
    """every auction of one item first seen since then (epoch seconds), oldest first: tuples in the order of COLS"""
    rows = db.execute('SELECT %s FROM auction WHERE item_id=? AND first_obs IN (SELECT obs_id FROM observation WHERE taken_at>=?)' % ','.join(COLS), (item_id, since)).fetchall()
    if has_packs(db):
        ok = {r[0] for r in db.execute('SELECT obs_id FROM observation WHERE taken_at>=?', (since,))}
        for n, b in db.execute('SELECT n, data FROM auction_pack WHERE day>=? AND item_from<=? AND item_to>=?', (since // 86400, item_id, item_id)):
            rows += [r for r in decode(b, n, **AUCTION) if r[1] == item_id and r[8] in ok]
    return sorted(rows, key=lambda r: (r[8], r[0]))


def item_hours(db, item_id, since=0):
    """hourly prices of one item, oldest first: tuples in the order of HOUR"""
    rows = db.execute('SELECT %s FROM item_hour WHERE item_id=? AND taken_at>=?' % ','.join(HOUR), (item_id, since)).fetchall()
    if has_packs(db):
        for n, b in db.execute('SELECT n, data FROM hour_pack WHERE day>=? AND item_from<=? AND item_to>=?', (since // 86400, item_id, item_id)):
            rows += [r for r in decode(b, n) if r[0] == item_id and r[2] >= since]
    return sorted(rows, key=lambda r: r[2])


def unpacked(path, obs):
    """a second connection in which the tables auction and variant hold everything listed in these observations"""
    db = sqlite3.connect(path, timeout=60)
    lo, hi = min(obs), max(obs)
    db.execute('CREATE TEMP TABLE auction AS SELECT * FROM main.auction WHERE first_obs<=? AND last_obs>=?', (hi, lo))
    names = [r[1] for r in db.execute('PRAGMA temp.table_info(auction)')]
    pos = [COLS.index(c) if c != 'kind' else -1 for c in names]
    for kind, n, b in db.execute('SELECT kind, n, data FROM auction_pack WHERE obs_from<=? AND obs_to>=?', (hi, lo)).fetchall():
        db.executemany('INSERT INTO temp.auction VALUES (%s)' % ','.join('?' * len(names)),
                       ([kind if i < 0 else r[i] for i in pos] for r in decode(b, n, **AUCTION) if r[8] <= hi and r[9] >= lo))
    db.execute('CREATE INDEX temp.a_id ON auction (auction_id)')
    db.execute('CREATE INDEX temp.a_life ON auction (kind, first_obs, last_obs)')
    db.execute('CREATE TEMP TABLE variant (variant_id INTEGER PRIMARY KEY, item_id INTEGER, spec TEXT)')
    db.execute('INSERT INTO temp.variant SELECT * FROM main.variant')
    want = {r[0] for r in db.execute('SELECT DISTINCT variant_id FROM temp.auction')}
    for (b,) in db.execute('SELECT data FROM main.variant_pack').fetchall():
        db.executemany('INSERT INTO temp.variant VALUES (?,?,?)', (r for r in json.loads(zlib.decompress(b)) if r[0] in want))
    db.commit()
    return db


def verify(db, path, raw_dir, days=1, log=print):
    """rebuild the downloads of the oldest unchecked packed days and compare them with the files; a match sets verified=2"""
    n = bad = 0
    last = db.execute('SELECT MAX(day) FROM auction_pack').fetchone()[0] if has_packs(db) else None
    if last is None:
        return n, bad
    todo = collections.defaultdict(list)
    for obs, t, rel in db.execute("SELECT obs_id, taken_at, file FROM observation WHERE source LIKE 'api_%' AND verified IN (0,1) AND taken_at<? ORDER BY taken_at",
                                  ((last + 1) * 86400,)):
        if os.path.exists(os.path.join(raw_dir, rel)):
            todo[t // 86400].append((obs, rel))
    for day in sorted(todo)[:days]:
        u, good = unpacked(path, [o for o, _ in todo[day]]), []
        for obs, rel in todo[day]:
            with gzip.open(os.path.join(raw_dir, rel)) as f:
                want = sorted(fpdb.canon(a) for a in json.load(f)['auctions'])
            n += 1
            if fpdb.rebuild(u, obs) == want:
                good.append(obs)
            else:
                bad += 1
                log('NOT THE SAME: ' + rel)
        u.close()
        with db:
            db.executemany('UPDATE observation SET verified=2 WHERE obs_id=?', [(o,) for o in good])
            db.executemany('UPDATE observation SET verified=-1 WHERE obs_id=?', [(o,) for o, _ in todo[day] if o not in good])
    return n, bad


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('db')
    ap.add_argument('--verify', metavar='RAW_DIR')
    ap.add_argument('--max', type=int, default=1)
    ap.add_argument('--item', type=int)
    ap.add_argument('--days', type=int, default=36500)
    a = ap.parse_args()
    db = fpdb.connect(a.db)
    if a.item:
        t = dict(db.execute('SELECT obs_id, taken_at FROM observation'))
        when = lambda o: time.strftime('%Y-%m-%d %H:%M', time.gmtime(t[o])) if o else ''
        print('auction_id,unit_price,buyout,bid,qty,first_seen_utc,last_seen_utc')
        for r in item_auctions(db, a.item, max(0, int(time.time()) - a.days * 86400)):
            print(','.join('' if x is None else str(x) for x in (r[0], r[3], r[4], r[5], r[6], when(r[8]), when(r[9]))))
    elif a.verify:
        n, bad = verify(db, a.db, a.verify, a.max)
        print('%d of %d downloads rebuilt exactly from the packed data' % (n - bad, n))
        sys.exit(bad > 0)
    else:
        pack(db)


if __name__ == '__main__':
    main()
