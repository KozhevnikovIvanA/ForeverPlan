-- Plan.lua: written by Claude (2026-11-09 23:50). Picked up on /reload.
-- Rule: every ingredient bought (AH or vendor), valued at LIVE price. One press = one action.
-- Step types:
--   note       {text}
--   scan       {}                                  full AH scan (also automatic on AH open after 15 min)
--   sweep      {minEach?, minTotal?, maxItems?}    buy everything listed below vendor sell price (from latest scan)
--   vendorsell {}                                  sell exactly the units the sweep bought, at any vendor
--   buy        {itemID, qty|target, maxUnit, maxReq?}  AH buy; counts only server-confirmed purchases
--   check      {itemID, maxUnit|minUnit, skip}     live price guard; on fail skips the next `skip` steps
--   vendor     {itemID|name, qty|target, where}    buy from an open merchant
--   craft      {prof, recipeID|name, qty, itemID?, untilSkill?}
--   post       {itemID, qty|keep, minUnit, maxUnit?, price?, undercut?, duration?}
-- On Forever, AH purchases arrive by MAIL.
--
-- State 23:50 (Nov 10): 4g43 gold. On AH (24h): Shadow Oil x30 @16s97, Giant Growth x30 @4s66 (+38 @4s67, 2h).
-- Rule for this plan: each batch <= 5% of the item's daily volume, and still profitable at the day's lowest price.
-- Plan.lua: written by Claude (2026-11-16 20:10 UTC). Picked up on /reload.
-- Step types added in 0.23.x: turnin {qty, match?, accept?, where?}, fill {crate, bundle, qty}, receipt {qty, crates}.
-- 0.24.0: the reputation work moved to the Rep window (Rep key, /fp rep): batches of receipts priced from the latest
-- scan, see ForeverPlan_Policy.receipts below.
ForeverPlan_Plan = {
  id = "rep-run-2026-11-16",
  title = "Reputation: use the Rep key",
  steps = {
    { type = "note", text = "Reputation to Honored now runs from the Favor & Reputation window (Rep key, or /fp rep). At the AH: press for a batch of 10 receipts priced from the latest scan; press again for the next batch until it stops (70c per rep cap, 4g per batch, half your gold). Then mailbox, then the camp: the same key fills crates, hands them in, buys receipts, puts them on empty crates and hands those in." },
  },
}

-- Project window (/fp proj): buy and learn 4 Alchemy recipes for new trade lines (29 Nov 2026, Claude).
-- Prices from the 28 Nov 12:30 Alliance scan; profits at 3-day typical prices after the 5% cut.
--   Elixir of the Mongoose        recipe ~0.48g (29 listed)  +5s per elixir,   ~147 sold/day
--   Elixir of Fortitude           recipe ~0.50g (3 listed)   +4s per elixir,   ~127 sold/day
--   Greater Fire Protection Pot.  recipe ~18.0g (10 listed)  +18s per potion,  ~45 sold/day  (Onyxia opens 9 Dec)
--   Greater Shadow Protection Pot recipe ~18.1g (18 listed, typical 14.9g, falling) +12s per potion, ~130 sold/day
-- Each buy step holds if the cheapest is above its max: press Skip to leave that one for later.
ForeverPlan_Project = {
  id = "alch-recipes-2026-11-29",
  title = "Learn 4 Alchemy recipes (new lines)",
  steps = {
    { type = "note", text = "Buy 4 Alchemy recipes for new trade lines. Max prices: Mongoose 0g60, Fortitude 0g55, Greater Fire Protection 21g, Greater Shadow Protection 16g (it was 18g14 on 28 Nov: Skip it if still above 16g). At the Alliance AH, press." },
    { type = "buy", itemID = 13491, target = 1, maxUnit = 6000 },     -- Recipe: Elixir of the Mongoose (0.48g on 28 Nov)
    { type = "buy", itemID = 250370, target = 1, maxUnit = 5500 },    -- Recipe: Elixir of Fortitude (0.50g)
    { type = "buy", itemID = 13494, target = 1, maxUnit = 210000 },   -- Recipe: Greater Fire Protection Potion (18.0g; typical 20g)
    { type = "buy", itemID = 13499, target = 1, maxUnit = 160000 },   -- Recipe: Greater Shadow Protection Potion (18.14g now; typical 14.9g, trend falling)
    { type = "note", text = "Mailbox: collect the recipes. Press." },
    { type = "use", itemID = 13491, prof = "Alchemy", recipeOf = 17571, why = "Learn Elixir of the Mongoose." },
    { type = "use", itemID = 250370, prof = "Alchemy", recipeOf = 1250783, why = "Learn Elixir of Fortitude." },
    { type = "use", itemID = 13494, prof = "Alchemy", recipeOf = 17574, why = "Learn Greater Fire Protection Potion." },
    { type = "use", itemID = 13499, prof = "Alchemy", recipeOf = 17578, why = "Learn Greater Shadow Protection Potion." },
    { type = "note", text = "Done. Tell Claude: the four new lines get added to the Workhorse product list (/reload first)." },
  },
}

