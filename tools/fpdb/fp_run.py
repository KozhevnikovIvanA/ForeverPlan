"""One command: add new data to the database, check it, rebuild Market.lua and write the market report.

usage: python3 fp_run.py --db fp.sqlite --raw RAW_DIR --sv ForeverPlan.lua --recipes recipes.json
                         --plan Plan.lua --market-out Market.lua --report-out report.md
"""
import argparse, json, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fpdb, market_lua, report

ap = argparse.ArgumentParser()
for k in ('db', 'raw', 'sv', 'recipes', 'plan', 'market-out', 'report-out'):
    ap.add_argument('--' + k)
ap.add_argument('--skills', default='{"Alchemy":225,"Cooking":225,"First Aid":215}')
a = ap.parse_args()
t0 = time.time()
db = fpdb.connect(a.db)
if a.raw:
    fpdb.ingest_api(db, a.raw, log=lambda m: None)
    db.execute('CREATE INDEX IF NOT EXISTS tmp_life ON auction (kind, first_obs, last_obs)')
    db.execute('CREATE INDEX IF NOT EXISTS tmp_gap ON auction_gap (obs_id)')
    n, bad = fpdb.verify(db, a.raw, 'all')
    db.execute('DROP INDEX tmp_life'); db.execute('DROP INDEX tmp_gap'); db.commit()
    print(f'snapshots checked: {n - bad} of {n} rebuilt exactly' + (' — SEE FAILURES ABOVE' if bad else ''))
if a.sv:
    d = fpdb.load_sv(a.sv)
    fpdb.ingest_sv(db, d)
    sk = {p: v[0] for p, v in ((d.get('chars') or {}).get(fpdb.char_key(d), {}).get('skills') or {}).items() if isinstance(v, list)}
    if sk:
        a.skills = json.dumps(sk)
if a.recipes:
    fpdb.ingest_recipe_sources(db, a.recipes)
if a.plan and a.market_out:
    n, cap = market_lua.build(db, a.plan, a.market_out)
    print(f'Market.lua: {n} items')
if a.report_out:
    txt = report.Report(db).render(json.loads(a.skills))
    open(a.report_out, 'w').write(txt)
    print(f'report written: {a.report_out}')
print(f'done in {time.time() - t0:.0f}s')
