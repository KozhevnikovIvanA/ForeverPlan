# ForeverPlan

WoW Forever auction-house and crafting addon, plus the data pipeline around it.

Rules the code follows: **one key press = one game action**, no external input automation.

## Layout

| Path | What it is |
|---|---|
| `addon/ForeverPlan/` | The in-game addon. Copy this folder to `<WoW>/_forever_/Interface/AddOns/ForeverPlan`. |
| `addon/ForeverPlan/Core.lua` | Everything: scans, Workhorse plan runner, Builder, Patterns, Products, layouts/macros, slash commands (`/fp`). |
| `addon/ForeverPlan/Plan.lua` | Plans and policy written by Claude (`ForeverPlan_Plan`, `ForeverPlan_Project`, `ForeverPlan_Policy`). |
| `addon/ForeverPlan/Market.lua` | Generated market data (3-day typical prices, daily sales) from the Blizzard API snapshots. |
| `api/` | Windows poller for the Blizzard auction-house API (PowerShell + scheduled task). |
| `tools/` | Python analysis scripts: `mkmarket5.py` builds `Market.lua` from raw snapshots; `fpdb/` is the SQLite database loader and reports. |
| `kb/` | Recipe graph builder. |

## Not in the repo (see `.gitignore`)

- `api/config.json`, `api/token.json`, `api/state.json`, any `ah_client_key.txt`: API credentials and tokens. Never commit them.
- `api/raw/`, `db/`, scans and reports: data, kept locally.
- `WTF/` SavedVariables: per-account data, includes other sellers' names (kept local only).

## Known platform assumptions (to fix for Mac / multiple clients)

- `api/*.ps1`, `fp_poll.vbs`: Windows-only (PowerShell, Task Scheduler).
- `tools/*.py`: hard-coded paths (`C:\Program Files (x86)\World of Warcraft\_forever_\...` or the Claude workspace `/home/claude/fp`, `/mnt/user-data/...`) and a hard-coded character key (`Evan-...`).
- Addon character keys: `CharDB()` and `AHKey()` are derived from realm name; on Forever the realm name is empty, so keys look like `Evan-` and `-Alliance`. Several characters/clients on one account share one `ForeverPlanDB` SavedVariables file.
