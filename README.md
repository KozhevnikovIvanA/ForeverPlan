# Data snapshot — 29 Nov 2026 (one-off)


| File | Contents | Unzips to |
|---|---|---|
| raw-20261110-20261116.zip | Blizzard AH API raw pulls, 10–16 Nov | `ForeverPlanData/api/raw/` |
| raw-20261117-20261122.zip | raw pulls, 17–22 Nov | `ForeverPlanData/api/raw/` |
| raw-20261123-20261129.zip | raw pulls, 23–29 Nov | `ForeverPlanData/api/raw/` |
| db-fp-sqlite.zip | `db/fp.sqlite` (analysis DB) | `ForeverPlanData/` |
| misc.zip | discover, scans, kb, reports, poll.log, opportunities csv, neutral.json | `ForeverPlanData/` |
| savedvariables.zip | addon SavedVariables `ForeverPlan.lua` | game folder `_forever_/` (path uses `ACCOUNT` in place of the real account name) |

Sanitized before upload:
- Seller/character names removed: `DB.sellers` emptied, `.w` dropped from `DB.front`, names stripped from `shist`; in `fp.sqlite` the `seller_seen` table is empty and `listing.seller` is NULL.
- No credentials: `api/config.json`, `token.json`, `state.json` and the client key are not included. Recreate them locally on the Mac.

## Getting it on the Mac

Files are split into ~95 MB parts (GitHub's per-file limit is 100 MB). LFS wasn't usable from the session that made this.

```
git clone --single-branch -b data-snapshot https://github.com/KozhevnikovIvanA/ForeverPlan.git fp-data
cd fp-data
for f in $(ls parts | sed 's/\.part[0-9]*$//' | sort -u); do cat parts/$f.part* > $f; done
shasum -a 256 -c SHA256SUMS
mkdir -p ForeverPlanData/api/raw
for z in raw-*.zip; do unzip -q $z -d ForeverPlanData/api/raw; done
unzip -q db-fp-sqlite.zip -d ForeverPlanData; unzip -q misc.zip -d ForeverPlanData; unzip -q savedvariables.zip
```
