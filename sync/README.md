# Sync: one home for the data, the same addon on both machines

```
Windows PC  --saved data-->                      <--saved data--  MacBook
            <--other machine's records,  Mac mini  other machine's records,-->
               market prices, addon      (always on)  market prices, addon
                                             |
                              Battle.net auction API, every 5 minutes
```

The Mac mini tracks the auction house and owns the databases. The playing machines never open a database over the
network: each sends its saved file after every `/reload` or logout, and gets back what the other one recorded.

| In `~/ForeverPlanData` on the mini | What |
|---|---|
| `db/play.sqlite` | your mails, posts, crafts, gold and settings from every machine, merged without double counting |
| `db/fp.sqlite` | the auction database (`tools/fpdb/schema.sql`), with the merged activity in the `my_*` tables |
| `db/neutral.sqlite` | the same for the neutral auction house |
| `raw/` | the downloads from Battle.net |
| `inbox/` | the last 30 saved files of each machine |

### Packing

With `{"pack": true}` in `~/ForeverPlanData/config.json`, auctions are packed about 8 times smaller a week after they were first seen, and hourly prices
after a month. Each day of downloads is then rebuilt from the packed data and compared with the files. With `"keep_raw_days": 14` as well, downloads
older than that are deleted, but only those that were rebuilt exactly. Without it nothing is deleted.
Once packing has started, snapshots older than the newest one in the database are kept as files but not added to it.

Every auction of an item, packed or not: `python3 tools/fpdb/pack.py ~/ForeverPlanData/db/fp.sqlite --item 13468 --days 90`.
In Python: `pack.item_auctions(db, item)` and `pack.item_hours(db, item)`.

## Set up

**1. Mac mini** (needs Apple's command line tools: `xcode-select --install`)
```
git clone --single-branch https://github.com/KozhevnikovIvanA/ForeverPlan.git ~/ForeverPlan
cd ~/ForeverPlan && python3 sync/fp_mini.py setup && python3 sync/fp_mini.py key
```
(`--single-branch` skips the 1.6 GB `data-snapshot` branch.) It prints the exact commands for steps 2 and 3, with a one-time code that
each machine swaps for the sync token, and asks for the Battle.net client ID and secret in a window. A code works for one machine: `fp_mini.py pair` makes the next.
The mini must stay awake and logged in. If macOS asks whether Python may accept connections, allow it.

**2. MacBook** and **3. Windows PC**: in a checkout of this repository, run the command that step 1 printed.
Each makes a backup of the current addon folder first. Add `--adopt` (Mac) or `-Adopt` (Windows) to replace addon files
that differ from GitHub. Without it they are kept, and the addon is not updated.
Quit and restart WoW once, because the addon has new files.

On the MacBook, `python3 sync/fp_client.py key` asks for the Battle.net key, for its gear lookup and for the mini. It sends the key only through Tailscale.

**4. Leave the PC on until its log says `0 left`**: it uploads the auction snapshots it has collected. The mini then builds its
database from them, which can take an hour. When `python3 sync/fp_mini.py status` on the mini shows a recent poll, stop the old tracking on the PC:
```
Unregister-ScheduledTask -TaskName "ForeverPlan AH poll" -Confirm:$false
```

**5. Pick the settings to start from**: on the machine whose Trader, flask mix, product, Builder and watchlist settings you want, type
`/fp sync mine`, then `/reload`.

## Trying a branch before it is merged

Clone with `--single-branch -b BRANCH` instead. The mini serves the addon from the branch it has checked out, and follows GitHub by itself
only on `main`. After the merge: `git fetch origin main:main && git checkout main`, then run `fp_mini.py setup` again.

## Undo

`python3 sync/fp_client.py uninstall` (Mac) or `fp_client.ps1 -Uninstall` (Windows) stops the helper. Then, with WoW closed, copy the
`ForeverPlan-backup-...` folder back over `Interface/AddOns/ForeverPlan`. `fp_mini.py uninstall` stops the mini and keeps its data.

## Playing

1. Log out (or `/reload`) on one machine and give it up to two minutes.
2. Log in on the other. Chat says what came over. If you were already logged in there, `/reload`.

If the PC is shut down within seconds of logging out, its last session is sent the next time it is on.
Away from home nothing is lost: the helper sends everything once the mini is reachable again.

- **Merged:** auction mails, posts, crafts, deposits, recipes, bank, and the settings listed above (the last change wins).
- **Gear in the Gather panel:** press Get gear, and press it again when it says "Load gear". The MacBook does the lookup
  itself (`fp_client.py key` asks for the Battle.net key once, for the MacBook and the mini). The PC uses its own `api/fp_gear.ps1`.
- **Not merged:** window positions, and market data recorded in game (only the recording client saves that, `/fp client`).
- **Addon updates:** the mini follows `main`. Helpers install an update while WoW is closed, and never over a file changed by hand.
- `/fp sync` in game, `fp_mini.py status`, `fp_client.py status` and `fp_client.ps1 -Status` show the state.

The connection is plain HTTP with a secret token, meant for the home network. Don't forward the port to the internet.

## Tests
```
python3 sync/tests/test_sync.py
python3 sync/tests/test_pack.py
lua5.1 sync/tests/test_addon.lua
```
