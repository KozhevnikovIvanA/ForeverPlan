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
| `sync/` | Mac mini service (auction tracking, shared database) and the sync helpers for the MacBook and the PC. Start with `sync/README.md`. |
| `tools/` | Python analysis scripts: `mkmarket5.py` builds `Market.lua` from raw snapshots; `fpdb/` is the SQLite database loader and reports. |
| `kb/` | Recipe graph builder. |

## Not in the repo (see `.gitignore`)

- `api/config.json`, `api/token.json`, `api/state.json`, any `ah_client_key.txt`: API credentials and tokens. Never commit them.
- `api/raw/`, `db/`, scans and reports: data, kept locally.
- `~/ForeverPlanData` on the Mac mini: databases, snapshots, the API key and the sync token.
- `WTF/` SavedVariables: per-account data, includes other sellers' names (kept local only).

## Known platform assumptions

- `api/fp_poll.ps1` is the old Windows poller; `sync/ah_poll.py` replaces it. `api/fp_gear.ps1` (gear lookup) is still Windows-only.
- `tools/*.py`: hard-coded paths (`C:\Program Files (x86)\World of Warcraft\_forever_\...` or the Claude workspace `/home/claude/fp`, `/mnt/user-data/...`).
- Addon character keys: `CharDB()` and `AHKey()` are derived from realm name; on Forever the realm name is empty, so keys look like `Evan-` and `-Alliance`. Several characters/clients on one account share one `ForeverPlanDB` SavedVariables file.
