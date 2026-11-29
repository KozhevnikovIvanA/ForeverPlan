-- ForeverPlan database (SQLite). Times are UTC epoch seconds; money is copper (integers).
-- Facts are only added, never edited. Derived tables can be dropped and rebuilt from the facts.
PRAGMA foreign_keys = OFF;

CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);

------------------------------------------------------------------ observations (every AH picture)
-- source: api_commodities | api_items | ingame_scan | ingame_search
-- scope:  full_ah  (anything absent is not listed) | one_item (only the searched item is known)
CREATE TABLE IF NOT EXISTS observation (
  obs_id     INTEGER PRIMARY KEY,
  taken_at   INTEGER NOT NULL,
  source     TEXT NOT NULL,
  scope      TEXT NOT NULL,
  item_id    INTEGER,              -- set for one_item searches
  file       TEXT,                 -- raw file it came from (api) or saved-variables key (in-game)
  n_listings INTEGER,
  verified   INTEGER DEFAULT 0,    -- 1 = rebuilt from the database and matched the raw file exactly
  UNIQUE (source, taken_at, item_id)
);

------------------------------------------------------------------ API auctions, stored once per lifetime
-- kind: 'c' commodities file, 'i' items file (auction ids are unique within a kind)
CREATE TABLE IF NOT EXISTS variant (          -- exact item description from the API (bonus lists, modifiers, ...)
  variant_id INTEGER PRIMARY KEY,
  item_id    INTEGER NOT NULL,
  spec       TEXT NOT NULL UNIQUE           -- canonical JSON of the API "item" object
);
CREATE TABLE IF NOT EXISTS auction (            -- auction ids are unique across both API files
  auction_id INTEGER PRIMARY KEY,
  kind       TEXT NOT NULL,
  item_id    INTEGER NOT NULL,
  variant_id INTEGER NOT NULL,
  unit_price INTEGER,                 -- commodities
  buyout     INTEGER,                 -- items (whole stack)
  bid        INTEGER,                 -- items, state when first seen
  qty        INTEGER NOT NULL,        -- state when first seen
  time_left  INTEGER NOT NULL,        -- 0 SHORT, 1 MEDIUM, 2 LONG, 3 VERY_LONG, when first seen
  first_obs  INTEGER NOT NULL,
  last_obs   INTEGER NOT NULL,
  obs_long   INTEGER,                 -- first observation where time left had dropped to LONG / MEDIUM / SHORT
  obs_medium INTEGER,
  obs_short  INTEGER
);
CREATE TABLE IF NOT EXISTS auction_change (   -- full state whenever qty or bid changed (or time left went up)
  auction_id INTEGER NOT NULL,
  obs_id     INTEGER NOT NULL,
  qty        INTEGER NOT NULL,
  bid        INTEGER,
  time_left  INTEGER NOT NULL,
  PRIMARY KEY (auction_id, obs_id)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS auction_dup (      -- the API occasionally lists the same auction twice in one file
  obs_id INTEGER NOT NULL, auction_id INTEGER NOT NULL, raw TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS auction_gap (      -- missing from an observation inside its lifetime
  auction_id INTEGER NOT NULL, obs_id INTEGER NOT NULL,
  PRIMARY KEY (auction_id, obs_id)
) WITHOUT ROWID;

------------------------------------------------------------------ in-game listings (no auction ids)
CREATE TABLE IF NOT EXISTS listing (
  obs_id     INTEGER NOT NULL,
  item_id    INTEGER NOT NULL,
  unit_price INTEGER,
  qty        INTEGER NOT NULL,
  own_qty    INTEGER DEFAULT 0,
  n_sellers  INTEGER,
  seller     TEXT,                    -- known when a price level has one seller
  bid        INTEGER,
  time_left  INTEGER,
  variant    TEXT                     -- gear link key from in-game scans
);
CREATE INDEX IF NOT EXISTS listing_obs ON listing (obs_id, item_id);
CREATE INDEX IF NOT EXISTS listing_item ON listing (item_id, obs_id);
CREATE TABLE IF NOT EXISTS seller_seen (      -- other sellers, from in-game searches (local only, never shared)
  t INTEGER NOT NULL, seller TEXT NOT NULL, item_id INTEGER NOT NULL,
  price INTEGER, qty INTEGER, at_front INTEGER DEFAULT 0, source TEXT,
  UNIQUE (t, seller, item_id, source)
);

------------------------------------------------------------------ catalog ("local wowhead")
CREATE TABLE IF NOT EXISTS item (
  item_id INTEGER PRIMARY KEY, name TEXT, quality INTEGER, class_id INTEGER, subclass_id INTEGER,
  item_level INTEGER, req_level INTEGER, stack INTEGER, vendor_sell INTEGER, vendor_buy INTEGER,
  is_commodity INTEGER
);
CREATE INDEX IF NOT EXISTS item_name ON item (name);
CREATE TABLE IF NOT EXISTS recipe (
  spell_id INTEGER PRIMARY KEY, profession TEXT, name TEXT, out_item INTEGER,
  yield_min INTEGER, yield_max INTEGER, skill_needed INTEGER,
  learned INTEGER,                    -- for your character, as last seen in game
  source TEXT, source_check INTEGER   -- where to learn it (third-party sites); 1 = sources disagree
);
CREATE TABLE IF NOT EXISTS recipe_reagent (spell_id INTEGER, item_id INTEGER, qty INTEGER, PRIMARY KEY (spell_id, item_id));
CREATE TABLE IF NOT EXISTS vendor_offer (
  item_id INTEGER PRIMARY KEY, price INTEGER, npc TEXT, zone TEXT, subzone TEXT, unlimited INTEGER, seen_at INTEGER
);
CREATE TABLE IF NOT EXISTS trainer_offer (
  trainer TEXT, name TEXT, cost INTEGER, level INTEGER, req INTEGER, seen_at INTEGER, PRIMARY KEY (trainer, name)
);

------------------------------------------------------------------ your own activity
CREATE TABLE IF NOT EXISTS my_sale (            -- mail: auctions sold / bought, writ payments (duplicates removed)
  t INTEGER, kind TEXT, item_name TEXT, item_id INTEGER, qty INTEGER, money INTEGER,
  bid INTEGER, buyout INTEGER, cut INTEGER, deposit INTEGER, subj TEXT,
  UNIQUE (t, kind, subj, money)
);
CREATE TABLE IF NOT EXISTS my_post (t INTEGER, item_id INTEGER, qty INTEGER, unit_price INTEGER, deposit INTEGER, duration INTEGER,
  UNIQUE (t, item_id, qty, unit_price));
CREATE TABLE IF NOT EXISTS my_buy  (t INTEGER, item_id INTEGER, qty INTEGER, unit_price INTEGER, line TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS my_craft (t INTEGER, t_end INTEGER, spell_id INTEGER, out_item INTEGER, n INTEGER, UNIQUE (t, spell_id));
CREATE TABLE IF NOT EXISTS my_money (t INTEGER PRIMARY KEY, money INTEGER);
CREATE TABLE IF NOT EXISTS my_inventory (t INTEGER, item_id INTEGER, qty INTEGER, PRIMARY KEY (t, item_id)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS addon_log (t INTEGER, line TEXT, UNIQUE (t, line));

------------------------------------------------------------------ derived (rebuildable)
-- per item per full-AH observation; sold_est is an estimate (method in meta: sold_method)
CREATE TABLE IF NOT EXISTS item_hour (
  obs_id INTEGER, taken_at INTEGER, item_id INTEGER,
  min_price INTEGER, p10 INTEGER, qty INTEGER, n_listings INTEGER, new_qty INTEGER, sold_est INTEGER,
  PRIMARY KEY (item_id, obs_id)
) WITHOUT ROWID;
