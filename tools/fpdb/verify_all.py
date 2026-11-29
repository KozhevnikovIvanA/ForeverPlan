import sys, time, fpdb
db = fpdb.connect(sys.argv[1])
t0 = time.time()
db.execute('CREATE INDEX IF NOT EXISTS tmp_life ON auction (kind, first_obs, last_obs)')
db.execute('CREATE INDEX IF NOT EXISTS tmp_gap ON auction_gap (obs_id)')
n, bad = fpdb.verify(db, sys.argv[2], 'all')
db.execute('DROP INDEX tmp_life'); db.execute('DROP INDEX tmp_gap'); db.commit()
print(f'verify: {n - bad} of {n} snapshots rebuilt exactly, {time.time()-t0:.0f}s')
