"""python3 sync/tests/test_pack.py : three weeks of made-up auctions go in, get packed, checked and tidied up; nothing may change"""
import gzip, json, os, random, shutil, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path[:0] = [os.path.join(ROOT, 'sync'), os.path.join(ROOT, 'tools', 'fpdb')]
TMP = tempfile.mkdtemp(prefix='fppack')
os.environ['FP_DATA'] = TMP + '/mini'
import fp_mini, fpdb, pack

random.seed(4)
now = int(time.time())
start = now - 21 * 86400
live, ids = {}, 1000


def auction(kind, t):
    global ids
    ids += random.randint(1, 9)
    a = {'id': ids, 'item': {'id': random.randint(1, 40)}, 'quantity': random.randint(1, 20), 'time_left': 'VERY_LONG'}
    if kind == 'commodities':
        a['unit_price'] = random.randint(1, 10 ** 6)
    else:
        a['item']['bonus_lists'] = [random.randint(1, 60)]
        if random.random() < .8: a['buyout'] = random.randint(1, 10 ** 9)
        if random.random() < .5: a['bid'] = random.randint(1, 10 ** 9)
    return [a, t + random.randint(1, 47) * 3600]


hour = start
while hour < now:
    stamp = time.strftime('%Y%m%d-%H%M%S', time.gmtime(hour))
    for key in ('commodities', 'items', 'neutral_commodities', 'neutral_items'):
        L = live.setdefault(key, [])
        L[:] = [x for x in L if x[1] > hour] + [auction(key.split('_')[-1], hour) for _ in range(6)]
        for a, end in L:
            left = end - hour
            a['time_left'] = 'SHORT' if left < 1800 else 'MEDIUM' if left < 7200 else 'LONG' if left < 43200 else 'VERY_LONG'
            if random.random() < .05 and a['quantity'] > 1: a['quantity'] -= 1
        shown = [a for a, _ in L if random.random() > .01]                      # now and then one is missing
        if random.random() < .1: shown.append(shown[0])                         # or listed twice
        f = '%s/mini/raw/%s/%s_%s.json.gz' % (TMP, stamp[:8], key, stamp)
        os.makedirs(os.path.dirname(f), exist_ok=True)
        with gzip.open(f, 'wt') as h: json.dump({'auctions': shown}, h)
    hour += 3600

mini = fp_mini.Mini()
assert mini.ingest_market() == 'ok'
names = mini.raw_names()
dbs = [fp_mini.p('db', n) for n in ('fp.sqlite', 'neutral.sqlite')]


def everything():
    out = []
    for f in dbs:
        db = fpdb.connect(f)
        spec = dict(db.execute('SELECT variant_id, spec FROM variant'))
        if pack.has_packs(db):
            import zlib
            for (b,) in db.execute('SELECT data FROM variant_pack'): spec.update((r[0], r[2]) for r in json.loads(zlib.decompress(b)))
        for i in range(1, 41):
            a = pack.item_auctions(db, i)
            out.append(([r[:2] + (spec[r[2]],) + r[3:] for r in a], pack.item_hours(db, i)))
        db.close()
    return out


before = everything()
mini.tidy(); assert everything() == before and mini.raw_names() == names               # off unless config.json says so
pack_size = lambda f, t: fpdb.connect(f).execute('SELECT COUNT(*) FROM ' + t).fetchone()[0]
json.dump({'pack': True}, open(fp_mini.p('config.json'), 'w'))
for _ in range(16): mini.tidy()                                                         # one day of downloads is checked each time
assert everything() == before and mini.raw_names() == names                             # packed, nothing deleted
for f in dbs:
    db = fpdb.connect(f)
    left, packed = db.execute('SELECT COUNT(*) FROM auction').fetchone()[0], db.execute('SELECT SUM(n) FROM auction_pack').fetchone()[0]
    ok, bad = (db.execute('SELECT COUNT(*) FROM observation WHERE verified=?', (v,)).fetchone()[0] for v in (2, -1))
    assert packed > left and ok > 12 * 48 and not bad, (left, packed, ok, bad)
    db.close()
json.dump({'pack': True, 'keep_raw_days': 14}, open(fp_mini.p('config.json'), 'w'))
mini.tidy()
gone = set(names) - set(mini.raw_names())
assert gone and all(fpdb.file_time(n) <= now - 14 * 86400 for n in gone)
assert mini.known_raw() == names and everything() == before                             # the PC must not send them again
# a packed database takes new snapshots, and leaves out one that turns up late
f = fp_mini.p('raw', time.strftime('%Y%m%d', time.gmtime(now + 60)), 'items_%s.json.gz' % time.strftime('%Y%m%d-%H%M%S', time.gmtime(now + 60)))
os.makedirs(os.path.dirname(f), exist_ok=True)
with gzip.open(f, 'wt') as h: json.dump({'auctions': [a for a, _ in live['items']] + [auction('items', now)[0]]}, h)
shutil.copy(f, fp_mini.p('raw', sorted(os.listdir(fp_mini.p('raw')))[0], 'items_%s.json.gz' % time.strftime('%Y%m%d-%H%M%S', time.gmtime(start + 1800))))
n = pack_size(dbs[0], 'observation')
assert mini.ingest_market() == 'ok' and pack_size(dbs[0], 'observation') == n + 1
# a download that doesn't match is reported and never deleted
db = fpdb.connect(dbs[0])
db.execute("UPDATE observation SET verified=0 WHERE file IN (SELECT file FROM observation WHERE verified=2 ORDER BY taken_at DESC LIMIT 1)")
rel = db.execute('SELECT file FROM observation WHERE verified=0 AND source LIKE \'api_%\' ORDER BY taken_at LIMIT 1').fetchone()[0]
db.commit(); db.close()
with gzip.open(fp_mini.p('raw', rel), 'wt') as h: json.dump({'auctions': []}, h)
try:
    mini.tidy(); raise SystemExit('a wrong download went unnoticed')
except RuntimeError as e:
    assert 'NOT THE SAME' in str(e) or 'packing' in str(e)
db = fpdb.connect(dbs[0]); assert db.execute('SELECT verified FROM observation WHERE file=?', (rel,)).fetchone()[0] == -1; db.close()
shutil.rmtree(TMP)
print('pack: ok')