ForeverPlan_Policy = {
  -- In-game planner (0.8.0): after each AH scan it proposes a plan in a preview window; Approve runs it with Next.
  planner = {
    on = true, autoPropose = false,  -- full scans feed the Deals window; the Workhorse price-checks live
    work = { 8827, 3824, 250329, 13423, 250342, 250349, 249431, 13452, 13511, 13512, 13510, 250341, 250333 },  -- 12 Dec: + Greater Mageblood Elixir, Greater Cleric's Elixir (recipes bought with Favor).  -- 8 Dec (later): - Truefaith Vestments; + Flask of Supreme Power and Flask of the Titans (recipes not learned yet: shown for prices).  -- 6 Dec: + Flask of Distilled Wisdom (30 Dreamfoil + 10 Icecap + Black Lotus + Crystal Vial; ~27.1g cost vs ~29.9g).  -- 2 Dec: + Elixir of the Mongoose (recipe bought for raid week; 2 Silversage + 2 Plaguebloom + Crystal Vial; ~1g10 today vs 81s 3-day median). 27 Nov rebuild (prices = 3-day median, AH ingredient cost, after 5% cut): Draught of Water Walking (+1s97, ~570 sold/day), Shadow Oil (+1s65 at 16s94 median, +7s at today's 22s90), Elixir of the Phalanx (+10s25, ~55/day), Stonescale Oil (+28c: thin, kept because you asked), Lesser Arcane Elixir (~break-even on AH Kingsblood, worth it on cheap herbs), Elixir of Strength (+3s30, ~150/day), Viridian Dye (+5s33, ~190/day). Removed: Elixir of the Owl (-15s now), Elixir of Lesser Agility (-16c), Goblin Rocket Fuel (+1s47, thin)
    lot = 20, dripEvery = 300,   -- post products in lots of 20; next lot when the last one has mostly sold, was undercut, or someone matched your price after you
    matchPrice = true, repostGap = 60,   -- post AT the cheapest price (newest listing at a price sells first); wait 60s between matched reposts
    stockHours = 8, reorderHours = 4,   -- hold 8h of your own expected sales (listed + bags); craft again only when below 4h
    testBatch = 20, provenBatches = 2, provenSold = 40,   -- new/unproven product: max 20 per batch until it has sold 40 over 2+ batches
    manual = true,   -- you pick quantities in Products/Herbs and press Build plan (no auto cycle)
    minTrend = -0.20,    -- skip products whose price falls >20%/day (day over day, same UTC hours)
    reserve = 0.10,            -- keep 10% of gold
    minNet = 50, minROI = 0.25, -- per unit, after the 5% AH cut
    maxShare = 0.10,           -- <= 10% of an item's daily sales (minus what you already have listed)
    maxBatch = 100, minBatch = 10, noDataBatch = 20,
    spike = 1.25, floorPct = 0.85,
    profs = { "Alchemy", "First Aid", "Cooking" },
    needsCamp = { [3449] = true }, allowCamp = true,           -- Shadow Oil needs the Fermenter camp
    vendorOK = { [3371] = true, [3372] = true, [2692] = true, [2678] = true, [3713] = true },  -- buy vials/spices at a vendor
    exclude = {},
    keep = { [249410] = true },                                -- Sulfuric Acid: keep
  },
  budget = { perVisit = 6000, repShareOfGold = 0.10 },  -- reputation program (Favor crates + writs): max 10% of current gold, never above 60s per visit

  -- Deals window (0.9.0): commodities listed far below their usual price, bought to relist. Needs Market.lua.
  deals = {
    on = false,          -- below-median flips OFF (11 Nov): no reliable fair price yet. Vendor sweep stays on.
    buyBelow = 0.60,     -- buy listings at <= 60% of the usual (median) price
    resaleAt = 0.90,     -- assume we relist at 90% of the usual price
    minNet = 20, minROI = 0.25,
    minDaily = 100,      -- only items selling >= 100 a day
    minTrend = -0.25,    -- skip items that fell more than 25% over the data window
    maxShare = 0.05,     -- buy at most 5% of a day's sales per item
    perItem = 0.15, budgetShare = 0.30,   -- at most 15% of gold per item, 30% of gold on deals in total
    minPrice = 20,
    exclude = {},
  },

  -- Rule 1: anything listed below what a vendor pays. Items whose price is only an old saved value show as CHECK (red):
  -- compare the Sell Price in the tooltip before buying.
  -- sell = known real vendor prices that differ from the client's (Iron Grenade: client 5s, vendor pays 1s25).
  sweep = { on = true, minEach = 5, minTotal = 20, maxItems = 1000, probeMaxCost = 5000, sell = { [4390] = 125 } },

  -- Rule 2a: Merchant's Favor via Waylaid Crates (crate + cheapest fill bundle)
  favor = {
    on = true, target = 720,                      -- ~4 Honored-tier recipes at 180 Favor
    pctile = 20, minHistory = 6,
    capPerFavor = 100,                            -- Favor window: DEAL when net cost per Favor (after the silver back) is under 1s00, or 10%+ under its usual
    maxCratesPerVisit = 6,
    crates = {
      { crate = "Waylaid Crate: Apprentice Herbs", favor = 5, silver = 250,
        bundles = { {"Peacebloom", 20}, {"Silverleaf", 20}, {"Mageroyal", 10}, {"Briarthorn", 10} } },   -- 17 Nov: Earthroot x10 never completed the fill; Mageroyal x10 did
      { crate = "Waylaid Crate: Apprentice Ore", favor = 5, silver = 250, bundles = { {"Copper Ore", 20}, {"Tin Ore", 20} } },
      { crate = "Waylaid Crate: Apprentice Textiles", favor = 5, silver = 250, bundles = { {"Light Leather", 20} } }, -- 40 Linen reported bugged
      { crate = "Waylaid Crate: Apprentice Curiosities", favor = 5, silver = 250, bundles = { {"Strange Dust", 20} } },
      { crate = "Waylaid Crate: Apprentice Fabrics", favor = 10, silver = 500, bundles = { {"Bolt of Linen Cloth", 20}, {"Cured Light Hide", 2} } },
      { crate = "Waylaid Crate: Apprentice Ingots", favor = 10, silver = 500, bundles = { {"Copper Bar", 20}, {"Tin Bar", 20}, {"Bronze Bar", 10} } },
      { crate = "Waylaid Crate: Apprentice Parts", favor = 10, silver = 500, guess = true,   -- Favor not confirmed yet
        bundles = { {"Handful of Copper Bolts", 16}, {"Copper Tube", 16}, {"Copper Modulator", 4} } },
      { crate = "Waylaid Crate: Journeyman Curiosities", favor = 10, silver = 500, guess = true,   -- Favor not confirmed yet
        bundles = { {"Soul Dust", 20}, {"Greater Astral Essence", 4}, {"Small Glowing Shard", 6}, {"Large Glowing Shard", 2} } },
      { crate = "Waylaid Crate: Journeyman Herbs", favor = 10, silver = 500,
        bundles = { {"Stranglekelp", 10}, {"Bruiseweed", 10}, {"Wild Steelbloom", 10}, {"Grave Moss", 10}, {"Kingsblood", 10} } },
      { crate = "Waylaid Crate: Journeyman Ore", favor = 10, silver = 500, bundles = { {"Silver Ore", 10}, {"Iron Ore", 20} } },
      { crate = "Waylaid Crate: Journeyman Textiles", favor = 10, silver = 500, bundles = { {"Wool Cloth", 20}, {"Silk Cloth", 40}, {"Medium Leather", 20} } },
      { crate = "Waylaid Crate: Journeyman Ingots", favor = 20, silver = 1000, bundles = { {"Silver Bar", 10}, {"Iron Bar", 20} } },
      { crate = "Waylaid Crate: Earthly Expert Herbs", favor = 15, silver = 750,
        bundles = { {"Liferoot", 20}, {"Fadeleaf", 10}, {"Goldthorn", 10}, {"Khadgar's Whisker", 10} } },
      { crate = "Waylaid Crate: Expert Ore", favor = 15, silver = 750, bundles = { {"Gold Ore", 10}, {"Mithril Ore", 20} } },
      { crate = "Waylaid Crate: Expert Textiles", favor = 15, silver = 750, bundles = { {"Mageweave Cloth", 40}, {"Heavy Leather", 20} } },
      { crate = "Waylaid Crate: Expert Ingots", favor = 30, silver = 1500, bundles = { {"Mithril Bar", 20}, {"Steel Bar", 15}, {"Gold Bar", 10} } },
      -- 0.43.5: the rest of the crate types (Favor by tier: gathered 5/10/15, crafted 10/20/30; Parts and Artisan not confirmed)
      { crate = "Waylaid Crate: Journeyman Fabrics", favor = 20, silver = 1000, bundles = { {"Bolt of Woolen Cloth", 6}, {"Bolt of Silk Cloth", 10}, {"Cured Medium Hide", 2} } },
      { crate = "Waylaid Crate: Expert Fabrics", favor = 30, silver = 1500, bundles = { {"Bolt of Mageweave", 8}, {"Cured Heavy Hide", 2} } },
      { crate = "Waylaid Crate: Expert Curiosities", favor = 15, silver = 750,
        bundles = { {"Vision Dust", 20}, {"Greater Mystic Essence", 4}, {"Small Radiant Shard", 6}, {"Large Radiant Shard", 2} } },
      { crate = "Waylaid Crate: Flowering Expert Herbs", favor = 15, silver = 750,
        bundles = { {"Wintersbite", 10}, {"Firebloom", 10}, {"Purple Lotus", 20}, {"Arthas' Tears", 10} } },
    },
  },

  -- Rule 2c (0.24.0): reputation by Forged Delivery Receipts, run from the Rep window (Rep key). Replaces the
  -- crate + writ queue there. Measured 16 Nov: receipt = 15 Favor, Crate Return = +50 rep and 1s back.
  receipts = {
    on = true, target = "Honored",
    batch = 20,              -- receipts per batch (each = 1 empty crate + 15 Favor): +1000 rep
    capPerRep = 100,         -- 16 Nov: "finish Honored today even if it costs a few gold more": stop above 1s per rep
    capPerFavor = 300,       -- never pay more than 3s per Favor
    perBatch = 80000, share = 0.6,   -- a batch spends at most 8g and at most 60% of your gold
    empties = {              -- bought only to stay EMPTY for receipts (never filled): the cheapest crates with costly fills
      "Waylaid Crate: Expert Ore", "Waylaid Crate: Journeyman Ore", "Waylaid Crate: Apprentice Ore",
      "Waylaid Crate: Expert Curiosities", "Waylaid Crate: Journeyman Curiosities", "Waylaid Crate: Apprentice Curiosities",
      "Waylaid Crate: Artisan Ore", "Waylaid Crate: Artisan Curiosities",
      "Waylaid Crate: Flowering Expert Herbs", "Waylaid Crate: Flowering Artisan Herbs",   -- 16 Nov: 33 bought as empties
    },
  },

  -- Rule 2b: Azeroth Commerce Authority reputation via sealed writs (random order inside)
  rep = {
    on = true, faction = "Azeroth Commerce Authority", target = "Honored",
    pctile = 20, minHistory = 6, maxPerVisit = 5,
    writs = {
      { name = "Sealed Journeyman's Writ", rep = 75, cap = 1000 },   -- never above 10s
      { name = "Sealed Expert's Writ", rep = 125, cap = 1200 },       -- never above 12s
    },
  },
}
