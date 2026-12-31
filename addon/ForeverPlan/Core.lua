-- ForeverPlan Core.lua (v0.7.2)
-- Rule: every key press / click performs at most ONE game action.
local ADDON, ns = ...
local VERSION = "0.63.0"

BINDING_HEADER_FOREVERPLAN = "ForeverPlan"
BINDING_NAME_FOREVERPLAN_NEXT = "Plan: do next action"
BINDING_NAME_FOREVERPLAN_SWEEP = "Sweep: do next action"
BINDING_NAME_FOREVERPLAN_REP = "Favor & Reputation: do next action"

local DB
ns.ahOpen, ns.merchantOpen, ns.tradeOpen = false, false, false

---------------------------------------------------------------- helpers
local function P(...) print("|cff66ccffForeverPlan|r:", ...) end

local function money(c)
  if not c then return "?" end
  c = math.floor(c + 0.5)
  local g, s, cp = math.floor(c / 10000), math.floor((c % 10000) / 100), c % 100
  local t = {}
  if g > 0 then t[#t + 1] = g .. "g" end
  if s > 0 then t[#t + 1] = s .. "s" end
  if cp > 0 or #t == 0 then t[#t + 1] = cp .. "c" end
  return table.concat(t, " ")
end

-- pcall wrapper that reports errors; returns ok, results...
local function call(fn, ...)
  if type(fn) ~= "function" then P("|cffff5555API missing|r") return false end
  -- 0.55.5: which kind of AH message this call sends (s search, p price check, c confirm, b post, x cancel), so the
  -- throttle's QUEUED/DROPPED/SENT/RESPONSE events can be matched to it
  local A = C_AuctionHouse
  ns.sendKind = A and ((fn == A.SendSearchQuery and "s") or (fn == A.StartCommoditiesPurchase and "p")
    or (fn == A.ConfirmCommoditiesPurchase and "c") or ((fn == A.PostCommodity or fn == A.ConfirmPostCommodity
    or fn == A.PostItem or fn == A.ConfirmPostItem) and "b") or (fn == A.CancelAuction and "x")) or nil
  local r = { pcall(fn, ...) }
  ns.sendKind = nil
  if not r[1] then P("|cffff5555error:|r " .. tostring(r[2])) end
  return unpack(r)
end

local function ItemInfo(id)
  local f = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if f then return f(id) end
end

local function ItemCount(id)
  if C_Item and C_Item.GetItemCount then return C_Item.GetItemCount(id, false, false) or 0 end
  return (GetItemCount and GetItemCount(id)) or 0
end

local function ItemName(id)
  if not id then return "?" end
  local n = ItemInfo(id)
  if not n and C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
  return n or (DB and DB.items[id] and DB.items[id].n) or ("item " .. id)
end

-- bags + items waiting in the mailbox (bought on the AH, not collected yet): use for planning, not for crafting
function ns.Owned(id) return ItemCount(id) + ((DB and DB.mailIn and DB.mailIn[id]) or 0) end
-- your own sales of this item in the last 24h (sale mails): the only demand number that cannot be a cancel
function ns.OurDaily(id)
  if not ns.SoldSince then return 0 end
  local t = ns.SoldSince(time() - 86400)
  local m = t[ItemName(id)] or (DB.items[id] and DB.items[id].n and t[DB.items[id].n])
  return m and m.n or 0
end
local function Icon(id)
  return (C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(id)) or (GetItemIcon and GetItemIcon(id)) or 134400
end

-- Deals list columns (x, width within a 570px row); the header uses the same numbers
ns.DEAL_COLS = {
  { k = "tag", x = 26, w = 40 },
  { k = "name", x = 68, w = 150, h = "Item" },
  { k = "qty", x = 220, w = 36, j = "RIGHT", h = "Qty" },
  { k = "buy", x = 260, w = 62, j = "RIGHT", h = "Max buy" },
  { k = "worth", x = 326, w = 62, j = "RIGHT", h = "Worth" },
  { k = "profit", x = 392, w = 62, j = "RIGHT", h = "Profit" },
  { k = "margin", x = 458, w = 38, j = "RIGHT", h = "Margin" },
}
local function NoWrap(fs) if fs.SetWordWrap then fs:SetWordWrap(false) end; if fs.SetNonSpaceWrap then fs:SetNonSpaceWrap(false) end end

local function ItemMeta(id)
  if not id or not DB then return end
  local name, _, quality, _, _, _, _, maxStack, _, _, sell = ItemInfo(id)
  if name then
    local old = DB.items[id]
    DB.items[id] = { n = name, q = quality, st = maxStack, s = sell, sv = old and old.sv }
  elseif C_Item and C_Item.RequestLoadItemDataByID then
    pcall(C_Item.RequestLoadItemDataByID, id)
  end
end

local function CharKey() return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?") end
-- Neutral (Blackwater) auction houses: Booty Bay, Gadgetzan, Everlook, plus Forever's goblin ports. They are a separate
-- market shared with the Horde, with a 15% cut, so anything read there is stored under "<realm>-Neutral" and never
-- mixed into the faction AH's prices, search history, sellers or your listings. /fp ah neutral|faction overrides
-- the zone check for the current visit if it ever guesses wrong.
-- (kept on ns, not as locals: Core.lua is at Lua's 200-locals limit)
ns.NEUTRAL_AH_PLACES = { ["Booty Bay"] = true, ["Gadgetzan"] = true, ["Everlook"] = true,
  ["Powderfuse Port"] = true, ["Steamwheedle Port"] = true }
function ns.DetectNeutralAH()
  local P_ = ns.NEUTRAL_AH_PLACES
  local sz = GetSubZoneText and GetSubZoneText() or ""
  local mz = GetMinimapZoneText and GetMinimapZoneText() or ""
  local z = GetZoneText and GetZoneText() or ""
  return (P_[sz] or P_[mz] or P_[z]) and true or false
end
local function AHKey() return (GetRealmName() or "?") .. "-" .. (ns.ahNeutral and "Neutral" or (UnitFactionGroup("player") or "?")) end
-- Client role (0.40, re-added on 0.60.1): each install (Windows PC, Mac) keeps its own SavedVariables. Only the
-- "recording" client writes AH market data (full scans, price history, search history, seller and front tracking,
-- price tape, market meter). A "reader" still searches the AH live, so the Builder, Trader, Snipe, buying and posting
-- all work, but it saves no market data that could be mixed into the database. Your own activity (sales, posts,
-- crafts, money) is still logged on every client.
-- Default: Mac = reader, Windows = recorder. Change with /fp client record | read | name <id>.
function ns.Client()
  DB.client = DB.client or {}
  local c = DB.client
  local mac = IsMacClient and IsMacClient() and true or false
  if c.record == nil then c.record = not mac end
  if not c.id then c.id = mac and "mac" or "pc" end
  return c
end
function ns.RecordAH() return DB ~= nil and ns.Client().record == true end

local function CharDB()
  local k = CharKey()
  DB.chars[k] = DB.chars[k] or {}
  local c = DB.chars[k]
  c.recipes = c.recipes or {}
  return c
end

-- 0.41.4: remember what is equipped (links) and the main caster stats, for gear planning
function ns.SaveEquip()
  local c = CharDB()
  local eq, n = {}, 0
  for slot = 1, 19 do
    local l = GetInventoryItemLink("player", slot)
    if l then eq[slot] = l; n = n + 1 end
  end
  -- 0.58.2: at logout the client returns no items and zero stats; keep the last real snapshot
  if n == 0 then return end
  c.equip = eq
  c.equipTime = time()
  local st = {}
  if GetSpellBonusHealing then st.heal = GetSpellBonusHealing() end
  if GetSpellBonusDamage then st.spell = GetSpellBonusDamage(2) end
  local _, int = UnitStat("player", 4)
  local _, spi = UnitStat("player", 5)
  st.int, st.spi = int, spi
  st.mana = UnitPowerMax("player", 0)
  c.stats = st
end

local function Log(s)
  local l = DB.log
  l[#l + 1] = date("%Y-%m-%d %H:%M:%S") .. " " .. s
  while #l > 5000 do table.remove(l, 1) end
  if ns.LogHook then pcall(ns.LogHook, s) end
end

local BAG_LAST = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4

local function BagRange(from, to)
  local t = {}
  for bag = from, to do
    local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
    if ok and n then
      for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.itemID then
          t[info.itemID] = (t[info.itemID] or 0) + (info.stackCount or 1)
        end
      end
    end
  end
  return t
end

local function FindInBags(id)
  for bag = 0, BAG_LAST do
    local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
    if ok and n then
      for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.itemID == id and not info.isLocked then return bag, slot, info end
      end
    end
  end
end

local function ReadSkills()
  local skills = {}
  if GetNumSkillLines and GetSkillLineInfo then
    for i = 1, GetNumSkillLines() do
      local name, header, _, rank, _, _, maxRank = GetSkillLineInfo(i)
      if name and not header and rank then skills[name] = { rank, maxRank } end
    end
  end
  if GetProfessions and GetProfessionInfo then
    local p = { GetProfessions() }
    for i = 1, 6 do
      if p[i] then
        local name, _, rank, maxRank = GetProfessionInfo(p[i])
        if name then skills[name] = { rank, maxRank } end
      end
    end
  end
  return skills
end

---------------------------------------------------------------- character snapshot
local function Snapshot()
  if not DB then return end
  local bags = BagRange(0, BAG_LAST)
  -- at logout the client may already have unloaded bags/money: never overwrite real data with empty
  if next(bags) == nil and GetMoney() == 0 then return end
  local c = CharDB()
  c.time = time()
  c.level = UnitLevel("player")
  c.class = select(2, UnitClass("player"))
  c.money = GetMoney()
  c.bags = bags
  local sk = ReadSkills()
  if next(sk) then c.skills = sk end
  if ns.CurrencyByName then c.favor = ns.CurrencyByName("Merchant's Favor") or c.favor end
  if ns.FactionStanding then
    local st, val, lo, hi = ns.FactionStanding("Azeroth Commerce Authority")
    if st then c.rep = { standing = st, value = val, min = lo, max = hi } end
  end
  for id in pairs(c.bags) do if not DB.items[id] then ItemMeta(id) end end
end

-- Craft log (v0.15): DB.crafts = { { t, sid = recipe spell, out = item, n = casts }, ... } (last 3000)
-- consecutive casts of the same recipe within 60s are merged into one batch
function ns.NoteCraft(spellID)
  if not (DB and spellID) then return end
  local r
  for _, pr in pairs(CharDB().recipes or {}) do
    local x = pr.list and (pr.list[spellID] or pr.list[tostring(spellID)])
    if x and x.out then r = x; break end
  end
  if not r then return end
  DB.crafts = DB.crafts or {}
  local c = DB.crafts
  local now = time()
  local last = c[#c]
  if last and last.sid == spellID and now - (last.t2 or last.t) < 60 then
    last.n = last.n + 1; last.t2 = now
  else
    c[#c + 1] = { t = now, sid = spellID, out = r.out, n = 1 }
  end
  while #c > 3000 do table.remove(c, 1) end
end

-- Wealth timeline (v0.15): DB.wealth = { "t|money|listedUnits|id:n,id:n,...", ... }
-- at login/reload, mailbox close and at most every 30 min otherwise; last 3000 entries
local function SaveWealth(force)
  if not DB then return end
  DB.wealth = DB.wealth or {}
  local w = DB.wealth
  local now = time()
  local last = w[#w] and tonumber(w[#w]:match("^(%d+)"))
  if not force and last and now - last < 1800 then return end
  local c = CharDB()
  if not c.bags or not c.money or c.money == 0 then return end
  local parts = {}
  for id, n in pairs(c.bags) do if n and n > 0 then parts[#parts + 1] = id .. ":" .. n end end
  local listed = 0
  local o = DB.owned and DB.owned[CharKey()]
  for _, a in ipairs((o and o.list) or {}) do if (a.st or 0) == 0 then listed = listed + (a.q or 0) end end
  w[#w + 1] = ("%d|%d|%d|%s"):format(now, c.money, listed, table.concat(parts, ","))
  while #w > 3000 do table.remove(w, 1) end
end
ns.SaveWealth = SaveWealth

local function SnapshotBank()
  local c = CharDB()
  local nb = NUM_BANKBAGSLOTS or 7
  local t = BagRange(-1, -1)
  for id, n in pairs(BagRange(BAG_LAST + 1, BAG_LAST + nb)) do t[id] = (t[id] or 0) + n end
  c.bank, c.bankTime = t, time()
end

---------------------------------------------------------------- recipe export
local function TradeProfInfo()
  local info
  if C_TradeSkillUI.GetBaseProfessionInfo then info = C_TradeSkillUI.GetBaseProfessionInfo() end
  if (not info or not info.professionName or info.professionName == "") and C_TradeSkillUI.GetChildProfessionInfo then
    info = C_TradeSkillUI.GetChildProfessionInfo()
  end
  return info
end

local function ExportTrade()
  if not (C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs) then return end
  local prof = TradeProfInfo()
  local pname = prof and prof.professionName
  if not pname or pname == "" then return end
  local ids = C_TradeSkillUI.GetAllRecipeIDs() or {}
  local list, n = {}, 0
  for _, rid in ipairs(ids) do
    local info = C_TradeSkillUI.GetRecipeInfo(rid)
    if info then
      local r = { name = info.name, learned = info.learned, diff = info.relativeDifficulty,
                  ups = info.numSkillUps, avail = info.numAvailable }
      local ok, sch = pcall(C_TradeSkillUI.GetRecipeSchematic, rid, false)
      if ok and sch then
        r.out, r.outMin, r.outMax = sch.outputItemID, sch.quantityMin, sch.quantityMax
        if sch.outputItemID then ItemMeta(sch.outputItemID) end
        r.reag = {}
        for _, slot in ipairs(sch.reagentSlotSchematics or {}) do
          local rg = slot.reagents and slot.reagents[1]
          if rg and rg.itemID then
            r.reag[#r.reag + 1] = rg.itemID
            r.reag[#r.reag + 1] = slot.quantityRequired or 1
            ItemMeta(rg.itemID)
          end
        end
      end
      list[rid] = r
      n = n + 1
    end
  end
  local c = CharDB()
  local old = c.recipes[pname]
  c.recipes[pname] = { time = time(), skill = prof.skillLevel, max = prof.maxSkillLevel, list = list }
  if not old or (old.skill ~= prof.skillLevel) then
    P(("exported %d %s recipes (skill %s)"):format(n, pname, tostring(prof.skillLevel)))
  end
end

local function ProfSkill(name)
  if not name then return end
  if ns.tradeOpen and C_TradeSkillUI then
    local prof = TradeProfInfo()
    if prof and prof.professionName == name then return prof.skillLevel end
  end
  local sk = ReadSkills()[name]
  if sk then return sk[1] end
  local r = CharDB().recipes[name]
  return r and r.skill
end

local function ResolveRecipe(step)
  if step.recipeID then return step.recipeID end
  if not step.name then return end
  for pname, p in pairs(CharDB().recipes) do
    if not step.prof or step.prof == pname then
      for rid, r in pairs(p.list or {}) do if r.name == step.name then return rid end end
    end
  end
end

---------------------------------------------------------------- merchant export
local function ExportMerchant()
  if not GetMerchantNumItems then return end
  for i = 1, GetMerchantNumItems() do
    local id = GetMerchantItemID and GetMerchantItemID(i)
    if id then
      ns.lastAvail = nil
      local price, qty
      if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
        local info = C_MerchantFrame.GetItemInfo(i)
        if info then price, qty, ns.lastAvail = info.price, info.stackCount, info.numAvailable end
      end
      if not price and GetMerchantItemInfo then
        local _, _, p, q = GetMerchantItemInfo(i)
        price, qty = p, q
      end
      if price and price > 0 then
        DB.vendor[id] = math.floor(price / math.max(1, qty or 1) + 0.5)
        -- where it is sold, and whether stock is limited (numAvailable -1 = unlimited), for vendor-to-AH flips
        local avail = ns.lastAvail
        if avail == nil and GetMerchantItemInfo then avail = select(5, GetMerchantItemInfo(i)) end
        ns.lastAvail = nil
        DB.vendorAt = DB.vendorAt or {}
        DB.vendorAt[id] = { npc = UnitName("npc") or "?", zone = (GetZoneText and GetZoneText()) or "?",
                            sub = (GetSubZoneText and GetSubZoneText()) or "", avail = avail, t = time() }
      end
    end
  end
end

---------------------------------------------------------------- trainer export
local function ExportTrainer()
  if not (GetNumTrainerServices and GetTrainerServiceInfo) then return end
  if SetTrainerServiceTypeFilter then
    for _, t in ipairs({ "available", "unavailable", "used" }) do pcall(SetTrainerServiceTypeFilter, t, 1) end
  end
  local list = {}
  for i = 1, GetNumTrainerServices() do
    local name, _, kind = GetTrainerServiceInfo(i)
    if name and kind ~= "header" then
      local skName, skLevel
      if GetTrainerServiceSkillReq then skName, skLevel = GetTrainerServiceSkillReq(i) end
      local cost = GetTrainerServiceCost and GetTrainerServiceCost(i)
      local lvl = GetTrainerServiceLevelReq and GetTrainerServiceLevelReq(i)
      list[#list + 1] = { name = name, kind = kind, skill = skName, req = skLevel, cost = cost, lvl = lvl }
    end
  end
  if #list > 0 then
    local npc = UnitName("npc") or "?"
    DB.trainer[npc] = { time = time(), list = list }
    P(("exported %d trainer entries (%s)"):format(#list, npc))
  end
end

---------------------------------------------------------------- full AH scan (ReplicateItems)
-- Resolve name / vendor price / class for every scanned item, in background passes.
local function ResolveItems(ids, plain)
  local pending = {}
  for _, id in ipairs(ids) do
    local m = DB.items[id]
    if not (m and m.s and m.c) then pending[#pending + 1] = id end
  end
  local total = #pending
  local function pass(n)
    local left = {}
    for _, id in ipairs(pending) do
      local name, _, quality, ilvl, reqLevel, _, _, maxStack, _, _, sell, classID, subClassID = ItemInfo(id)
      if name then
        local old = DB.items[id]
        DB.items[id] = { n = name, q = quality, il = ilvl, rl = reqLevel, st = maxStack, s = sell, c = classID, sc = subClassID, sv = old and old.sv }
      else
        left[#left + 1] = id
      end
    end
    pending = left
    if #pending > 0 and n < 8 then
      C_Timer.After(4, function() pass(n + 1) end)
    else
      P(("item info: %d/%d resolved. Saved on /reload or logout."):format(total - #pending, total))
      if plain then return end
      if ns.ScanRecipeItems then
        local ok, ni = pcall(ns.ScanRecipeItems)
        if ok then P(("read %d recipe item tooltips"):format(ni or 0)) end
      end
      if ns.ScanRecipes and DB.ui.autograph ~= false and time() - (DB.recipeDBTime or 0) > 86400 then
        C_Timer.After(2, ns.ScanRecipes)
      end
    end
  end
  pass(1)
end

-- item data (vendor price, quality, item level, type) for everything recipes make or use, so recipes whose
-- items were never on the AH can be priced too; once a day after login, or /fp itemcache
function ns.CacheRecipeItems(force)
  if not DB or not DB.recipeDB then return 0 end
  if not force and time() - (DB.recipeItemCacheTime or 0) < 86400 then return 0 end
  local ids, seen = {}, {}
  local function add(id)
    id = tonumber(id)
    if id and id > 0 and not seen[id] then
      seen[id] = true
      local m = DB.items[id]
      if not (m and m.s and m.c) then ids[#ids + 1] = id end
    end
  end
  for _, r in pairs(DB.recipeDB) do
    add(r.o)
    for j = 1, #(r.r or {}), 2 do add(r.r[j]) end
  end
  DB.recipeItemCacheTime = time()
  Log(("recipe item cache: %d items to look up"):format(#ids))
  if #ids > 0 then P(("looking up %d recipe items (vendor prices, levels)..."):format(#ids)); ResolveItems(ids, true) end
  return #ids
end

-- Full-scan reader, in slices: WoW stops an addon that works too long in one go ("script ran too long"), and a
-- 160k-auction scan plus the gear capture is too much for one frame. So: 6000 auctions per frame, then the price
-- history 800 items per frame, then the save. ns.scanJob holds the progress.
local SCAN_SLICE, HIST_SLICE = 6000, 800
local function FinishScan(job)
  local key, now = job.key or AHKey(), job.now
  ns.scanning, ns.scanJob, ns.scanSaving, ns.scanBest = false, nil, nil, nil
  if job.neutral then
    DB.lastNeutralScan = now   -- not lastFullScan: that one means "fresh Alliance prices" to the planner
    DB.neutralScans = DB.neutralScans or {}
    DB.neutralScans[#DB.neutralScans + 1] = now
    while #DB.neutralScans > 200 do table.remove(DB.neutralScans, 1) end
    P(("|cff55ff55neutral scan saved|r (%s): %d auctions, %d items. Type /reload and tell Claude to compare it with the Alliance AH."):format(key, job.total, #job.ids))
    Log(("neutral scan %s %d auctions %d items"):format(key, job.total, #job.ids))
    ResolveItems(job.ids)
    ns.Refresh()
    return
  end
  DB.lastFullScan = now
  DB.gearScan = { time = now, n = job.gearN, items = job.gearCache.__out }
  P(("|cff55ff55scan saved|r: %d auctions, %d items, %d gear listings (%d owners missing). Resolving item info..."):format(job.total, #job.ids, job.gearN, job.noOwner))
  Log(("scan %d auctions %d items %d gear"):format(job.total, #job.ids, job.gearN))
  ResolveItems(job.ids)
  C_Timer.After(3, function() if ns.AutoPropose then local ok, err = pcall(ns.AutoPropose); if not ok then P("|cffff5555planner:|r " .. tostring(err)) end end end)
  local step = ns.CurStep()
  if step and step.type == "scan" then ns.Advance() else ns.Refresh() end
end
local HistStepInner
local function HistStep(job)
  local ok, err = pcall(HistStepInner, job)
  if not ok then ns.scanning, ns.scanJob, ns.scanSaving = false, nil, nil; Log("scan save error: " .. tostring(err)); P("|cffff5555scan save error:|r " .. tostring(err)) end
end
HistStepInner = function(job)
  if ns.scanJob ~= job then return end
  local h = DB.hist[job.key or AHKey()]
  local stop = math.min(#job.ids, job.hi + HIST_SLICE)
  for k = job.hi + 1, stop do
    local id = job.ids[k]
    local e = job.items[id]
    local minU, qty = nil, 0
    for j = 1, #e.a, 5 do
      local c, b = e.a[j], e.a[j + 1]
      qty = qty + c
      if b > 0 then local u = b / c; if not minU or u < minU then minU = u end end
    end
    local hl = h[id] or {}
    hl[#hl + 1] = ("%d:%d:%d"):format(job.now, math.floor(math.min(minU or 0, 2000000000)), math.min(qty, 2000000000))
    while #hl > 40 do table.remove(hl, 1) end
    h[id] = hl
  end
  job.hi = stop
  if job.hi < #job.ids then C_Timer.After(0, function() HistStep(job) end) else FinishScan(job) end
end
-- save a fully read pass (prices complete; some seller names may be missing)
local function SaveScanJob(job)
  if ns.scanSaving then return end
  ns.scanSaving, ns.scanBest = true, nil
  local key = ns.scanKey or AHKey()
  job.key, job.neutral = key, ns.scanNeutral
  job.now = time()
  DB.scans[key] = { time = job.now, n = job.total, items = job.items, owners = job.owners, me = UnitName("player"),
                    stride = 5, version = VERSION, client = ns.Client().id }
  DB.hist[key] = DB.hist[key] or {}
  DB.scanLost = nil
  job.ids, job.hi = {}, 0
  for id in pairs(job.items) do job.ids[#job.ids + 1] = id end
  ns.scanJob = job
  HistStep(job)
end
-- the AH closed or the data vanished mid-scan: keep the last complete pass if there is one, else remember the loss
-- so the next AH visit re-requests it as soon as the server allows
local function ScanLost(why)
  local best = ns.scanBest
  if best and best.total > 0 then
    Log("scan: " .. why .. "; saved the last complete pass")
    P("AH data went away (" .. why .. "): saved the last complete read, " .. best.total .. " auctions")
    SaveScanJob(best)
    return
  end
  ns.scanning, ns.scanJob, ns.scanBest = false, nil, nil
  DB.scanLost = time()
  Log("scan lost: " .. why)
  P("scan lost (" .. why .. "). Next time the AH is open you will be told when to press Scan again.")
end
ns.ScanLost = ScanLost
local function ProcessReplicate(pass)
  if not ns.scanning then return end -- a parallel pass already saved this scan
  local n = C_AuctionHouse.GetNumReplicateItems() or 0
  local job = { pass = pass, n = n, i = 0, items = {}, total = 0, noOwner = 0, owners = {}, ownerIdx = {},
                gearCache = { __out = {} }, gearN = 0 }
  ns.scanJob = job
  local getTL = C_AuctionHouse.GetReplicateItemTimeLeft
  local function step()
    if ns.scanJob ~= job or not ns.scanning then return end
    -- the AH being closed is not fatal: the client may still hold the data. Only stop if it is really gone.
    if not ns.ahOpen and not ns.scanClosedNoted then ns.scanClosedNoted = true; Log("scan: AH closed while reading, trying to finish") end
    if (C_AuctionHouse.GetNumReplicateItems() or 0) < job.n then ScanLost("AH closed, data cleared"); return end
    local stop = math.min(job.n, job.i + SCAN_SLICE)
    local got0 = job.total
    local items, owners, ownerIdx = job.items, job.owners, job.ownerIdx
    for i = job.i, stop - 1 do
      local _, _, count, quality, _, _, _, minBid, _, buyout, _, _, _, owner, _, _, itemID =
        C_AuctionHouse.GetReplicateItemInfo(i)
      if not itemID and C_AuctionHouse.GetReplicateItemLink then
        local link = C_AuctionHouse.GetReplicateItemLink(i)
        itemID = link and tonumber(link:match("item:(%d+)"))
      end
      if itemID then
        local e = items[itemID]
        if not e then e = { a = {} }; items[itemID] = e end
        e.q = e.q or quality
        local oi = 0
        if owner and owner ~= "" then
          oi = ownerIdx[owner]
          if not oi then oi = #owners + 1; owners[oi] = owner; ownerIdx[owner] = oi end
        else
          job.noOwner = job.noOwner + 1
        end
        local a = e.a
        a[#a + 1] = count or 1
        a[#a + 1] = buyout or 0
        a[#a + 1] = minBid or 0
        a[#a + 1] = oi
        a[#a + 1] = (getTL and getTL(i)) or 0   -- 1 short .. 4 very long
        job.total = job.total + 1
        if ns.GearNote and (quality or 0) >= 2 then
          local okG = pcall(ns.GearNote, i, itemID, quality, count, buyout, job.gearCache)
          if okG then job.gearN = job.gearN + 1 end
        end
      end
    end
    if job.total == got0 and stop > job.i and not ns.ahOpen then ScanLost("AH closed, data cleared"); return end
    job.i = stop
    ns.scanProgress = job.n > 0 and (job.i / job.n) or 1
    if job.i < job.n then C_Timer.After(0, step); return end
    -- all auctions read
    local waited = GetTime() - (ns.scanFirstData or GetTime())
    Log(("scan pass %d: %d auctions, %.0f%% without seller, %.0fs since data arrived"):format(job.pass, job.total,
        job.total > 0 and 100 * job.noOwner / job.total or 0, waited))
    -- re-read up to 3 more times while seller names are still arriving, but never past 90 s: then save what we have
    if job.total > 0 and job.noOwner / job.total > 0.05 and job.pass < 4 and waited < 90 then
      ns.scanBest = job   -- complete prices: kept in case the next pass is cut short
      C_Timer.After(5, function() ProcessReplicate(job.pass + 1) end)
      return
    end
    if job.total == 0 and not ns.ahOpen then ScanLost("AH closed before the data was read"); return end
    if job.total == 0 then
      -- the server returned nothing (throttled or failed): keep the previous scan
      ns.scanning, ns.scanJob = false, nil
      Log("scan returned 0 auctions: kept the previous scan")
      P("full scan came back empty (server throttle?): kept the previous scan")
      return
    end
    SaveScanJob(job)
  end
  step = (function(inner) return function() local ok, err = pcall(inner)
    if not ok then
      Log("scan error: " .. tostring(err))
      if not ns.ahOpen or ns.scanBest then ScanLost("read error: " .. tostring(err))
      else ns.scanning, ns.scanJob = false, nil; P("|cffff5555scan error:|r " .. tostring(err)) end
    end end end)(step)
  step()
end

---------------------------------------------------------------- own sales: mailbox + owned auctions
local function ScanMail()
  if not (GetInboxNumItems and GetInboxHeaderInfo) then return end
  local added, seenNow = 0, {}
  DB.seenMailN = DB.seenMailN or {}
  for i = 1, GetInboxNumItems() do
    local _, _, sender, subject, money, _, daysLeft = GetInboxHeaderInfo(i)
    if subject and daysLeft then
      local itype, itemName, buyer, bid, buyout, deposit, cut
      if GetInboxInvoiceInfo then itype, itemName, buyer, bid, buyout, deposit, cut = GetInboxInvoiceInfo(i) end
      if itype or subject:find("[Aa]uction") then
        local arrive = time() - math.floor((30 - daysLeft) * 86400)
        local key = subject .. "|" .. tostring(money) .. "|" .. math.floor(arrive / 1800)
        -- 0.45.2: identical mails (same subject, gold and half hour) are counted, not merged into one
        seenNow[key] = (seenNow[key] or 0) + 1
        local had = DB.seenMailN[key] or (DB.seenMail[key] and 1 or 0)
        if seenNow[key] > had then
          DB.seenMailN[key] = seenNow[key]
          DB.seenMail[key] = arrive
          DB.sales[#DB.sales + 1] = { t = arrive, subj = subject, money = money, type = itype, item = itemName,
                                      bid = bid, buyout = buyout, dep = deposit, cut = cut, char = CharKey() }
          added = added + 1
          if ns.SN and ns.SN.OnMail then pcall(ns.SN.OnMail, subject, itype, itemName, bid, buyout, cut, money) end
        end
      end
    end
  end
  while #DB.sales > 10000 do table.remove(DB.sales, 1) end
  if added > 0 then P(("recorded %d auction mails"):format(added)) end
end

-- Your own sales since time t0, from "Auction successful" mails (recorded when the mailbox is opened;
-- the mail arrives ~1h after the sale). One mail can be seen twice (before/after taking the gold): dedupe.
function ns.SoldSince(t0)
  local out, seen, me = {}, {}, CharKey()
  for _, m in ipairs(DB.sales or {}) do
    local subj = m.subj or ""
    if m.t and m.t >= t0 and (m.char == nil or m.char == me) and (m.type == "seller" or subj:find("^Auction successful")) then
      local name = m.item or subj:match("^Auction successful: (.-) %(%d+%)$") or subj:match("^Auction successful: (.+)$")
      local key = subj .. "|" .. tostring(m.bid) .. "|" .. math.floor(m.t / 300)
      if name and not seen[key] then
        seen[key] = true
        local n = tonumber(subj:match("%((%d+)%)$")) or 1
        local o = out[name] or { n = 0, net = 0, mails = 0 }
        o.n, o.mails = o.n + n, o.mails + 1
        o.net = o.net + math.max(0, (m.bid or 0) - (m.cut or 0))
        out[name] = o
      end
    end
  end
  -- sold on the AH but the mail hasn't arrived yet: your owned-auctions list marks them as sold (status 1)
  local ow = DB.owned and DB.owned[me]
  if ow and ow.list and (ow.t or 0) >= t0 then
    for _, a in ipairs(ow.list) do
      if (a.st or 0) == 1 and a.id then
        local name = ItemName(a.id)
        local o = out[name] or { n = 0, net = 0, mails = 0 }
        o.n = o.n + (a.q or 0)
        -- sold entries report the total for the whole auction (active ones report the unit price)
        o.net = o.net + math.floor((a.b or 0) * 0.95)
        o.pending = (o.pending or 0) + (a.q or 0)
        out[name] = o
      end
    end
  end
  return out
end
function ns.TodayStart()
  local d = date("*t"); d.hour, d.min, d.sec = 0, 0, 0
  return time(d)
end

-- per-unit price of one of your listings (older snapshots only have the stack total b)
function ns.OwnU(a) return a.u or (a.b and math.floor(a.b / math.max(1, a.q or 1) + 0.5)) end
local function SaveOwned()
  local list = {}
  local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
  for i = 1, n do
    local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
    if o and o.itemKey then
      -- buyoutAmount of an owned auction is the WHOLE stack; u = per unit (what the price lists show)
      list[#list + 1] = { id = o.itemKey.itemID, q = o.quantity, b = o.buyoutAmount, st = o.status, tl = o.timeLeftSeconds,
                          u = o.buyoutAmount and math.floor(o.buyoutAmount / math.max(1, o.quantity or 1) + 0.5) }
    end
  end
  if ns.ahNeutral then
    DB.ownedNeutral = DB.ownedNeutral or {}
    DB.ownedNeutral[CharKey()] = { t = time(), list = list }
    return
  end
  DB.owned[CharKey()] = { t = time(), list = list }
  if ns.lastPostAt and GetTime() - ns.lastPostAt < 120 then
    local best
    for _, o in ipairs(list) do if o.tl and (not best or o.tl > best.tl) then best = o end end
    if best then Log(("owned after post: %d x%d time left %d min"):format(best.id or 0, best.q or 0, math.floor((best.tl or 0) / 60))) end
    ns.lastPostAt = nil
  end
end

function ns.StartScan()
  if not ns.ahOpen then P("open the auction house first") return end
  if ns.scanning then P("scan already running") return end
  if not ns.RecordAH() then
    P(("this client (%s) doesn't record AH data, so full scans are off here. Live searches still work. /fp client record makes it a recording client."):format(ns.Client().id))
    return
  end
  local wait = 900 - (time() - math.max(DB.lastFullScan or 0, DB.lastNeutralScan or 0))
  if wait > 0 then P(("last full scan was <15 min ago; server may ignore this (try in %d min)"):format(math.ceil(wait / 60))) end
  ns.scanning, ns.scanFirstData, ns.scanBest, ns.scanSaving, ns.scanClosedNoted = true, nil, nil, nil, nil
  ns.scanKey, ns.scanNeutral = AHKey(), ns.ahNeutral and true or false
  if ns.scanNeutral then P("neutral AH: this scan is saved separately (" .. ns.scanKey .. "), your Alliance prices stay untouched") end
  DB.scanReq = time()
  local t0 = GetTime()
  ns.scanStarted = t0
  C_Timer.After(90, function()
    if ns.scanning and ns.scanStarted == t0 and not ns.scanJob then
      ns.scanning = false
      if not ns.ahOpen then DB.scanLost = time() end
      Log("scan timed out after 90s" .. (ns.lastError and (" (last error: " .. ns.lastError .. ")") or ""))
      P("scan timed out (throttled?). Try again later.") ns.Refresh()
    end
  end)
  local ok = call(C_AuctionHouse.ReplicateItems)
  Log("scan requested" .. (ok and "" or " - call failed"))
  P("full scan requested...")
end

---------------------------------------------------------------- targeted search
-- Competitor tracking: the AH names the seller when a price level has a single owner.
-- DB.sellers[name] = { first, last, items = { [itemID] = { p = last price, lo = lowest, q = qty, t, n = times seen } } }
-- DB.front[itemID] = recent history of who sat at the cheapest price level (max 300 entries per item)
local function NoteSellers(id, rows)
  if not DB then return end
  DB.sellers = DB.sellers or {}; DB.front = DB.front or {}
  local me = UnitName("player")
  local now = time()
  local names = {}
  for idx, x in ipairs(rows) do
    local list = x.owners
    if type(list) == "table" then
      for _, nm in ipairs(list) do
        if type(nm) == "string" and nm ~= "" and nm ~= me and nm ~= "player" then
          local s = DB.sellers[nm]
          if not s then s = { first = now, items = {} }; DB.sellers[nm] = s end
          s.last = now
          local it = s.items[id] or {}
          it.p = math.floor(x.unit or 0); it.t = now; it.n = (it.n or 0) + 1
          if (x.nOwn or #list) == 1 then it.q = (x.qty or 0) - (x.own or 0) end
          if not it.lo or it.p < it.lo then it.lo = it.p end
          s.items[id] = it
        end
      end
    end
    if idx == 1 then
      local who
      if type(list) == "table" and #list > 0 then who = table.concat(list, ",") end
      local h = DB.front[id] or {}
      h[#h + 1] = { t = now, p = math.floor(x.unit or 0), q = x.qty or 0, w = who or "?", n = x.nOwn or (list and #list) or 0, mine = (x.own or 0) > 0 }
      while #h > 300 do table.remove(h, 1) end
      DB.front[id] = h
    end
  end
end
ns.NoteSellers = NoteSellers
-- one line for tooltips: who sits at the cheapest level(s) right now
function ns.FrontSellers(id, levels)
  local s = ns.searchCache and ns.searchCache[id]
  if not (s and s.rows) then return nil end
  local out = {}
  for i = 1, math.min(levels or 3, #s.rows) do
    local x = s.rows[i]
    local who = (type(x.owners) == "table" and #x.owners > 0) and table.concat(x.owners, ", ") or ((x.nOwn and x.nOwn > 1) and (x.nOwn .. " sellers") or "?")
    if (x.own or 0) > 0 then who = who .. " (incl. you)" end
    out[#out + 1] = ("%s x%d: %s"):format(money(math.floor(x.unit or 0)), x.qty or 0, who)
  end
  return table.concat(out, "\n")
end

-- Search history (v0.15): DB.shist[itemID] = { "t|unit:qty:yours:sellers:name;...", ... }
-- one entry per item per 5 minutes, top 10 price levels, kept 3 days
local function SaveHistory(id, rows)
  if not DB or #rows == 0 then return end
  DB.shist = DB.shist or {}
  local h = DB.shist[id]
  if not h then h = {}; DB.shist[id] = h end
  local now = time()
  local last = h[#h] and tonumber(h[#h]:match("^(%d+)"))
  if last and now - last < 300 then return end
  local parts = {}
  for i = 1, math.min(10, #rows) do
    local x = rows[i]
    local who = ""
    if type(x.owners) == "table" and #x.owners == 1 then who = tostring(x.owners[1]):gsub("[|;:]", "") end
    parts[#parts + 1] = ("%d:%d:%d:%d:%s"):format(math.floor(x.unit or 0), x.qty or 0, x.own or 0, x.nOwn or 0, who)
  end
  h[#h + 1] = now .. "|" .. table.concat(parts, ";")
  while #h > 0 and now - (tonumber(h[1]:match("^(%d+)")) or now) > 3 * 86400 do table.remove(h, 1) end
end

---------------------------------------------------------------- Tape (0.42.4): every change in a watched item's price ladder, at refresh speed
-- Each search result for a taped item (default: Flask of Distilled Wisdom) is compared with the previous one and
-- only the price levels that changed are written. DB.tape[id] = list of lines:
--   "t|K|p:q:own:n:who;..."  keyframe = the whole ladder (first result, or after a gap of more than 20 s)
--   "t|D|p:dq:down:n:who;..." changes since the last result (dq/down = change in total/your quantity at that price)
-- t = epoch seconds to 0.1 s, p = unit price in copper, n = number of sellers on the level, who = seller if only one.
-- Levels above the deepest price both results reached are ignored, so a partly loaded ladder isn't read as sales.
do
local tapeLast, tapeLastT = {}, {}
local gtBase, epBase
local function PreciseNow()
  if not gtBase then gtBase, epBase = GetTime(), time() end
  return epBase + (GetTime() - gtBase)
end
function ns.TapeIds() DB.tapeIds = DB.tapeIds or { [13511] = true }; return DB.tapeIds end
ns.TapeRecord = function(id, rows)
  if not DB or ns.ahNeutral or not ns.TapeIds()[id] or #rows == 0 then return end
  DB.tape = DB.tape or {}
  local list = DB.tape[id]; if not list then list = {}; DB.tape[id] = list end
  local now = PreciseNow()
  local cur, curMax = {}, 0
  for _, x in ipairs(rows) do
    local p = math.floor(x.unit or 0)
    local c = cur[p] or { q = 0, own = 0, n = 0, who = "" }
    c.q = c.q + (x.qty or 0); c.own = c.own + (x.own or 0); c.n = c.n + (x.nOwn or 0)
    c.who = (type(x.owners) == "table" and #x.owners == 1 and (x.nOwn or 1) == 1) and tostring(x.owners[1]):gsub("[|;:]", "") or ""
    cur[p] = c
    if p > curMax then curMax = p end
  end
  local prev, parts, kind = tapeLast[id], {}, "D"
  if not prev or now - (tapeLastT[id] or 0) > 20 then
    kind = "K"
    local ps = {}
    for p in pairs(cur) do ps[#ps + 1] = p end
    table.sort(ps)
    for _, p in ipairs(ps) do local c = cur[p]; parts[#parts + 1] = ("%d:%d:%d:%d:%s"):format(p, c.q, c.own, c.n, c.who) end
  else
    local prevMax = 0
    for p in pairs(prev) do if p > prevMax then prevMax = p end end
    local lim = math.min(prevMax, curMax)
    local seen, ps = {}, {}
    for p in pairs(cur) do if p <= lim then seen[p] = true; ps[#ps + 1] = p end end
    for p in pairs(prev) do if p <= lim and not seen[p] then ps[#ps + 1] = p end end
    table.sort(ps)
    for _, p in ipairs(ps) do
      local a, b = prev[p], cur[p]
      local dq = (b and b.q or 0) - (a and a.q or 0)
      local down = (b and b.own or 0) - (a and a.own or 0)
      if dq ~= 0 or down ~= 0 or (a and b and a.who ~= b.who) then
        parts[#parts + 1] = ("%d:%d:%d:%d:%s"):format(p, dq, down, b and b.n or 0, b and b.who or "")
      end
    end
  end
  tapeLast[id], tapeLastT[id] = cur, now
  if #parts == 0 then return end
  list[#list + 1] = ("%.1f|%s|%s"):format(now, kind, table.concat(parts, ";"))
  -- keep 7 days and at most 60,000 lines per item (trimmed in one pass when over)
  local first = tonumber(list[1]:match("^([%d%.]+)")) or now
  if #list > 62000 or first < now - 7 * 86400 then
    local keep, cut = {}, now - 7 * 86400
    for i = math.max(1, #list - 59999), #list do
      local t = tonumber(list[i]:match("^([%d%.]+)")) or now
      if t >= cut then keep[#keep + 1] = list[i] end
    end
    DB.tape[id] = keep
  end
end
function ns.TapeCommand(arg)
  local ids = ns.TapeIds()
  local verb, rest = (arg or ""):match("^(%S*)%s*(.*)$")
  local n = tonumber(rest)
  if verb == "add" and n then ids[n] = true; P("tape: recording " .. ItemName(n))
  elseif (verb == "del" or verb == "remove") and n then ids[n] = nil; P("tape: stopped " .. ItemName(n))
  elseif verb == "clear" then DB.tape = {}; tapeLast = {}; P("tape: cleared")
  end
  for id in pairs(ids) do
    local l = DB.tape and DB.tape[id] or {}
    P(("tape: %s - %d lines%s"):format(ItemName(id), #l, #l > 0 and (", last " .. date("%H:%M:%S", math.floor(tonumber(l[#l]:match("^([%d%.]+)")) or 0))) or ""))
  end
  P("tape: /fp tape add <itemID> | del <itemID> | clear")
end
end

local function SaveSample(id, kind, rows)
  if ns.ahNeutral then return end   -- neutral AH prices never go into the faction history
  if ns.RecordAH() then   -- reader client: no seller/front/search history, tape or meter saved (live results stay in ns.searchCache)
    pcall(NoteSellers, id, rows)
    pcall(SaveHistory, id, rows)
    local okT, errT = pcall(ns.TapeRecord, id, rows)
    if not okT then Log("tape: " .. tostring(errT)) end
    if ns.MT and ns.MT.Record then local okM, errM = pcall(ns.MT.Record, id, rows); if not okM then Log("meter: " .. tostring(errM)) end end
  end
  if ns.SN and ns.SN.Note then pcall(ns.SN.Note, id, rows) end
  if ns.SN and ns.SN.OwnWatch then pcall(ns.SN.OwnWatch, id, rows) end
  if ns.SN and ns.SN.DumpWatch then pcall(ns.SN.DumpWatch, id, rows) end
  local r = {}
  for i = 1, math.min(#rows, 15) do
    local x = rows[i]
    r[#r + 1] = x.qty; r[#r + 1] = math.floor(x.unit or 0); r[#r + 1] = x.buyout or 0; r[#r + 1] = x.mine and 1 or 0
  end
  DB.samples[id] = { t = time(), k = kind, r = r }
end

local function DoSearch(id)
  if ns.SN and ns.SN.QueueBusy and ns.SN.QueueBusy() then return end   -- 0.55.5: would knock our queued message out
  if ns.SN and ns.SN.InProbeWin and ns.SN.InProbeWin() then return end   -- 0.56.2: probe window: price checks only
  local key = C_AuctionHouse.MakeItemKey(id)
  local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
  ns.search = { itemID = id, pending = true, time = GetTime(), tp = (GetTimePreciseSec and GetTimePreciseSec()) or GetTime(), rows = {} }
  ns.ownSearch = { id = id, t = GetTime() }   -- 0.62.2: results of this search are ours (Trader, price checks...), not your click
  local ok = call(C_AuctionHouse.SendSearchQuery, key, { { sortOrder = po, reverseSort = false } }, true)
  if not ok then ns.search = nil end
  if ok and ns.SN and ns.SN.TR then pcall(ns.SN.TR, "s") end
  ns.Refresh()
end

-- 0.46.6: how long the AH takes to answer each request (search, price check, confirm), in ms
function ns.TM(kind, dt, extra)
  if not DB then return end
  DB.tm = DB.tm or {}
  local L = DB.tm[kind] or {}
  DB.tm[kind] = L
  L[#L + 1] = { t = time(), ms = math.floor(dt * 1000 + 0.5), x = extra }
  while #L > 400 do table.remove(L, 1) end
end
local function OnCommodityResults(id)
  if ns.search and ns.search.itemID == id and ns.search.pending and ns.search.time then pcall(ns.TM, "search", GetTime() - ns.search.time) end
  local rows = {}
  local n = C_AuctionHouse.GetNumCommoditySearchResults(id) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
    if r and ns.RawRow then pcall(ns.RawRow, id, i, r) end
    if r then rows[#rows + 1] = { qty = r.quantity, unit = r.unitPrice, mine = r.containsOwnerItem or false,
                                  own = r.numOwnerItems or ((r.containsOwnerItem and r.quantity) or 0),
                                  owners = r.owners, nOwn = r.totalNumberOfOwners, aid = r.auctionID, tl = r.timeLeftSeconds } end
  end
  table.sort(rows, function(a, b) return a.unit < b.unit end)
  if ns.RawSearch then pcall(ns.RawSearch, id, n) end
  ns.search = { itemID = id, kind = "commodity", rows = rows, time = GetTime(), rTP = (GetTimePreciseSec and GetTimePreciseSec()) or GetTime() }
  ns.searchCache[id] = ns.search
  SaveSample(id, "commodity", rows)
  local ours = ns.ownSearch and ns.ownSearch.id == id and GetTime() - ns.ownSearch.t < 15
  if ours then ns.ownSearch = nil end
  if ns.RepostOnResults then local okR, errR = pcall(ns.RepostOnResults, id, ours); if not okR then Log("repost: " .. tostring(errR)) end end
  ns.Refresh()
  if ns.SN and ns.SN.TR then pcall(ns.SN.TR, "r") end
  if ns.SN and ns.SN.Step then C_Timer.After(0, function() pcall(ns.SN.Step) end) end   -- 0.53.3: act on the new list now
end

local function OnItemResults(itemKey)
  if not itemKey or not itemKey.itemID then return end
  local id, rows = itemKey.itemID, {}
  local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  -- Forever groups identical listings of items that don't stack (writs, bags, gear): one row = `quantity` separate
  -- auctions, and buyoutAmount is the price of ONE of them; a bid buys one. Stackable items: one row = one stack.
  local _, _, _, _, _, _, _, maxStack = ItemInfo(id)
  maxStack = maxStack or (DB.items[id] and DB.items[id].st) or 1
  local grouped = maxStack <= 1
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    if r and r.buyoutAmount and r.buyoutAmount > 0 then
      local q = math.max(1, r.quantity or 1)
      local own = 0
      if r.containsOwnerItem then own = grouped and (r.numOwnerItems or 1) or q end
      rows[#rows + 1] = { auctionID = r.auctionID, qty = q, buyout = r.buyoutAmount, link = r.itemLink, grouped = grouped,
                          unit = grouped and r.buyoutAmount or (r.buyoutAmount / q), mine = r.containsOwnerItem or false, own = own,
                          owners = r.owners, nOwn = r.totalNumberOfOwners }
    end
  end
  table.sort(rows, function(a, b) return a.unit < b.unit end)
  ns.search = { itemID = id, kind = "item", rows = rows, time = GetTime() }
  ns.searchCache[id] = ns.search
  SaveSample(id, "item", rows)
  ns.Refresh()
end

ns.searchCache = {}
-- allowStale: a search marked stale (you just posted into it) is still the best price picture for display;
-- only posting decisions insist on a non-stale search
local function Fresh(id, maxAge, allowStale)
  local s = ns.searchCache[id]
  if ns.search and ns.search.itemID == id and not ns.search.pending then s = ns.search end
  if s and s.itemID == id and not s.pending and (allowStale or not s.stale) and (GetTime() - s.time) < (maxAge or 45) then return s end
end

local function Searching(id)
  local s = ns.search
  return s and s.itemID == id and s.pending and (GetTime() - s.time) < 10
end

-- units at this price level that are NOT yours (commodity rows mix everyone's units at one price)
local function Others(r)
  local own = r.own
  if own == nil then own = r.mine and (r.qty or 1) or 0 end
  return math.max(0, (r.qty or 1) - own)
end
ns.Others = Others
local function LowestOther(s)
  for _, r in ipairs(s.rows) do if Others(r) > 0 and r.unit and r.unit > 0 then return r.unit end end
end
-- cheapest price level with at least n units listed by others (ignores 1-4 unit dumps)
local function LowestOtherDepth(s, n)
  local got, last = 0, nil
  for _, r in ipairs(s.rows) do
    local o = Others(r)
    if o > 0 and r.unit and r.unit > 0 then got = got + o; last = r.unit; if got >= n then return r.unit end end
  end
  return last
end
ns.LowestOtherDepth = LowestOtherDepth

---------------------------------------------------------------- plan progress
-- Two plan tracks: "main" (Workhorse: approved cycles or Plan.lua) and "proj" (a longer project, e.g. levelling Cooking)
local TRACK = "main"
local function Plan()
  if TRACK == "proj" then return ns.ProjPlan() end
  if DB and DB.genPlan and DB.genPlan.active then return DB.genPlan end   -- approved in-game plan
  return ForeverPlan_Plan
end

-- the Project track: an in-game project (/fp bags) until a new Plan.lua project arrives
function ns.ProjPlan()
  if DB and DB.genProj and DB.genProj.active then return DB.genProj end
  return ForeverPlan_Project
end

local function Prog()
  local c = CharDB()
  local plan = Plan()
  local key = TRACK == "proj" and "projProgress" or "progress"
  local id = (plan and plan.id) or "none"
  if not c[key] or c[key].planId ~= id then c[key] = { planId = id, step = 1, state = {} } end
  return c[key]
end

-- run f with the given track active; actions it returns also run in that track
local function WithTrack(t, f, ...)
  local prev = TRACK
  TRACK = t
  local ok, d = pcall(f, ...)
  TRACK = prev
  if not ok then error(d) end
  if type(d) == "table" and d.run then
    local r = d.run
    d.run = function() local p2 = TRACK; TRACK = t; local ok2, e = pcall(r); TRACK = p2; if not ok2 then error(e) end end
  end
  return d
end

function ns.CurStep()
  local plan = Plan()
  if not plan or not plan.steps then return end
  local pr = Prog()
  return plan.steps[pr.step], pr
end

function ns.Advance(msg)
  local pr = Prog()
  pr.step, pr.state = pr.step + 1, {}
  if not ns.actWin or ns.actWin == "plan" then ns.quote, ns.quotePending = nil, nil end
  ns.postConfirm = nil
  if msg then P(msg) end
  ns.Refresh()
end

-- How many still to buy in this step. Counts what THIS step bought (purchases may arrive by mail,
-- so bag counts can't be trusted). target = top up bags to N (checked once, at step start).
local function BuyNeed(step, st)
  if st.need == nil then
    local have = ItemCount(step.itemID)
    st.need = step.target and math.max(0, step.target - have) or (step.qty or 0)
    st.bought = 0
  end
  return st.need - (st.bought or 0)
end

---------------------------------------------------------------- deciders: return {label, text, run?, done?}
local D = {}

D.note = function(step) return { label = "OK", text = step.text or "", run = function() ns.Advance() end } end

-- use an item from your bags (e.g. learn a recipe or a cookbook); done once it is gone or used once
D.use = function(step, st)
  local id = step.itemID
  local sk = step.prof and CharDB().skills and CharDB().skills[step.prof]
  if sk and step.cap and (sk[2] or 0) >= step.cap then return { done = true } end   -- rank already learned
  if step.recipeOf then   -- recipe already known
    local pr = CharDB().recipes and CharDB().recipes[step.prof or ""]
    local r = pr and pr.list and (pr.list[step.recipeOf] or pr.list[tostring(step.recipeOf)])
    if r and r.learned then return { done = true } end
  end
  local head = ("Use %s"):format(ItemName(id)) .. (step.why and ("\n" .. step.why) or "")
  if st.used and ItemCount(id) < (st.base or 1) then return { done = true } end
  if st.base == nil then st.base = ItemCount(id) end
  local bag, slot = FindInBags(id)
  if not bag then
    if st.used then return { done = true } end
    return { label = "(not in bags)", text = head .. "\nCollect it from the mailbox first." }
  end
  return { label = "Use " .. ItemName(id), text = head, secure = { bag = bag, slot = slot },
           after = function() st.used = true; Log(("use %d"):format(id)) end }
end

-- learn from an open trainer: the first service whose name contains step.match
D.train = function(step, st)
  local head = ("Train: %s"):format(step.match) .. (step.where and ("\n" .. step.where) or "")
  if st.done then return { done = true } end
  local sk = step.prof and CharDB().skills and CharDB().skills[step.prof]
  if sk and step.cap and (sk[2] or 0) >= step.cap then return { done = true } end   -- already have this rank
  if not (GetNumTrainerServices and ns.trainerOpen) then return { label = "(open the trainer)", text = head } end
  for i = 1, GetNumTrainerServices() do
    local name, _, kind = GetTrainerServiceInfo(i)
    if name and name:find(step.match, 1, true) then
      if kind == "used" then return { done = true } end
      if kind ~= "available" then return { label = "(not available)", text = head .. "\nThe trainer lists it but you can't learn it yet." } end
      return { label = "Learn " .. name, text = head, run = function() st.done = true; call(BuyTrainerService, i); Log("train " .. name) end }
    end
  end
  return { label = "(not here)", text = head .. "\nThis trainer doesn't teach it." }
end

D.scan = function(step, st)
  st.since = st.since or time()
  -- a scan that already happened (e.g. the automatic one on AH open) satisfies this step
  if DB.lastFullScan and not ns.scanning and (DB.lastFullScan >= st.since or time() - DB.lastFullScan < 600) then
    return { done = true }
  end
  local ago = DB.lastFullScan and math.floor((time() - DB.lastFullScan) / 60)
  local t = (step.text or "Full AH scan") .. (ago and ("\nLast scan: %d min ago"):format(ago) or "")
  if ns.scanning then
    local j = ns.scanJob
    local prog = j and ("reading pass %d: %d%%"):format(j.pass, math.floor(100 * (ns.scanProgress or 0)))
               or ("waiting for the server (%ds)"):format(math.floor(GetTime() - (ns.scanStarted or GetTime())))
    return { label = "Scanning...", text = t .. "\n" .. prog }
  end
  local wait = 900 - (time() - (DB.lastFullScan or 0))
  if wait > 0 then
    return { label = ("Scan in %d:%02d"):format(math.floor(wait / 60), wait % 60),
             text = t .. "\nServer allows one full scan per 15 min. Wait, or press Skip and scan next visit." }
  end
  if not ns.ahOpen then return { label = "(AH closed)", text = t .. "\nGo to the auctioneer." } end
  return { label = "Full scan", text = t, run = ns.StartScan }
end

-- "Requires Alchemy (180)" from an item's tooltip
local function ReqSkill(itemID)
  if not (C_TooltipInfo and C_TooltipInfo.GetItemByID) then return end
  local ok, data = pcall(C_TooltipInfo.GetItemByID, itemID)
  if not ok or not data or not data.lines then return end
  for _, line in ipairs(data.lines) do
    local t = line.leftText
    if t then
      local prof, n = t:match("Requires (.-) %((%d+)%)")
      if prof and n then return prof, tonumber(n) end
    end
  end
end

-- price needed to buy `rem` units from a commodity search (other sellers only)
local function PriceFor(s, rem)
  local got, last = 0, nil
  for _, r in ipairs(s.rows or {}) do
    if not r.mine then got, last = got + r.qty, r.unit; if got >= rem then return last end end
  end
  return last
end

D.buy = function(step, st)
  local id = step.itemID
  local rem = BuyNeed(step, st)
  local maxU = st.maxOverride or step.maxUnit
  local head = ("Buy %s: %d more (bought %d), max %s each"):format(ItemName(id), math.max(rem, 0), st.bought or 0, money(maxU))
  if rem <= 0 then return { done = true } end
  if step.maxReq then
    local prof, n = ReqSkill(id)
    if not n then
      head = head .. " [req ?]"
    else
      head = head .. (" [req %s %d]"):format(prof, n)
      if n > step.maxReq then
        return { label = "(skip)", text = head .. ("\n|cffffaa00HOLD|r: requires %d, plan allows %d. Press Skip."):format(n, step.maxReq) }
      end
    end
  end
  if not ns.ahOpen then return { label = "(AH closed)", text = head .. "\nGo to the auction house." } end
  local pb = ns.pendingBuy
  if pb and pb.itemID == id then return { label = "Buying...", text = head .. "\nWaiting for the server to confirm." } end
  local q = ns.quote
  if q and q.itemID == id and C_AuctionHouse.GetQuoteDurationRemaining then
    local left = C_AuctionHouse.GetQuoteDurationRemaining()
    if left and left <= 0 then ns.quote = nil; q = nil end
  end
  if q and q.itemID == id then
    local left = C_AuctionHouse.GetQuoteDurationRemaining and C_AuctionHouse.GetQuoteDurationRemaining()
    return { label = "Confirm buy", text = head .. ("\nQuote: %d @ %s = %s%s"):format(q.qty, money(q.unit), money(q.total),
               left and ("  (expires in %ds)"):format(math.floor(left)) or ""),
      run = function()
        ns.quote = nil
        if ns.search then ns.search.stale = true end
        local t0 = GetTime()
        ns.pendingBuy = { st = st, itemID = id, qty = q.qty, unit = q.unit, t = t0, sweep = step.sweep, flip = step.flip }
        if call(C_AuctionHouse.ConfirmCommoditiesPurchase, id, q.qty) then
          Log(("confirm %d x%d @%d"):format(id, q.qty, math.floor(q.unit)))
          C_Timer.After(20, function()
            local pb = ns.pendingBuy
            if pb and pb.t == t0 then
              ns.pendingBuy = nil
              Log(("no result for %d x%d after 20s (not counted)"):format(id, q.qty))
              P("no purchase confirmation from the server; not counted. Press to retry.")
              if ns.search then ns.search.stale = true end
              ns.Refresh()
            end
          end)
        else
          ns.pendingBuy = nil
        end
      end }
  end
  if ns.quotePending then return { label = "Waiting...", text = head .. "\nWaiting for price quote..." } end
  if st.needMax and st.needMax > maxU then
    local need = st.needMax
    local pct = math.floor((need / step.maxUnit - 1) * 100 + 0.5)
    return { label = ("Still buy (max %s)"):format(money(need)), text = head .. ("\n|cffffaa00HOLD|r: the price is now %s. Press to raise this step's max to %s (+%d%%), then press again to buy. Or Skip."):format(money(need), money(need), pct),
             run = function() st.maxOverride, st.needMax = need, nil; Log(("still buy %d: max %d -> %d"):format(id, step.maxUnit, need)); ns.Refresh() end }
  end
  if Searching(id) then return { label = "Searching...", text = head } end
  local s = Fresh(id)
  -- fast path for bulk (commodity) items: ask for a quote straight away, no search press
  if not s and step.fast and not st.slow then
    local ok, info = pcall(C_AuctionHouse.GetItemKeyInfo, C_AuctionHouse.MakeItemKey(id))
    if ok and info and info.isCommodity then
      return { label = ("Buy %d"):format(rem), text = head .. "\nFast buy: quote first, you confirm next.",
        run = function()
          ns.quotePending = { itemID = id, qty = rem, maxUnit = maxU, st = st, t = GetTime() }
          if not call(C_AuctionHouse.StartCommoditiesPurchase, id, rem) then ns.quotePending = nil; st.slow = true end
          ns.Refresh()
        end }
    end
  end
  if not s then return { label = "Search", text = head, run = function() DoSearch(id) end } end
  if s.kind == "commodity" then
    local got, cost = 0, 0
    for _, r in ipairs(s.rows) do
      if not r.mine then
        if r.unit > maxU then break end
        local take = math.min(r.qty, rem - got)
        got, cost = got + take, cost + take * r.unit
        if got >= rem then break end
      end
    end
    if got == 0 then
      local need = PriceFor(s, rem) or LowestOther(s)
      if need then
        local pct = math.floor((need / step.maxUnit - 1) * 100 + 0.5)
        return { label = ("Still buy (max %s)"):format(money(need)), text = head .. ("\n|cffffaa00HOLD|r: cheapest %s > max. Press to raise this step's max to %s (+%d%%), then press again to buy. Or Skip."):format(money(LowestOther(s)), money(need), pct),
                 run = function() st.maxOverride = need; st.slow = true; Log(("still buy %d: max %d -> %d"):format(id, step.maxUnit, need)); ns.Refresh() end }
      end
      return { label = "Re-search", text = head .. ("\n|cffffaa00HOLD|r: cheapest %s > max. Skip or wait."):format(money(LowestOther(s))),
               run = function() DoSearch(id) end }
    end
    return { label = ("Quote %d"):format(got), text = head .. ("\n%d available at or below max, est. %s"):format(got, money(cost)),
      run = function()
        ns.quotePending = { itemID = id, qty = got, maxUnit = maxU, t = GetTime(), st = st }
        if not call(C_AuctionHouse.StartCommoditiesPurchase, id, got) then ns.quotePending = nil end
        ns.Refresh()
      end }
  end
  -- individual auctions: grouped rows (items that don't stack) sell one per bid; stacks sell whole
  local best
  for _, r in ipairs(s.rows) do
    if not r.mine and r.unit <= maxU then
      if r.grouped or r.qty <= rem then best = r break end
      if not best and r.qty <= rem * (step.overshoot or 2) then best = r end
    end
  end
  if not best then
    local need = LowestOther(s)
    if need then
      local pct = math.floor((need / step.maxUnit - 1) * 100 + 0.5)
      return { label = ("Still buy (max %s)"):format(money(need)), text = head .. ("\n|cffffaa00HOLD|r: nothing at or below max (cheapest %s). Press to raise this step's max to %s (+%d%%), then press again to buy. Or Skip."):format(money(need), money(need), pct),
               run = function() st.maxOverride = need; Log(("still buy %d: max %d -> %d"):format(id, step.maxUnit, need)); ns.Refresh() end }
    end
    return { label = "Re-search", text = head .. ("\n|cffffaa00HOLD|r: nothing at or below max (cheapest %s)."):format(money(LowestOther(s))),
             run = function() DoSearch(id) end }
  end
  local got = best.grouped and 1 or best.qty
  return { label = best.grouped and ("Buy 1 @ %s"):format(money(best.buyout)) or ("Buy stack of %d"):format(best.qty),
    text = head .. (best.grouped and ("\nOne listing @ %s (%d listed at this price)"):format(money(best.buyout), best.qty)
                    or ("\nStack %d @ %s each = %s total"):format(best.qty, money(best.unit), money(best.buyout))),
    run = function()
      s.stale = true
      st.bought = (st.bought or 0) + got
      if step.sweep then DB.sweepBought[id] = (DB.sweepBought[id] or 0) + got end
      ns.lastBid = { st = st, id = id, qty = got, sweep = step.sweep, t = GetTime() }
      if call(C_AuctionHouse.PlaceBid, best.auctionID, best.buyout) then
        Log(("buy %d x%d total %d%s"):format(id, got, best.buyout, best.grouped and " (one listing)" or ""))
        if ns.RepSpend then pcall(ns.RepSpend, id, got, best.buyout, false) end
        if ns.BB and ns.BB.Spend then pcall(ns.BB.Spend, id, got, best.buyout) end
        if ns.WT and ns.WT.Spend then pcall(ns.WT.Spend, id, got, best.buyout) end
      end
    end }
end

-- Live price guard before committing: maxUnit = an input must still be this cheap,
-- minUnit = an output must still sell at least this. On fail, skip the next `skip` steps.
D.check = function(step, st)
  local id = step.itemID
  local head = ("Check %s: %s"):format(ItemName(id),
    step.maxUnit and ("<= " .. money(step.maxUnit)) or (">= " .. money(step.minUnit)))
  if step.text then head = head .. "\n" .. step.text end
  if not ns.ahOpen then return { label = "(AH closed)", text = head .. "\nGo to the auction house." } end
  if Searching(id) then return { label = "Searching...", text = head } end
  local s = Fresh(id, 120)
  if not s then return { label = "Check price", text = head, run = function() DoSearch(id) end } end
  local lo = LowestOther(s)
  local ok = true
  if step.maxUnit and lo and lo > step.maxUnit then ok = false end
  if step.minUnit and (not lo or lo < step.minUnit) then ok = false end
  if ok then
    return { label = "OK (" .. money(lo) .. ")", text = head .. "\nStill worth it. Press to continue.",
             run = function() ns.Advance() end }
  end
  local n = step.skip or 0
  return { label = ("Skip %d steps"):format(n),
           text = head .. ("\n|cffffaa00Price moved|r: now %s. Not worth it; press to skip."):format(money(lo)),
           run = function()
             local pr = Prog()
             pr.step = pr.step + n
             ns.Advance("skipped " .. n .. " steps (price moved)")
           end }
end

-- Below-vendor sweep: from the latest full scan, queue every item listed under its vendor sell
-- price (with a margin), then buy them one press at a time. Purchases are tracked so the
-- vendorsell step sells exactly those units and nothing else.
local function BuildSweepQueue(step)
  local scan = DB.scans[AHKey()]
  if not scan then return {} end
  local minEach = step.minEach or 5          -- copper profit per unit
  local minTotal = step.minTotal or 20       -- copper profit per item line
  local stride = scan.stride or 4
  local q = {}
  local over = step.sell or {}
  for id, e in pairs(scan.items) do
    local m = DB.items[id]
    local live
    if m then
      -- the saved price can be stale (Forever hotfixed some, e.g. Iron Grenade 5s -> 1s25): use what the client says now,
      -- which is the same number the tooltip shows
      live = select(11, ItemInfo(id))
      if live and live > 0 then m.s = live else live = nil end
    end
    local vend = over[id] or (m and (m.sv or m.s))
    -- a real vendor payout or a live client price counts as verified; only an old saved price gets a test lot
    local verified = over[id] or (m and m.sv) or live
    if vend and vend > minEach then
      local maxU = vend - math.max(minEach, math.floor(vend * 0.05))
      local qty, profit = 0, 0
      local a = e.a
      for j = 1, #a, stride do
        local c, b = a[j], a[j + 1]
        local mine = stride == 5 and a[j + 3] ~= 0
        if b > 0 and not mine and b / c <= maxU then
          qty = qty + c
          profit = profit + (vend * c - b)
        end
      end
      if qty > 0 and profit >= minTotal then
        -- unverified = only an old saved price: listed in full but flagged CHECK, so you confirm the tooltip first
        q[#q + 1] = { id = id, max = maxU, qty = qty, vend = vend, est = profit, cost = vend * qty - profit, check = not verified }
      end
    end
  end
  -- deals: commodities listed far below their usual price, bought to relist (needs Market.lua)
  local dl = (ForeverPlan_Policy and ForeverPlan_Policy.deals) or {}
  local MK = ForeverPlan_Market and ForeverPlan_Market.items
  if dl.on ~= false and MK then
    local gold = GetMoney()
    local total, perItem = math.floor(gold * (dl.budgetShare or 0.30)), math.floor(gold * (dl.perItem or 0.15))
    local buyBelow, resaleAt = dl.buyBelow or 0.60, dl.resaleAt or 0.90
    local deals = {}
    for id, e in pairs(scan.items) do
      local mk, meta = MK[id], DB.items[id]
      if mk and mk.m and mk.m >= (dl.minPrice or 20) and (mk.v or 0) >= (dl.minDaily or 100) and (mk.tr or 0) >= (dl.minTrend or -0.25)
         and meta and (meta.st or 1) > 1 and not (dl.exclude and dl.exclude[id]) then
        local maxU = math.floor(mk.m * buyBelow)
        local resale = math.floor(mk.m * resaleAt)
        local cap = math.floor(mk.v * (dl.maxShare or 0.05))
        local qty, cost = 0, 0
        local rows = {}
        for j = 1, #e.a, stride do
          local c, b = e.a[j], e.a[j + 1]
          local oi = stride == 5 and e.a[j + 3] or 0
          local mine = oi ~= 0 and scan.owners and scan.owners[oi] == scan.me
          if b > 0 and not mine and b / c <= maxU then rows[#rows + 1] = { b / c, c } end
        end
        table.sort(rows, function(x, y) return x[1] < y[1] end)
        for _, r in ipairs(rows) do
          local t = math.min(r[2], cap - qty)
          if t <= 0 or cost + t * r[1] > perItem then break end
          qty, cost = qty + t, cost + t * r[1]
        end
        if qty > 0 then
          local unit = cost / qty
          local net = resale * 0.95 - unit
          if net >= (dl.minNet or 20) and net / unit >= (dl.minROI or 0.25) then
            deals[#deals + 1] = { id = id, max = math.ceil(rows[#rows] and math.min(maxU, rows[#rows][1]) or maxU), qty = qty, est = math.floor(net * qty),
                                  flip = true, cost = cost, median = mk.m, resale = resale, daily = mk.v }
          end
        end
      end
    end
    table.sort(deals, function(x, y) return x.est / math.max(1, x.cost) > y.est / math.max(1, y.cost) end)
    local spent = 0
    for _, x in ipairs(deals) do
      if spent + x.cost <= total then
        spent = spent + x.cost
        x.why = ("DEAL: %s vs usual %s, relist ~%s (sells ~%d/day)"):format(money(math.floor(x.cost / x.qty)), money(x.median), money(x.resale), x.daily)
        q[#q + 1] = x
        Log(("deal %d x%d avg %d median %d est %d"):format(x.id, x.qty, math.floor(x.cost / x.qty), x.median, x.est))
      end
    end
  end
  for _, x in ipairs(q) do x.roi = x.est / math.max(1, x.cost or 1) end
  table.sort(q, function(x, y) if x.roi ~= y.roi then return x.roi > y.roi end return x.est > y.est end)
  while #q > (step.maxItems or 20) do table.remove(q) end
  return q
end

-- Generic executor for a queue of {id, qty, max, why, sweep?}: one press = one AH action.
local function AnySearchPending()
  local s = ns.search
  return s and s.pending and (GetTime() - s.time) < 10
end

-- Generic executor for a queue of {id, qty, max, why, sweep?}: one press = one AH action.
-- st.auto (Sweep and Favor windows): item lookups (searches only read the AH) fire by themselves and
-- vanished items are skipped by themselves, so every press is a purchase step.
local function RunQueue(st, pre)
  local q = st.queue[st.i]
  if not q then return { done = true } end
  if not ns.ahOpen then return { label = "(AH closed)", text = pre .. "Go to the auction house." } end
  st.sub[st.i] = st.sub[st.i] or {}
  local sub = st.sub[st.i]
  local qty = q.qty
  if q.fill then
    if sub.need == nil then
      local cs = st.sub[q.fill.crateIdx]
      local crates = ((cs and cs.bought) or 0) + q.fill.owned
      qty = math.max(0, crates * q.fill.bundle - ItemCount(q.id))
      if qty == 0 then sub.need, sub.bought = 0, 0 end
    end
  end
  local idx = st.i
  local nextItem = function()
    if st.i ~= idx then return end            -- already moved on (a skip was queued twice)
    st.i = st.i + 1; ns.quote, ns.quotePending = nil, nil; ns.Refresh()
  end
  local autoSkip = function()                 -- queue a skip once for this queue position
    if not sub.skipQueued then sub.skipQueued = true; C_Timer.After(0, nextItem) end
  end
  local pseudo = { itemID = q.id, qty = qty, maxUnit = q.max, sweep = q.sweep, flip = q.flip, overshoot = (q.sweep or q.flip) and 1 or 2, fast = true }
  if st.auto then
    local busy = ns.quote or ns.quotePending or ns.pendingBuy
    local isCommodity = false
    local okK, info = pcall(C_AuctionHouse.GetItemKeyInfo, C_AuctionHouse.MakeItemKey(q.id))
    if okK and info and info.isCommodity then isCommodity = true end
    -- items sold one auction at a time need a lookup for their auction IDs; do it without a press
    local finished = sub.need ~= nil and (sub.need - (sub.bought or 0)) <= 0
    if sub.lookQueued then
      return { label = "Looking up...", text = pre .. ("[%d/%d] %s\n%s"):format(st.i, #st.queue, q.why or "", ItemName(q.id)) }
    end
    if not finished and (not isCommodity or sub.slow) and not busy and not Fresh(q.id) and not Searching(q.id)
       and not AnySearchPending() and (sub.looked or 0) < 2 then
      sub.looked = (sub.looked or 0) + 1
      sub.lookQueued = true
      C_Timer.After(0, function() sub.lookQueued = nil; if ns.ahOpen then DoSearch(q.id) end end)
      return { label = "Looking up...", text = pre .. ("[%d/%d] %s\n%s"):format(st.i, #st.queue, q.why or "", ItemName(q.id)) }
    end
    if not finished and (sub.looked or 0) >= 2 and not Fresh(q.id) and not Searching(q.id) and not busy then
      if not sub.skipQueued then Log(("queue: %d no search result, skipped"):format(q.id)) end
      autoSkip()
      return { label = "Skipping...", text = pre .. ItemName(q.id) .. ": no search result, skipped." }
    end
  end
  local d = D.buy(pseudo, sub)
  if d.done then
    st.i = st.i + 1
    return RunQueue(st, pre)
  end
  if st.auto and sub.slow ~= true and pseudo.fast and d.label == "Search" then sub.slow = true end
  local s = Fresh(q.id)
  if s and not ns.quote and not ns.quotePending and not ns.pendingBuy then
    local any = false
    for _, r in ipairs(s.rows) do if not r.mine and r.unit <= q.max then any = true break end end
    if not any and not q.noSkip then
      if st.auto then
        if not sub.skipQueued then Log(("queue: %d gone or above %d, skipped"):format(q.id, math.floor(q.max))) end
        autoSkip()
        return { label = "Skipping...", text = pre .. ItemName(q.id) .. ": gone or now above " .. money(q.max) .. "." }
      end
      return { label = "Next item", text = pre .. ItemName(q.id) .. ": gone or now above " .. money(q.max) .. ".", run = nextItem }
    end
  end
  d.text = pre .. ("[%d/%d] %s\n"):format(st.i, #st.queue, q.why or "") .. (d.text or "")
  return d
end

D.sweep = function(step, st)
  if not st.queue then
    st.queue = BuildSweepQueue(step)
    for _, x in ipairs(st.queue) do if not x.flip then x.sweep = true; x.why = (x.check and "CHECK vendor price in the tooltip: " or "below vendor price ") .. money(x.vend) end end
    st.i, st.sub = 1, {}
  end
  return RunQueue(st, "Sweep: buy below vendor price\n")
end

---------------------------------------------------------------- rules engine (ForeverPlan_Policy)
local function Policy() return ForeverPlan_Policy or {} end

local nameIndex
local function IdByName(n)
  if not nameIndex then
    nameIndex = {}
    for id, m in pairs(DB.items) do if m.n and not nameIndex[m.n] then nameIndex[m.n] = id end end
  end
  return nameIndex[n]
end

-- average unit price to buy `need` units from the latest full scan (other sellers only)
local function ScanLow(id, need)
  local scan = DB.scans[AHKey()]
  local e = scan and scan.items[id]
  if not e then return end
  local stride = scan.stride or 4
  local rows, a = {}, e.a
  for j = 1, #a, stride do
    local c, b = a[j], a[j + 1]
    local oi = stride == 5 and a[j + 3] or 0
    local mine = oi ~= 0 and scan.owners and scan.owners[oi] == scan.me
    if b > 0 and not mine then rows[#rows + 1] = { b / c, c } end
  end
  table.sort(rows, function(x, y) return x[1] < y[1] end)
  need = need or 1
  local got, cost = 0, 0
  for _, r in ipairs(rows) do
    local k = math.min(r[2], need - got)
    got, cost = got + k, cost + k * r[1]
    if got >= need then return cost / need end
  end
end

-- p-th percentile of the lowest price recorded across our scans (nil until minN scans exist)
local function Pctile(id, p, minN)
  local h = DB.hist[AHKey()] and DB.hist[AHKey()][id]
  local v = {}
  for _, rec in ipairs(h or {}) do
    local _, mn = rec:match("^(%d+):(%d+):")
    mn = tonumber(mn)
    if mn and mn > 0 then v[#v + 1] = mn end
  end
  if #v < (minN or 6) then return nil, #v end
  table.sort(v)
  return v[math.max(1, math.floor(#v * (p or 20) / 100 + 0.5))], #v
end

local function CurrencyByName(name)
  if not (C_CurrencyInfo and C_CurrencyInfo.GetCurrencyListSize) then return end
  for i = 1, C_CurrencyInfo.GetCurrencyListSize() do
    local info = C_CurrencyInfo.GetCurrencyListInfo(i)
    if info and info.name == name then return info.quantity end
  end
end
ns.CurrencyByName = CurrencyByName

local STANDING = { Hated = 1, Hostile = 2, Unfriendly = 3, Neutral = 4, Friendly = 5, Honored = 6, Revered = 7, Exalted = 8 }
local function FactionStanding(name)
  if C_Reputation and C_Reputation.GetNumFactions and C_Reputation.GetFactionDataByIndex then
    for i = 1, C_Reputation.GetNumFactions() do
      local f = C_Reputation.GetFactionDataByIndex(i)
      if f and f.name == name then return f.reaction, f.currentStanding, f.currentReactionThreshold, f.nextReactionThreshold end
    end
  end
  if GetNumFactions and GetFactionInfo then
    for i = 1, GetNumFactions() do
      local n, _, standing, bmin, bmax, val = GetFactionInfo(i)
      if n == name then return standing, val, bmin, bmax end
    end
  end
end
ns.FactionStanding = FactionStanding

---------------------------------------------------------------- reputation test tracker (0.23.0)
-- Measures what each hand-in or purchase really gives: Azeroth Commerce Authority reputation (from the chat
-- line, else from the bar), Merchant's Favor and quest money. Passive: it only reads and logs.
local REP_FACTION = "Azeroth Commerce Authority"
local function RepNow()
  local r, val = FactionStanding(REP_FACTION)
  return { rep = val, standing = r, favor = CurrencyByName("Merchant's Favor"), money = GetMoney() }
end
local repTimer
local function RepFlush()
  repTimer = nil
  local now, last = RepNow(), ns.repSnap
  ns.repSnap = now
  local cx = ns.repCtx
  if not last or not cx then ns.repCtx = nil; return end
  local dfav = (now.favor and last.favor) and (now.favor - last.favor) or 0
  local drep = (now.rep and last.rep) and (now.rep - last.rep) or nil
  local rep = cx.chatRep or drep
  if dfav == 0 and (rep or 0) == 0 then ns.repCtx = nil; return end   -- ordinary quests: nothing for this faction
  ns.repCtx = nil
  local e = { t = time(), quest = cx.quest, qid = cx.qid, item = cx.item, rep = rep, repBar = drep, chat = cx.chatRep,
              favor = dfav, qmoney = cx.qmoney, repNow = now.rep, standing = now.standing, favorNow = now.favor }
  local c = CharDB()
  c.repLog = c.repLog or {}
  table.insert(c.repLog, e)
  while #c.repLog > 500 do table.remove(c.repLog, 1) end
  local line = ("%s%s: rep %s, Favor %+d (now %s), money %s"):format(cx.quest or "(no quest)",
    cx.item and (" [" .. cx.item .. "]") or "", rep and ("%+d"):format(rep) or "?", dfav, tostring(now.favor),
    cx.qmoney and money(cx.qmoney) or "-")
  Log("replog " .. line)
  P("|cffffd200rep test|r " .. line)
  if cx.quest and cx.quest:find("^Crate Return") and rep and rep / (cx.n or 1) < 50 then
    DB.receiptStop = true
    P("|cffff5555Crate Return paid " .. rep .. " reputation (was 50): receipts stopped. Tell Claude.|r")
  end
end
local function RepSoon()
  if repTimer then repTimer:Cancel() end
  repTimer = C_Timer.NewTimer(1.5, RepFlush)
end
local function RepCtx() ns.repCtx = ns.repCtx or {}; return ns.repCtx end
-- the "before" picture, taken just before something can change it (not while a change is being collected)
local function RepBefore() if not repTimer then ns.repSnap = RepNow() end end

function ns.RepTrack(e, a1, a2, a3)
  if e == "GOSSIP_SHOW" then ns.qui = "gossip"
  elseif e == "GOSSIP_CLOSED" then if ns.qui == "gossip" then ns.qui = nil end
  elseif e == "QUEST_GREETING" then ns.qui = "greeting"
  elseif e == "QUEST_DETAIL" then ns.qui = "detail"
  elseif e == "QUEST_PROGRESS" then ns.qui = "progress"
  elseif e == "QUEST_COMPLETE" then ns.qui = "complete"
  elseif e == "QUEST_FINISHED" then ns.qui = nil
  end
  if e == "QUEST_PROGRESS" or e == "QUEST_COMPLETE" or e == "QUEST_DETAIL" then
    if GetTitleText then ns.lastQuestTitle = GetTitleText() end
    RepBefore()
  elseif e == "PLAYER_ENTERING_WORLD" or e == "MERCHANT_SHOW" or e == "GOSSIP_SHOW" then
    C_Timer.After(e == "PLAYER_ENTERING_WORLD" and 5 or 0.2, RepBefore)
  elseif e == "QUEST_TURNED_IN" then
    ns.turnedIn = (ns.turnedIn or 0) + 1
    local cx = RepCtx()
    -- several hand-ins inside the 1.5 s window are one record: add their money up and count them
    cx.qid, cx.qmoney, cx.n = a1, (cx.qmoney or 0) + (a3 or 0), (cx.n or 0) + 1
    local t
    if C_QuestLog and C_QuestLog.GetTitleForQuestID then local ok, x = pcall(C_QuestLog.GetTitleForQuestID, a1); if ok then t = x end end
    cx.quest = (t or ns.lastQuestTitle or ("quest " .. tostring(a1))) .. (cx.n > 1 and (" x" .. cx.n) or "")
    RepSoon()
  elseif e == "CHAT_MSG_COMBAT_FACTION_CHANGE" then
    if issecretvalue and issecretvalue(a1) then return end
    local f, n = (a1 or ""):match("^Reputation with (.+) increased by (%d+)")
    if f and f:find("Commerce", 1, true) then local cx = RepCtx(); cx.chatRep = (cx.chatRep or 0) + tonumber(n) end
    RepSoon()
  elseif e == "CURRENCY_DISPLAY_UPDATE" or e == "UPDATE_FACTION" then
    if ns.repCtx then RepSoon() end
  end
end

pcall(function()
  hooksecurefunc(C_Container, "UseContainerItem", function(bag, slot)
    local info = C_Container.GetContainerItemInfo(bag, slot)
    local nm = info and info.itemID and ItemName(info.itemID)
    if nm and (nm:find("Crate", 1, true) or nm:find("Receipt", 1, true) or nm:find("Shipment", 1, true)) then
      RepBefore()
      RepCtx().item = nm
      RepSoon()
    end
  end)
end)
pcall(function()
  hooksecurefunc("BuyMerchantItem", function(i, n)
    local nm
    if C_MerchantFrame and C_MerchantFrame.GetItemInfo then local x = C_MerchantFrame.GetItemInfo(i); nm = x and x.name end
    if not nm and GetMerchantItemInfo then nm = GetMerchantItemInfo(i) end
    RepBefore()
    RepCtx().item = ("bought %s x%d"):format(tostring(nm), n or 1)
    RepSoon()
  end)
end)


---------------------------------------------------------------- crates: fill and receipts (0.23.1)
local function FindNameInBags(name)
  for bag = 0, BAG_LAST do
    local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
    if ok and n then
      for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.itemID and not info.isLocked and ItemName(info.itemID) == name then return bag, slot, info end
      end
    end
  end
end
local function CountName(name)
  local t = 0
  for id, n in pairs(BagRange(0, BAG_LAST)) do if ItemName(id) == name then t = t + n end end
  return t
end

-- One-off trace of what a crate opens (events + visible frames), so the fill can be automated. Max 3 traces.
local traceF
function ns.CrateTrace(what)
  DB.crateTraces = DB.crateTraces or {}
  if #DB.crateTraces >= 3 then return end
  local tr = { t = time(), what = what, ev = {}, frames = {} }
  table.insert(DB.crateTraces, tr)
  traceF = traceF or CreateFrame("Frame")
  local skip = { COMBAT_LOG_EVENT_UNFILTERED = 1, UNIT_AURA = 1, UNIT_POWER_UPDATE = 1, UNIT_POWER_FREQUENT = 1, CURSOR_CHANGED = 1,
    UPDATE_MOUSEOVER_UNIT = 1, UNIT_HEALTH = 1, ACTIONBAR_UPDATE_COOLDOWN = 1, SPELL_UPDATE_COOLDOWN = 1, BAG_UPDATE_COOLDOWN = 1,
    UNIT_FLAGS = 1, PLAYER_STARTED_MOVING = 1, PLAYER_STOPPED_MOVING = 1, WORLD_CURSOR_TOOLTIP_UPDATE = 1, MODIFIER_STATE_CHANGED = 1 }
  traceF:SetScript("OnEvent", function(_, e, ...)
    if skip[e] or #tr.ev >= 60 then return end
    local a = {}
    for k = 1, math.min(select("#", ...), 4) do a[k] = tostring((select(k, ...))) end
    tr.ev[#tr.ev + 1] = e .. " " .. table.concat(a, ",")
  end)
  pcall(traceF.RegisterAllEvents, traceF)
  C_Timer.After(1.2, function()
    for _, nm in ipairs({ "GossipFrame", "PlayerChoiceFrame", "QuestFrame", "StaticPopup1", "StaticPopup2", "ItemInteractionFrame", "ItemTextFrame" }) do
      local f = _G[nm]
      if f and f.IsShown and f:IsShown() then tr.frames[#tr.frames + 1] = nm end
    end
    pcall(function()
      for k, v in pairs(_G) do
        if type(k) == "string" and type(v) == "table" and v.IsShown and (k:find("Choice") or k:find("Crate") or k:find("Waylaid") or k:find("Supply") or k:find("Shipment")) then
          local ok, sh = pcall(v.IsShown, v)
          if ok and sh then tr.frames[#tr.frames + 1] = k end
        end
      end
    end)
    if C_GossipInfo and C_GossipInfo.GetOptions then
      for _, o in ipairs(C_GossipInfo.GetOptions() or {}) do tr.frames[#tr.frames + 1] = "gossip option: " .. tostring(o.name) end
    end
    if C_PlayerChoice and C_PlayerChoice.GetCurrentPlayerChoiceInfo then
      local ok, ci = pcall(C_PlayerChoice.GetCurrentPlayerChoiceInfo)
      if ok and ci then
        tr.frames[#tr.frames + 1] = "player choice: " .. tostring(ci.questionText)
        for _, o in ipairs(ci.options or {}) do tr.frames[#tr.frames + 1] = ("  option %s | %s"):format(tostring(o.header), tostring(o.description)) end
      end
    end
  end)
  C_Timer.After(4, function() pcall(traceF.UnregisterAllEvents, traceF); Log(("crate trace %s: %d events, frames %s"):format(what, #tr.ev, table.concat(tr.frames, "; "))) end)
end

-- The window a crate opens: try the known kinds; returns a run function choosing the option that names the bundle.
local function FillOption(bundle)
  local b = bundle:lower()
  if C_GossipInfo and C_GossipInfo.GetOptions and GossipFrame and GossipFrame:IsShown() then
    for _, o in ipairs(C_GossipInfo.GetOptions() or {}) do
      if o.name and o.name:lower():find(b, 1, true) then
        return o.name, function() call(C_GossipInfo.SelectOption, o.gossipOptionID); Log("fill gossip " .. o.name) end
      end
    end
  end
  if C_PlayerChoice and C_PlayerChoice.GetCurrentPlayerChoiceInfo then
    local ok, ci = pcall(C_PlayerChoice.GetCurrentPlayerChoiceInfo)
    if ok and ci and ci.options then
      for _, o in ipairs(ci.options) do
        local txt = ((o.header or "") .. " " .. (o.description or "")):lower()
        local btn = o.buttons and o.buttons[1]
        if txt:find(b, 1, true) and btn then
          return o.header or bundle, function() call(C_PlayerChoice.SendPlayerChoiceResponse, btn.id); Log("fill choice " .. tostring(o.header)) end
        end
      end
    end
  end
end

-- fill {crate = itemID, bundle = "Item name", qty}: press 1 uses the next crate (the game then shows a targeting
-- cursor), press 2 uses the biggest stack of the fill on it. Both go through the secure button.
local function BiggestStack(id)
  local bb, bs, bn
  for bag = 0, BAG_LAST do
    local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
    if ok and n then
      for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info and info.itemID == id and not info.isLocked and (info.stackCount or 1) > (bn or 0) then bb, bs, bn = bag, slot, info.stackCount or 1 end
      end
    end
  end
  return bb, bs, bn
end
local function Targeting() return SpellIsTargeting and SpellIsTargeting() end

D.fill = function(step, st)
  local id = step.crate
  if st.base == nil then st.base = ItemCount(id) end
  local used = st.base - ItemCount(id)
  local want = math.min(step.qty or st.base, st.base)
  local head = ("Fill %s with %s: %d of %d"):format(ItemName(id):gsub("^Waylaid Crate: ", ""), step.bundle, used, want)
  if used >= want then return { done = true } end
  local bid = IdByName(step.bundle)
  local bb, bs
  if bid then bb, bs = BiggestStack(bid) end   -- 0.29.6: "bid and F()" kept only the bag, never the slot
  if Targeting() then
    if ns.targetFor ~= "fill" then return { label = "(cursor busy)", text = head .. "\nSomething else is waiting for a target: finish it or right-click to cancel." } end
    if ns.fillCrate and ns.fillCrate ~= id then return { label = "(other crate open)", text = head .. "\nThe open crate is a " .. ItemName(ns.fillCrate) .. ": fill it by hand or right-click to cancel." } end
    if not bb then return { label = "(no " .. step.bundle .. ")", text = head .. "\nNo " .. step.bundle .. " in bags: right-click to cancel the cursor." } end
    return { label = "Fill with " .. step.bundle, text = head .. "\nThe crate is open: press to put the " .. step.bundle .. " in.", secure = { bag = bb, slot = bs },
             after = function() Log("fill with " .. step.bundle); if ns.CrateDiag then ns.CrateDiag("after fill with") end end }
  end
  local lbl, run = FillOption(step.bundle)
  if run then return { label = "Fill: " .. lbl, text = head, run = run } end
  local bag, slot = FindInBags(id)
  if not bag then return { label = "(no crate)", text = head .. "\nNo crate of this type in bags (mail?)." } end
  if not bb then return { label = "(no " .. step.bundle .. ")", text = head .. "\nNo " .. step.bundle .. " in bags (mail? bank?)." } end
  return { label = "Open crate", text = head .. "\nPress 1 opens the crate, press 2 puts the " .. step.bundle .. " in.", secure = { bag = bag, slot = slot },
           after = function() ns.targetFor, ns.fillCrate = "fill", id; Log("fill open " .. id) end }
end

-- receipt {qty, crates = {itemIDs used EMPTY}}: press 1 picks up a Forged Delivery Receipt, press 2 puts it on the next empty crate.
-- (Cancelling a cursor is reserved for the game: right-click cancels it.)
D.receipt = function(step, st)
  local RN = "Forged Delivery Receipt"
  if DB.receiptStop then return { label = "(stopped)", text = "Receipts stopped: the last Crate Return paid under 50 reputation. /fp receipts on to resume." } end
  if st.base == nil then st.base = CountName(RN) end
  local done = st.base - CountName(RN)
  local want = math.min(step.qty or st.base, st.base)
  local head = ("Receipts on empty crates: %d of %d"):format(done, want)
  if done >= want then return { done = true } end
  local cb, cs, cid
  for _, c in ipairs(step.crates or {}) do cb, cs = FindInBags(c); if cb then cid = c break end end
  if Targeting() then
    if ns.targetFor ~= "receipt" then return { label = "(cursor busy)", text = head .. "\nSomething else is waiting for a target: finish it or right-click to cancel." } end
    if not cb then return { label = "(no empty crate)", text = head .. "\nNo empty crate of the listed types left: right-click to cancel." } end
    return { label = "Put on " .. (ItemName(cid):gsub("^Waylaid Crate: ", "")), text = head, secure = { bag = cb, slot = cs },
             after = function() ns.targetFor = nil; Log("receipt on " .. cid) end }
  end
  if not cb then return { label = "(no empty crate)", text = head .. "\nNone of the listed empty crates in bags (mail?)." } end
  local rb, rs = FindNameInBags(RN)
  if not rb then return { label = "(no receipt)", text = head .. "\nBuy receipts from Dianne Softstep (9.1, 76.5) first." } end
  -- one press = one receipt: "/use receipt" + "/use crate" in one macro. Proven 16 Nov 23:12 (0.27.4: 7 presses,
  -- 6 Crate Returns). 0.29.0 wrongly split it into two presses because the FILL macro needs two. If the crate half
  -- ever misses, the cursor stays up and the next press shows "Put on ..." (targetFor is set for that).
  if not step.twoPress then
    return { label = "Receipt on " .. (ItemName(cid):gsub("^Waylaid Crate: ", "")), text = head .. "\nOne press per receipt.",
             secure = { macro = ("/use %d %d\n/use %d %d"):format(rb, rs, cb, cs) },
             after = function() ns.targetFor = "receipt"; Log("receipt on " .. cid) end }
  end
  if true then
    return { label = "Pick up receipt", text = head .. "\nPress 1 picks up a receipt, press 2 puts it on an empty crate.", secure = { bag = rb, slot = rs },
             after = function() ns.targetFor = "receipt"; Log("receipt pick") end }
  end
  local slots = {}
  for _, c in ipairs(step.crates or {}) do
    for bag = 0, BAG_LAST do
      local okN, n = pcall(C_Container.GetContainerNumSlots, bag)
      if okN and n then
        for slot = 1, n do
          local info = C_Container.GetContainerItemInfo(bag, slot)
          if info and info.itemID == c and not info.isLocked then
            for _ = 1, (info.stackCount or 1) do slots[#slots + 1] = ("%d %d"):format(bag, slot) end
          end
        end
      end
    end
  end
  local rinfo = C_Container.GetContainerItemInfo(rb, rs)
  local n = math.min(want - done, #slots, (rinfo and rinfo.stackCount) or 1, 6)
  local lines = {}
  for k = 1, n do lines[#lines + 1] = ("/use %d %d\n/use %s"):format(rb, rs, slots[k]) end
  return { label = n > 1 and ("Receipts on %d crates"):format(n) or ("Receipt on " .. (ItemName(cid):gsub("^Waylaid Crate: ", ""))), text = head,
           secure = { macro = table.concat(lines, "\n") },
           after = function() Log(("receipts on %d crates (%s)"):format(n, tostring(cid))) end }
end


-- what the game shows after a crate is used: cursor targeting? an item interaction window? (logged 0.2 s and 1 s later)
function ns.CrateDiag(what)
  local function snap(tag)
    local parts = {}
    parts[#parts + 1] = "SpellIsTargeting=" .. tostring(SpellIsTargeting and SpellIsTargeting())
    parts[#parts + 1] = "SpellCanTargetItem=" .. tostring(SpellCanTargetItem and SpellCanTargetItem())
    if SpellCanTargetItemID then parts[#parts + 1] = "SpellCanTargetItemID=" .. tostring(SpellCanTargetItemID()) end
    local ct, a, b = GetCursorInfo()
    parts[#parts + 1] = ("cursor=%s,%s,%s"):format(tostring(ct), tostring(a), tostring(b))
    local shown = {}
    for _, nm in ipairs({ "GossipFrame", "PlayerChoiceFrame", "QuestFrame", "StaticPopup1", "StaticPopup2", "ItemInteractionFrame",
                          "ItemTextFrame", "LootFrame", "ItemSocketingFrame", "TradeFrame", "MerchantFrame" }) do
      local f = _G[nm]
      if f and f.IsShown and f:IsShown() then shown[#shown + 1] = nm end
    end
    if StaticPopup1 and StaticPopup1:IsShown() and StaticPopup1.which then shown[#shown + 1] = "popup:" .. tostring(StaticPopup1.which) end
    parts[#parts + 1] = "shown=" .. table.concat(shown, ",")
    Log(("crate diag %s %s: %s"):format(what, tag, table.concat(parts, " ")))
  end
  C_Timer.After(0.2, function() pcall(snap, "+0.2s") end)
  C_Timer.After(1.0, function() pcall(snap, "+1s") end)
end
pcall(function()
  -- also when you open a crate by hand: record the same picture
  hooksecurefunc(C_Container, "UseContainerItem", function(bag, slot)
    local info = C_Container.GetContainerItemInfo(bag, slot)
    local nm = info and info.itemID and ItemName(info.itemID) or ""
    if nm:find("^Waylaid Crate") and not (SpellIsTargeting and SpellIsTargeting()) then ns.targetFor, ns.fillCrate = "fill", info.itemID end
    if nm == "Forged Delivery Receipt" then ns.targetFor = "receipt" end
    if nm:find("^Waylaid Crate") or nm == "Forged Delivery Receipt" then C_Timer.After(0.3, ns.Refresh) end
  end)
end)

function ns.RepLogPrint()
  local L = CharDB().repLog or {}
  if #L == 0 then P("rep test: nothing recorded yet (hand in a crate or writ, or buy a receipt)") return end
  P(("rep test: last %d of %d"):format(math.min(12, #L), #L))
  for i = math.max(1, #L - 11), #L do
    local x = L[i]
    P(("  %s %s%s: rep %s, Favor %+d, money %s"):format(date("%H:%M", x.t), x.quest or "(no quest)",
      x.item and (" [" .. x.item .. "]") or "", x.rep and ("%+d"):format(x.rep) or "?", x.favor or 0, x.qmoney and money(x.qmoney) or "-"))
  end
  local _, v, lo, hi = FactionStanding(REP_FACTION)
  if v and lo and hi and hi > lo then
    P(("  now: %d / %d into this standing (%d to go), Favor %s"):format(v - lo, hi - lo, hi - v, tostring(CurrencyByName("Merchant's Favor"))))
  end
end

-- Hand in quests at an open quest NPC: one dialog action per press (select the finished quest, continue, take the
-- reward). accept = true also accepts quests whose title matches (or any, without match), e.g. a crate's delivery.
D.turnin = function(step, st)
  if st.base == nil then st.base = ns.turnedIn or 0 end
  local got, want = (ns.turnedIn or 0) - st.base, step.qty or 1
  local head = ("Hand in %d of %d%s"):format(got, want, step.match and (": " .. step.match) or "") .. (step.where and ("\n" .. step.where) or "")
  if got >= want then return { done = true } end
  local function fits(t) return not step.match or (t and t:lower():find(step.match:lower(), 1, true)) end
  local q = ns.qui
  if q == "complete" then
    local t = GetTitleText and GetTitleText()
    local nc = (GetNumQuestChoices and GetNumQuestChoices()) or 0
    if nc > 1 then
      -- 0.29.7: crate quests (Sealed Expert Crate) offer a reward choice; take the one that vendors for most,
      -- like RestedXP does. Not for other quests (their choices can be gear you want).
      if fits(t) then
        local best, bestV, names = 1, -1, {}
        for i = 1, nc do
          local link = GetQuestItemLink and GetQuestItemLink("choice", i)
          local nm, _, _, _, _, _, _, _, _, _, sell = nil
          if link then nm, _, _, _, _, _, _, _, _, _, sell = ItemInfo(link) end
          local _, _, cnt = GetQuestItemInfo("choice", i)
          local v = (sell or 0) * (cnt or 1)
          names[#names + 1] = ("%s x%d=%d"):format(tostring(nm or link or i), cnt or 1, v)
          if v > bestV then best, bestV = i, v end
        end
        return { label = "Complete: " .. (t or "quest") .. " (reward " .. best .. ")", text = head,
                 run = function() call(GetQuestReward, best); Log(("turnin reward %s, choice %d of [%s]"):format(tostring(t), best, table.concat(names, "; "))) end }
      end
      return { label = "(pick a reward)", text = head .. "\nChoose a reward yourself." }
    end
    return { label = "Complete: " .. (t or "quest"), text = head,
             run = function() call(GetQuestReward, nc == 1 and 1 or 0); Log("turnin reward " .. tostring(t)) end }
  elseif q == "progress" then
    local t = GetTitleText and GetTitleText()
    if IsQuestCompletable and not IsQuestCompletable() then return { label = "(not complete)", text = head .. "\n" .. tostring(t) .. " isn't complete yet." } end
    return { label = "Continue: " .. (t or "quest"), text = head, run = function() call(CompleteQuest); Log("turnin continue " .. tostring(t)) end }
  elseif q == "detail" then
    local t = GetTitleText and GetTitleText()
    if step.accept and fits(t) then
      return { label = "Accept: " .. (t or "quest"), text = head, run = function() call(AcceptQuest); Log("turnin accept " .. tostring(t)) end }
    end
    return { label = "(not this quest)", text = head .. "\nThis step doesn't accept " .. tostring(t) .. ". Close it." }
  elseif q == "gossip" and C_GossipInfo and C_GossipInfo.GetActiveQuests then
    for _, a in ipairs(C_GossipInfo.GetActiveQuests() or {}) do
      if a.isComplete and fits(a.title) then
        return { label = "Select: " .. (a.title or "quest"), text = head,
                 run = function() call(C_GossipInfo.SelectActiveQuest, a.questID); Log("turnin select " .. tostring(a.title)) end }
      end
    end
    if step.accept and C_GossipInfo.GetAvailableQuests then
      for _, a in ipairs(C_GossipInfo.GetAvailableQuests() or {}) do
        if fits(a.title) then
          return { label = "Open: " .. (a.title or "quest"), text = head,
                   run = function() call(C_GossipInfo.SelectAvailableQuest, a.questID); Log("turnin open " .. tostring(a.title)) end }
        end
      end
    end
    return { label = "(nothing to hand in)", text = head .. "\nThis NPC has no finished quest for this step." }
  elseif q == "greeting" and GetNumActiveQuests then
    for i = 1, GetNumActiveQuests() do
      local t, fin = GetActiveTitle(i)
      if fin ~= false and fits(t) then
        return { label = "Select: " .. (t or "quest"), text = head, run = function() call(SelectActiveQuest, i); Log("turnin select " .. tostring(t)) end }
      end
    end
    return { label = "(nothing to hand in)", text = head }
  end
  return { label = "(talk to the NPC)", text = head }
end

-- Favor: buy empty crates + their cheapest fill while BOTH sit in their cheapest 20% (or, before
-- enough history exists, while net cost per Favor is under the cap), until the Favor target is covered.
local function BuildFavorQueue(pol, budget)
  local fp = pol.favor
  if not fp or fp.on == false then return {}, 0 end
  local have = CurrencyByName("Merchant's Favor") or 0
  local pending = 0
  local inBags = {}
  for id, n in pairs(BagRange(0, BAG_LAST)) do
    local m = DB.items[id]
    if m and m.n and m.n:find("Crate", 1, true) then inBags[m.n] = (inBags[m.n] or 0) + n end
  end
  for _, def in ipairs(fp.crates or {}) do
    local short = def.crate:gsub("^Waylaid Crate: ", "")
    for n, cnt in pairs(inBags) do if n:find(short, 1, true) then pending = pending + cnt * def.favor end end
  end
  local need = (fp.target or 0) - have - pending
  local note = ("Favor: %d have, %d in crates, target %d"):format(have, pending, fp.target or 0)
  if need <= 0 then return {}, 0, note .. " - reached" end
  local opts = {}
  for _, def in ipairs(fp.crates or {}) do
    local cid = IdByName(def.crate)
    local cAvg = cid and ScanLow(cid, 1)
    if cAvg then
      local cP = Pctile(cid, fp.pctile, fp.minHistory)
      local best
      for _, b in ipairs(def.bundles) do
        local iid = IdByName(b[1])
        local avg = iid and ScanLow(iid, b[2])
        if avg then
          local p = Pctile(iid, fp.pctile, fp.minHistory)
          -- owned units count at sale value (price minus the 5% AH cut); the rest at purchase price
          local have = ItemCount(iid)
          local cost = (math.min(have, b[2]) * 0.95 + math.max(0, b[2] - have)) * avg
          if (have >= b[2] or not p or avg <= p) and (not best or cost < best.cost) then
            best = { id = iid, qty = b[2], cost = cost, unit = avg, name = b[1] }
          end
        end
      end
      if best and (not cP or cAvg <= cP) then
        local per = (cAvg + best.cost - (def.silver or 0)) / def.favor
        if per <= (fp.capPerFavor or 75) then opts[#opts + 1] = { def = def, cid = cid, cAvg = cAvg, b = best, per = per } end
      end
    end
  end
  table.sort(opts, function(x, y) return x.per < y.per end)
  local q, spent, used = {}, 0, 0
  for _, o in ipairs(opts) do
    if need <= 0 then break end
    local short = o.def.crate:gsub("^Waylaid Crate: ", "")
    local owned = 0
    for n, cnt in pairs(inBags) do if n:find(short, 1, true) then owned = owned + cnt end end
    local each = o.cAvg + o.b.cost
    local n = math.min(math.ceil(need / o.def.favor), (fp.maxCratesPerVisit or 6) - used, math.floor((budget - spent) / each))
    if n > 0 then
      q[#q + 1] = { id = o.cid, qty = n, max = math.ceil(o.cAvg * 1.15), why = ("Favor: %d crate(s) %s (%dc per Favor)"):format(n, short, math.floor(o.per)) }
      q[#q + 1] = { id = o.b.id, qty = 0, max = math.ceil(o.b.unit * 1.15),
                    why = ("Favor: fill %s with %d %s each"):format(short, o.b.qty, o.b.name),
                    fill = { crateIdx = #q, bundle = o.b.qty, owned = owned } }
      spent, need, used = spent + n * each, need - n * o.def.favor, used + n
    end
    if used >= (fp.maxCratesPerVisit or 6) then break end
  end
  return q, spent, note
end

-- Reputation: buy sealed writs while in their cheapest 20% (and under a hard cap), until the standing target.
local function BuildRepQueue(pol, budget)
  local rp = pol.rep
  if not rp or rp.on == false then return {}, 0 end
  local standing = FactionStanding(rp.faction or "Azeroth Commerce Authority")
  local tgt = STANDING[rp.target or "Honored"] or 6
  local note = ("Reputation: %s (target %s)"):format(standing and ("standing " .. standing) or "unknown - open the reputation panel once", rp.target or "Honored")
  if standing and standing >= tgt then return {}, 0, note .. " - reached" end
  local q, spent = {}, 0
  for _, w in ipairs(rp.writs or {}) do
    local id = IdByName(w.name)
    local avg = id and ScanLow(id, 1)
    if avg and avg <= (w.cap or 1e9) then
      local p = Pctile(id, rp.pctile, rp.minHistory)
      if not p or avg <= p then
        local n = math.min(rp.maxPerVisit or 5, math.floor((budget - spent) / avg))
        if n > 0 then
          q[#q + 1] = { id = id, qty = n, max = math.ceil(math.min(avg * 1.15, w.cap or 1e9)), why = ("Reputation: %s (%d rep each)"):format(w.name, w.rep or 0) }
          spent = spent + n * avg
        end
      end
    end
  end
  return q, spent, note
end

D.auto = function(step, st)
  local pol = Policy()
  local scan = DB.scans[AHKey()]
  if not scan then return { label = "(need scan)", text = "Rules: open the AH; the scan runs first." } end
  if not st.queue or scan.time > (st.built or 0) then
    nameIndex = nil
    -- reputation program (Favor crates + writs) never spends more than a share of current gold
    local share = (pol.budget and pol.budget.repShareOfGold) or 0.10
    local budget = math.min((pol.budget and pol.budget.perVisit) or 5000, math.floor(GetMoney() * share))
    local q, notes = {}, {}
    if not pol.sweep or pol.sweep.on ~= false then
      for _, x in ipairs(BuildSweepQueue(pol.sweep or {})) do if not x.flip then x.sweep = true; x.why = (x.check and "CHECK vendor price in the tooltip: " or "below vendor price ") .. money(x.vend); q[#q + 1] = x end end
    end
    local fq, fs, fnote = BuildFavorQueue(pol, budget)
    local off = #q
    for _, x in ipairs(fq) do
      if x.fill then x.fill.crateIdx = x.fill.crateIdx + off end
      q[#q + 1] = x
    end
    if fnote then notes[#notes + 1] = fnote end
    notes[#notes + 1] = ("Reputation budget this visit: %s (%d%% of gold)"):format(money(budget), math.floor(share * 100 + 0.5))
    local rq, _, rnote = BuildRepQueue(pol, budget - (fs or 0))
    for _, x in ipairs(rq) do q[#q + 1] = x end
    if rnote then notes[#notes + 1] = rnote end
    local merged = q
    st.queue, st.i, st.sub, st.built, st.notes = merged, 1, {}, time(), table.concat(notes, "\n")
    CharDB().autoNotes = st.notes
    Log(("rules queue: %d lines (%s)"):format(#merged, st.notes:gsub("\n", "; ")))
  end
  return RunQueue(st, "Rules\n" .. (st.notes ~= "" and (st.notes .. "\n") or ""))
end

-- Budget for the reputation program: never more than a share of current gold.
local function RepBudget(pol)
  local share = (pol.budget and pol.budget.repShareOfGold) or 0.10
  return math.min((pol.budget and pol.budget.perVisit) or 5000, math.floor(GetMoney() * share)), share
end

local function ScanAge()
  return DB.lastFullScan and (time() - DB.lastFullScan) or nil
end

-- When a window's queue is finished: offer a new scan once the 15-min throttle allows it.
local function QueueFinished(head)
  local age = ScanAge()
  if ns.ahOpen and not ns.scanning and (not age or age >= 900) then
    return { label = "Scan AH", text = head .. "\nNew scan allowed: press to scan, then a new queue is built.", run = function() ns.StartScan() end }
  end
  local wait = age and math.max(0, 900 - age) or 0
  return { label = "(done)", text = head .. (ns.scanning and "\nScanning..." or ("\nNext scan possible in %d min."):format(math.ceil(wait / 60))) }
end

-- Sweep window: buy everything below vendor price from the latest scan; at a vendor, sell those units.
local function SweepDecide(st)
  local pol = Policy()
  if ns.merchantOpen then
    st.vstep = st.vstep or { onDone = function() ns.Refresh() end }
    st.vs = st.vs or {}
    local d = D.vendorsell(st.vstep, st.vs)
    if not d.done then d.text = "Vendor phase\n" .. (d.text or ""); return d end
  end
  local scan = DB.scans[AHKey()]
  if not scan then return { label = "(need scan)", text = "Open the AH; the scan runs first." } end
  local maxAge = ((pol.sweep and pol.sweep.maxAgeMin) or 20) * 60
  local age = time() - scan.time
  if age > maxAge then
    st.queue = nil
    return QueueFinished(("Last full scan is %d min old; the sweep only uses a scan under %d min."):format(math.floor(age / 60), maxAge / 60))
  end
  st.auto = true
  if not st.queue or scan.time > (st.built or 0) then
    st.queue = BuildSweepQueue(pol.sweep or {})
    for _, x in ipairs(st.queue) do if not x.flip then x.sweep = true; x.why = (x.check and "CHECK vendor price in the tooltip: " or "below vendor price ") .. money(x.vend) end end
    st.i, st.sub, st.built = 1, {}, scan.time
    local est = 0
    for _, x in ipairs(st.queue) do est = est + x.est end
    st.est = est
    Log(("sweep queue: %d items, est. profit %d"):format(#st.queue, est))
  end
  if pol.sweep and pol.sweep.on == false then return { label = "(off)", text = "Sweep is off in ForeverPlan_Policy." } end
  local d = RunQueue(st, ("Est. profit this scan: %s\n"):format(money(st.est or 0)))
  if d.done and ns.ahOpen and DB.flipBought and next(DB.flipBought) then
    -- relist what the deals bought: 1c under the cheapest, never below cost + 10% or 75% of the usual price
    st.fps = st.fps or {}
    for id, f in pairs(DB.flipBought) do
      if f.n > 0 and ItemCount(id) > 0 then
        local mk = ForeverPlan_Market and ForeverPlan_Market.items and ForeverPlan_Market.items[id]
        local fl = math.ceil(f.cost / f.n / 0.95 * 1.10)
        if mk and mk.m then fl = math.max(fl, math.floor(mk.m * 0.75)) end
        st.fps[id] = st.fps[id] or { step = { itemID = id, qty = math.min(f.n, ItemCount(id)), minUnit = fl }, st = {} }
        local x = st.fps[id]
        local pd = D.post(x.step, x.st)
        if pd.done then
          Log(("deal relisted %d x%d floor %d"):format(id, x.step.qty, fl))
          DB.flipBought[id], st.fps[id] = nil, nil
        else
          pd.text = "Deals: relist what you bought\n" .. (pd.text or "")
          return pd
        end
      end
    end
  end
  if d.done then
    local left = 0
    for _, n in pairs(DB.sweepBought) do left = left + n end
    local fl = 0
    for _, f in pairs(DB.flipBought or {}) do fl = fl + (f.n or 0) end
    return QueueFinished(("Deals done (%d items).%s%s"):format(#st.queue,
      left > 0 and ("\n%d units to vendor: collect mail, open any vendor."):format(left) or "",
      fl > 0 and ("\n%d deal units to relist: collect mail, back to the AH."):format(fl) or ""))
  end
  return d
end


---------------------------------------------------------------- receipt run (0.24.0)
-- Reputation by Forged Delivery Receipts, in batches. One unit = 1 empty crate + 15 Merchant's Favor -> +50 reputation
-- (measured 16 Nov: Crate Return = +50 rep and 1s back; filled crates give Favor and silver, no reputation).
-- At the AH: each batch picks the next best `batch` units from the latest full scan (walking past what earlier
-- batches already took), as long as the marginal cost per reputation stays under capPerRep. Away from the AH the
-- same key runs the camp work: fill crates, hand them in, buy receipts, put them on empty crates, hand those in.
local RECEIPT_ID, CONTAINER_ID = 262902, 262917
local function RR() return (Policy().receipts) or {} end
local function ScanRows(id)
  -- a live search from the last 15 minutes beats the full scan
  local ls = ns.searchCache and ns.searchCache[id]
  if ls and ls.rows and not ls.pending and ls.time and GetTime() - ls.time < 900 then
    local rows = {}
    for _, r in ipairs(ls.rows) do if not r.mine and r.unit and r.unit > 0 then rows[#rows + 1] = { r.unit, r.qty or 1 } end end
    table.sort(rows, function(x, y) return x[1] < y[1] end)
    return rows
  end
  local scan = DB.scans[AHKey()]
  local e = scan and scan.items[id]
  if not e then return {} end
  local stride = scan.stride or 4
  local rows, a = {}, e.a
  for j = 1, #a, stride do
    local c, b = a[j], a[j + 1]
    local oi = stride == 5 and a[j + 3] or 0
    local mine = oi ~= 0 and scan.owners and scan.owners[oi] == scan.me
    if b > 0 and not mine then rows[#rows + 1] = { b / c, c } end
  end
  table.sort(rows, function(x, y) return x[1] < y[1] end)
  return rows
end
-- cost of units off+1 .. off+n from sorted rows; returns total, price of the last unit (nil if not enough listed)
local function TakeCost(rows, off, n)
  if n <= 0 then return 0, 0 end
  local seen, cost, got, last = 0, 0, 0, 0
  for _, r in ipairs(rows) do
    local lo, hi = seen, seen + r[2]
    if hi > off then
      local k = math.min(hi - math.max(lo, off), n - got)
      cost, got, last = cost + k * r[1], got + k, r[1]
      if got >= n then return cost, last end
    end
    seen = hi
  end
end
-- bags + mailbox + bought this session but not seen yet (AH purchases arrive by mail; the mail list is only read at a mailbox)
local function Owned(id)
  local tr = DB.repRun and DB.repRun.transit
  return ItemCount(id) + ((DB.mailIn and DB.mailIn[id]) or 0) + ((tr and tr[id]) or 0)
end
local function EmptyIds()
  local t = {}
  for _, n in ipairs(RR().empties or {}) do local id = IdByName(n); if id then t[#t + 1] = id end end
  return t
end
local function FillDefs()
  local isEmpty = {}
  for _, n in ipairs(RR().empties or {}) do isEmpty[n] = true end
  local t = {}
  for _, def in ipairs((Policy().favor or {}).crates or {}) do
    if not isEmpty[def.crate] and not def.guess then local id = IdByName(def.crate); if id then t[#t + 1] = { def = def, id = id } end end
  end
  return t
end
-- Favor still to come from crates in bags/mail (unfilled fill crates by their table value, sealed ones by tier)
local function PendingFavor()
  local f = 0
  for _, x in ipairs(FillDefs()) do f = f + Owned(x.id) * x.def.favor end
  for id, n in pairs(BagRange(0, BAG_LAST)) do
    local nm = ItemName(id)
    if nm:find("^Sealed") and nm:find("Crate", 1, true) then
      f = f + n * ((nm:find("Apprentice") and 5) or (nm:find("Journeyman") and 10) or (nm:find("Expert") and 15) or (nm:find("Artisan") and 20) or 10)
    end
  end
  return f
end
local function RepState()
  local r = RR()
  local s = { favor = CurrencyByName("Merchant's Favor") or 0, pend = PendingFavor(), receipts = ItemCount(RECEIPT_ID),
              containers = ItemCount(CONTAINER_ID), empties = 0 }
  for _, id in ipairs(EmptyIds()) do s.empties = s.empties + Owned(id) end
  local reaction, val, lo, hi = FactionStanding(REP_FACTION)
  local tgt = STANDING[r.target or "Honored"] or 6
  s.reaction, s.val = reaction, val
  if reaction and val and hi then
    if reaction >= tgt then s.repLeft = 0
    elseif reaction == tgt - 1 then s.repLeft = hi - val
    else s.repLeft = (hi - val) + 6000 * (tgt - 1 - reaction) end
  end
  -- units already on the way: containers + empties (each becomes a container once it has a receipt)
  s.unitsLeft = s.repLeft and math.max(0, math.ceil(s.repLeft / 50) - s.containers - s.empties)
  -- Favor not yet promised to an empty crate (receipts in bags already paid theirs)
  s.surplus = s.favor + s.pend - 15 * math.max(0, s.empties - s.receipts)
  return s
end

-- The ~20 searches that matter: the 6 best crate types by what we last knew (search, scan or Market.lua), the
-- two cheapest fills of each, and the 4 cheapest empty-crate types. Searching those live replaces the full scan.
do
local function KnownUnit(id, n)
  local ls = ns.searchCache and ns.searchCache[id]
  if ls and ls.rows and ls.rows[1] then
    local got, cost = 0, 0
    for _, r in ipairs(ls.rows) do if not r.mine then local k = math.min(r.qty or 1, (n or 1) - got); got, cost = got + k, cost + k * r.unit; if got >= (n or 1) then return cost / got end end end
  end
  local p = ScanLow(id, n or 1)
  if p then return p end
  local mk = ForeverPlan_Market and ForeverPlan_Market.items and ForeverPlan_Market.items[id]
  return mk and mk.m
end
function ns.RepSearchIds()
  local opts = {}
  for _, x in ipairs(FillDefs()) do
    local cp = KnownUnit(x.id, 1)
    local bl = {}
    for _, b in ipairs(x.def.bundles) do
      local bid = IdByName(b[1]); local p = bid and KnownUnit(bid, b[2])
      if p then bl[#bl + 1] = { bid, p * b[2] } end
    end
    table.sort(bl, function(a, b) return a[2] < b[2] end)
    if cp and bl[1] then opts[#opts + 1] = { id = x.id, per = (cp + bl[1][2] - (x.def.silver or 0)) / x.def.favor, b = bl } end
  end
  table.sort(opts, function(a, b) return a.per < b.per end)
  local ids, seen = {}, {}
  local function add(id) if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
  for k = 1, math.min(6, #opts) do add(opts[k].id); add(opts[k].b[1] and opts[k].b[1][1]); add(opts[k].b[2] and opts[k].b[2][1]) end
  local em = {}
  for _, id in ipairs(EmptyIds()) do local p = KnownUnit(id, 5); if p then em[#em + 1] = { id, p } end end
  table.sort(em, function(a, b) return a[2] < b[2] end)
  for k = 1, math.min(4, #em) do add(em[k][1]) end
  return ids
end
-- live prices are fresh if the last rep price check finished in the last 10 minutes
function ns.RepLiveFresh() return ns.repLiveT and GetTime() - ns.repLiveT < 600 end
function ns.RepCheckPrices(after)
  local ids = ns.RepSearchIds()
  ns.PriceCheck(function() ns.repLiveT = GetTime(); if after then after() end end, ids, "rep", 600)
end
end

-- preview = true: the suggestion only (nothing is marked as bought)
local function BuildReceiptBatch(preview, wantUnits, wantBudget)
  local r = RR()
  DB.repRun = DB.repRun or {}
  local real = DB.repRun
  if not preview then real.used, real.reserved = {}, {} end
  real.used, real.reserved = real.used or {}, real.reserved or {}
  local run = real
  if preview then
    local function cp(t) local c = {} for k, v in pairs(t or {}) do c[k] = v end return c end
    run = { scanTime = real.scanTime, used = cp(real.used), reserved = cp(real.reserved), fill = cp(real.fill), transit = cp(real.transit) }
  end
  local used = run.used
  local s = RepState()
  if not s.unitsLeft then return nil, "Open the Reputation panel once (the addon can't read the Azeroth Commerce Authority bar)." end
  if s.unitsLeft <= 0 then return nil, ("Enough bought for %s: %d containers + %d empty crates on the way."):format(r.target or "Honored", s.containers, s.empties) end
  local B = math.min(wantUnits or r.batch or 10, s.unitsLeft)
  local budget = wantBudget or math.min(r.perBatch or 40000, math.floor(GetMoney() * (r.share or 0.5)))
  local cap, capF = r.capPerRep or 70, r.capPerFavor or 250
  local rowsC = {}
  local function rows(id) rowsC[id] = rowsC[id] or ScanRows(id); return rowsC[id] end
  local plan, spent, upfront, units, favorPool, why = {}, 0, 0, 0, s.surplus, nil
  local ownedLeft = {}
  local function own(id) if ownedLeft[id] == nil then ownedLeft[id] = math.max(0, ItemCount(id) - ((run.reserved and run.reserved[id]) or 0)) end return ownedLeft[id] end
  local function add(id, n, price, kind, note)
    local p = plan[id] or { id = id, qty = 0, max = 0, kind = kind, cost = 0, note = note }
    plan[id] = p
    p.qty, p.max, p.cost = p.qty + n, math.max(p.max, price), p.cost + n * price
    if kind == "crate" and note then p.fills = p.fills or {}; p.fills[note] = (p.fills[note] or 0) + n end
    used[id] = (used[id] or 0) + n
  end
  local lastMarginal, lastPerFavor = 0, 0
  for _ = 1, B do
    -- cheapest next empty crate
    local eBest
    for _, id in ipairs(EmptyIds()) do
      local c = TakeCost(rows(id), used[id] or 0, 1)
      if c and (not eBest or c < eBest.c) then eBest = { id = id, c = c } end
    end
    if not eBest then why = "no empty crates listed"; break end
    -- Favor for this unit: the pool first (it may be negative: empty crates already waiting for Favor), then crates
    local cnt, picks, bought, favorCost = {}, {}, 0, 0
    while favorPool + bought < 15 do
      local best
      for _, x in ipairs(FillDefs()) do
        local cc = TakeCost(rows(x.id), (used[x.id] or 0) + (cnt[x.id] or 0), 1)
        if cc then
          for _, bd in ipairs(x.def.bundles) do
            local bid = IdByName(bd[1])
            if bid then
              local fromOwn = math.min(math.max(own(bid) - (cnt["own" .. bid] or 0), 0), bd[2])
              local bc, blast = TakeCost(rows(bid), (used[bid] or 0) + (cnt[bid] or 0), bd[2] - fromOwn)
              if bc then
                local per = (cc + bc - (x.def.silver or 0)) / x.def.favor
                if not best or per < best.per then best = { per = per, x = x, bid = bid, bq = bd[2], fromOwn = fromOwn, cc = cc, bc = bc, blast = blast, bname = bd[1] } end
              end
            end
          end
        end
      end
      if not best then why = "no crate with a listed fill"; break end
      if best.per > capF then why = ("Favor now costs %s each (cap %s)"):format(money(best.per), money(capF)); break end
      cnt[best.x.id] = (cnt[best.x.id] or 0) + 1
      cnt[best.bid] = (cnt[best.bid] or 0) + (best.bq - best.fromOwn)
      cnt["own" .. best.bid] = (cnt["own" .. best.bid] or 0) + best.fromOwn
      picks[#picks + 1] = best
      favorCost = favorCost + best.cc + best.bc - (best.x.def.silver or 0)
      bought = bought + best.x.def.favor
      lastPerFavor = best.per
    end
    if favorPool + bought < 15 then break end
    local marginal = (15 * (#picks > 0 and lastPerFavor or 0) + eBest.c - 100) / 50
    local unitCost = eBest.c + favorCost
    if marginal > cap then why = ("next 50 rep costs %s per rep (cap %s)"):format(money(marginal), money(cap)); break end
    local unitCash = eBest.c
    for _, pk in ipairs(picks) do unitCash = unitCash + pk.cc + pk.bc end
    if upfront + unitCash > budget then why = ("batch budget %s reached"):format(money(budget)); break end
    -- commit the unit
    add(eBest.id, 1, eBest.c, "empty")
    for _, pk in ipairs(picks) do
      add(pk.x.id, 1, pk.cc, "crate", pk.bname)
      local n = pk.bq - pk.fromOwn
      if n > 0 then add(pk.bid, n, pk.blast, "fill") end
      if pk.fromOwn > 0 then
        ownedLeft[pk.bid] = own(pk.bid) - pk.fromOwn
        run.reserved = run.reserved or {}; run.reserved[pk.bid] = (run.reserved[pk.bid] or 0) + pk.fromOwn
      end
      run.fill = run.fill or {}; run.fill[pk.x.id] = pk.bname
    end
    favorPool = favorPool + bought - 15
    spent, upfront, units, lastMarginal = spent + unitCost, upfront + unitCash, units + 1, marginal
  end
  if units == 0 then return nil, "Stopped: " .. (why or "nothing to buy") end
  local q = {}
  local order = { empty = 3, crate = 1, fill = 2 }
  local list = {}
  for _, p in pairs(plan) do list[#list + 1] = p end
  table.sort(list, function(a, b) if order[a.kind] ~= order[b.kind] then return order[a.kind] < order[b.kind] end return a.id < b.id end)
  for _, p in ipairs(list) do
    local tag = p.kind == "empty" and "empty crate (for a receipt)" or p.kind == "crate" and ("Favor crate, fill: " .. tostring(p.note)) or "fill"
    q[#q + 1] = { id = p.id, qty = p.qty, max = math.ceil(p.max * 1.05) + 1, noSkip = true,   -- a crate batch needs every line: Still buy, never skip
                  why = ("%s x%d, up to %s each (~%s)"):format(tag, p.qty, money(math.ceil(p.max * 1.05) + 1), money(p.cost)) }
  end
  -- (nothing goes "in transit" at planning time: only confirmed purchases count, see ns.RepSpend)
  local net = spent - units * 100
  local note = ("Batch: %d receipts = +%d rep. ~%s up front, ~%s net after the silver back (%s per rep; the last one %s)%s"):format(units, units * 50,
    money(upfront), money(net), money(net / (units * 50)), money(lastMarginal), why and ("\nStops after this: " .. why) or "")
  if preview then
    local parts = {}
    for _, p in ipairs(list) do
      parts[#parts + 1] = ("%d %s%s <= %s"):format(p.qty, (ItemName(p.id):gsub("^Waylaid Crate: ", "")), p.kind == "empty" and " (empty)" or "", money(math.ceil(p.max * 1.05) + 1))
    end
    local short = ("Suggested: +%d rep (%d receipts) for ~%s net, %s per rep. Buy: %s.%s"):format(units * 50, units,
      money(net), money(net / (units * 50)), table.concat(parts, ", "), why and (" Stops after: " .. why) or "")
    return q, short, units
  end
  Log(("receipt batch: %d units, spent %d, why %s"):format(units, spent, tostring(why)))
  return q, note, units, list, net
end

-- camp work, one action per press
local function CampAction(st)
  local s = RepState()
  local head = ("Reputation: %s to go | Favor %d (+%d coming) | receipts %d, empty crates %d, containers %d"):format(
    s.repLeft and tostring(s.repLeft) or "?", s.favor, s.pend, s.receipts, s.empties, s.containers)
  -- 1. a quest dialog is open: hand in
  if ns.qui and ns.qui ~= "gossip" or (ns.qui == "gossip" and C_GossipInfo and #((C_GossipInfo.GetActiveQuests and C_GossipInfo.GetActiveQuests()) or {}) + #((C_GossipInfo.GetAvailableQuests and C_GossipInfo.GetAvailableQuests()) or {}) > 0) then
    st.ti = st.ti or {}
    local d = D.turnin({ qty = 1, accept = true, match = "crate" }, st.ti)   -- "A Sealed Crate", "Crate Return"
    if d.done then st.ti = {}; d = D.turnin({ qty = 1, accept = true, match = "crate" }, st.ti) end
    if d.run or d.label ~= "(talk to the NPC)" then d.text = head .. "\n" .. (d.text or ""); return d end
  end
  -- 2. receipt vendor open: buy what the empty crates need
  if ns.merchantOpen and GetMerchantNumItems then
    local want = (s.repLeft == 0) and 0 or math.min(s.empties - s.receipts, math.floor(s.favor / 15))
    for i = 1, GetMerchantNumItems() do
      if GetMerchantItemID(i) == RECEIPT_ID then
        if want > 0 then
          return { label = ("Buy receipt (%d to go)"):format(want), text = head, run = function() if call(BuyMerchantItem, i, 1) then Log("receipt buy") end end }
        end
        break
      end
    end
  end
  -- 3. a receipt is on the cursor: put it on an empty crate
  if (SpellIsTargeting and SpellIsTargeting() and ns.targetFor == "receipt") or (not (SpellIsTargeting and SpellIsTargeting()) and s.receipts > 0 and s.empties > 0 and not DB.receiptStop and s.repLeft ~= 0) then
    st.rc = st.rc or {}
    local ids = {}
    for _, id in ipairs(EmptyIds()) do if ItemCount(id) > 0 then ids[#ids + 1] = id end end
    if #ids > 0 then
      local d = D.receipt({ qty = s.receipts, crates = ids }, st.rc)
      if d.done then st.rc = {}; d = D.receipt({ qty = s.receipts, crates = ids }, st.rc) end
      if d.run or d.secure then d.text = head .. "\n" .. (d.text or ""); return d end
    end
  end
  -- 4. fill crates whose bundle is in bags (or finish the fill whose cursor is up)
  local fillCursor = SpellIsTargeting and SpellIsTargeting() and ns.targetFor == "fill"
  for _, x in ipairs(FillDefs()) do
    -- 0.29.4: the secure button's use of the crate doesn't reach the UseContainerItem hook, so fillCrate comes from
    -- the Open-crate press itself; with no record, the open crate is taken to be the first fillable one (as before)
    if ItemCount(x.id) > 0 and (not fillCursor or not ns.fillCrate or x.id == ns.fillCrate) then
      local pick = DB.repRun and DB.repRun.fill and DB.repRun.fill[x.id]
      local bundle
      for _, b in ipairs(x.def.bundles) do
        local bid = IdByName(b[1])
        if bid and ItemCount(bid) >= b[2] and (not bundle or b[1] == pick) then bundle = b[1] end
      end
      if bundle then
        st.fl = st.fl or {}
        if st.fl.crate ~= x.id then st.fl = { crate = x.id } end
        local d = D.fill({ crate = x.id, bundle = bundle, qty = 1 }, st.fl)
        if d.done then st.fl = { crate = x.id }; d = D.fill({ crate = x.id, bundle = bundle, qty = 1 }, st.fl) end
        d.text = head .. "\n" .. (d.text or "")
        return d
      end
    end
  end
  -- 5. the camp NPCs: press 1 targets them (secure /target macro), the next press talks (the game's own
  --    "Interact with Target" key action, bound to the Rep key for that press)
  local sealedN = 0
  for id, n in pairs(BagRange(0, BAG_LAST)) do local nm = ItemName(id); if nm:find("^Sealed") and nm:find("Crate", 1, true) then sealedN = sealedN + n end end
  local function talkTo(npc, why)
    if UnitName("target") ~= npc then
      return { label = "Target " .. npc, text = head .. "\n" .. why, secure = { macro = "/target " .. npc } }
    end
    return { label = "Talk to " .. npc, text = head .. "\n" .. why .. "\nPress your Rep key (it talks to your target) or right-click " .. npc .. ".", bind = "INTERACTTARGET" }
  end
  if sealedN > 0 or s.containers > 0 then
    return talkTo("Marcy Baker", ("Hand in %d filled crates and %d receipt crates at Marcy Baker (9.6, 70.9)."):format(sealedN, s.containers))
  end
  if s.empties > s.receipts and s.favor >= 15 and s.repLeft ~= 0 then
    return talkTo("Dianne Softstep", ("Buy %d receipts at Dianne Softstep (9.1, 76.5)."):format(math.min(s.empties - s.receipts, math.floor(s.favor / 15))))
  end
  -- 6. where to go next
  local mailCrates = 0
  for id, n in pairs(DB.mailIn or {}) do local nm = ItemName(id); if nm:find("Crate", 1, true) or nm:find("Fadeleaf") then mailCrates = mailCrates + n end end
  local sealed = 0
  for id, n in pairs(BagRange(0, BAG_LAST)) do local nm = ItemName(id); if nm:find("^Sealed") and nm:find("Crate", 1, true) then sealed = sealed + n end end
  local todo = {}
  if mailCrates > 0 then todo[#todo + 1] = ("Collect %d crate/fill items from the mailbox."):format(mailCrates) end
  if sealed > 0 or s.containers > 0 then todo[#todo + 1] = ("Marcy Baker (9.6, 70.9): talk to her to hand in %d filled crates and %d containers, then press."):format(sealed, s.containers) end
  if s.empties > s.receipts and s.favor >= 15 then todo[#todo + 1] = ("Dianne Softstep (9.1, 76.5): open her shop to buy %d receipts, then press."):format(math.min(s.empties - s.receipts, math.floor(s.favor / 15))) end
  if s.empties > s.receipts and s.favor < 15 and sealed == 0 then todo[#todo + 1] = "Not enough Favor for the next receipt: buy another batch at the AH." end
  local idle = #todo == 0
  if idle then
    if s.unitsLeft and s.unitsLeft > 0 then todo[#todo + 1] = ("Next batch: open the AH and press (%d receipts still needed)."):format(s.unitsLeft)
    else todo[#todo + 1] = "Target reached or everything is on the way." end
  end
  return { label = "(see text)", text = head .. "\n" .. table.concat(todo, "\n"), idle = idle }
end

local function RepRunDecide(st)
  st.auto = true
  if ns.ahOpen then
    if st.queue then
      local d = RunQueue(st, (st.notes or "") .. "\n")
      if not d.done then return d end
      st.queue = nil
      st.batchNo = (st.batchNo or 0) + 1
      ns.repLiveT = nil                     -- we just took listings: search again before the next batch
      Log(("receipt batch %d bought"):format(st.batchNo))
    end
    local s = RepState()
    local head = ("Reputation: %s to go | Favor %d (+%d coming) | empty crates %d, receipts %d%s"):format(
      s.repLeft and tostring(s.repLeft) or "?", s.favor, s.pend, s.empties, s.receipts,
      st.batchNo and (" | %d batches bought this visit"):format(st.batchNo) or "")
    if ns.pc and ns.pc.tag == "rep" then
      return { label = ("Searching %d/%d..."):format(ns.pc.i or 0, #(ns.pc.ids or {})), text = head .. "\nChecking live prices for the crates, fills and empty crates that matter." }
    end
    if s.unitsLeft == 0 then
      return { label = "(enough bought)", text = head .. "\nEverything for " .. (RR().target or "Honored") .. " is bought or on the way. Mailbox, then the camp: the same button fills, hands in and applies receipts." }
    end
    if not ns.RepLiveFresh() then
      local n = #ns.RepSearchIds()
      return { label = ("Check prices (%d searches)"):format(n), text = head .. "\nLive prices before the next batch: about 20 searches (the best crate types, their two cheapest fills, the cheapest empty crates).",
               run = function() ns.RepCheckPrices() end }
    end
    local pq, pnote = ns.RepPreview()
    if not pq then return { label = "(stop buying)", text = head .. "\n" .. tostring(pnote) .. "\nGo do the camp work with what you have." } end
    return { label = "Buy batch", text = head .. "\n" .. pnote, run = function()
      nameIndex = nil
      local q, note = BuildReceiptBatch()
      if not q then P(note); ns.Refresh(); return end
      st.queue, st.i, st.sub, st.notes = q, 1, {}, note
      P(note)
      ns.Refresh()
    end }
  end
  st.stopped, st.lastDone = nil, nil
  local d = CampAction(st)
  if d.label == "(see text)" and d.idle then
    if ns.RepProjectRunning() then
      d.text = d.text .. "\nA reputation project is the Work plan now: run it with the Plan key (Work tab)."
    else
      local pq, pnote = ns.RepPreview()
      if pq then d.text = d.text .. "\n" .. pnote; d.label = "Make project"; d.run = function() ns.MakeRepProject() end end
    end
  end
  return d
end



-- what the project has actually cost so far: AH spend (recorded at each confirmed purchase), silver back and
-- reputation (from the rep tracker, since the project was made)
function ns.RepSpend(id, qty, total, commodity)
  local g = DB.genPlan
  if g and g.rep and g.active and ns.RepProjectRunning() then g.rep.spent = (g.rep.spent or 0) + (total or 0) end
  -- commodities are already added to the mailbox list on purchase; single auctions are not, so count them here
  if not commodity then
    DB.repRun = DB.repRun or {}
    DB.repRun.transit = DB.repRun.transit or {}
    DB.repRun.transit[id] = (DB.repRun.transit[id] or 0) + (qty or 0)
  end
end
local function RepActual(g)
  local back, rep = 0, 0
  for _, e in ipairs(CharDB().repLog or {}) do
    if e.t >= (g.made or 0) then back = back + (e.qmoney or 0); rep = rep + math.max(0, e.rep or 0) end
  end
  local spent = g.rep.spent or 0
  return spent, back, rep, rep > 0 and (spent - back) / rep or nil
end
function ns.RepProjectLine(g)
  local r = g.rep
  local spent, back, rep, per = RepActual(g)
  local s = ("Planned: +%d rep for %s net = %s per rep."):format(r.units * 50, money(r.net), money(r.per))
  if spent > 0 or rep > 0 then
    s = s .. (" So far: spent %s, %s back, +%d rep%s"):format(money(spent), money(back), rep,
      per and (" = %s per rep"):format(money(per)) or " (cost per rep shows after the first Crate Return)")
  end
  return s
end
D.repsummary = function(step, st)
  local g = DB.genPlan
  if not (g and g.rep) then return { done = true } end
  local spent, back, rep, per = RepActual(g)
  local r = g.rep
  local text = ("Project done.\nSpent %s at the AH, %s came back on hand-ins: %s net for +%d rep = %s per rep (planned %s).\n/fp replog lists every hand-in. The Rep tab has the next suggestion."):format(
    money(spent), money(back), money(spent - back), rep, per and money(per) or "?", money(r.per))
  if not st.logged then st.logged = true; Log("rep project result: " .. text:gsub("\n", " ")) end
  return { label = "OK", text = text, run = function() ns.Advance() end }
end


-- Auto hand-in at the camp (0.27.4), like RestedXP does for guide quests: when a dialog opens on a crate quest
-- ("A Sealed Crate", "Crate Return") the addon takes the next step by itself (select, accept, continue, complete).
-- Only titles containing "crate". At Dianne Softstep it buys the receipts your empty crates need. Hold Shift
-- while talking to skip it; /fp autocrate off turns it off.
do
local autoBusy
function ns.AutoCrate(e)
  if DB.ui.autoCrate == false or (IsShiftKeyDown and IsShiftKeyDown()) or autoBusy then return end
  if e == "MERCHANT_SHOW" then
    if ns.RepProjectRunning and ns.RepProjectRunning() then return end   -- the project's own step buys them
    C_Timer.After(0.3, function()
      if not ns.merchantOpen then return end
      for i = 1, (GetMerchantNumItems and GetMerchantNumItems() or 0) do
        if GetMerchantItemID(i) == RECEIPT_ID then
          local s = RepState()
          local n = math.min(s.empties - s.receipts, math.floor(s.favor / 15))
          if n > 0 then
            if call(BuyMerchantItem, i, n) then Log(("auto: bought %d receipts"):format(n)); P(("bought %d Forged Delivery Receipts (%d Favor)"):format(n, n * 15)) end
          end
          return
        end
      end
    end)
    return
  end
  autoBusy = true
  C_Timer.After(0.15, function()
    autoBusy = nil
    local d = D.turnin({ qty = 1, accept = true, match = "crate" }, {})
    if d and d.run then d.run(); Log("auto: " .. tostring(d.label)) end
  end)
end
end

-- a reputation project is the active Work plan and not finished yet
function ns.RepProjectRunning()
  local g = DB.genPlan
  if not (g and g.active and tostring(g.id):find("^rep%-")) then return false end
  local pr = CharDB().progress
  return not (pr and pr.planId == g.id and pr.step > #g.steps)
end

-- One project for the whole batch (+50 rep per receipt): buy everything, mailbox, fill, hand in, receipts, hand in.
-- It becomes the Work plan (Plan key / Work tab) until it is finished.
function ns.MakeRepProject(rep)
  nameIndex = nil
  if ns.RepProjectRunning() then P("rep project: one is still running in the Work tab; finish it first") return end
  local wantU = rep and math.ceil(rep / 50) or nil
  -- a sized project may spend up to 60% of your gold (a normal one: the policy's per-batch limit)
  local wantB = wantU and math.floor(GetMoney() * 0.6) or nil
  local q, note, units, list, net = BuildReceiptBatch(false, wantU, wantB)
  if not q then P("rep project: " .. tostring(note)); return end
  local steps = {}
  local function S(t) steps[#steps + 1] = t end
  local up = 0
  for _, p in ipairs(list) do up = up + p.cost end
  S({ type = "note", text = ("Reputation project: +%d rep (%d receipts), ~%s up front, ~%s net. At an Alliance AH, press."):format(units * 50, units, money(up), money(net)) })
  local crates, empties = {}, {}
  for _, p in ipairs(list) do
    S({ type = "buy", itemID = p.id, qty = p.qty, maxUnit = math.ceil(p.max * 1.05) + 1, fast = p.kind ~= "crate" or nil })
    if p.kind == "crate" then crates[#crates + 1] = p end
    if p.kind == "empty" then empties[#empties + 1] = p.id end
  end
  S({ type = "note", text = "Mailbox: collect everything. Press." })
  local nCr = 0
  for _, p in ipairs(crates) do
    -- one fill step per fill kind (e.g. 16 with Silverleaf, 1 with your own Briarthorn)
    local kinds = {}
    for b, n in pairs(p.fills or { [p.note] = p.qty }) do kinds[#kinds + 1] = { b = b, n = n } end
    table.sort(kinds, function(x, y) return x.n > y.n end)
    for _, k in ipairs(kinds) do S({ type = "fill", crate = p.id, bundle = k.b, qty = k.n }) end
    nCr = nCr + p.qty
  end
  S({ type = "note", text = "Go to the Three Corners camp, Redridge (10.5, 72.7). Press." })
  if nCr > 0 then
    S({ type = "turnin", qty = nCr, accept = true, match = "crate", where = ("Marcy Baker (9.6, 70.9): hand in the %d filled crates. Talk to her, then press once per dialog step."):format(nCr) })
  end
  S({ type = "vendor", itemID = RECEIPT_ID, name = "Forged Delivery Receipt", target = units, where = "Dianne Softstep, Uncertified Scribe (9.1, 76.5): open her shop. 15 Favor each." })
  S({ type = "receipt", qty = units, crates = empties })
  S({ type = "turnin", qty = units, accept = true, match = "crate", where = ("Marcy Baker (9.6, 70.9): hand in the %d receipt crates (Crate Return, +50 each)."):format(units) })
  S({ type = "repsummary" })
  local id = "rep-" .. date("%m%d-%H%M%S")
  DB.genPlan = { id = id, title = ("Reputation +%d"):format(units * 50), steps = steps, active = true, made = time(),
                 rep = { units = units, up = up, net = net, per = net / (units * 50), spent = 0 } }
  Log(("rep project %s: %d steps, %d units, net %d"):format(id, #steps, units, net or 0))
  P(("rep project made: +%d rep, %d steps. It's now the Work plan: press the Plan key (Work tab)."):format(units * 50, #steps))
  if ns.ShowWin then ns.ShowWin("plan", true) end
  ns.Refresh()
end

-- Favor project (0.43.3): "I need N Favor" -> the cheapest mix of Waylaid Crates and fills, walking each order book
-- (every next crate and every next fill unit at its real listed price, so a deep cheap stack beats a thin cheaper one
-- and the mix moves to the next crate type when the first one's cheap listings run out), then a Work-plan project:
-- buy, mailbox, fill, hand in at Marcy Baker. Fills you already own are used first (counted at no cost).
-- (0.43.6: no price cap and no batching: the plan is the cheapest mix for exactly the Favor asked for.)
do
  -- returns plan or nil, why. plan = { list, need, favor, net, up, per, last, have, pend }
  -- The cheapest way to N Favor at today's prices: every next crate and every next fill unit at the real listing it
  -- would take (whole order books, no price cap, no batching). Fills you own are used first at no cost.
  function ns.FavorPlan(target)
    nameIndex = nil
    local have, pend = CurrencyByName("Merchant's Favor") or 0, PendingFavor()
    local need = target or 0   -- 0.43.7: the Favor to BUY (what you hold or have in crates is shown, not subtracted)
    if need <= 0 then return nil, "Type how much Favor to buy." end
    local rowsC, used, ownUsed = {}, {}, {}
    local function rows(id) rowsC[id] = rowsC[id] or ScanRows(id); return rowsC[id] end
    local plan, favor, net, up, last, why = {}, 0, 0, 0, 0, nil
    local groups = {}
    local function add(id, n, price, kind, note)
      local p = plan[id] or { id = id, qty = 0, max = 0, kind = kind, cost = 0 }
      plan[id] = p
      p.qty, p.max, p.cost = p.qty + n, math.max(p.max, price), p.cost + n * price
      if note then p.fills = p.fills or {}; p.fills[note] = (p.fills[note] or 0) + 1 end
      used[id] = (used[id] or 0) + n
    end
    while favor < need do
      local best
      for _, x in ipairs(FillDefs()) do
        local cc, clast = TakeCost(rows(x.id), used[x.id] or 0, 1)
        if cc then
          for _, bd in ipairs(x.def.bundles) do
            local bid = IdByName(bd[1])
            if bid then
              local fromOwn = math.min(math.max(ItemCount(bid) - (ownUsed[bid] or 0), 0), bd[2])
              local bc, blast = TakeCost(rows(bid), used[bid] or 0, bd[2] - fromOwn)
              if bc then
                local cost = cc + bc - (x.def.silver or 0)
                local per = cost / x.def.favor
                if not best or per < best.per then
                  best = { per = per, x = x, bid = bid, bq = bd[2], fromOwn = fromOwn, cc = cc, bc = bc, blast = blast or 0, bname = bd[1], cost = cost }
                end
              end
            end
          end
        end
      end
      if not best then why = "the AH has no more crates with a fill listed"; break end
      add(best.x.id, 1, best.cc, "crate", best.bname)
      local n = best.bq - best.fromOwn
      if n > 0 then add(best.bid, n, best.blast, "fill") end
      if best.fromOwn > 0 then ownUsed[best.bid] = (ownUsed[best.bid] or 0) + best.fromOwn end
      local gk = best.x.id .. ":" .. best.bname
      local g = groups[gk]
      if not g then
        g = { cid = best.x.id, def = best.x.def, bname = best.bname, bid = best.bid, bq = best.bq, n = 0, cc = 0, bc = 0, own = 0, net = 0 }
        groups[gk] = g
      end
      g.n, g.cc, g.bc, g.own, g.net = g.n + 1, g.cc + best.cc, g.bc + best.bc, g.own + best.fromOwn, g.net + best.cost
      favor, net, up, last = favor + best.x.def.favor, net + best.cost, up + best.cc + best.bc, best.per
    end
    if favor == 0 then return nil, "Nothing to buy: " .. tostring(why) end
    local list = {}
    for _, p in pairs(plan) do
      list[#list + 1] = p
      p.ceil = math.ceil(p.max * 1.02) + 1   -- the dearest listing the plan takes, +2% for small moves before you buy
    end
    table.sort(list, function(a, b) if a.kind ~= b.kind then return a.kind == "crate" end return a.cost > b.cost end)
    local glist = {}
    for _, g in pairs(groups) do
      g.favor = g.n * g.def.favor
      local pc, pf = plan[g.cid], plan[g.bid]
      g.cmax, g.fmax = pc and pc.max, pf and pf.max
      g.cavg = g.cc / g.n
      local fu = g.n * g.bq - g.own
      g.favg = fu > 0 and g.bc / fu or nil
      glist[#glist + 1] = g
    end
    table.sort(glist, function(a, b) return a.favor > b.favor end)
    return { groups = glist, made = time(), list = list, need = need, favor = favor, net = net, up = up, per = net / favor,
             last = last, have = have, pend = pend, target = target, why = why, gold = GetMoney() }
  end

  function ns.FavorPlanText(pl)
    local parts = {}
    for _, p in ipairs(pl.list) do
      parts[#parts + 1] = ("%d %s <= %s"):format(p.qty, (ItemName(p.id):gsub("^Waylaid Crate: ", "")), money(p.ceil))
    end
    return ("Buy %d Favor (you have %d, %d more in crates). Plan: +%d Favor for %s up front, %s net after the silver back = %s per Favor.\nBuy: %s.%s"):format(
      pl.need, pl.have, pl.pend, pl.favor, money(pl.up), money(pl.net), money(math.floor(pl.per)),
      table.concat(parts, ", "), pl.favor < pl.need and ("\n|cffffaa00Short by %d: %s.|r"):format(pl.need - pl.favor, tostring(pl.why)) or "")
  end

  local function Running()
    local g = DB and DB.genPlan
    if not (g and g.active) then return false end
    local pr = CharDB().progress
    return not (pr and pr.planId == g.id and pr.step > #g.steps)
  end

  ns.FavorProjectRunning = Running
  -- the Work-plan project from a plan made by ns.FavorPlan
  function ns.FavorStart(pl, replace)
    local target = pl.target
    if Running() and not replace then P("favor project: a project is still running in the Work tab; finish it (or /fp reset) first"); return end
    if Running() then P(("favor project: replaced the Work plan '%s'"):format(tostring(DB.genPlan and DB.genPlan.title))); Log("favor project replaces " .. tostring(DB.genPlan and DB.genPlan.id)) end
    local steps = {}
    local function S(t) steps[#steps + 1] = t end
    S({ type = "note", text = ("Favor project: buy %d Favor.\n%s\nAt an Alliance AH, press."):format(target, ns.FavorPlanText(pl)) })
    local crates = {}
    for _, p in ipairs(pl.list) do
      -- no fast path: a search shows the book and only what is listed at or under the ceiling is quoted
      S({ type = "buy", itemID = p.id, qty = p.qty, maxUnit = p.ceil })
      if p.kind == "crate" then crates[#crates + 1] = p end
    end
    S({ type = "note", text = "Mailbox: collect everything. Press." })
    local nCr = 0
    for _, p in ipairs(crates) do
      local kinds = {}
      for b, n in pairs(p.fills or {}) do kinds[#kinds + 1] = { b = b, n = n } end
      table.sort(kinds, function(x, y) return x.n > y.n end)
      for _, k in ipairs(kinds) do S({ type = "fill", crate = p.id, bundle = k.b, qty = k.n }) end
      nCr = nCr + p.qty
    end
    S({ type = "note", text = "Go to the Three Corners camp, Redridge (10.5, 72.7). Press." })
    S({ type = "turnin", qty = nCr, accept = true, match = "crate", where = ("Marcy Baker (9.6, 70.9): hand in the %d filled crates. Talk to her, then press once per dialog step."):format(nCr) })
    S({ type = "note", text = ("Done: about +%d Favor (asked %d). Check the Favor count, then buy the recipes from Nina Surefire (10.8, 72.4)."):format(pl.favor, target) })
    local id = "fav-" .. date("%m%d-%H%M%S")
    DB.genPlan = { id = id, title = ("Favor +%d"):format(target), steps = steps, active = true, made = time() }
    DB.favorTarget = target
    Log(("favor project %s: target %d, need %d, plan +%d, net %d, up %d"):format(id, target, pl.need, pl.favor, pl.net, pl.up))
    P(("favor project made: +%d Favor, %s net, %d steps. It's the Work plan now: press the Plan key."):format(pl.favor, money(pl.net), #steps))
    if ns.ShowWin then ns.ShowWin("plan", true) end
    ns.Refresh()
    return true
  end
  local function Build(target)
    local pl, why = ns.FavorPlan(target)
    if not pl then P("favor project: " .. tostring(why)); return end
    return ns.FavorStart(pl)
  end

  -- /fp favor <N>: live prices first when the AH is open (about 20 searches), then the project
  -- 0.43.8: "finish my crates": fill every Waylaid Crate in bags (with fills you hold; the cheapest fill is bought
  -- for the rest) and hand in every filled crate. Replaces the Work plan.
  function ns.FavorFinishProject()
    nameIndex = nil
    local steps, buys, fills, nFill = {}, {}, {}, 0
    local function S(t) steps[#steps + 1] = t end
    local ownLeft, rowsC, used = {}, {}, {}
    local function own(id) if ownLeft[id] == nil then ownLeft[id] = ItemCount(id) end return ownLeft[id] end
    for _, x in ipairs(FillDefs()) do
      local left = ItemCount(x.id)
      if left > 0 then
        nFill = nFill + left
        -- fills you already hold first, the bundle you have most of first
        local opts = {}
        for _, bd in ipairs(x.def.bundles) do local bid = IdByName(bd[1]); if bid then opts[#opts + 1] = { name = bd[1], id = bid, q = bd[2] } end end
        table.sort(opts, function(a, b) return math.floor(own(a.id) / a.q) > math.floor(own(b.id) / b.q) end)
        for _, o in ipairs(opts) do
          local k = math.min(left, math.floor(own(o.id) / o.q))
          if k > 0 then
            fills[#fills + 1] = { crate = x.id, bundle = o.name, qty = k }
            ownLeft[o.id], left = own(o.id) - k * o.q, left - k
          end
        end
        -- the rest: buy the cheapest bundle, priced listing by listing
        while left > 0 do
          local best
          for _, o in ipairs(opts) do
            rowsC[o.id] = rowsC[o.id] or ScanRows(o.id)
            local c, lastP = TakeCost(rowsC[o.id], used[o.id] or 0, o.q)
            if c and (not best or c < best.c) then best = { o = o, c = c, lastP = lastP } end
          end
          if not best then break end
          local o = best.o
          used[o.id] = (used[o.id] or 0) + o.q
          local b = buys[o.id] or { id = o.id, qty = 0, max = 0, cost = 0 }
          buys[o.id] = b
          b.qty, b.max, b.cost = b.qty + o.q, math.max(b.max, best.lastP or 0), b.cost + best.c
          fills[#fills + 1] = { crate = x.id, bundle = o.name, qty = 1 }
          left = left - 1
        end
        if left > 0 then P(("finish crates: no fill listed for %d %s: fill them by hand"):format(left, ItemName(x.id))) end
      end
    end
    local sealed = 0
    for id, n in pairs(BagRange(0, BAG_LAST)) do local nm = ItemName(id); if nm:find("^Sealed") and nm:find("Crate", 1, true) then sealed = sealed + n end end
    if nFill + sealed == 0 then P("finish crates: no Waylaid or sealed crates in your bags"); return end
    local cost = 0
    for _, b in pairs(buys) do cost = cost + b.cost end
    S({ type = "note", text = ("Finish crates: fill %d, hand in %d.%s Press."):format(nFill, nFill + sealed, cost > 0 and (" Fills to buy: ~%s."):format(money(cost)) or "") })
    if next(buys) then
      for _, b in pairs(buys) do S({ type = "buy", itemID = b.id, qty = b.qty, maxUnit = math.ceil(b.max * 1.02) + 1 }) end
      S({ type = "note", text = "Mailbox: collect the fills. Press." })
    end
    -- merge fill steps per crate + bundle
    local merged, order = {}, {}
    for _, f in ipairs(fills) do
      local k = f.crate .. ":" .. f.bundle
      if not merged[k] then merged[k] = { type = "fill", crate = f.crate, bundle = f.bundle, qty = 0 }; order[#order + 1] = k end
      merged[k].qty = merged[k].qty + f.qty
    end
    for _, k in ipairs(order) do S(merged[k]) end
    S({ type = "note", text = "Go to the Three Corners camp, Redridge (10.5, 72.7). Press." })
    S({ type = "turnin", qty = nFill + sealed, accept = true, match = "crate", where = ("Marcy Baker (9.6, 70.9): hand in the %d filled crates. Talk to her, then press once per dialog step."):format(nFill + sealed) })
    S({ type = "note", text = "Done: all crates handed in. Check the Favor count." })
    if Running() then Log("finish crates replaces " .. tostring(DB.genPlan and DB.genPlan.id)) end
    local id = "fav-" .. date("%m%d-%H%M%S")
    DB.genPlan = { id = id, title = "Finish crates", steps = steps, active = true, made = time() }
    Log(("finish crates %s: fill %d, sealed %d, buy %d"):format(id, nFill, sealed, cost))
    P(("Work plan replaced: fill %d crate(s), hand in %d. Press the Plan key."):format(nFill, nFill + sealed))
    if ns.ShowWin then ns.ShowWin("plan", true) end
    ns.Refresh()
  end

  function ns.MakeFavorProject(target)
    target = tonumber(target)
    if not target or target <= 0 then P("/fp favor <total Favor you need>, e.g. /fp favor 240"); return end
    if Running() then P("favor project: a project is still running in the Work tab; finish it (or /fp reset) first"); return end
    if ns.ahOpen and ns.RepCheckPrices then
      P(("favor project: checking live prices for %d Favor..."):format(target))
      ns.RepCheckPrices(function() Build(target) end)
    else
      P("favor project: AH closed, planning from the last scan; the buy steps re-check prices at the AH")
      Build(target)
    end
  end
end

-- the suggestion is cached for a few seconds (the window refreshes on every event)
local prevCache
function ns.RepPreview()
  local scan = DB.scans[AHKey()]
  local key = (scan and scan.time or 0) .. ":" .. tostring(ns.repLiveT) .. ":" .. (CurrencyByName("Merchant's Favor") or 0) .. ":" .. GetMoney()
  if prevCache and prevCache.key == key and GetTime() - prevCache.t < 5 then return prevCache.q, prevCache.note end
  local ok, q, note = pcall(BuildReceiptBatch, true)
  if not ok then q, note = nil, "error: " .. tostring(q) end
  prevCache = { key = key, t = GetTime(), q = q, note = note }
  return q, note
end

-- Favor & Reputation window: Favor crates + fills, then sealed writs, inside the 10%-of-gold budget.
local function RepDecide(st)
  local pol = Policy()
  if pol.receipts and pol.receipts.on then return RepRunDecide(st) end
  st.auto = true
  local scan = DB.scans[AHKey()]
  if not scan then return { label = "(need scan)", text = "Open the AH; the scan runs first." } end
  if not st.queue or scan.time > (st.built or 0) then
    nameIndex = nil
    local budget, share = RepBudget(pol)
    local q, notes = {}, {}
    local fq, fs, fnote = BuildFavorQueue(pol, budget)
    for _, x in ipairs(fq) do q[#q + 1] = x end
    if fnote then notes[#notes + 1] = fnote end
    local rq, _, rnote = BuildRepQueue(pol, budget - (fs or 0))
    for _, x in ipairs(rq) do q[#q + 1] = x end
    if rnote then notes[#notes + 1] = rnote end
    notes[#notes + 1] = ("Budget: %s (%d%% of gold)"):format(money(budget), math.floor(share * 100 + 0.5))
    st.queue, st.i, st.sub, st.built, st.notes = q, 1, {}, scan.time, table.concat(notes, "\n")
    CharDB().autoNotes = st.notes
    Log(("rep queue: %d lines (%s)"):format(#q, st.notes:gsub("\n", "; ")))
  end
  local d = RunQueue(st, st.notes .. "\n")
  if d.done then return QueueFinished(st.notes .. ("\nNothing (more) to buy at good prices (%d lines done)."):format(#st.queue)) end
  return d
end
ns.SweepDecide, ns.RepDecide = SweepDecide, RepDecide

-- Sell to any open merchant exactly the units the sweep bought (never your own stock).
D.vendorsell = function(step, st)
  local left = 0
  for _, n in pairs(DB.sweepBought) do left = left + n end
  if left <= 0 then return { done = true } end
  local head = ("Vendor-sell sweep items: %d units left"):format(left)
  if not ns.merchantOpen then return { label = "(open a vendor)", text = head .. "\nCollect mail first, then open any vendor." } end
  for bag = 0, BAG_LAST do
    local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
    if ok and n then
      for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        local want = info and DB.sweepBought[info.itemID]
        if want and want > 0 and not info.isLocked and (info.stackCount or 1) <= want then
          return { label = ("Sell %s x%d"):format(ItemName(info.itemID), info.stackCount or 1), text = head,
            run = function()
              local before = GetMoney()
              if call(C_Container.UseContainerItem, bag, slot) then
                ns.pendingSale = { id = info.itemID, n = info.stackCount or 1, money = before, t = GetTime() }
                DB.sweepBought[info.itemID] = want - (info.stackCount or 1)
                Log(("vendorsell %d x%d"):format(info.itemID, info.stackCount or 1))
              end
            end }
        end
      end
    end
  end
  return { label = "Skip", text = head .. "\nNot in bags yet (mail?) or stacks merged with your own. Press to finish.",
           run = function() wipe(DB.sweepBought); if step.onDone then step.onDone() else ns.Advance() end end }
end

D.vendor = function(step, st)
  local id = step.itemID
  local rem = BuyNeed(step, st)
  local head = ("Vendor: buy %s x%d"):format(step.name or ItemName(id), math.max(rem, 0))
  if rem <= 0 then return { done = true } end
  if not ns.merchantOpen then return { label = "(no vendor)", text = head .. "\n" .. (step.where or "Open a vendor that sells it.") } end
  for i = 1, GetMerchantNumItems() do
    local mname
    if step.name then
      if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
        local info = C_MerchantFrame.GetItemInfo(i); mname = info and info.name
      end
      if not mname and GetMerchantItemInfo then mname = GetMerchantItemInfo(i) end
    end
    if (id and GetMerchantItemID(i) == id) or (step.name and mname == step.name) then
      local n = math.min(rem, (GetMerchantItemMaxStack and GetMerchantItemMaxStack(i)) or rem)
      return { label = ("Buy %d"):format(n), text = head,
               run = function()
                 st.bought = (st.bought or 0) + n
                 if call(BuyMerchantItem, i, n) then Log(("vendor %s x%d"):format(tostring(id or step.name), n)) end
               end }
    end
  end
  return { label = "(not sold here)", text = head .. "\nThis vendor doesn't sell it. " .. (step.where or "") }
end

local PROF_LINE = { Alchemy = 171, ["First Aid"] = 129, Cooking = 185, Tailoring = 197 }

-- Open the profession window, on the recipe if the client supports it. UI only, not a game action.
local function OpenRecipeUI(rid, prof)
  if rid and C_TradeSkillUI.OpenRecipe and pcall(C_TradeSkillUI.OpenRecipe, rid) then return end
  local sl = prof and PROF_LINE[prof]
  if sl and C_TradeSkillUI.OpenTradeSkill then
    local ok, err = pcall(C_TradeSkillUI.OpenTradeSkill, sl)
    if not ok then P("couldn't open " .. prof .. ": " .. tostring(err)) end
  else
    P("open " .. (prof or "the profession") .. " yourself (from the spellbook)")
  end
end

-- How many casts the bags can cover. Forever's GetRecipeInfo has no numAvailable, so count reagents.
local function Craftable(rid, info)
  if info and info.numAvailable and info.numAvailable > 0 then return info.numAvailable end
  local ok, sch = pcall(C_TradeSkillUI.GetRecipeSchematic, rid, false)
  if not ok or not sch or not sch.reagentSlotSchematics then return 0 end
  local n
  for _, slot in ipairs(sch.reagentSlotSchematics) do
    local req = slot.quantityRequired or 0
    if slot.required ~= false and req > 0 and slot.reagents and slot.reagents[1] then
      local have = 0
      for _, rg in ipairs(slot.reagents) do if rg.itemID then have = have + ItemCount(rg.itemID) end end
      local k = math.floor(have / req)
      n = n and math.min(n, k) or k
    end
  end
  return n or 0
end

D.craft = function(step, st)
  local rid = ResolveRecipe(step)
  local ri = rid and C_TradeSkillUI and C_TradeSkillUI.GetRecipeInfo and C_TradeSkillUI.GetRecipeInfo(rid)
  local nm = step.name or (ri and ri.name) or ("recipe " .. tostring(rid))
  local head = ("Craft %s"):format(nm)
  if step.untilSkill then
    local cur = ProfSkill(step.prof)
    head = head .. (" until %s %d (now %s)"):format(step.prof or "", step.untilSkill, tostring(cur))
    if cur and cur >= step.untilSkill then return { done = true } end
  end
  local rem = 999
  if step.qty then
    local out = step.itemID
    if not out and rid then
      local ok, sch = pcall(C_TradeSkillUI.GetRecipeSchematic, rid, false)
      out = ok and sch and sch.outputItemID
    end
    if out then
      local have = ItemCount(out)
      if st.base == nil then st.base = have end
      rem = step.qty - (have - st.base)
    else
      st.done = st.done or 0
      rem = step.qty - st.done
    end
    head = head .. (" x%d left"):format(math.max(rem, 0))
    if rem <= 0 then return { done = true } end
  end
  local openIt = function() OpenRecipeUI(rid, step.prof) end
  if not ns.tradeOpen then return { label = "Open " .. (step.prof or "profession"), text = head, run = openIt } end
  if not rid then return { label = "(recipe?)", text = head .. "\nRecipe not found in exported recipes." } end
  local info = C_TradeSkillUI.GetRecipeInfo(rid)
  if not info or not info.learned then return { label = "Open " .. (step.prof or "profession"), text = head .. "\nWrong profession window open.", run = openIt } end
  if UnitCastingInfo("player") then return { label = "Crafting...", text = head } end
  local n = math.min(rem, Craftable(rid, info))
  if n <= 0 then return { label = "(no mats)", text = head .. "\n|cffffaa00Missing reagents.|r Skip or buy mats." } end
  return { label = ("Craft %d"):format(n), text = head,
    run = function()
      if call(C_TradeSkillUI.CraftRecipe, rid, n) then
        if not step.itemID and st.done then st.done = st.done + n end
        Log(("craft %d x%d"):format(rid, n))
      end
    end }
end

-- LIFO queue tracking: when you post a commodity, remember how many OTHER units already sat at that price.
-- Any extra others at your price later were posted after you, and sell before you (newest first).
local function OthersAt(s, price)
  local n, own = 0, 0
  for _, r in ipairs((s and s.rows) or {}) do if r.unit == price then n = n + Others(r); own = own + (r.own or 0) end end
  return n, own
end
local function NotePost(id, price)
  if not (DB and id and price) then return end
  DB.postTie = DB.postTie or {}
  local s = ns.searchCache and ns.searchCache[id]
  local base = (s and s.rows and not s.pending and (GetTime() - (s.time or 0)) < 300) and OthersAt(s, price) or nil
  DB.postTie[id] = { p = price, base = base, t = time() }
end
-- units listed by others at your newest post's price AFTER you posted (nil = unknown)
function ns.Behind(id, s)
  local pt = DB and DB.postTie and DB.postTie[id]
  s = s or (ns.searchCache and ns.searchCache[id])
  if not (pt and pt.base and s and s.rows and not s.pending) then return nil end
  local n, own = OthersAt(s, pt.p)
  if own == 0 then return nil end          -- your units at that price are gone (sold or cancelled)
  if n < pt.base then pt.base = n end       -- older listings at your price were cancelled: they no longer count
  return n - pt.base
end
-- Post log (v0.15): every post you make, through the addon or the normal AH window.
-- DB.posts = { { t, id, q, p = unit price, d = duration code, dep = deposit paid (filled when gold drops) }, ... } (last 5000)
local function RecordPost(id, qty, unit, dur)
  if not (DB and id) then return end
  DB.posts = DB.posts or {}
  local rec = { t = time(), id = id, q = qty or 0, p = math.floor(unit or 0), d = dur }
  DB.posts[#DB.posts + 1] = rec
  while #DB.posts > 5000 do table.remove(DB.posts, 1) end
  -- the deposit is charged a moment later: PLAYER_MONEY matches it to this record
  ns.pendingPost = { id = id, qty = qty or 0, money = GetMoney(), t = GetTime(), rec = rec }
  -- refresh this item's price a few seconds after the post (skipped if another search run is busy)
  C_Timer.After(3, function()
    if ns.ahOpen and not ns.pc and not ns.scanning and not (ns.search and ns.search.pending) then pcall(DoSearch, id) end
  end)
end
ns.RecordPost = RecordPost
pcall(function()
  hooksecurefunc(C_AuctionHouse, "PostCommodity", function(loc, dur, qty, price)
    local ok, id = pcall(C_Item.GetItemID, loc)
    if ok and id then NotePost(id, price); RecordPost(id, qty, price, dur) end
  end)
  hooksecurefunc(C_AuctionHouse, "PostItem", function(loc, dur, qty, bid, buyout)
    local ok, id = pcall(C_Item.GetItemID, loc)
    if ok and id and buyout then RecordPost(id, qty or 1, buyout / math.max(1, qty or 1), dur) end
  end)
  -- a confirmed post charges the deposit after the confirmation, so restart the deposit window
  local function touch() if ns.pendingPost then ns.pendingPost.t = GetTime(); ns.pendingPost.money = GetMoney() end end
  hooksecurefunc(C_AuctionHouse, "ConfirmPostCommodity", touch)
  hooksecurefunc(C_AuctionHouse, "ConfirmPostItem", touch)
end)

local function PostNow(step, id, bag, slot, info, rem, price)
  local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
  local dur = step.duration or (ForeverPlan_Policy and ForeverPlan_Policy.postDuration) or 3
  ns.lastPostAt = GetTime()
  local status = C_AuctionHouse.GetItemCommodityStatus(loc)
  local isCommodity = Enum and Enum.ItemCommodityStatus and status == Enum.ItemCommodityStatus.Commodity
  if isCommodity then
    local ok, needs = call(C_AuctionHouse.PostCommodity, loc, dur, rem, price)
    if ok then
      Log(("post %d x%d @%d commodity dur %d"):format(id, rem, price, dur))
      if needs then ns.postConfirm = { c = true, loc = loc, dur = dur, qty = rem, price = price } end
    end
  else
    local qty = math.min(rem, info.stackCount or 1)
    local buyout = price * qty
    local ok, needs = call(C_AuctionHouse.PostItem, loc, dur, qty, nil, buyout)
    if ok then
      Log(("post %d x%d buyout %d item dur %d"):format(id, qty, buyout, dur))
      if needs then ns.postConfirm = { c = false, loc = loc, dur = dur, qty = qty, price = buyout } end
    end
  end
end

D.post = function(step, st)
  local id = step.itemID
  local have = ItemCount(id)
  local rem
  if step.lot then
    -- post one lot only; the rest stays in bags and the Workhorse drips it out as lots sell
    if st.base == nil then st.base = have end
    rem = step.lot - (st.base - have)
  elseif step.keep then rem = have - step.keep
  else
    if st.base == nil then st.base = have end
    rem = (step.qty or have) - (st.base - have)
  end
  rem = math.min(rem, have)
  local head = ("Post %s: %d left, floor %s"):format(ItemName(id), math.max(rem, 0), money(step.minUnit))
  if rem <= 0 then return { done = true } end
  if not ns.ahOpen then return { label = "(AH closed)", text = head .. "\nGo to the auction house." } end
  local pc = ns.postConfirm
  if pc then
    return { label = "Confirm post", text = head .. "\nThe game asked for confirmation.",
      run = function()
        ns.postConfirm = nil
        if pc.c then call(C_AuctionHouse.ConfirmPostCommodity, pc.loc, pc.dur, pc.qty, pc.price)
        else call(C_AuctionHouse.ConfirmPostItem, pc.loc, pc.dur, pc.qty, nil, pc.price) end
      end }
  end
  if Searching(id) then return { label = "Searching...", text = head } end
  local s = Fresh(id, 60)
  if not s then return { label = "Search", text = head, run = function() DoSearch(id) end } end
  local lo = LowestOtherDepth(s, step.depth or 5)
  local price
  -- newest listing at a price sells first (LIFO), so matching the cheapest level jumps the queue without giving away 1c
  local match = ns.PLRules and ns.PLRules().matchPrice ~= false
  if lo then price = lo - (step.undercut or (match and 0 or 1)) else price = step.price or step.maxUnit or step.minUnit end
  if step.maxUnit and price and price > step.maxUnit then price = step.maxUnit end
  if step.minUnit and price and price < step.minUnit then
    if step.belowFloor == "floor" then price = step.minUnit
    else
      return { label = "Re-search", text = head .. ("\n|cffffaa00HOLD|r: market %s below floor. Skip or wait."):format(money(lo)),
               run = function() DoSearch(id) end }
    end
  end
  if not price or price <= 0 then return { label = "(no price)", text = head .. "\nNo price in plan and nothing listed." } end
  price = math.floor(price)
  local bag, slot, info = FindInBags(id)
  if not bag then return { label = "(not in bags)", text = head } end
  return { label = ("Post @ %s"):format(money(price)),
    text = head .. ("\nLowest other: %s"):format(lo and money(lo) or "none"),
    run = function() s.stale = true; PostNow(step, id, bag, slot, info, rem, price) end }
end

local function Decide()
  local plan = Plan()
  if not plan or not plan.steps then return ns.WorkIdle and ns.WorkIdle() or { label = "-", text = "No plan." } end
  for _ = 1, #plan.steps + 1 do
    local step, pr = ns.CurStep()
    if step and step.type == "note" and pr.step >= #plan.steps and ns.WorkIdle and TRACK == "main" then
      return ns.WorkIdle("|cff66ff66Plan finished.|r " .. (step.text or ""))
    end
    if not step then
      if TRACK == "proj" then return { label = "Done", text = "|cff66ff66Project finished.|r Claude will add the next stage." } end
      if ns.WorkIdle then return ns.WorkIdle("|cff66ff66Plan finished.|r") end
      return { label = "Plan done", text = "Plan finished." }
    end
    local f = D[step.type]
    if not f then return { label = "Skip", text = "Unknown step type: " .. tostring(step.type), run = function() ns.Advance() end } end
    local ok, d = pcall(f, step, pr.state)
    if not ok then return { label = "Skip", text = "|cffff5555Step error:|r " .. tostring(d), run = function() ns.Advance() end } end
    if not d.done then
      d.idx, d.total = pr.step, #plan.steps
      if plan.rep and ns.RepProjectLine then d.text = ns.RepProjectLine(plan) .. "\n" .. (d.text or "") end
      return d
    end
    local p2 = Prog()
    p2.step, p2.state = p2.step + 1, {}
  end
  return { label = "-", text = "?" }
end

---------------------------------------------------------------- full recipe graph (all professions)
-- Probes recipe IDs through C_TradeSkillUI.GetRecipeSchematic, which answers for any recipe,
-- not only your own professions. Runs in small background batches.
local RECIPE_RANGES = { { 1, 60000 }, { 400000, 480000 }, { 1200000, 1340000 } }

function ns.ScanRecipeItems()
  local tip = C_TooltipInfo and C_TooltipInfo.GetItemByID
  if not tip then return 0 end
  DB.recipeItems = {}
  local n = 0
  for id, m in pairs(DB.items) do
    local nm = m.n or ""
    if m.c == 9 or nm:find("Waylaid") or nm:find("Writ") or nm:find("Crate") then
      local ok, data = pcall(tip, id)
      if ok and data and data.lines then
        local e = { n = m.n, lines = {} }
        for _, line in ipairs(data.lines) do
          local t = line.leftText
          if t and t ~= "" then
            e.lines[#e.lines + 1] = t
            local prof, lvl = t:match("Requires (.-) %((%d+)%)")
            if prof and not e.prof then e.prof, e.req = prof, tonumber(lvl) end
          end
        end
        DB.recipeItems[id] = e
        n = n + 1
      end
    end
  end
  return n
end

function ns.ScanRecipes()
  local getSch = C_TradeSkillUI and C_TradeSkillUI.GetRecipeSchematic
  if not getSch then P("this client has no recipe schematic API") return end
  if ns.recipeScan then P("recipe graph scan already running") return end
  local getLine = C_TradeSkillUI.GetTradeSkillLineForRecipe
  local db, found, probed = {}, 0, 0
  local ri, cur = 1, RECIPE_RANGES[1][1]
  local total = 0
  for _, r in ipairs(RECIPE_RANGES) do total = total + (r[2] - r[1] + 1) end
  ns.recipeScan = true
  P(("recipe graph: probing %d recipe IDs in the background (~1-2 min)..."):format(total))
  local nextReport = 50000
  local function tick()
    local n = 0
    while n < 1500 do
      local r = RECIPE_RANGES[ri]
      if not r then break end
      if cur > r[2] then
        ri = ri + 1
        cur = RECIPE_RANGES[ri] and RECIPE_RANGES[ri][1]
        if not cur then break end
      else
        local ok, sch = pcall(getSch, cur, false)
        if ok and sch and sch.reagentSlotSchematics and #sch.reagentSlotSchematics > 0 then
          local reag = {}
          for _, slot in ipairs(sch.reagentSlotSchematics) do
            local rg = slot.reagents and slot.reagents[1]
            if rg and rg.itemID and slot.required ~= false then
              reag[#reag + 1] = rg.itemID
              reag[#reag + 1] = slot.quantityRequired or 1
            end
          end
          if #reag > 0 then
            local e = { o = sch.outputItemID, mn = sch.quantityMin, mx = sch.quantityMax, r = reag, n = sch.name }
            if getLine then
              local ok2, sl, sln, parent = pcall(getLine, cur)
              if ok2 then e.lid, e.l, e.p = sl, sln, parent end
            end
            db[cur] = e
            found = found + 1
          end
        end
        cur, n, probed = cur + 1, n + 1, probed + 1
      end
    end
    if probed >= nextReport then
      P(("recipe graph: %d%% (%d recipes so far)"):format(math.floor(probed * 100 / total), found))
      nextReport = nextReport + 50000
    end
    if RECIPE_RANGES[ri] then
      C_Timer.After(0.05, tick)
    else
      DB.recipeDB = db
      DB.recipeDBTime = time()
      local ni = ns.ScanRecipeItems()
      ns.recipeScan = false
      P(("|cff55ff55recipe graph done|r: %d recipes, %d recipe items read. /reload then tell Claude 'done'."):format(found, ni))
      Log(("recipe graph %d recipes, %d recipe items"):format(found, ni))
    end
  end
  tick()
end

---------------------------------------------------------------- UI: three independent windows
-- plan  = Plan.lua steps (progress saved per character)
-- sweep = below-vendor sweep, rebuilt after every scan
-- rep   = Merchant's Favor crates + reputation writs, rebuilt after every scan
-- Each window has its own button and key binding. Only one AH purchase can be open at a time,
-- so while one window holds a quote the others wait.
local ORDER = { "plan", "proj", "sweep", "rep" }
local WIN = {}
ns.win = WIN
local DEFAULT_POS = { plan = { "CENTER", "CENTER", 0, -220 }, proj = { "CENTER", "CENTER", 0, 160 }, sweep = { "CENTER", "CENTER", -340, -220 }, rep = { "CENTER", "CENTER", 340, -220 } }

local function Busy(key)
  if ns.quote and C_AuctionHouse.GetQuoteDurationRemaining then
    local left = C_AuctionHouse.GetQuoteDurationRemaining()
    if left and left <= 0 then ns.quote = nil end
  end
  local qp = ns.quotePending
  if qp and qp.t and GetTime() - qp.t > 10 then ns.quotePending = nil end
  if (ns.quote or ns.quotePending or ns.pendingBuy) and ns.actWin and ns.actWin ~= key then return ns.actWin end
end

local WIN_NAME = { plan = "Workhorse", proj = "Project", sweep = "Deals", rep = "Reputation (receipt batches)" }

local function MakeWin(key, decide, gname)
  local w = { key = key, st = {}, decide = decide }
  local f = CreateFrame("Frame", "ForeverPlanFrame" .. (key == "plan" and "" or key), UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  local isPlan = key == "plan" or key == "proj"
  local trk = key == "proj" and "proj" or "main"
  f:SetSize(330, key == "rep" and 132 or 112)
  f:SetFrameStrata("MEDIUM")
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    local c = key == "plan" and { 0, 0, 0 } or key == "proj" and { 0.08, 0.05, 0 } or key == "sweep" and { 0, 0.08, 0.02 } or { 0.07, 0.03, 0.10 }
    f:SetBackdropColor(c[1], c[2], c[3], 0.85)
  end
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    DB.ui.pos = DB.ui.pos or {}
    DB.ui.pos[key] = { p, rp, x, y }
  end)
  local p = DEFAULT_POS[key]
  f:SetPoint(p[1], UIParent, p[2], p[3], p[4])

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetSize(20, 20)
  close:SetPoint("TOPRIGHT", 0, 0)
  close:SetScript("OnClick", function() ns.ShowWin(key, false) end)

  w.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  w.title:SetPoint("TOPLEFT", 8, -7)
  w.title:SetPoint("TOPRIGHT", -26, -7)
  w.title:SetJustifyH("LEFT")
  if w.title.SetWordWrap then w.title:SetWordWrap(false) end

  w.body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  w.body:SetPoint("TOPLEFT", 8, -22)
  w.body:SetPoint("BOTTOMRIGHT", -8, 34)
  w.body:SetJustifyH("LEFT")
  w.body:SetJustifyV("TOP")

  w.doBtn = CreateFrame("Button", gname, f, "UIPanelButtonTemplate")
  w.doBtn:SetSize(isPlan and 190 or 250, 22)
  w.doBtn:SetPoint("BOTTOMLEFT", 8, 8)
  w.doBtn:SetScript("OnClick", function() ns.Press(key) end)

  w.skipBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  w.skipBtn:SetSize(56, 22)
  w.skipBtn:SetPoint("LEFT", w.doBtn, "RIGHT", 4, 0)
  w.skipBtn:SetText("Skip")
  w.skipBtn:SetScript("OnClick", function()
    if ns.actWin == key then ns.quote, ns.quotePending = nil, nil end
    if key == "plan" and w.cur and w.cur.relistId then
      ns.relistSkip = ns.relistSkip or {}
      ns.relistSkip[w.cur.relistId] = true
      ns.Refresh()
    elseif isPlan then
      WithTrack(trk, function() ns.Advance("skipped step") end)
    else
      local st = w.st
      if st.queue and st.i then st.i = st.i + 1 end
      ns.Refresh()
    end
  end)

  if key == "sweep" then
    f:SetSize(610, 360)
    w.body:ClearAllPoints()
    w.body:SetPoint("BOTTOMLEFT", 8, 34)
    w.body:SetPoint("RIGHT", -8, 0)
    w.body:SetHeight(44)
    for _, c in ipairs(ns.DEAL_COLS) do
      if c.h then
        local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
      end
    end
    local sf = CreateFrame("ScrollFrame", "ForeverPlanDealScroll", f, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 6, -36)
    sf:SetPoint("BOTTOMRIGHT", -28, 82)
    local content = CreateFrame("Frame", nil, sf)
    content:SetSize(570, 10)
    sf:SetScrollChild(content)
    w.sf, w.content, w.rows = sf, content, {}
  end
  if isPlan then
    f:SetSize(470, 340)
    w.body:ClearAllPoints()
    w.body:SetPoint("BOTTOMLEFT", 8, 34)
    w.body:SetPoint("RIGHT", -8, 0)
    w.body:SetHeight(50)
    local sf = CreateFrame("ScrollFrame", "ForeverPlanStepScroll" .. key, f, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", 6, -22)
    sf:SetPoint("BOTTOMRIGHT", -28, 90)
    local content = CreateFrame("Frame", nil, sf)
    content:SetSize(430, 10)
    sf:SetScrollChild(content)
    w.sf, w.content, w.rows = sf, content, {}
    local backBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    backBtn:SetSize(56, 22)
    backBtn:SetPoint("LEFT", w.skipBtn, "RIGHT", 4, 0)
    backBtn:SetText("Back")
    backBtn:SetScript("OnClick", function()
      WithTrack(trk, function() local pr = Prog(); pr.step, pr.state = math.max(1, pr.step - 1), {} end)
      ns.Refresh()
    end)
  end
  w.f = f
  WIN[key] = w
  return w
end

MakeWin("plan", function() return Decide() end, "ForeverPlanDoButton")
MakeWin("proj", function() return WithTrack("proj", Decide) end, "ForeverPlanProjButton")
MakeWin("sweep", function(st) return SweepDecide(st) end, "ForeverPlanSweepButton")
MakeWin("rep", function(st) return RepDecide(st) end, "ForeverPlanRepButton")

function ns.ShowWin(key, show)
  local w = WIN[key]
  if not w then return end
  DB.ui.hide = DB.ui.hide or {}
  DB.ui.hide[key] = not show
  if show then w.f:Show() else w.f:Hide() end
  ns.Refresh()
end

---------------------------------------------------------------- Workhorse step list
local NOTE_ICON = "Interface\\Icons\\INV_Misc_Note_01"
local STEP_TAG = { buy = "|cffffd100AH buy|r", vendor = "|cffffd100Vendor|r", craft = "|cff66ccffCraft|r", post = "|cff66ff66Post|r",
                   note = "|cffaaaaaaNote|r", scan = "Scan", sweep = "Sweep", vendorsell = "Vendor sell", check = "Check", vsell = "|cff66ff66Vendor sell|r" }
local function StepItem(step)
  if step.itemID then return step.itemID end
end
local function RecipeOf(step)
  local c = CharDB()
  local pr = step.prof and c.recipes and c.recipes[step.prof]
  local l = pr and pr.list
  return l and step.recipeID and (l[step.recipeID] or l[tostring(step.recipeID)])
end
local function StepText(step)
  local t = step.type
  local nm = step.itemID and ItemName(step.itemID) or ""
  if t == "buy" then return nm, ("to %d, max %s"):format(step.target or step.qty or 0, money(step.maxUnit or 0))
  elseif t == "vendor" then return nm, ("to %d"):format(step.target or step.qty or 0)
  elseif t == "craft" then return nm, ("x%d"):format(step.qty or 0)
  elseif t == "post" then return nm, step.minUnit and ("floor %s"):format(money(step.minUnit)) or ""
  elseif t == "note" then return (step.text or ""):sub(1, 60), ""
  end
  return nm ~= "" and nm or t, ""
end
local function ListRow(w, i)
  local r = w.rows[i]
  if r then return r end
  r = CreateFrame("Button", nil, w.content)
  r:SetSize(430, 22)
  r:SetPoint("TOPLEFT", 0, -(i - 1) * 23)
  r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
  r.mark = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.mark:SetPoint("LEFT", 2, 0); r.mark:SetWidth(14)
  r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 18, 0)
  r.tag = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.tag:SetPoint("LEFT", 42, 0); r.tag:SetWidth(62); r.tag:SetJustifyH("LEFT")
  r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.name:SetPoint("LEFT", 106, 0); r.name:SetWidth(190); r.name:SetJustifyH("LEFT")
  NoWrap(r.name); NoWrap(r.tag)
  r.reag = {}
  for k = 1, 3 do
    local tx = r:CreateTexture(nil, "ARTWORK"); tx:SetSize(14, 14); tx:SetPoint("LEFT", 300 + (k - 1) * 16, 0); r.reag[k] = tx
  end
  r.detail = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); r.detail:SetPoint("RIGHT", -4, 0); r.detail:SetWidth(120); r.detail:SetJustifyH("RIGHT"); NoWrap(r.detail)
  local hl = r:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.07)
  r:SetScript("OnEnter", function(self)
    local st = self.step
    if not st then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    local id = StepItem(st)
    if id then GameTooltip:SetItemByID(id) else GameTooltip:SetText(STEP_TAG[st.type] or st.type) end
    GameTooltip:AddLine(" ")
    local nm, det = StepText(st)
    GameTooltip:AddLine((STEP_TAG[st.type] or st.type) .. "  " .. nm .. (det ~= "" and ("  (" .. det .. ")") or ""), 1, 1, 1, true)
    if st.type == "craft" then
      local rc = RecipeOf(st)
      if rc and rc.reag then
        for j = 1, #rc.reag, 2 do GameTooltip:AddLine(("  %d x %s per craft"):format(rc.reag[j + 1], ItemName(rc.reag[j])), 0.8, 0.8, 0.8) end
      end
    end
    if st.where then GameTooltip:AddLine(st.where, 0.8, 0.8, 0.8, true) end
    if st.text and st.type ~= "note" then GameTooltip:AddLine(st.text, 0.8, 0.8, 0.8, true) end
    if st.type == "note" then GameTooltip:AddLine(st.text or "", 0.9, 0.9, 0.9, true) end
    GameTooltip:Show()
  end)
  r:SetScript("OnLeave", function() GameTooltip:Hide() end)
  w.rows[i] = r
  return r
end
local function FillPlanList(w)
  if not w.rows then return end
  local plan = Plan()
  local steps = (plan and plan.steps) or {}
  local cur = 0
  if plan and plan.steps then cur = Prog().step end
  local last = steps[#steps]
  if TRACK == "main" and (cur > #steps or (cur == #steps and last and last.type == "note")) then steps = {} end   -- finished: show the idle state only
  for i, st in ipairs(steps) do
    local r = ListRow(w, i)
    r.step = st
    local id = StepItem(st)
    r.icon:SetTexture(id and Icon(id) or NOTE_ICON)
    r.tag:SetText(STEP_TAG[st.type] or st.type)
    local nm, det = StepText(st)
    r.name:SetWidth(st.type == "note" and 310 or 190)
    r.name:SetText(nm)
    r.detail:SetText(det)
    for k = 1, 3 do r.reag[k]:Hide() end
    if st.type == "craft" then
      local rc = RecipeOf(st)
      if rc and rc.reag then
        local k = 0
        for j = 1, #rc.reag, 2 do
          k = k + 1
          if k <= 3 then r.reag[k]:SetTexture(Icon(rc.reag[j])); r.reag[k]:Show() end
        end
      end
    end
    if i < cur then r.mark:SetText("|cff66ff66v|r"); r.bg:SetColorTexture(0, 0, 0, 0); r.name:SetAlpha(0.55)
    elseif i == cur then r.mark:SetText("|cffffd100>|r"); r.bg:SetColorTexture(0.9, 0.7, 0.1, 0.18); r.name:SetAlpha(1)
    else r.mark:SetText("|cff777777.|r"); r.bg:SetColorTexture(0, 0, 0, 0); r.name:SetAlpha(1) end
    r:Show()
  end
  for i = #steps + 1, #w.rows do w.rows[i]:Hide() end
  w.content:SetHeight(math.max(10, #steps * 23))
  if cur > 0 and w.lastCur ~= cur then
    w.lastCur = cur
    pcall(w.sf.SetVerticalScroll, w.sf, math.max(0, (cur - 3) * 23))
  end
end


---------------------------------------------------------------- Deals list: every opportunity as a row with its own button
local function DealPseudo(x)
  return { itemID = x.id, qty = x.qty, maxUnit = x.max, sweep = x.sweep, flip = x.flip, overshoot = 1, fast = true }
end
local function OtherOpen(id)
  local q, qp, pb = ns.quote, ns.quotePending, ns.pendingBuy
  return (q and q.itemID ~= id) or (qp and qp.itemID ~= id) or (pb and pb.itemID ~= id)
end
local function DealDecision(w, i)
  local x = w.st.queue[i]
  w.st.sub = w.st.sub or {}
  w.st.sub[i] = w.st.sub[i] or {}
  local ok, d = pcall(D.buy, DealPseudo(x), w.st.sub[i])
  if not ok then return { label = "error", text = tostring(d) } end
  if not d.done and OtherOpen(x.id) then return { label = "(wait)", text = "Another purchase is open." } end
  return d
end
local function DealRow(w, i)
  local r = w.rows[i]
  if r then return r end
  r = CreateFrame("Frame", nil, w.content)
  r:SetSize(570, 24)
  r:SetPoint("TOPLEFT", 0, -(i - 1) * 25)
  r:EnableMouse(true)
  r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
  r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
  for _, c in ipairs(ns.DEAL_COLS) do
    local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs)
    r[c.k] = fs
  end
  r.btn = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.btn:SetSize(68, 20); r.btn:SetPoint("LEFT", 500, 0)
  r.btn:SetScript("OnClick", function()
    local d = DealDecision(w, r.i)
    if d and d.run then ns.actWin = "sweep"; d.run() end
    ns.Refresh()
    C_Timer.After(0.3, ns.Refresh)
  end)
  local function tip(self)
    local x = w.st.queue and w.st.queue[r.i]
    if not x then return end
    GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
    GameTooltip:SetItemByID(x.id)
    GameTooltip:AddLine(" ")
    if x.flip then
      GameTooltip:AddLine(("Deal: buy %d at up to %s (avg %s) = %s"):format(x.qty, money(x.max), money(math.floor(x.cost / x.qty)), money(math.floor(x.cost))), 1, 1, 1, true)
      GameTooltip:AddLine(("Usual price %s; relist ~%s = %s each after the 5%% cut"):format(money(x.median), money(x.resale), money(math.floor(x.resale * 0.95))), 0.9, 0.9, 0.9, true)
      GameTooltip:AddLine(("Sells ~%d a day. Est. profit %s"):format(x.daily or 0, money(x.est)), 0.9, 0.9, 0.9, true)
    else
      local m = DB.items[x.id] or {}
      GameTooltip:AddLine(("Vendor pays %s each (%s)"):format(money(x.vend), m.sv and "payout verified" or (x.check and "|cffff5555old saved price: compare with the Sell Price above before buying|r" or "live game price")), 1, 1, 1, true)
      GameTooltip:AddLine(("Buy %d at up to %s, sell to any vendor. Est. profit %s"):format(x.qty, money(x.max), money(x.est)), 0.9, 0.9, 0.9, true)
    end
    local d = DealDecision(w, r.i)
    if d and d.text then GameTooltip:AddLine(" "); GameTooltip:AddLine(d.text, 0.7, 0.7, 0.7, true) end
    GameTooltip:Show()
  end
  r:SetScript("OnEnter", tip)
  r:SetScript("OnLeave", function() GameTooltip:Hide() end)
  r.btn:SetScript("OnEnter", tip)
  r.btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
  w.rows[i] = r
  return r
end
-- Drop rows whose fresh search found nothing at or below the max price: they are gone, not worth a row.
local function PruneGone(st)
  if not st or not st.queue then return end
  st.sub = st.sub or {}
  local nq, nsub, ni, cut = {}, {}, nil, 0
  for i, x in ipairs(st.queue) do
    local sub = st.sub[i] or {}
    local ok, d = pcall(D.buy, DealPseudo(x), sub)
    if ok and d and d.label == "Re-search" and not OtherOpen(-1) then
      cut = cut + 1
      Log(("deals: %d not found at <= %d, removed"):format(x.id, math.floor(x.max)))
    else
      nq[#nq + 1] = x; nsub[#nq] = sub
      if not ni and i >= (st.i or 1) then ni = #nq end
    end
  end
  if cut > 0 then st.queue, st.sub, st.i = nq, nsub, ni or (#nq + 1) end
end
ns.PruneGone = PruneGone

local function FillDealsList(w)
  if not w.rows then return end
  pcall(PruneGone, w.st)
  local q = (w.st and w.st.queue) or {}
  for i, x in ipairs(q) do
    local r = DealRow(w, i)
    r.i = i
    r.icon:SetTexture(Icon(x.id))
    r.tag:SetText(x.flip and "|cff66ff66DEAL|r" or (x.check and "|cffff5555CHECK|r" or "|cffffd100VEND|r"))
    r.name:SetText(ItemName(x.id))
    r.qty:SetText("x" .. x.qty)
    r.buy:SetText(money(x.max))
    r.worth:SetText(x.flip and money(x.resale) or money(x.vend))
    r.profit:SetText("|cff66ff66+" .. money(x.est) .. "|r")
    r.margin:SetText(("%d%%"):format(math.floor((x.roi or 0) * 100)))
    local d = DealDecision(w, i)
    if d.done then
      r.btn:SetText("Done"); r.btn:Disable(); r.bg:SetColorTexture(0.1, 0.4, 0.1, 0.18)
    else
      r.btn:SetText(d.label or "-")
      if d.run then r.btn:Enable() else r.btn:Disable() end
      if x.check then r.bg:SetColorTexture(0.6, 0.1, 0.1, 0.22) else r.bg:SetColorTexture(0, 0, 0, i % 2 == 0 and 0.15 or 0) end
    end
    r:Show()
  end
  for i = #q + 1, #w.rows do w.rows[i]:Hide() end
  w.content:SetHeight(math.max(10, #q * 25))
end

local function RefreshWin(w)
  if not w.f:IsShown() then return end
  local ok, d = pcall(w.decide, w.st)
  if not ok then d = { label = "-", text = "|cffff5555error:|r " .. tostring(d) } end
  local other = Busy(w.key)
  if other and d.run then
    d = { label = "(wait)", text = (d.text or "") .. ("\n|cffffaa00Waiting:|r %s window has a purchase open."):format(WIN_NAME[other]) }
  end
  w.cur = d
  local head
  if w.key == "plan" then
    local plan = Plan()
    local fin = d.idx == nil or (plan and plan.steps and d.idx >= #plan.steps and plan.steps[#plan.steps].type == "note")
    head = fin and "Workhorse  |cff888888idle|r" or ("Workhorse %s  %s"):format("[" .. d.idx .. "/" .. d.total .. "]", plan and plan.title or "")
  elseif w.key == "proj" then
    local plan = ns.ProjPlan()
    head = ("Project %s  %s"):format(d.idx and ("[" .. d.idx .. "/" .. d.total .. "]") or "", plan and plan.title or "(none)")
  else
    local st = w.st
    head = WIN_NAME[w.key] .. ((st.queue and #st.queue > 0) and ("  [%d/%d]"):format(math.min(st.i or 1, #st.queue), #st.queue) or "")
  end
  w.title:SetText(head)
  if w.key == "plan" then pcall(FillPlanList, w) end
  if w.key == "proj" then pcall(WithTrack, "proj", FillPlanList, w) end
  if w.key == "sweep" then local ok, err = pcall(FillDealsList, w); if not ok then w.body:SetText("list error: " .. tostring(err)) end end
  if w.key == "prod" and ns.FillProdList then local ok, err = pcall(ns.FillProdList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "herbs" and ns.FillHerbList then local ok, err = pcall(ns.FillHerbList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "gear" and ns.FillGearList then local ok, err = pcall(ns.FillGearList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "flips" and ns.FillFlipList then local ok, err = pcall(ns.FillFlipList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "rep" and ns.FillFavorList then local ok, err = pcall(ns.FillFavorList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "writs" and ns.FillWritList then local ok, err = pcall(ns.FillWritList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "mix" and ns.FillMixList then local ok, err = pcall(ns.FillMixList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "build" and ns.FillBuildList then local ok, err = pcall(ns.FillBuildList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "watch" and ns.FillWatchList then local ok, err = pcall(ns.FillWatchList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  if w.key == "pats" and ns.FillPatList then local ok, err = pcall(ns.FillPatList, w); if not ok then d = { label = "-", text = "list error: " .. tostring(err) } end end
  w.body:SetText(d.text or "")

  w.doBtn:SetText(d.label or "-")
  if d.run then w.doBtn:Enable() else w.doBtn:Disable() end
  if ns.SecureFor then local okS, errS = pcall(ns.SecureFor, w, d); if not okS then Log("secure button: " .. tostring(errS)) end end
  -- 0.29.5: say why a secure step's button is grey instead of leaving a dead button
  if d.secure and not (_G["ForeverPlanSecure" .. w.key] and _G["ForeverPlanSecure" .. w.key]:IsShown()) then
    local why = InCombatLockdown() and "you are in combat (the game locks addon buttons until combat ends)" or "the action button could not be set up"
    w.doBtn:SetText("(wait: " .. (InCombatLockdown() and "combat" or "button") .. ")")
    w.body:SetText((d.text or "") .. "\n|cffffaa00Button off:|r " .. why .. ". You can also click the item yourself.")
    local now = GetTime()
    if not ns.secWhyT or now - ns.secWhyT > 5 then ns.secWhyT = now; Log(("secure button not shown on %s (%s): %s"):format(w.key, tostring(d.label), why)) end
  end
end


-- Using an item (opening a crate, a Forged Delivery Receipt, learning a recipe) is reserved for secure code: an
-- addon's own button gets "blocked from an action only available to the Blizzard UI". A step that uses an item
-- returns d.secure = {bag, slot}; its window then shows a secure button on top of its own, and the window's key
-- is pointed at that button while the step lasts. Still one press = one item use.
do
local BIND = { plan = "FOREVERPLAN_NEXT", rep = "FOREVERPLAN_REP", sweep = "FOREVERPLAN_SWEEP" }
local secBtn = {}
function ns.SecureFor(w, d)
  local sb = secBtn[w.key]
  if not sb then
    if InCombatLockdown() then return end
    sb = CreateFrame("Button", "ForeverPlanSecure" .. w.key, w.f, "SecureActionButtonTemplate,UIPanelButtonTemplate")
    sb:RegisterForClicks("AnyUp", "AnyDown")
    sb:SetAllPoints(w.doBtn)
    sb:SetFrameLevel(w.doBtn:GetFrameLevel() + 3)
    sb:Hide()
    sb:HookScript("PostClick", function(self)
      local a = self.after
      self.after = nil
      if a then pcall(a) end
      C_Timer.After(0.3, ns.Refresh)
    end)
    secBtn[w.key] = sb
  end
  if InCombatLockdown() then return end
  local s = d and d.secure
  if s and (s.macro or (s.bag and s.slot)) then
    local sig
    if s.macro then
      sb:SetAttribute("type", "macro"); sb:SetAttribute("macrotext", s.macro); sb:SetAttribute("item", nil)
      sig = s.macro
    else
      sb:SetAttribute("type", "item"); sb:SetAttribute("item", s.bag .. " " .. s.slot); sb:SetAttribute("macrotext", nil)
      sig = s.bag .. " " .. s.slot
    end
    sb:SetText(d.label or "Use")
    sb.after = d.after
    if not sb:IsShown() or sb.bagslot ~= sig then
      ClearOverrideBindings(sb)
      local bind = BIND[w.key]
      if bind then for _, k in ipairs({ GetBindingKey(bind) }) do SetOverrideBindingClick(sb, true, k, sb:GetName(), "LeftButton") end end
    end
    sb.bagslot = sig
    sb:Show()
  elseif d and d.bind then
    if sb:IsShown() then sb:Hide() end
    if sb.bagslot ~= "bind:" .. d.bind then
      ClearOverrideBindings(sb)
      local bind = BIND[w.key]
      if bind then for _, k in ipairs({ GetBindingKey(bind) }) do SetOverrideBinding(sb, true, k, d.bind) end end
      sb.bagslot = "bind:" .. d.bind
    end
  elseif sb.bagslot then
    sb:Hide(); sb.bagslot = nil
    ClearOverrideBindings(sb)
  end
end
end

ns.current = nil
function ns.Refresh()
  if not DB then return end
  for _, k in ipairs(ORDER) do RefreshWin(WIN[k]) end
  ns.current = WIN.plan.cur
end

local lastPress = {}
function ns.Press(key)
  if not DB then return end
  local w = WIN[key]
  if not w then return end
  local now = GetTime()
  if now - (lastPress[key] or 0) < 0.25 then return end -- no key-repeat double actions
  lastPress[key] = now
  if ns.ahOpen and ns.ahNeutral then
    P("neutral AH (" .. (GetSubZoneText() or "") .. "): plan buttons are off here, only /fp scan works. Use the Alliance AH for buying and posting.")
    return
  end
  if not w.f:IsShown() then ns.ShowWin(key, true) end
  RefreshWin(w)
  local d = w.cur
  if d and d.run then
    ns.actWin = key
    d.run()
  end
  ns.Refresh()
  C_Timer.After(0.3, ns.Refresh)
end

function ForeverPlan_Next() ns.Press("plan") end
function ForeverPlan_Sweep() ns.Press("sweep") end
function ForeverPlan_Rep() ns.Press("rep") end

---------------------------------------------------------------- in-game planner: scan -> proposed plan -> approve -> run
-- Rules live in ForeverPlan_Policy.planner (Plan.lua). Slow-moving market facts (daily sales, medians) come from
-- ForeverPlan_Market (Market.lua, written by Claude from the hourly API data); live prices come from the latest scan.
local PL_DEFAULT = {
  on = true, autoPropose = false,   -- full scans feed the Deals window; the Workhorse uses live price checks
  work = { 6662, 3826, 1710, 250339, 3390 },   -- Workhorse products: Giant Growth, Troll's Blood, Greater Healing, Mageblood, Lesser Agility
  liveMaxAge = 600,
  horizon = 12,            -- size a batch to what you'd sell in this many hours
  cDefault = 0.05, cMax = 0.10,   -- capture rate (your share of market sales) if Market.lua has none; cap
  lot = 20, dripEvery = 300,
  matchPrice = true,       -- post AT the cheapest price level (newest sells first) instead of 1c under
  repostGap = 60,          -- seconds to wait between drip posts when someone matched your price after you
  stockHours = 8, reorderHours = 4,   -- hold 8h of your expected sales (listed + bags); craft only below 4h
  testBatch = 20, provenBatches = 2, provenSold = 40,   -- unproven products: at most 20 per batch until 2 batches / 40 sold
  manual = true,           -- you pick quantities in the Products and Herbs windows, then "Build plan"
  minTrend = -0.20,        -- skip a product whose price is falling faster than this per day (vs the same hours yesterday)
  deferPct = 0.15,         -- ingredients this much above their evening price: only make what sells before evening
  cheapFrom = 19,          -- UTC hour the cheap-ingredient window starts
  reserve = 0.10,          -- keep this share of gold unspent (deposits, surprises)
  minNet = 50,             -- copper profit per unit after the 5% cut
  minROI = 0.25,           -- profit / cost
  maxShare = 0.10,         -- at most this share of the item's daily sales (minus what you already have listed)
  maxBatch = 100, minBatch = 10, noDataBatch = 20,
  spike = 1.25,            -- if the cheapest price is > 1.25x the median, plan on the median instead
  floorPct = 0.85,         -- post floor = max(break-even + 5%, 85% of median)
  profs = { "Alchemy", "First Aid" },
  needsCamp = { [3449] = true },   -- Shadow Oil (Fermenter); skipped unless allowCamp
  allowCamp = false,
  vendorOK = { [3371] = true, [3372] = true, [2692] = true, [2678] = true },  -- vials, spices: buy at a vendor
  exclude = {},
  keep = {},               -- items never relisted automatically (e.g. Sulfuric Acid you keep)
}
local function PLRules()
  local r = {}
  for k, v in pairs(PL_DEFAULT) do r[k] = v end
  local pol = (ForeverPlan_Policy and ForeverPlan_Policy.planner) or {}
  for k, v in pairs(pol) do r[k] = v end
  -- 0.43.9: the product list = Plan.lua's work list minus what you switched off, plus what you added
  -- (Products window -> "Choose products"). Everything that uses the work list follows the choice.
  if DB and r.work then
    local off, t, seen = DB.prodOff or {}, {}, {}
    for _, id in ipairs(r.work) do if not off[id] and not seen[id] then seen[id] = true; t[#t + 1] = id end end
    for _, id in ipairs(DB.prodAddList or {}) do if not off[id] and not seen[id] then seen[id] = true; t[#t + 1] = id end end
    r.baseWork, r.work = r.work, t
  end
  return r
end
ns.PLRules = PLRules

local function Mkt(id) return ForeverPlan_Market and ForeverPlan_Market.items and ForeverPlan_Market.items[id] end
local function UtcHour() local t = date("!*t"); return t.hour + t.min / 60 end
-- expected market sales of an item over the next `hours`, from the hourly profile (UTC) or the daily figure
local function SalesAhead(id, hours)
  local mk = Mkt(id)
  if not mk then return nil end
  if not mk.h then return mk.v and mk.v * hours / 24 end
  local h0, tot = math.floor(UtcHour()), 0
  for k = 0, math.ceil(hours) - 1 do tot = tot + (mk.h[((h0 + k) % 24) + 1] or 0) end
  return tot
end
-- Capture rate c = your sales / market sales while you were listed.
-- Prior: Claude's offline count in Market.lua (up to Market.t). New evidence: your sale mails since then
-- vs the market's expected sales over the same hours (mail lags ~1h, so the last hour is left out).
local function Capture(id, R)
  local MK = ForeverPlan_Market
  local cp = MK and MK.capture and MK.capture[id]
  local sold, mkt = (cp and cp.sold) or 0, (cp and cp.mkt) or 0
  local t0 = (MK and MK.t) or (time() - 86400)
  local sold0 = ns.SoldSince(t0)
  local mine = sold0[ItemName(id)] or (DB.items[id] and sold0[DB.items[id].n or ""])
  local newSold = mine and mine.n or 0
  local newMkt = 0
  local mk = Mkt(id)
  local listed = (ns.ListedByMe and ns.ListedByMe(id) or 0) > 0 or newSold > 0
  if mk and listed then
    local hrs = math.max(0, (time() - 3600 - t0) / 3600)
    local h0 = (tonumber(date("!%H", t0)) or 0)
    for k = 0, math.floor(hrs) - 1 do newMkt = newMkt + ((mk.h and mk.h[((h0 + k) % 24) + 1]) or ((mk.v or 0) / 24)) end
  end
  local c
  if cp or newSold > 0 or newMkt > 0 then
    c = (sold + newSold + 25) / (mkt + newMkt + 500)
  else
    c = R.cDefault
  end
  local info = { c = c, sold = sold + newSold, mkt = math.floor(mkt + newMkt), newSold = newSold, newMkt = math.floor(newMkt), prior = cp }
  return math.min(c, R.cMax), info
end
ns.Capture = function(id) return Capture(id, PLRules()) end

-- other sellers' listings, cheapest first: { {unit, count}, ... }
local function Ladder(id)
  local live = Fresh(id, (PLRules().liveMaxAge or 600), true)
  if live and live.rows and #live.rows > 0 then
    local L = {}
    for _, r in ipairs(live.rows) do local o = Others(r); if o > 0 and r.unit and r.unit > 0 then L[#L + 1] = { r.unit, o } end end
    table.sort(L, function(x, y) return x[1] < y[1] end)
    if ns.srcSeen then ns.srcSeen[id] = ns.srcSeen[id] or ("live:" .. math.floor((GetTime() - live.time) / 60)) end
    return L, "live", GetTime() - live.time
  end
  local scan = DB.scans[AHKey()]
  local e = scan and scan.items[id]
  if not e then return {} end
  local stride = scan.stride or 4
  local L = {}
  for j = 1, #e.a, stride do
    local c, b = e.a[j], e.a[j + 1]
    local mine = stride == 5 and e.a[j + 3] ~= 0 and scan.owners and scan.owners[e.a[j + 3]] == scan.me
    if b > 0 and not mine then L[#L + 1] = { b / c, c } end
  end
  table.sort(L, function(x, y) return x[1] < y[1] end)
  if ns.srcSeen then ns.srcSeen[id] = ns.srcSeen[id] or "scan" end
  return L, "scan", scan.time and (time() - scan.time) or nil
end

local function MedianOf(id)
  local m = Mkt(id)
  if m and m.m then return m.m end
  local h = DB.hist[AHKey()] and DB.hist[AHKey()][id]
  if not h or #h < 3 then return nil end
  local v = {}
  for _, s in ipairs(h) do local p = tonumber(s:match("^%d+:(%d+)")); if p and p > 0 then v[#v + 1] = p end end
  if #v < 3 then return nil end
  table.sort(v)
  return v[math.floor(#v / 2) + 1]
end
ns.MedianOf = MedianOf

-- average and marginal price for n units after `skip` units already claimed by earlier batches
local function LadderCost(id, skip, n)
  local L = Ladder(id)
  local pos, got, cost, last = 0, 0, 0, nil
  for _, r in ipairs(L) do
    local u, c = r[1], r[2]
    local avail = c
    if pos < skip then local s = math.min(c, skip - pos); pos = pos + s; avail = c - s end
    if avail > 0 and got < n then
      local t = math.min(avail, n - got)
      got, cost, last = got + t, cost + t * u, u
      if got >= n then return cost / n, last end
    end
  end
  return nil
end

local function ListedByMe(id)
  local o = DB.owned[CharKey()]
  local n = 0
  for _, a in ipairs((o and o.list) or {}) do if a.id == id and (a.st or 0) == 0 then n = n + (a.q or 0) end end
  return n
end
ns.ListedByMe = ListedByMe


function ns.BuildProposal(opts)
  opts = opts or {}
  ns.srcSeen = {}
  local R = PLRules()
  local only
  if opts.work and R.work and #R.work > 0 then only = {}; for _, id in ipairs(R.work) do only[id] = true end end
  local scan = DB.scans[AHKey()]
  if not scan then return nil, "no scan yet" end
  local gold = GetMoney()
  local budget = math.floor(gold * (1 - R.reserve))
  local claimed = {}            -- AH units already claimed per ingredient
  local need = {}               -- total units needed per ingredient
  local fromVendor = {}
  local cands, skipped = {}, {}
  local c = CharDB()
  local profSet = {}
  for _, p in ipairs(R.profs) do profSet[p] = true end
  for prof, pr in pairs(c.recipes or {}) do
    if profSet[prof] then
      for rid, r in pairs(pr.list or {}) do
        rid = tonumber(rid) or rid
        if r.learned and r.out and r.reag and not R.exclude[r.out] and (not only or only[r.out]) then
          cands[#cands + 1] = { rid = rid, prof = prof, r = r, per = ((r.outMin or 1) + (r.outMax or 1)) / 2 }
        end
      end
    end
  end
  -- first pass: price each recipe at a nominal batch, rank by ROI
  local function price(cd, units, commit)
    local crafts = math.ceil(units / cd.per)
    local cost, lines = 0, {}
    for j = 1, #cd.r.reag, 2 do
      local id, k = cd.r.reag[j], cd.r.reag[j + 1]
      local want = crafts * k
      local u, last
      local vend = DB.vendor[id]
      if R.vendorOK[id] and vend and vend > 0 then
        u, last = vend, vend
        lines[#lines + 1] = { id = id, n = want, u = u, last = last, vendor = true }
      else
        u, last = LadderCost(id, claimed[id] or 0, want)
        if not u then return nil, ItemName(id) .. ": not enough on the AH" end
        lines[#lines + 1] = { id = id, n = want, u = u, last = last }
      end
      cost = cost + u * want
    end
    return cost / (crafts * cd.per), lines, crafts
  end
  for _, cd in ipairs(cands) do
    local out = cd.r.out
    local m = MedianOf(out)
    local L = Ladder(out)
    local cheapest = L[1] and L[1][1]
    local sell = cheapest and math.max(1, math.floor(cheapest) - (R.matchPrice ~= false and 0 or 1))
    local why
    if not sell then why = "not on the AH" end
    local spiked = false
    if sell and m and sell > m * R.spike then sell, spiked = math.floor(m), true end
    local mk = Mkt(out)
    local daily = mk and mk.v
    -- Rule: batch = c x expected market sales over the horizon - your unsold stock (listed + bags)
    local c, cp = Capture(out, R)
    local H = R.horizon
    -- if ingredients are dear vs their evening price, only cover sales until the cheap window starts
    local dear, dearPct = false, 0
    local hr = UtcHour()
    if hr >= 7 and hr < R.cheapFrom then
      local nowC, eveC = 0, 0
      for j = 1, #cd.r.reag, 2 do
        local id, k = cd.r.reag[j], cd.r.reag[j + 1]
        local mi = Mkt(id)
        local L = Ladder(id)
        if mi and mi.ev and L[1] and not R.vendorOK[id] then nowC = nowC + L[1][1] * k; eveC = eveC + mi.ev * k end
      end
      if eveC > 0 and nowC > eveC * (1 + R.deferPct) then dear, dearPct = true, nowC / eveC - 1; H = math.max(1, R.cheapFrom - hr) end
    end
    -- Small-lot trading: stock in bags is the buffer, so hold only stockHours of YOUR expected sales
    -- (listed + bags), and restock only when it drops below reorderHours.
    H = math.min(H, R.stockHours or H)
    local S = SalesAhead(out, H)
    local Sr = SalesAhead(out, math.min(H, R.reorderHours or 0))
    local U = ListedByMe(out) + ItemCount(out)
    local cap = S and math.floor(c * S) - U or (R.noDataBatch - U)
    local reorder = Sr and math.floor(c * Sr) or 0
    local perHour = S and H > 0 and c * S / H or nil
    if S and U > 0 and U >= reorder then cap = 0 end
    cap = math.min(cap, R.maxBatch)
    -- new or unproven product: small test batch until it has sold through a few batches
    local hist = cp and cp.prior
    local proven = hist and (hist.n or 0) >= (R.provenBatches or 2) and (hist.sold or 0) >= (R.provenSold or 40)
    cd.test = not proven
    if not proven then cap = math.min(cap, R.testBatch or 20) end
    cd.c, cd.cp, cd.H, cd.S, cd.U, cd.dear, cd.dearPct, cd.reorder, cd.perHour = c, cp, H, S, U, dear, dearPct, reorder, perHour
    if not why and R.needsCamp[cd.rid] and not R.allowCamp then why = "needs a camp (Fermenter)" end
    if not why and cap < R.minBatch then
      why = S and ("stock OK: %d yours (listed + bags) = ~%dh of your sales (~%d/h at c %d%%); crafts again below %d%s"):format(
              U, perHour and perHour > 0 and math.floor(U / perHour) or 99, perHour and math.floor(perHour + 0.5) or 0, c * 100, reorder,
              dear and ", ingredients dear till evening" or "")
        or "stock covers the no-data batch"
    end
    local unit
    if not why then
      unit = price(cd, math.max(R.minBatch, math.min(cap, 40)))
      if not unit then why = "ingredients not on the AH" end
    end
    local est = sell and (m and math.min(sell, m) or sell)
    -- value at the price expected when it sells (about half the horizon away), using the daily trend
    if est and mk and mk.tr and mk.tr < 0 then est = math.floor(est * (1 + math.max(-0.3, mk.tr) * (cd.H or 12) / 2 / 24)) end
    cd.est = est
    if not why and mk and mk.tr and mk.tr < (R.minTrend or -0.20) then
      why = ("price falling %d%%/day vs the same hours yesterday"):format(math.floor(-mk.tr * 100))
    end
    if not why then
      local net = est * 0.95 - unit
      if net < R.minNet then why = net < 0 and ("loses %s each"):format(money(math.floor(-net))) or ("net %s below %s"):format(money(math.floor(net)), money(R.minNet))
      elseif net / unit < R.minROI then why = ("ROI %d%% below %d%%"):format(net / unit * 100, R.minROI * 100) end
      cd.net, cd.roi = net, net / unit
    end
    cd.sell, cd.median, cd.spiked, cd.cap, cd.daily, cd.unit = sell, m, spiked, cap, daily, unit
    if why then cd.why = why; skipped[#skipped + 1] = cd end
  end
  local good = {}
  for _, cd in ipairs(cands) do if not cd.why then good[#good + 1] = cd end end
  table.sort(good, function(a, b) return a.roi > b.roi end)
  -- allocate gold, best ROI first; reprice each batch against what earlier batches already claimed
  local chosen, spend = {}, 0
  for _, cd in ipairs(good) do
    local units = cd.cap
    local unit, lines, crafts
    while units >= R.minBatch do
      unit, lines, crafts = price(cd, units)
      if unit then
        local cost = 0
        for _, l in ipairs(lines) do cost = cost + l.u * l.n end
        local net = cd.est * 0.95 - unit
        if spend + cost <= budget and net >= R.minNet then cd.cost = cost; break end
      end
      unit = nil
      units = math.floor(units * 0.75)
    end
    if unit and cd.cost then
      cd.units, cd.unit, cd.lines, cd.crafts = crafts * cd.per, unit, lines, crafts
      cd.net = cd.est * 0.95 - unit
      cd.breakeven = math.ceil(unit / 0.95)
      cd.floor = math.max(math.ceil(cd.breakeven * 1.05), math.floor((cd.median or cd.sell) * R.floorPct))
      if cd.floor > cd.sell then cd.floor = cd.sell end
      spend = spend + cd.cost
      for _, l in ipairs(lines) do
        need[l.id] = (need[l.id] or 0) + l.n
        if l.vendor then fromVendor[l.id] = true else claimed[l.id] = (claimed[l.id] or 0) + l.n end
      end
      chosen[#chosen + 1] = cd
    else
      cd.why = "not enough gold for a minimum batch"
      skipped[#skipped + 1] = cd
    end
  end
  -- relist: our products sitting in bags (returned by mail)
  local relist = {}
  local sold = {}
  for _, m in ipairs(DB.sales or {}) do
    local n = m.item or (m.subj and m.subj:match("^Auction expired: (.-) %(") ) or (m.subj and m.subj:match("^Auction expired: (.+)$"))
    if n then sold[n] = true end
  end
  for _, cd in ipairs(cands) do
    local out = cd.r.out
    local have = ItemCount(out)
    local ours = sold[ItemName(out)] or ListedByMe(out) > 0
    if have > 0 and cd.sell and ours and not R.keep[out] then
      local fl = math.max(1, math.floor((cd.median or cd.sell) * R.floorPct))
      if cd.unit then fl = math.max(fl, math.ceil(cd.unit / 0.95)) end
      relist[#relist + 1] = { id = out, n = have, sell = math.max(cd.sell, fl), floor = fl }
    end
  end
  -- steps + preview rows
  local steps, rows = {}, {}
  local function row(t) rows[#rows + 1] = t end
  local exp = 0
  -- your listings that were undercut: wait or repost? (information only)
  local seenL = {}
  for _, a in ipairs((DB.owned[CharKey()] and DB.owned[CharKey()].list) or {}) do
    local au = a.b and ns.OwnU(a)
    if (a.st or 0) == 0 and a.id and au and not seenL[a.id .. ":" .. au] and (not only or only[a.id]) then
      seenL[a.id .. ":" .. au] = true
      local L = Ladder(a.id)
      local ahead = 0
      for _, r in ipairs(L) do if r[1] < au then ahead = ahead + r[2] end end
      if ahead > 0 then
        local perH = SalesAhead(a.id, 1) or 0
        local hAhead = perH > 0 and ahead / perH or nil
        local left = (a.tl or 0) / 3600
        local verdict = (hAhead and hAhead <= left) and ("wait: ~%.0fh of cheaper stock ahead, %.0fh left"):format(hAhead, left)
          or ("likely to expire: %s cheaper units ahead, %.0fh left. Cancel + repost loses the deposit"):format(ahead, left)
        row({ kind = "listed", id = a.id, n = a.q or 0, price = au, tags = { (hAhead and hAhead <= left) and "wait" or "repost?" },
              tip = { ("Your listing: %d at %s, undercut by %d units"):format(a.q or 0, money(au), ahead), verdict,
                      perH > 0 and ("Market sells ~%d an hour right now"):format(perH) or "No hourly sales data" } })
      end
    end
  end
  for _, x in ipairs(relist) do
    steps[#steps + 1] = { type = "post", itemID = x.id, lot = (R.lot and R.lot > 0) and R.lot or nil, keep = (not (R.lot and R.lot > 0)) and 0 or nil, minUnit = x.floor }
    row({ kind = "relist", id = x.id, n = x.n, price = x.sell, tags = { "relist", "24h" },
          tip = { ("Returned or unsold in your bags: %d"):format(x.n), ("Posts at the cheapest price, never below %s"):format(money(x.floor)) } })
  end
  local ahNeed, vNeed = {}, {}
  for id, n in pairs(need) do if fromVendor[id] then vNeed[#vNeed + 1] = id else ahNeed[#ahNeed + 1] = id end end
  table.sort(ahNeed); table.sort(vNeed)
  for _, id in ipairs(ahNeed) do
    local tot, last, n = 0, 0, need[id]
    for _, cd in ipairs(chosen) do for _, l in ipairs(cd.lines) do if l.id == id and not l.vendor then tot = tot + l.u * l.n; last = math.max(last, l.last or 0) end end end
    local maxU = math.ceil(last * 1.05) + 1
    steps[#steps + 1] = { type = "buy", itemID = id, target = n, maxUnit = maxU, fast = true }
    row({ kind = "buy", id = id, n = n, price = math.floor(tot / n), total = tot, tags = { "AH buy" },
          tip = { ("Average %s, dearest unit %s, limit %s"):format(money(math.floor(tot / n)), money(math.floor(last)), money(maxU)),
                  "Tops your bags up to this count; what you already hold is used first." } })
  end
  if #ahNeed > 0 then steps[#steps + 1] = { type = "note", text = "Mailbox: collect everything. Press." } end
  for _, id in ipairs(vNeed) do
    local at = DB.vendorAt and DB.vendorAt[id]
    local where = at and ("%s (%s%s)"):format(at.npc or "?", at.sub ~= "" and (at.sub .. ", ") or "", at.zone or "") or "a vendor that sells it"
    steps[#steps + 1] = { type = "vendor", itemID = id, target = need[id], where = "Buy at " .. where }
    row({ kind = "vendor", id = id, n = need[id], price = DB.vendor[id], total = DB.vendor[id] * need[id], tags = { "vendor" },
          tip = { ("Vendor price %s (AH is dearer)"):format(money(DB.vendor[id])), "Where: " .. where } })
  end
  -- order: plain crafts, then everything that needs a fire/camp (one trip: campfire, Fermenter, camp crafts, cooking)
  local function place(cd) return R.needsCamp[cd.rid] and 2 or (cd.prof == "Cooking" and 1 or 0) end
  table.sort(chosen, function(a, b) return place(a) < place(b) end)
  local anyCamp = false
  for _, cd in ipairs(chosen) do if R.needsCamp[cd.rid] then anyCamp = true end end
  if anyCamp then
    -- Fermenter must be bought with the other AH buys; insert before the mailbox note
    local at = #steps
    for k = #steps, 1, -1 do if steps[k].type == "note" then at = k; break end end
    table.insert(steps, at, { type = "buy", itemID = 279970, target = 1, maxUnit = 1300 })
    row({ kind = "buy", id = 279970, n = 1, price = 1000, total = 1000, tags = { "AH buy", "camp" }, tip = { "Fermenter: placed next to a campfire, needed for Shadow Oil" } })
  end
  local fireNoted = false
  for _, cd in ipairs(chosen) do
    if place(cd) > 0 and not fireNoted then
      steps[#steps + 1] = { type = "note", text = anyCamp
        and "Camp (outside the city): Basic Campfire Kit, then the Fermenter next to it. Cook and craft everything here. Press."
        or "Cooking needs a fire: the Pig and Whistle kitchen in Old Town, or a Basic Campfire Kit. Press." }
      fireNoted = true
    end
    steps[#steps + 1] = { type = "craft", prof = cd.prof, recipeID = cd.rid, itemID = cd.r.out, qty = cd.units }
  end
  if #chosen > 0 then steps[#steps + 1] = { type = "note", text = "Back to the AH. Press." } end
  for _, cd in ipairs(chosen) do
    steps[#steps + 1] = { type = "post", itemID = cd.r.out, lot = (R.lot and R.lot > 0) and R.lot or nil, keep = (not (R.lot and R.lot > 0)) and 0 or nil, minUnit = cd.floor }
    local profit = cd.net * cd.units
    exp = exp + profit
    local tags = { cd.prof, ("ROI %d%%"):format(cd.roi * 100) }
    if cd.test then tags[#tags + 1] = "TEST batch" end
    if cd.spiked then tags[#tags + 1] = "spike: priced at median" end
    if not cd.daily then tags[#tags + 1] = "no sales data" end
    tags[#tags + 1] = ("c %d%%"):format(cd.c * 100)
    if cd.dear then tags[#tags + 1] = ("until %d:00 UTC: ingredients +%d%% vs evening"):format(R.cheapFrom, cd.dearPct * 100) end
    row({ kind = "make", id = cd.r.out, n = cd.units, price = cd.sell, total = profit, tags = tags,
          tip = { ("Cost %s each. Posts at %s (matching the cheapest); profit counted at %s (lower of that and the median): net %s after the 5%% cut")
                    :format(money(math.floor(cd.unit)), money(cd.sell), money(math.floor(cd.est)), money(math.floor(cd.net))),
                  cd.median and ("Median %s; post floor %s; break-even %s"):format(money(cd.median), money(cd.floor), money(cd.breakeven)) or ("Post floor " .. money(cd.floor)),
                  cd.daily and ("Sells ~%d a day; this batch is %d%% of that"):format(cd.daily, cd.units / cd.daily * 100) or "No daily sales data: small batch",
                  cd.S and ("Size: hold %dh of your sales = c %.1f%% x %d market sales = %d, minus your %d unsold (listed + bags); restock point %d"):format(cd.H, cd.c * 100, cd.S, math.floor(cd.c * cd.S), cd.U, cd.reorder or 0) or "",
                  cd.cp and ("c measured: you sold %d of %d market sales while listed (%d batches)"):format(cd.cp.sold or 0, cd.cp.mkt or 0, cd.cp.n or 0) or "c: default (no history yet)",
                  ("%d crafts; listed by you already: %d"):format(cd.crafts, ListedByMe(cd.r.out)) } })
  end
  do  -- info rows ("yours on AH") go last, after the actionable rows
    local act, info = {}, {}
    for _, r in ipairs(rows) do if r.kind == "listed" then info[#info + 1] = r else act[#act + 1] = r end end
    for _, r in ipairs(info) do act[#act + 1] = r end
    rows = act
  end
  table.sort(skipped, function(a, b) return (a.net or -1e9) > (b.net or -1e9) end)
  local id = ("auto-%s"):format(date("%m%d-%H%M%S"))
  local mAge = ForeverPlan_Market and ForeverPlan_Market.t and math.floor((time() - ForeverPlan_Market.t) / 3600)
  local p = {
    id = id, auto = true, made = time(), title = ("%s %s: %d crafts"):format(opts.work and "cycle" or "auto", date("%H:%M"), #chosen), steps = steps, rows = rows,
    skipped = skipped, spend = spend, profit = exp, gold = gold, budget = budget,
    note = (function()
      local live, sc, oldest = 0, 0, 0
      for _, v in pairs(ns.srcSeen or {}) do
        if v == "scan" then sc = sc + 1 else live = live + 1; oldest = math.max(oldest, tonumber(v:match("%d+")) or 0) end
      end
      local px = sc == 0 and ("Prices: all %d items live (searched up to %d min ago)."):format(live, oldest)
        or ("Prices: %d live, |cffffaa00%d from the full scan (%d min old)|r."):format(live, sc, math.floor((time() - scan.time) / 60))
      return px .. (" Daily sales & usual prices: Market.lua %s."):format(
        mAge and ((mAge .. "h old") .. (mAge >= 3 and " (/reload loads the latest)" or "")) or "missing")
    end)(),
  }
  steps[#steps + 1] = { type = "note", text = "Done. A new scan proposes the next plan." }
  DB.proposal = p
  Log(("proposal %s: %d crafts, spend %d, expected %d"):format(id, #chosen, spend, math.floor(exp)))
  return p
end

---------------------------------------------------------------- preview window
local PV
local function TagText(tags)
  local t = {}
  for _, s in ipairs(tags or {}) do t[#t + 1] = "|cff88bbff[" .. s .. "]|r" end
  return table.concat(t, " ")
end
local KIND = { listed = "|cff888888Yours on AH|r", relist = "|cff66ff66Relist|r", buy = "|cffffd100Buy|r", vendor = "|cffffd100Vendor|r", make = "|cff66ccffMake + post|r" }

local function PVRow(i)
  local r = PV.rows[i]
  if r then return r end
  r = CreateFrame("Button", nil, PV.content)
  r:SetSize(500, 22)
  r:SetPoint("TOPLEFT", 0, -(i - 1) * 23)
  r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
  r.kind = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.kind:SetPoint("LEFT", 26, 0); r.kind:SetWidth(70); r.kind:SetJustifyH("LEFT")
  r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.name:SetPoint("LEFT", 98, 0); r.name:SetWidth(170); r.name:SetJustifyH("LEFT")
  r.qty = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.qty:SetPoint("LEFT", 270, 0); r.qty:SetWidth(40); r.qty:SetJustifyH("RIGHT")
  r.price = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.price:SetPoint("LEFT", 315, 0); r.price:SetWidth(80); r.price:SetJustifyH("RIGHT")
  r.total = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.total:SetPoint("LEFT", 400, 0); r.total:SetWidth(95); r.total:SetJustifyH("RIGHT")
  local hl = r:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.08)
  r:SetScript("OnEnter", function(self)
    local d = self.data
    if not d then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if d.id then GameTooltip:SetItemByID(d.id) else GameTooltip:SetText(d.title or "") end
    GameTooltip:AddLine(" ")
    if d.tags then GameTooltip:AddLine(TagText(d.tags), 1, 1, 1, true) end
    for _, l in ipairs(d.tip or {}) do GameTooltip:AddLine(l, 0.9, 0.9, 0.9, true) end
    GameTooltip:Show()
  end)
  r:SetScript("OnLeave", function() GameTooltip:Hide() end)
  PV.rows[i] = r
  return r
end

local function MakePreview()
  if PV then return PV end
  PV = { rows = {} }
  local f = CreateFrame("Frame", "ForeverPlanPreview", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(540, 420)
  f:SetPoint("CENTER", 0, 80)
  f:SetFrameStrata("HIGH")
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    f:SetBackdropColor(0.03, 0.03, 0.06, 0.95)
  end
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving); f:SetScript("OnDragStop", f.StopMovingOrSizing)
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton"); close:SetSize(20, 20); close:SetPoint("TOPRIGHT", 0, 0)
  close:SetScript("OnClick", function() f:Hide() end)
  PV.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal"); PV.title:SetPoint("TOPLEFT", 10, -8)
  PV.sum = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); PV.sum:SetPoint("TOPLEFT", 10, -26); PV.sum:SetPoint("RIGHT", -10, 0); PV.sum:SetJustifyH("LEFT")
  local hdr = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); hdr:SetPoint("TOPLEFT", 12, -62)
  hdr:SetText("                       Step                Item                                          Qty            Price                Total / profit")
  local sf = CreateFrame("ScrollFrame", "ForeverPlanPreviewScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 10, -76); sf:SetPoint("BOTTOMRIGHT", -30, 72)
  PV.content = CreateFrame("Frame", nil, sf); PV.content:SetSize(500, 10); sf:SetScrollChild(PV.content)
  PV.skip = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); PV.skip:SetPoint("BOTTOMLEFT", 10, 36); PV.skip:SetPoint("RIGHT", -10, 0)
  PV.skip:SetJustifyH("LEFT"); PV.skip:SetHeight(32); PV.skip:SetJustifyV("TOP")
  local ok = CreateFrame("Button", "ForeverPlanApproveButton", f, "UIPanelButtonTemplate"); ok:SetSize(150, 22); ok:SetPoint("BOTTOMLEFT", 10, 8)
  ok:SetText("Approve and run")
  ok:SetScript("OnClick", function() ns.ApproveProposal() end)
  local re = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); re:SetSize(90, 22); re:SetPoint("LEFT", ok, "RIGHT", 6, 0)
  re:SetText("Rebuild"); re:SetScript("OnClick", function() ns.BuildProposal(); ns.ShowProposal() end)
  local no = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); no:SetSize(80, 22); no:SetPoint("LEFT", re, "RIGHT", 6, 0)
  no:SetText("Dismiss"); no:SetScript("OnClick", function() f:Hide() end)
  PV.approve, PV.f = ok, f
  f:Hide()
  return PV
end

function ns.ShowProposal()
  local p = DB.proposal
  MakePreview()
  if not p then PV.title:SetText("ForeverPlan: no proposal yet (needs a scan)"); PV.f:Show(); return end
  PV.title:SetText("Proposed plan  |cff888888" .. p.id .. "|r")
  PV.sum:SetText(("Gold %s, budget %s (keeps %d%%).  Spend |cffffd100%s|r -> expected profit |cff66ff66%s|r.\n%s")
    :format(money(p.gold), money(p.budget), PLRules().reserve * 100, money(math.floor(p.spend)), money(math.floor(p.profit)), p.note or ""))
  for i, d in ipairs(p.rows) do
    local r = PVRow(i)
    r.data = d
    r.icon:SetTexture(Icon(d.id))
    r.kind:SetText(KIND[d.kind] or d.kind)
    r.name:SetText(ItemName(d.id))
    r.qty:SetText(d.kind == "listed" and ("|cff888888x" .. d.n .. "|r") or ("x" .. d.n))
    r.price:SetText(d.price and money(math.floor(d.price)) or "")
    r.total:SetText(d.total and ((d.kind == "make" and "|cff66ff66+" or "") .. money(math.floor(d.total)) .. (d.kind == "make" and "|r" or "")) or "")
    r:Show()
  end
  for i = #p.rows + 1, #PV.rows do PV.rows[i]:Hide() end
  PV.content:SetHeight(math.max(10, #p.rows * 23))
  local sk = {}
  for i = 1, math.min(4, #p.skipped) do
    local cd = p.skipped[i]
    sk[#sk + 1] = ItemName(cd.r.out) .. ": " .. (cd.why or "?")
  end
  PV.skip:SetText(#sk > 0 and ("Not planned: " .. table.concat(sk, "; ")) or "")
  if #p.rows == 0 then PV.approve:Disable() else PV.approve:Enable() end
  PV.f:Show()
end

function ns.ApproveProposal()
  local p = DB.proposal
  if not p or #p.steps == 0 then return end
  DB.genPlan = { id = p.id, title = p.title, steps = p.steps, active = true, made = p.made, auto = true }
  p.approved = true
  if p.manual then DB.ui.sel = nil end   -- selections are used up by the approved plan
  Log(("approved %s"):format(p.id))
  P("approved " .. p.id .. " - press Next.")
  if PV then PV.f:Hide() end
  ns.ShowWin("plan", true)
  ns.Refresh()
end

-- Workhorse: live-search every product and ingredient on the work list, then propose a cycle
function ns.WorkIds()
  local R = PLRules()
  local only = {}
  for _, id in ipairs(R.work or {}) do only[id] = true end
  local ids, seen = {}, {}
  local function add(id) if not seen[id] and not R.vendorOK[id] then seen[id] = true; ids[#ids + 1] = id end end
  for prof, pr in pairs(CharDB().recipes or {}) do
    for _, r in pairs(pr.list or {}) do
      if r.out and only[r.out] then   -- also unlearned work products, so a new product gets prices before you learn it
        add(r.out)
        for j = 1, #(r.reag or {}), 2 do add(r.reag[j]) end
      end
    end
  end
  return ids
end

function ns.PriceCheck(done, idList, tag, freshAge)
  local ids = idList or ns.WorkIds()
  ns.pc = { ids = ids, i = 0, tag = tag }
  Log(("price check %d items%s"):format(#ids, tag and (" (" .. tag .. ")") or ""))
  local poll
  local function nextOne()
    local pc = ns.pc
    if not pc then return end
    if not ns.ahOpen then ns.pc = nil; ns.Refresh(); return end
    pc.i = pc.i + 1
    local id = pc.ids[pc.i]
    if not id then
      ns.pc = nil
      if done then local ok, err = pcall(done); if not ok then P("|cffff5555planner:|r " .. tostring(err)) end end
      ns.Refresh()
      return
    end
    if Fresh(id, freshAge or 120) then return nextOne() end
    pc.waiting, pc.sent = id, GetTime()
    DoSearch(id)
    C_Timer.After(0.4, poll)
  end
  poll = function()
    local pc = ns.pc
    if not pc then return end
    if Fresh(pc.waiting, 10) or GetTime() - pc.sent > 4 then nextOne() else C_Timer.After(0.3, poll) end
    ns.Refresh()
  end
  nextOne()
end

-- one line: what you sold today (collected sale mails since local midnight)
function ns.TodayLine()
  local t, parts, tot, units = ns.SoldSince(ns.TodayStart()), {}, 0, 0
  local list = {}
  for name, o in pairs(t) do list[#list + 1] = { name = name, n = o.n, net = o.net } end
  table.sort(list, function(a, b) return a.net > b.net end)
  for _, x in ipairs(list) do
    tot, units = tot + x.net, units + x.n
    if #parts < 5 then parts[#parts + 1] = ("%s %d"):format(x.name:gsub("^Elixir of ", ""):gsub("^Savory ", ""), x.n) end
  end
  if units == 0 then return "|cff888888Sold today: nothing collected yet (open the mailbox).|r" end
  return ("|cff66ff66Sold today: %d units, %s|r  (%s%s)"):format(units, money(tot), table.concat(parts, ", "), #list > 5 and ", ..." or "")
end

function ns.WorkIdle(doneText)
  local head = (doneText and (doneText .. "\n") or "") .. ns.TodayLine() .. "\n"
  if ns.pc then
    local id = ns.pc.ids[ns.pc.i]
    return { label = "(checking)", text = head .. ("Live price check %d/%d: %s"):format(ns.pc.i, #ns.pc.ids, id and ItemName(id) or "") }
  end
  if not ns.ahOpen then return { label = "(open the AH)", text = head .. "Workhorse: open the AH to relist and price-check your products." } end
  if ns.quote or ns.quotePending or ns.pendingBuy then return { label = "(wait)", text = head .. "A purchase is open in another window." } end
  -- 1) relist your products sitting in bags (expired or never posted), one press each
  local R = PLRules()
  ns.relistSt = ns.relistSt or {}
  local holds = {}
  for _, id in ipairs(R.work or {}) do
    ns.relistSkip = ns.relistSkip or {}
    if ItemCount(id) > 0 and not R.keep[id] and not ns.relistSkip[id] then
      local m = MedianOf(id)
      local fl = m and math.floor(m * R.floorPct) or 1
      local x = ns.relistSt[id]
      local lot = (R.lot and R.lot > 0) and R.lot or nil
      if not x or x.fl ~= fl then x = { step = { itemID = id, keep = (not lot) and 0 or nil, lot = lot, minUnit = fl }, st = {}, fl = fl }; ns.relistSt[id] = x end
      -- drip: post the next lot only when your last one has mostly sold or been undercut
      ns.dripHold = ns.dripHold or {}
      ns.dripFront = ns.dripFront or {}
      local hold = false
      if lot and (x.st.base == nil or x.st.base == ItemCount(id)) then   -- this lot not started yet
        -- newest-first queue: hold while your lot is first in line; post the next lot when it has mostly sold,
        -- someone went cheaper, or someone matched your price after you (their units now sell before yours)
        local s = Fresh(id, 120)
        if s then
          local lo, front = LowestOther(s), 0
          for _, r in ipairs(s.rows) do if (r.own or 0) > 0 and (not lo or r.unit <= lo) then front = front + r.own end end
          local behind = ns.Behind(id, s)
          local pt = DB.postTie and DB.postTie[id]
          if front >= math.ceil(lot / 2) and not (behind and behind > 0) then
            hold = true; ns.dripHold[id] = time(); ns.dripFront[id] = front; ns.dripWhy = ns.dripWhy or {}; ns.dripWhy[id] = "first in line"
            x.st.base = nil
          elseif behind and behind > 0 and pt and time() - (pt.t or 0) < (R.repostGap or 60) then
            hold = true; ns.dripFront[id] = front; ns.dripWhy = ns.dripWhy or {}; ns.dripWhy[id] = ("%d matched after you; repost in %ds"):format(behind, (R.repostGap or 60) - (time() - pt.t))
            x.st.base = nil
          end
        end   -- no fresh search: D.post below asks for one (one key press)
      end
      if hold then
        holds[#holds + 1] = ("%s %d in bags (%d of yours at the front, %s)"):format(ItemName(id), ItemCount(id),
          ns.dripFront[id] or 0, (ns.dripWhy and ns.dripWhy[id]) or "first in line")
      end
      local d = hold and { done = true, hold = true } or D.post(x.step, x.st)
      if not d.done then
        d.relistId = id
        if #holds > 0 then head = head .. "|cff88ccffWaiting: " .. table.concat(holds, "; ") .. "|r\n" end
        local how = R.matchPrice ~= false and "at the cheapest price (newest sells first)" or "1c under the cheapest"
        d.text = head .. (lot and ("Drip %s: lot of %d (%d in bags), %s, floor %s\n"):format(ItemName(id), math.min(lot, ItemCount(id)), ItemCount(id), how, money(fl))
                                or ("Relist %s (%d in bags), %s, floor %s\n"):format(ItemName(id), ItemCount(id), how, money(fl))) .. (d.text or "")
        if d.label == "Re-search" then
          -- market is below our floor: don't block the cycle on it
          d.text = d.text .. "\nMarket below floor: kept in bags. Skip to move on."
        end
        return d
      elseif not d.hold then
        ns.relistSt[id] = nil
      end
    end
  end
  if #holds > 0 then head = head .. "|cff88ccffWaiting (your lot is still at the front): " .. table.concat(holds, "; ") .. "|r\n" end
  -- 2) a priced cycle waiting for review
  local p = DB.proposal
  if p and p.work and not p.approved and time() - p.made < 600 then
    return { label = ("Review cycle (+%s)"):format(money(math.floor(p.profit))), text = head .. "A cycle is ready: review it, then Approve.",
             run = function() ns.ShowProposal() end }
  end

  if R.manual then
    return { label = "Open Products", text = head .. "Idle. Pick how many to make in |cff88ccffProducts|r and how many herbs to buy in |cff88ccffHerbs|r, then press |cffffd100Build plan|r. The plan shows up here to run step by step.",
             run = function() ns.ShowWin("prod", true); ns.ShowWin("herbs", true) end }
  end
  local n = #ns.WorkIds()
  return { label = ("Price check (%d items)"):format(n), text = head .. "Workhorse: searches your products and their ingredients live, then proposes a cycle sized to your gold.",
           run = function()
             ns.PriceCheck(function()
               local p2 = ns.BuildProposal({ work = true })
               if p2 then p2.work = true; ns.ShowProposal() end
             end)
           end }
end

function ns.AutoPropose()
  local R = PLRules()
  if not R.on or not R.autoPropose then return end
  local g = DB.genPlan
  if g and g.active then
    local step = ns.CurStep()
    if step and step.type ~= "note" then return end   -- a plan is mid-run: don't interrupt
  end
  local ok, p = pcall(ns.BuildProposal)
  if not ok then P("|cffff5555planner error:|r " .. tostring(p)); return end
  if p then ns.ShowProposal() end
end


-- Saved-file size guard (0.27.0). The game loads ForeverPlan's saved file as one Lua chunk, and Lua refuses a chunk
-- with more than 262,143 different values. On 16 Nov it passed that (price history alone was ~166k different
-- strings), the file was refused, and the addon started with an empty database. So at logout: each item's price
-- history becomes one string (last 150 records), the gear scan (rebuilt by every scan) is dropped, and the log is cut.
function ns.PackForSave()
  for _, byItem in pairs(DB.hist or {}) do
    for id, v in pairs(byItem) do
      if type(v) == "table" then
        local from = math.max(1, #v - 149)
        byItem[id] = table.concat(v, ";", from, #v)
      end
    end
  end
  DB.gearScan = nil
  while #DB.log > 2000 do table.remove(DB.log, 1) end
  -- 0.56.5: on 15 Dec the file passed the limit again (44.7 MB; the snipe tapes, raw AH log and the seller
  -- book added ~100k+ different values) and the game started ForeverPlan with an EMPTY database. Now: every tape
  -- is saved as ONE string (one value instead of thousands), then the different values are counted and the
  -- seller book is trimmed until the file is safely under the limit. ns.UnpackTapes restores the tapes at login.
  for _, k in ipairs(ns.TAPES) do
    local T = DB[k]
    if type(T) == "table" then
      local out = {}
      for i = 1, #T do out[i] = tostring(T[i]) end
      DB["_pk_" .. k] = table.concat(out, "\1")
      DB[k] = nil
    end
  end
  local function Count()
    local seen, n = {}, 0
    local function walk(t, depth)
      if depth > 12 then return end
      for k, v in pairs(t) do
        if (type(k) == "string" or type(k) == "number") and not seen[k] then seen[k] = true; n = n + 1 end
        if type(v) == "table" then walk(v, depth + 1)
        elseif (type(v) == "string" or type(v) == "number") and not seen[v] then seen[v] = true; n = n + 1 end
      end
    end
    walk(DB, 0)
    return n
  end
  local n0 = Count()
  local n, cut = n0, nil
  for _, days in ipairs({ 7, 3, 1, 0 }) do
    if n <= (ns.SAVE_BUDGET or 180000) then break end
    local now, keep = time(), {}
    for nm, sl in pairs(DB.sellers or {}) do
      if days > 0 and type(sl) == "table" and (sl.last or 0) >= now - days * 86400 then keep[nm] = sl end
    end
    DB.sellers = keep; cut = days
    n = Count()
  end
  DB.packStat = { t = time(), before = n0, after = n, sellersKeptDays = cut, budget = ns.SAVE_BUDGET or 180000, limit = 262143 }
end
-- 0.56.5: the tapes packed at logout (see PackForSave), restored at login
ns.TAPES = { "thr", "ticks", "flowTape", "whyTape", "wheelTape", "raw", "log" }
ns.SAVE_BUDGET = 180000
function ns.UnpackTapes()
  for _, k in ipairs(ns.TAPES) do
    local s = DB["_pk_" .. k]
    if type(s) == "string" then
      local t = {}
      for rec in (s .. "\1"):gmatch("(.-)\1") do
        if k == "ticks" then t[#t + 1] = tonumber(rec) else t[#t + 1] = rec end
      end
      if type(DB[k]) == "table" then for _, x in ipairs(DB[k]) do t[#t + 1] = x end end
      DB[k] = t
      DB["_pk_" .. k] = nil
    end
  end
end

---------------------------------------------------------------- events
local ev = CreateFrame("Frame")
local function Reg(e) pcall(ev.RegisterEvent, ev, e) end
for _, e in ipairs({
  "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "PLAYER_LOGOUT", "BAG_UPDATE_DELAYED", "PLAYER_MONEY", "SKILL_LINES_CHANGED",
  "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "REPLICATE_ITEM_LIST_UPDATE",
  "COMMODITY_SEARCH_RESULTS_UPDATED", "ITEM_SEARCH_RESULTS_UPDATED",
  "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED",
  "AUCTION_HOUSE_AUCTION_CREATED", "AUCTION_HOUSE_SHOW_ERROR",
  "MERCHANT_SHOW", "MERCHANT_CLOSED", "BANKFRAME_OPENED",
  "TRADE_SKILL_SHOW", "TRADE_SKILL_CLOSE", "TRADE_SKILL_LIST_UPDATE", "TRADE_SKILL_DATA_SOURCE_CHANGED",
  "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_STOP", "MAIL_CLOSED", "TRAINER_SHOW", "TRAINER_UPDATE", "TRAINER_CLOSED", "MAIL_INBOX_UPDATE", "OWNED_AUCTIONS_UPDATED", "UI_ERROR_MESSAGE",
  "QUEST_DETAIL", "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_COMPLETE",
  "QUEST_PROGRESS", "QUEST_GREETING", "QUEST_FINISHED", "GOSSIP_SHOW", "GOSSIP_CLOSED",
  "CHAT_MSG_COMBAT_FACTION_CHANGE", "CURRENCY_DISPLAY_UPDATE", "UPDATE_FACTION",
  "ADDON_ACTION_FORBIDDEN", "ADDON_ACTION_BLOCKED",
}) do Reg(e) end

local tradeTimer, replTimer, trainerTimer
ev:SetScript("OnEvent", function(_, e, a1, a2, a3)
  if e == "ADDON_LOADED" then
    if a1 ~= ADDON then return end
    ForeverPlanDB = ForeverPlanDB or {}
    DB = ForeverPlanDB
    pcall(ns.UnpackTapes)
    -- unpack the price history packed at logout (see PackForSave)
    for _, byItem in pairs(DB.hist or {}) do
      for id, v in pairs(byItem) do
        if type(v) == "string" then local t = {}; for rec in v:gmatch("[^;]+") do t[#t + 1] = rec end; byItem[id] = t end
      end
    end
    DB.version = VERSION
    if not ns.Client().record then
      C_Timer.After(5, function() P(("client %s is a |cffffcc00reader|r: live AH searches only, no market data saved (/fp client)"):format(ns.Client().id)) end)
    end
    for _, k in ipairs({ "scans", "hist", "items", "vendor", "samples", "log", "chars", "ui", "trainer", "sales", "seenMail", "owned", "sweepBought" }) do DB[k] = DB[k] or {} end
    DB.ui.pos, DB.ui.hide = DB.ui.pos or {}, DB.ui.hide or {}
    DB.proposal = nil   -- a proposal is only valid in the session that priced it
    if DB.repRun and not DB.repRun.v25 then DB.repRun.transit, DB.repRun.v25 = {}, true end
    -- a new Plan.lua from Claude takes over from an in-game plan; otherwise the in-game plan stays
    if ForeverPlan_Plan and ForeverPlan_Plan.id and ForeverPlan_Plan.id ~= DB.filePlanId then
      if DB.filePlanId and DB.genPlan and not tostring(DB.genPlan.id):find("^rep%-") then DB.genPlan.active = false end
      DB.filePlanId = ForeverPlan_Plan.id
    end
    if ForeverPlan_Project and ForeverPlan_Project.id and ForeverPlan_Project.id ~= DB.fileProjId then
      if DB.fileProjId and DB.genProj then DB.genProj.active = false end
      DB.fileProjId = ForeverPlan_Project.id
    end
    if DB.ui.point and not DB.ui.pos.plan then DB.ui.pos.plan = DB.ui.point end     -- pre-0.7 position
    if DB.ui.hidden ~= nil and DB.ui.hide.plan == nil then DB.ui.hide.plan = DB.ui.hidden end
    for _, k in ipairs(ORDER) do
      local w, p = WIN[k], DB.ui.pos[k]
      if p then w.f:ClearAllPoints(); w.f:SetPoint(p[1], UIParent, p[2], p[3], p[4]) end
      if DB.ui.hide[k] then w.f:Hide() end
    end
    if ns.LauncherInit then local okL, errL = pcall(ns.LauncherInit); if not okL then P("launcher: " .. tostring(errL)) end end
    return
  end
  if not DB then return end
  if e == "ADDON_ACTION_FORBIDDEN" or e == "ADDON_ACTION_BLOCKED" then
    -- which call the game refused, and what we were doing: so it can be fixed instead of guessed
    local w = ns.win and ns.win.rep
    Log(("%s %s %s | rep step: %s | secure btn %s | stack: %s"):format(e, tostring(a1), tostring(a2),
      tostring(w and w.cur and w.cur.label), tostring(_G.ForeverPlanSecurerep and _G.ForeverPlanSecurerep:IsShown()),
      (debugstack and debugstack(2, 6, 0) or ""):gsub("\n", " / ")))
    -- 0.45.4: the automatic Snipe price check was refused: back to two presses, and drop the stuck check
    if ns.SN and ((ns.quotePending and ns.quotePending.pre) or tostring(a2):find("StartCommoditiesPurchase", 1, true)) then
      ns.SN.preOK = false
      if ns.quotePending and ns.quotePending.pre then ns.quotePending = nil end
      P("Snipe: the game needs a key press for the price check too, so buying stays two presses")
    end
  end
  if ns.RepTrack then local okR, errR = pcall(ns.RepTrack, e, a1, a2, a3); if not okR then Log("reptrack error: " .. tostring(errR)) end end
  if ns.AutoCrate and (e == "GOSSIP_SHOW" or e == "QUEST_GREETING" or e == "QUEST_DETAIL" or e == "QUEST_PROGRESS" or e == "QUEST_COMPLETE" or e == "MERCHANT_SHOW") then
    local okA, errA = pcall(ns.AutoCrate, e); if not okA then Log("autocrate error: " .. tostring(errA)) end
  end
  if e == "PLAYER_MONEY" and ns.pendingPost then
    -- deposit actually charged for the post we just made (gold drop right after posting)
    local pp = ns.pendingPost
    ns.pendingPost = nil
    local paid = pp.money - GetMoney()
    if GetTime() - pp.t < 10 and paid > 0 and pp.qty > 0 then
      DB.dep = DB.dep or {}
      DB.dep[pp.id] = { u = paid / pp.qty, t = time(), q = pp.qty }
      if pp.rec then pp.rec.dep = paid end
      Log(("deposit %d x%d = %d (%d each)"):format(pp.id, pp.qty, paid, math.floor(paid / pp.qty + 0.5)))
    end
  end
  if e == "PLAYER_MONEY" and ns.pouchOpen and ns.WritMoney then pcall(ns.WritMoney) end
  if e == "PLAYER_MONEY" and ns.pendingSale then
    local ps = ns.pendingSale
    ns.pendingSale = nil
    local gain = GetMoney() - ps.money
    if GetTime() - ps.t < 5 and gain > 0 then
      local per = math.floor(gain / ps.n + 0.5)
      local m = DB.items[ps.id] or {}
      DB.items[ps.id] = m
      if m.s and math.abs(per - m.s) > 1 then
        P(("|cffff5555%s: vendor paid %s each, client said %s|r"):format(ItemName(ps.id), money(per), money(m.s)))
      end
      m.sv = per
      Log(("vendor payout %d: %d each (client %s)"):format(ps.id, per, tostring(m.s)))
    end
  end
  if e == "PLAYER_ENTERING_WORLD" then C_Timer.After(30, function() pcall(ns.CacheRecipeItems) end) end
  if e == "PLAYER_ENTERING_WORLD" or e == "PLAYER_LOGOUT" or e == "BAG_UPDATE_DELAYED" or e == "PLAYER_MONEY" or e == "SKILL_LINES_CHANGED" then
    Snapshot()
    pcall(ns.SaveEquip)
    pcall(SaveWealth, e == "PLAYER_ENTERING_WORLD")
    if e == "PLAYER_LOGOUT" then local okP, errP = pcall(ns.PackForSave); if not okP then Log("pack error: " .. tostring(errP)) end end
  elseif e == "AUCTION_HOUSE_SHOW" then
    ns.ahOpen = true
    if ns.ahForce ~= nil then ns.ahNeutral = ns.ahForce else ns.ahNeutral = ns.DetectNeutralAH() end
    if ns.ahNeutral then P("|cffffcc00neutral auction house|r (" .. (GetSubZoneText() or "?") .. "): /fp scan here is saved separately; plan buttons are off.") end
    if DB.scanLost and not ns.scanning then
      -- a scan was lost when the AH closed: ask again as soon as the server's 15-minute limit allows
      local wait = math.max(2, 900 - (time() - (DB.scanReq or 0)) + 5)
      local when = wait <= 5 and "now" or date("at %H:%M:%S", time() + wait)
      if DB.ui.autoscan == true then
        -- automatic only when you opted in to auto-scans (/fp autoscan on); otherwise it's your press
        P(("the last scan was lost when the AH closed: re-requesting %s (keep the AH open)"):format(when))
        local lost = DB.scanLost
        C_Timer.After(wait, function()
          if ns.ahOpen and not ns.scanning and DB.scanLost == lost then Log("re-requesting lost scan"); ns.StartScan() end
        end)
      else
        P(("the last scan was lost when the AH closed: press Scan %s"):format(wait <= 5 and "now" or ("from " .. date("%H:%M", time() + wait))))
      end
    end
    if DB.ui.autoscan == true and not ns.ahNeutral and ns.RecordAH() and time() - (DB.lastFullScan or 0) >= 900 then
      C_Timer.After(2, function() if ns.ahOpen and not ns.scanning then P("auto-scan (15+ min since last)"); Log("auto-scan on AH open") ns.StartScan() end end)
    end
    C_Timer.After(1, function()
      local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
      pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = po, reverseSort = false } })
    end)
  elseif e == "OWNED_AUCTIONS_UPDATED" then pcall(SaveOwned); ns.Refresh()
  elseif e == "AUCTION_HOUSE_AUCTION_CREATED" then
    -- 0.49.2: no owned-list query after a bait in the Snipe cycle: it is one more AH message right when the race starts
    if ns.SN and ns.SN.Cfg and ns.SN.Cfg().cycle and ns.ahOpen and WIN and WIN.snipe and WIN.snipe.f:IsShown() then return end
    C_Timer.After(1, function()
      local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
      pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = po, reverseSort = false } })
    end)
  elseif e == "MAIL_CLOSED" then
    C_Timer.After(1, function() Snapshot(); pcall(SaveWealth, true) end)
  elseif e == "UNIT_SPELLCAST_SUCCEEDED" and a1 == "player" then
    pcall(ns.NoteCraft, a3)
  elseif e == "MAIL_INBOX_UPDATE" then
    pcall(ScanMail)
    pcall(function()
      if not (GetInboxNumItems and GetInboxItem) then return end
      local m = {}
      for i = 1, GetInboxNumItems() do
        for j = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
          local _, itemID, _, count = GetInboxItem(i, j)
          if itemID then m[itemID] = (m[itemID] or 0) + (count or 1) end
        end
      end
      DB.mailIn = m
      if DB.repRun then DB.repRun.transit = {} end
    end)
  elseif e == "AUCTION_HOUSE_CLOSED" then
    ns.ahOpen, ns.quote, ns.quotePending, ns.postConfirm, ns.search, ns.pendingBuy = false, nil, nil, nil, nil, nil
    ns.ahNeutral, ns.ahForce = false, nil
    ns.searchCache = {}
  elseif e == "REPLICATE_ITEM_LIST_UPDATE" then
    -- the server sends this again every time a batch of seller names arrives. Once reading has started, those
    -- repeats must not restart it (that is what kept big scans running for minutes): the owner re-pass picks them up.
    -- Start reading 2 s after the FIRST one (never pushed back, or a steady stream of name updates would hold it off).
    if ns.scanning then
      if not ns.scanFirstData then
        ns.scanFirstData = GetTime()
        if replTimer then replTimer:Cancel() end
        replTimer = C_Timer.NewTimer(2, function() replTimer = nil; ProcessReplicate(1) end)
      elseif ns.scanJob then ns.scanJob.more = true end
    end
  elseif e == "COMMODITY_SEARCH_RESULTS_UPDATED" then OnCommodityResults(a1)
  elseif e == "ITEM_SEARCH_RESULTS_UPDATED" then OnItemResults(a1)
  elseif e == "COMMODITY_PRICE_UPDATED" then
    local q = ns.quotePending
    ns.quotePending = nil
    if q and q.probe and ns.SN and ns.SN.ProbeAnswer then
      local okP, eP = pcall(ns.SN.ProbeAnswer, q, a1, a2)
      if not okP then Log("probe error: " .. tostring(eP)); pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
      return
    end
    if q and q.t then
      local dt = GetTime() - q.t
      pcall(ns.TM, "price", dt, q.busy)
      Log(("timing: price check answered in %d ms%s"):format(math.floor(dt * 1000 + 0.5), q.busy and (" (" .. q.busy .. ")") or ""))
    end
    if q and q.both then
      Log(("race: quote %s for x%d (limit %d)%s"):format(tostring(a1), q.qty or 0, q.maxUnit or 0, (a1 and a1 > q.maxUnit) and " ABOVE limit, confirm already sent" or ""))
      if ns.pendingBuy and ns.pendingBuy.both and a1 then ns.pendingBuy.unit = a1 end
      return
    end
    if q then
      -- a price that moved a little since the search: accept it when the extra is small (at most 20s in total
      -- and at most +50% per unit); otherwise cancel and offer "Still buy" at the new price instead of retrying
      local tol = (ForeverPlan_Policy and ForeverPlan_Policy.buyTolerance) or { copper = 2000, pct = 0.5 }
      local extra = a1 and (a1 - q.maxUnit) * (q.qty or 1) or 0
      if a1 and (a1 <= q.maxUnit or (not q.strict and extra <= (tol.copper or 2000) and a1 <= q.maxUnit * (1 + (tol.pct or 0.5)))) then
        if a1 > q.maxUnit then P(("price moved to %s (max %s): +%s in total, accepted"):format(money(a1), money(q.maxUnit), money(extra))); Log(("quote %d over max by %d total, accepted"):format(q.itemID, extra)) end
        ns.quote = { itemID = q.itemID, qty = q.qty, unit = a1, total = a2, qT = GetTime() }
        if ns.SN and ns.SN.TR then pcall(ns.SN.TR, "q") end
        if ns.SN and ns.SN.HuntNote then pcall(ns.SN.HuntNote, "quote", a1) end
      else
        -- 0.55.6: no Cancel for a Snipe quote: it is one more AH message (answered with error 10) that takes a slot
        -- and can knock our next price check out of the queue; the next price check replaces the open quote anyway
        if not (ns.snipeSt and q.st == ns.snipeSt) then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
        if ns.SN and ns.SN.HuntEnd and ns.snipeSt and q.st == ns.snipeSt then pcall(ns.SN.HuntEnd, "GONE at quote", a1) end
        if ns.snipeSt and q.st == ns.snipeSt then
          -- 0.45.9: someone took the cheap units: drop the old list and search again at once
          P(("snipe: gone, quote %s > max %s (nothing paid)"):format(money(a1), money(q.maxUnit)))
          if ns.SN and ns.SN.cyc then ns.SN.cyc.lost = (ns.SN.cyc.lost or 0) + 1 end
          Log(("snipe quote %d x%d @%d > max %d, not taken (no cancel sent)"):format(q.itemID, q.qty or 0, a1, q.maxUnit))
          if ns.SN and ns.SN.TestCount then pcall(ns.SN.TestCount, "gone", q.qty) end
          local sc = ns.searchCache and ns.searchCache[q.itemID]; if sc then sc.time = 0 end
          if ns.SN then ns.SN.huntT = nil; if ns.SN.Kick then pcall(ns.SN.Kick, q.itemID) end end
        else
          P(("quote %s > max %s, cancelled: press Still buy to pay it"):format(money(a1), money(q.maxUnit)))
          if q.st then q.st.slow = true; q.st.needMax = a1 end
        end
        if ns.search then ns.search.stale = true end
      end
    end
  elseif e == "COMMODITY_PRICE_UNAVAILABLE" or e == "COMMODITY_PURCHASE_FAILED" then
    local qT = ns.quotePending
    if qT and qT.t and e == "COMMODITY_PRICE_UNAVAILABLE" then Log(("timing: price check UNAVAILABLE after %d ms"):format(math.floor((GetTime() - qT.t) * 1000 + 0.5))) end
    if ns.SN and ns.SN.HuntEnd then pcall(ns.SN.HuntEnd, e == "COMMODITY_PURCHASE_FAILED" and "FAILED at confirm" or "price unavailable") end
    local pbT = ns.pendingBuy
    if pbT and pbT.t and e == "COMMODITY_PURCHASE_FAILED" then pcall(ns.TM, "confirm", GetTime() - pbT.t, "fail"); Log(("timing: confirm failed after %d ms"):format(math.floor((GetTime() - pbT.t) * 1000 + 0.5))) end
    ns.quotePending, ns.quote = nil, nil
    if ns.search then ns.search.stale = true end
    if e == "COMMODITY_PURCHASE_FAILED" then
      local pb = ns.pendingBuy
      ns.pendingBuy = nil
      if pb then
        Log(("FAILED buy %s x%s (%s)"):format(pb.itemID or "?", pb.qty or "?", tostring(ns.lastError)))
        if ns.SN and ns.SN.cyc and pb.st == ns.snipeSt then ns.SN.cyc.lost = (ns.SN.cyc.lost or 0) + 1 end
        if ns.SN and ns.SN.TestCount and pb.st == ns.snipeSt then pcall(ns.SN.TestCount, "fail", pb.qty); pcall(ns.SN.TR, "f") end
        P("|cffff5555purchase failed|r" .. (ns.lastError and (": " .. ns.lastError) or "") .. ". Not counted; press to retry.")
      end
      if pb and ns.snipeSt and pb.st == ns.snipeSt and ns.SN and ns.SN.Kick then pcall(ns.SN.Kick, pb.itemID) end
    else
      Log("price unavailable")
    end
  elseif e == "COMMODITY_PURCHASE_SUCCEEDED" then
    local pb = ns.pendingBuy
    ns.pendingBuy = nil
    if pb and ns.snipeSt and pb.st == ns.snipeSt and ns.SN and ns.SN.TestCount then pcall(ns.SN.TestCount, "won", pb.qty); pcall(ns.SN.TR, "o") end
    if pb and pb.t then pcall(ns.TM, "confirm", GetTime() - pb.t, "ok"); Log(("timing: confirm answered in %d ms"):format(math.floor((GetTime() - pb.t) * 1000 + 0.5))) end
    if pb then
      pb.st.bought = (pb.st.bought or 0) + pb.qty
      if pb.sweep then DB.sweepBought[pb.itemID] = (DB.sweepBought[pb.itemID] or 0) + pb.qty end
      if pb.flip then
        DB.flipBought = DB.flipBought or {}
        local f = DB.flipBought[pb.itemID] or { n = 0, cost = 0 }
        f.n, f.cost, f.t = f.n + pb.qty, f.cost + pb.qty * (pb.unit or 0), time()
        DB.flipBought[pb.itemID] = f
      end
      Log(("bought %d x%d @%d%s"):format(pb.itemID, pb.qty, math.floor(pb.unit or 0), pb.flip and " deal" or (pb.sweep and " sweep" or "")))
      if ns.RepSpend then pcall(ns.RepSpend, pb.itemID, pb.qty, pb.qty * (pb.unit or 0), true) end
      if ns.BB and ns.BB.Spend then pcall(ns.BB.Spend, pb.itemID, pb.qty, pb.qty * (pb.unit or 0)) end
      if ns.WT and ns.WT.Spend then pcall(ns.WT.Spend, pb.itemID, pb.qty, pb.qty * (pb.unit or 0)) end
      if ns.FI and ns.FI.Spend then pcall(ns.FI.Spend, pb.itemID, pb.qty, pb.qty * (pb.unit or 0)) end
      if ns.SN and ns.SN.Spend then pcall(ns.SN.Spend, pb.itemID, pb.qty, pb.qty * (pb.unit or 0), ns.snipeSt ~= nil and pb.st == ns.snipeSt) end
      DB.mailIn = DB.mailIn or {}
      DB.mailIn[pb.itemID] = (DB.mailIn[pb.itemID] or 0) + (pb.qty or 0)   -- AH purchases arrive by mail
    end
    P("purchase done")
    if ns.SN and ns.SN.HuntEnd then pcall(ns.SN.HuntEnd, "BOUGHT", pb and pb.unit) end
    if pb and ns.snipeSt and pb.st == ns.snipeSt and ns.SN and ns.SN.Kick then pcall(ns.SN.Kick, pb.itemID) end
  elseif e == "UI_ERROR_MESSAGE" then
    if ns.ahOpen or ns.merchantOpen or ns.tradeOpen then
      ns.lastError = tostring(a2 or a1)
      Log("ui error: " .. ns.lastError)
    end
  elseif e == "AUCTION_HOUSE_SHOW_ERROR" then
    ns.lastError = "AH error " .. tostring(a1)
    do
      local S, now = ns.SN, GetTime()
      local ctx = ""
      if S and S.probeSentT and now - S.probeSentT < 10 then ctx = (" | probe sent %d ms ago, pending %s, last answer %s"):format(math.floor((now - S.probeSentT) * 1000), tostring(ns.quotePending and ns.quotePending.probe), S.probeAnsT and (math.floor((now - S.probeAnsT) * 1000) .. " ms ago") or "none") end
      if ns.search and ns.search.time and now - ns.search.time < 3 then ctx = ctx .. (" | search %d ms ago"):format(math.floor((now - ns.search.time) * 1000)) end
      -- 0.55.4: a search the AH answered with an error never gets results: forget it now so the next one goes on the
      -- next free slot (it used to block searching for 3 s, right after every failed buy, while dumps were still up)
      -- 0.55.5: which of our messages this error answers (queue model): only that one is affected
      local la = S and S.lastAns
      ns.errKind = (la and now - la.t < 0.5 and la.k) or "?"
      ctx = ctx .. " | answer to " .. (({ s = "search", p = "price check", c = "confirm", b = "post", x = "cancel" })[ns.errKind] or "unknown")
      if (ns.errKind == "s" or ns.errKind == "?") and ns.search and ns.search.pending and ns.search.time and now - ns.search.time < 3 then ns.search.pending = nil; ctx = ctx .. ", search cleared" end
      Log(ns.lastError .. ctx)
    end
    local ek = ns.errKind or "?"
    -- 0.45.7: an AH error right after a Snipe Confirm = that purchase failed
    local pbE = ns.pendingBuy
    if (ek == "c" or ek == "?") and pbE and ns.snipeSt and pbE.st == ns.snipeSt and GetTime() - (pbE.t or 0) < 5 then
      ns.pendingBuy = nil
      Log(("FAILED buy %s x%s (%s)"):format(pbE.itemID or "?", pbE.qty or "?", ns.lastError))
      P("|cffff5555purchase failed|r: " .. ns.lastError .. ". Not counted; press to retry.")
      if ns.SN and ns.SN.Kick then pcall(ns.SN.Kick, pbE.itemID) end
      ns.Refresh()
    end
    -- 0.45.4: a price check the AH refused ends now, not after a 5 s hang
    local qp0 = ns.quotePending
    if (ek == "p" or ek == "?") and qp0 and GetTime() - (qp0.t or 0) < 5 then
      ns.quotePending = nil
      if ns.search then ns.search.stale = true end
      local sc = ns.searchCache and ns.searchCache[qp0.itemID]; if sc then sc.time = 0 end
      Log(("price check %d refused (%s)"):format(qp0.itemID, ns.lastError))
      if ns.SN and ns.SN.Kick then pcall(ns.SN.Kick, qp0.itemID) end
      ns.Refresh()
    end
    local lb = ns.lastBid
    if lb and GetTime() - lb.t < 5 then
      lb.st.bought = math.max(0, (lb.st.bought or 0) - lb.qty)
      if lb.sweep then DB.sweepBought[lb.id] = math.max(0, (DB.sweepBought[lb.id] or 0) - lb.qty) end
      if lb.wr and DB.wr and DB.wr.got then DB.wr.got[lb.id] = nil end
      Log(("bid on %d rejected; not counted"):format(lb.id))
      if ns.search then ns.search.stale = true end
    end
    ns.lastBid = nil
  elseif e == "MERCHANT_SHOW" then ns.merchantOpen = true; ExportMerchant()
  elseif e == "MERCHANT_CLOSED" then ns.merchantOpen = false
  elseif e == "BANKFRAME_OPENED" then SnapshotBank()
  elseif e == "TRADE_SKILL_SHOW" or e == "TRADE_SKILL_LIST_UPDATE" or e == "TRADE_SKILL_DATA_SOURCE_CHANGED" then
    ns.tradeOpen = true
    if tradeTimer then tradeTimer:Cancel() end
    tradeTimer = C_Timer.NewTimer(1, function() pcall(ExportTrade) ns.Refresh() end)
  elseif e == "TRADE_SKILL_CLOSE" then ns.tradeOpen = false
  elseif e == "TRAINER_CLOSED" then ns.trainerOpen = false
  elseif e == "QUEST_DETAIL" or e == "QUEST_ACCEPTED" or e == "QUEST_TURNED_IN" or e == "QUEST_COMPLETE" then
    if ns.WritQuest then local ok, err = pcall(ns.WritQuest, e, a1, a2, a3); if not ok then Log("writ quest error: " .. tostring(err)) end end
  elseif e == "TRAINER_SHOW" or e == "TRAINER_UPDATE" then
    ns.trainerOpen = true
    if trainerTimer then trainerTimer:Cancel() end
    trainerTimer = C_Timer.NewTimer(0.5, function() pcall(ExportTrainer) end)
  end
  ns.Refresh()
end)

C_Timer.NewTicker(1, function()
  for _, k in ipairs(ORDER) do if WIN[k].f:IsShown() then ns.Refresh() return end end
end)

---------------------------------------------------------------- slash

---------------------------------------------------------------- Herbs window: live herb prices vs their usual daily pattern
-- Ingredients of your Workhorse products (not vendor items). Live price = cheapest 20 units from your latest
-- search (the "Search herbs" button, or every 3 min while the AH is open). Stats from Market.lua (hourly API data).
do
  table.insert(ORDER, "herbs")
  WIN_NAME.herbs = "Herbs"
  DEFAULT_POS.herbs = { "CENTER", "CENTER", 340, 160 }
  ns.HERB_COLS = {
    { k = "name", x = 26, w = 118, h = "Herb" },
    { k = "live", x = 146, w = 56, j = "RIGHT", h = "Live" },
    { k = "ev", x = 204, w = 56, j = "RIGHT", h = "Evening" },
    { k = "lo", x = 262, w = 56, j = "RIGHT", h = "48h low" },
    { k = "med", x = 320, w = 56, j = "RIGHT", h = "Median" },
    { k = "need", x = 378, w = 40, j = "RIGHT", h = "Need" },
    { k = "uses", x = 424, w = 76, h = "For" },
    { k = "tag", x = 504, w = 64, h = "" },
  }
  function ns.HerbIds()
    local R = PLRules()
    local prod, ids, seen = {}, {}, {}
    for _, id in ipairs(R.work or {}) do prod[id] = true end
    for _, pr in pairs(CharDB().recipes or {}) do
      for _, r in pairs(pr.list or {}) do
        if r.learned and r.out and prod[r.out] then
          for j = 1, #(r.reag or {}), 2 do
            local id = r.reag[j]
            if not seen[id] and not R.vendorOK[id] and not prod[id] and id ~= 279970 then seen[id] = true; ids[#ids + 1] = id end
          end
        end
      end
    end
    table.sort(ids, function(a, b) return ItemName(a) < ItemName(b) end)
    return ids
  end
  -- price you would pay per unit for the cheapest n units (others' listings), from a search up to maxAge old
  function ns.HerbLive(id, n, maxAge)
    local s = ns.searchCache and ns.searchCache[id]
    if not (s and s.rows and not s.pending and (GetTime() - (s.time or 0)) < (maxAge or 900)) then return nil end
    local got, last = 0, nil
    for _, r in ipairs(s.rows) do
      local o = ns.Others(r)
      if o > 0 and r.unit then got = got + o; last = r.unit; if got >= n then break end end
    end
    return last, math.floor((GetTime() - s.time) / 60)
  end
  -- units of this herb your products would use in the next 24h (your share of sales, minus your stock)
  local function Short(n) return (n:gsub("^Elixir of ", ""):gsub("^Savory ", ""):gsub("^Minor ", ""):gsub(" Elixir$", ""):gsub(" Potion$", " Pot"):gsub("^Greater Healing", "Gr. Healing"):gsub("^Giant Clam ", "")) end
  function ns.HerbNeed(id)
    local R = PLRules()
    local need = 0
    local by = {}
    for _, pid in ipairs(R.work or {}) do
      for _, pr in pairs(CharDB().recipes or {}) do
        for _, r in pairs(pr.list or {}) do
          if r.learned and r.out == pid then
            local k
            for j = 1, #(r.reag or {}), 2 do if r.reag[j] == id then k = r.reag[j + 1] end end
            local mk = Mkt(pid)
            if k then
              local n = 0
              if mk and mk.v and not (mk.tr and mk.tr < (R.minTrend or -0.2)) then
                local c = ns.Capture(pid)
                local U = (ns.ListedByMe and ns.ListedByMe(pid) or 0) + ns.Owned(pid)
                local own = ns.OurDaily(pid)
                local units = math.max(0, (own >= 10 and own or c * mk.v) - U)
                n = units / ((r.outMin or 1) + (r.outMax or r.outMin or 1)) * 2 * k
              end
              need = need + n
              by[#by + 1] = { pid = pid, name = ItemName(pid), short = Short(ItemName(pid)), n = math.ceil(n), k = k }
            end
          end
        end
      end
    end
    return math.max(0, math.ceil(need - ns.Owned(id))), by
  end
  local function hourLocal(utc) local off = (tonumber(date("%H")) or 0) - (tonumber(date("!%H")) or 0); return (utc + off) % 24 end
  function ns.HerbStatus(id)
    local mk = Mkt(id) or {}
    local live, age = ns.HerbLive(id, 20)
    local ref = mk.ev and mk.m and math.min(mk.ev, mk.m) or mk.ev or mk.m
    local tag, col = "-", { 0, 0, 0, 0 }
    if live and ref then
      if (mk.lo and live <= mk.lo * 1.05) or live <= ref * 0.92 then tag, col = "|cff33ff33BARGAIN|r", { 0.1, 0.5, 0.1, 0.30 }
      elseif live <= ref * 1.05 then tag, col = "|cff99ff99good|r", { 0.1, 0.4, 0.1, 0.12 }
      elseif live <= ref * 1.20 then tag, col = "|cffffd100fair|r", { 0, 0, 0, 0 }
      else tag, col = "|cffff5555dear|r", { 0.5, 0.1, 0.1, 0.18 } end
    elseif not live then tag = "|cff888888search|r" end
    return { live = live, age = age, ref = ref, mk = mk, tag = tag, col = col }
  end
  local function HerbPseudo(id, need, st)
    local cap = st.live and math.floor(st.live * 1.03) + 1 or (st.ref and math.floor(st.ref * 1.05)) or nil
    return { itemID = id, target = ItemCount(id) + need, maxUnit = cap, fast = true, owned = ns.Owned(id) }
  end
  function ns.FillHerbList(w)
    local ids = ns.HerbIds()
    w.st.sub = w.st.sub or {}
    for i, id in ipairs(ids) do
      local r = w.rows[i]
      if not r then
        r = CreateFrame("Frame", nil, w.content)
        r:SetSize(696, 24); r:SetPoint("TOPLEFT", 0, -(i - 1) * 25); r:EnableMouse(true)
        r.ui = {}
        r.box = ns.NumBox(r, 652, function(v) if r.id then ns.Sel().buy[r.id] = v end end)
        r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
        r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
        for _, c in ipairs(ns.HERB_COLS) do
          local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
          fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
        end
        r.btn = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.btn:SetSize(72, 20); r.btn:SetPoint("LEFT", 572, 0)
        r.btn:SetScript("OnClick", function()
          if not r.dec or not r.dec.run then return end
          ns.actWin = "herbs"; r.dec.run(); ns.Refresh(); C_Timer.After(0.3, ns.Refresh)
        end)
        local function tip()
          local id2 = r.id; if not id2 then return end
          local hs = ns.HerbStatus(id2); local mk = hs.mk
          GameTooltip:SetOwner(r, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(id2); GameTooltip:AddLine(" ")
          GameTooltip:AddLine(("Live (cheapest 20): %s%s"):format(hs.live and money(hs.live) or "not searched", hs.age and (" - " .. hs.age .. " min ago") or ""), 1, 1, 1)
          GameTooltip:AddLine(("Evening (20-24h) median %s, 48h low %s, 25%% of hours below %s, overall median %s"):format(
            mk.ev and money(mk.ev) or "?", mk.lo and money(mk.lo) or "?", mk.q25 and money(mk.q25) or "?", mk.m and money(mk.m) or "?"), 0.9, 0.9, 0.9, true)
          if mk.ph then
            local best = {}
            for h = 1, 24 do if (mk.ph[h] or 0) > 0 then best[#best + 1] = { h - 1, mk.ph[h] } end end
            table.sort(best, function(a, b) return a[2] < b[2] end)
            local parts = {}
            for k = 1, math.min(4, #best) do parts[#parts + 1] = ("%02d:00 %s"):format(hourLocal(best[k][1]), money(best[k][2])) end
            GameTooltip:AddLine("Usually cheapest at: " .. table.concat(parts, ", "), 0.6, 1, 0.6, true)
          end
          local nd, by = ns.HerbNeed(id2)
          GameTooltip:AddLine(("Need for the next 24h: %d (your share of sales of the products that use it, minus your stock and bags)"):format(nd), 0.9, 0.9, 0.9, true)
          for _, b in ipairs(by or {}) do GameTooltip:AddLine(("  %s: %d x%d per craft -> %d"):format(b.name, math.floor(b.n / math.max(1, b.k) + 0.5), b.k, b.n), 0.8, 0.8, 0.8) end
          if r.dec and r.dec.text then GameTooltip:AddLine(" "); GameTooltip:AddLine(r.dec.text, 0.7, 0.7, 0.7, true) end
          GameTooltip:Show()
        end
        r:SetScript("OnEnter", tip); r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        r.btn:SetScript("OnEnter", tip); r.btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
        w.rows[i] = r
      end
      r.id = id
      if not r.box:HasFocus() then r.box:SetText(tostring(ns.Sel().buy[id] or 0)) end
      local hs = ns.HerbStatus(id)
      local need, by = ns.HerbNeed(id)
      -- "For": one icon per product that uses this herb (hover for its name and need)
      r.uses:SetText("")
      for k = 1, 4 do
        local b = by and by[k]
        local ic = r.ui[k]
        if b and not ic then
          ic = CreateFrame("Frame", nil, r); ic:SetSize(16, 16); ic:SetPoint("LEFT", 424 + (k - 1) * 19, 0); ic:EnableMouse(true)
          ic.t = ic:CreateTexture(nil, "ARTWORK"); ic.t:SetAllPoints()
          ic:SetScript("OnEnter", function(self)
            if not self.pid then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(self.pid); GameTooltip:AddLine(" ")
            GameTooltip:AddLine(("Uses %d %s per craft; need %d for the next 24h"):format(self.k or 0, ItemName(r.id), self.n or 0), 0.9, 0.9, 0.9, true)
            GameTooltip:Show()
          end)
          ic:SetScript("OnLeave", function() GameTooltip:Hide() end)
          r.ui[k] = ic
        end
        if ic then
          if b then ic.pid, ic.k, ic.n = b.pid, b.k, b.n; ic.t:SetTexture(Icon(b.pid)); ic.t:SetDesaturated(b.n == 0); ic:Show() else ic.pid = nil; ic:Hide() end
        end
      end
      r.icon:SetTexture(Icon(id))
      local inMail = (DB.mailIn and DB.mailIn[id]) or 0
      r.name:SetText(ItemName(id) .. ((ItemCount(id) + inMail) > 0 and (" |cff888888(" .. ItemCount(id) .. (inMail > 0 and ("+" .. inMail .. " mail") or "") .. ")|r") or ""))
      r.live:SetText(hs.live and money(hs.live) or "-")
      r.ev:SetText(hs.mk.ev and money(hs.mk.ev) or "-")
      r.lo:SetText(hs.mk.lo and money(hs.mk.lo) or "-")
      r.med:SetText(hs.mk.m and money(hs.mk.m) or "-")
      r.need:SetText(need > 0 and tostring(need) or "|cff8888880|r")
      r.tag:SetText(hs.tag)
      r.bg:SetColorTexture(hs.col[1], hs.col[2], hs.col[3], hs.col[4])
      w.st.sub[id] = w.st.sub[id] or {}
      local d
      if need > 0 and hs.live then
        local ok, dd = pcall(D.buy, HerbPseudo(id, need, hs), w.st.sub[id])
        d = ok and dd or { label = "err", text = tostring(dd) }
        local q, qp, pb = ns.quote, ns.quotePending, ns.pendingBuy
        if not d.done and ((q and q.itemID ~= id) or (qp and qp.itemID ~= id) or (pb and pb.itemID ~= id)) then d = { label = "(wait)", text = "Another purchase is open." } end
        if d.done then w.st.sub[id] = {} end
      end
      r.dec = d or false
      if d and d.run then r.btn:SetText(d.label == "Search" and "Search" or (d.label or "Buy")); r.btn:Enable()
      else r.btn:SetText(need > 0 and (hs.live and (d and d.label or "-") or "search first") or "enough"); r.btn:Disable() end
      r:Show()
    end
    for i = #ids + 1, #w.rows do w.rows[i]:Hide() end
    w.content:SetHeight(math.max(10, #ids * 25))
  end
  local function HerbDecide(st)
    local ids = ns.HerbIds()
    if ns.pc and ns.pc.tag == "herbs" then
      return { label = "(searching)", text = ("Searching herbs %d/%d..."):format(ns.pc.i, #ns.pc.ids) }
    end
    if not ns.ahOpen then return { label = "(open the AH)", text = "Open the AH to see live herb prices. Stats come from the hourly API data." } end
    local n, bar = 0, 0
    for _, id in ipairs(ids) do local hs = ns.HerbStatus(id); if hs.live then n = n + 1 end; if hs.tag:find("BARGAIN") then bar = bar + 1 end end
    return { label = ("Search herbs (%d)"):format(#ids),
             text = ("%d of %d herbs priced live; %d bargains. Green = at/below the evening price or 48h low. Each Buy: quote first, you confirm next. Auto-refresh every 3 min while the AH is open%s."):format(
               n, #ids, bar, DB.ui.herbAuto == false and " (off: /fp herbauto on)" or ""),
             run = function() ns.PriceCheck(nil, ids, "herbs") end }
  end
  local w = MakeWin("herbs", function(st) return HerbDecide(st) end, "ForeverPlanHerbButton")
  local f = w.f
  f:SetSize(736, 330)
  if f.SetBackdropColor then f:SetBackdropColor(0.02, 0.07, 0.02, 0.88) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(40)
  for _, c in ipairs(ns.HERB_COLS) do
    if c.h and c.h ~= "" then
      local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
      h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
    end
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanHerbScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 78)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(696, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.skipBtn:Hide()
  local bh = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); bh:SetPoint("TOPLEFT", 6 + 656, -24); bh:SetText("Buy")
  local bp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); bp:SetSize(110, 22); bp:SetPoint("LEFT", w.doBtn, "RIGHT", 4, 0); bp:SetText("Build plan")
  bp:SetScript("OnClick", function() ns.BuildManualPlan() end)
  local fs = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); fs:SetSize(90, 22); fs:SetPoint("LEFT", bp, "RIGHT", 4, 0); fs:SetText("Fill = need")
  fs:SetScript("OnClick", function() for _, id in ipairs(ns.HerbIds()) do ns.Sel().buy[id] = ns.HerbNeed(id) end; ns.Refresh() end)
  -- read-only auto refresh: searches herb prices every 3 min while this window is open and the AH is open
  C_Timer.NewTicker(180, function()
    if not DB or DB.ui.herbAuto == false or not ns.ahOpen or not f:IsShown() then return end
    if ns.pc or ns.quote or ns.quotePending or ns.pendingBuy or ns.scanning then return end
    for _, id in ipairs(ns.HerbIds()) do if ns.searchCache then ns.searchCache[id] = nil end end
    ns.PriceCheck(nil, ns.HerbIds(), "herbs")
  end)
end

---------------------------------------------------------------- Products window: how each Workhorse product is doing right now
do
  table.insert(ORDER, "prod")
  WIN_NAME.prod = "Products"
  DEFAULT_POS.prod = { "CENTER", "CENTER", -340, 160 }
  ns.PROD_COLS = {
    { k = "name", x = 26, w = 112, h = "Product" },
    { k = "live", x = 140, w = 50, j = "RIGHT", h = "Sell at" },
    { k = "cost", x = 192, w = 48, j = "RIGHT", h = "Cost" },
    { k = "margin", x = 242, w = 64, j = "RIGHT", h = "Margin" },
    { k = "sold", x = 308, w = 40, j = "RIGHT", h = "You 2h" },
    { k = "avg", x = 350, w = 50, j = "RIGHT", h = "@ avg" },
    { k = "mkt", x = 402, w = 40, j = "RIGHT", h = "Mkt/h" },
    { k = "stock", x = 444, w = 48, j = "RIGHT", h = "Stock" },
    { k = "ahead", x = 494, w = 44, j = "RIGHT", h = "Ahead" },
    { k = "tag", x = 544, w = 74, h = "" },
    { k = "relist", x = 620, w = 104, h = "Relist" },
    { k = "sug", x = 770, w = 34, j = "LEFT", h = "" },
  }
  local function RecipeFor(pid)
    for prof, pr in pairs(CharDB().recipes or {}) do
      for sid, r in pairs(pr.list or {}) do if r.learned and r.out == pid then return r, prof, tonumber(sid) end end
    end
  end
  ns.RecipeFor = RecipeFor
  local function RecipeAny(pid)
    local r, prof, sid = RecipeFor(pid)
    if r then return r, prof, sid end
    for prof2, pr in pairs(CharDB().recipes or {}) do
      for sid2, r2 in pairs(pr.list or {}) do if r2.out == pid and r2.reag then return r2, prof2, tonumber(sid2), true end end
    end
  end
  function ns.Sel() DB.ui.sel = DB.ui.sel or { make = {}, buy = {} }; return DB.ui.sel end
  -- suggested batch (same rules as the old planner: 8h of your sales, restock below 4h, test batch for unproven)
  function ns.SuggestMake(pid)
    local R = PLRules()
    local x = ns.ProdInfo(pid)
    if x.unlearned then return 0 end
    if not x.net or x.net < (R.minNet or 50) then return 0 end
    local mk = Mkt(pid)
    if mk and mk.tr and mk.tr < (R.minTrend or -0.2) then return 0 end
    local c, ci = Capture(pid, R)
    local S = SalesAhead(pid, R.stockHours or 8)
    local Sr = SalesAhead(pid, R.reorderHours or 4)
    if not S then return 0 end
    -- expected YOUR sales: your last-24h sales spread over the day like the market's hourly pattern;
    -- without enough own sales, fall back to share x market (the market count includes cancels, so it is high)
    local own = ns.OurDaily(pid)
    local function yours(Sx) if own >= 10 and mk and mk.v and mk.v > 0 then return own * Sx / mk.v end; return c * Sx end
    local U = x.listed + ns.Owned(pid)
    if U > 0 and Sr and U >= math.floor(yours(Sr)) then return 0 end
    local cap = math.min(math.floor(yours(S)) - U, R.maxBatch or 100)
    local hist = ci and ci.prior
    if not (hist and (hist.n or 0) >= (R.provenBatches or 2) and (hist.sold or 0) >= (R.provenSold or 40)) then cap = math.min(cap, R.testBatch or 20) end
    return math.max(0, cap)
  end
  local function NumBox(parent, x, onChange)
    local b = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    b:SetSize(34, 18); b:SetPoint("LEFT", x + 4, 0); b:SetAutoFocus(false)
    if b.SetNumeric then b:SetNumeric(true) end
    if b.SetMaxLetters then b:SetMaxLetters(4) end
    b:SetScript("OnTextChanged", function(self, user) if user then onChange(tonumber(self:GetText()) or 0) end end)
    b:SetScript("OnEnterPressed", function(self) self:ClearFocus(); ns.Refresh() end)
    b:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return b
  end
  ns.NumBox = NumBox
  local function OurMin(pid)
    local o = DB.owned[CharKey()]; local m
    for _, a in ipairs((o and o.list) or {}) do if a.id == pid and (a.st or 0) == 0 and a.b and a.b > 0 then local u = ns.OwnU(a); if not m or u < m then m = u end end end
    return m
  end
  -- Build a plan from your picks: Products "Make" (crafts + the ingredients they need) and Herbs "Buy" (extra stock)
  function ns.BuildManualPlan()
    local R = PLRules()
    local sel = ns.Sel()
    local need, extra, crafts = {}, {}, {}
    for pid, units in pairs(sel.make) do
      if (units or 0) > 0 then
        local r, prof, rid = RecipeFor(pid)
        if not r then P(("%s: recipe not learned yet (learn it, open the profession window, then Build plan again) - skipped"):format(ItemName(pid))) end
        if r then
          local per = ((r.outMin or 1) + (r.outMax or r.outMin or 1)) / 2
          local n = math.ceil(units / per)
          for j = 1, #(r.reag or {}), 2 do need[r.reag[j]] = (need[r.reag[j]] or 0) + n * r.reag[j + 1] end
          crafts[#crafts + 1] = { pid = pid, r = r, prof = prof, rid = rid, n = n, units = math.floor(n * per) }
        end
      end
    end
    for id, n in pairs(sel.buy) do if (n or 0) > 0 then extra[id] = n end end
    local steps, rows, spend, profit = {}, {}, 0, 0
    local ahBuys, vend = {}, {}
    local ids = {}
    for id in pairs(need) do ids[#ids + 1] = id end
    for id in pairs(extra) do if not need[id] then ids[#ids + 1] = id end end
    table.sort(ids, function(a, b) return ItemName(a) < ItemName(b) end)
    for _, id in ipairs(ids) do
      local target = (need[id] or 0) + (extra[id] or 0)
      local short = target - ns.Owned(id)
      if short > 0 then
        -- a vendor item (seen at a merchant with unlimited stock) is bought there whenever the AH is not cheaper
        local vp = DB.vendor[id] and not (DB.vendorAt and DB.vendorAt[id] and (DB.vendorAt[id].avail or -1) ~= -1) and DB.vendor[id] or nil
        local ahAvg = (not R.vendorOK[id]) and vp and LadderCost(id, 0, short) or nil
        if (R.vendorOK[id] and DB.vendor[id]) or (vp and (not ahAvg or ahAvg >= vp)) then
          vend[#vend + 1] = { type = "vendor", itemID = id, target = target, where = "Buy at " .. ((DB.vendorAt and DB.vendorAt[id] and DB.vendorAt[id].npc) or "a vendor that sells it") }
          spend = spend + DB.vendor[id] * short
          rows[#rows + 1] = { kind = "vendor", id = id, n = short, price = DB.vendor[id], total = DB.vendor[id] * short, tags = { "vendor" }, tip = { "Vendor item" } }
        else
          local avg, last = LadderCost(id, 0, short)
          local m = MedianOf(id)
          local maxU = last and (math.ceil(last * 1.05) + 1) or (m and math.floor(m * 1.1)) or nil
          if vp and maxU and maxU >= vp then maxU = vp - 1 end   -- never pay the AH more than the vendor asks
          ahBuys[#ahBuys + 1] = { type = "buy", itemID = id, target = target, maxUnit = maxU, fast = true }
          spend = spend + (avg or (m or 0)) * short
          rows[#rows + 1] = { kind = "buy", id = id, n = short, price = avg or m, total = (avg or m or 0) * short, tags = { "AH buy" },
                              tip = { avg and ("Average %s, dearest %s, limit %s"):format(money(math.floor(avg)), money(math.floor(last)), money(maxU)) or "Not enough listed: limit at 110% of median",
                                      need[id] and ("For crafts: %d%s"):format(need[id], extra[id] and (", plus %d extra stock"):format(extra[id]) or "") or ("Extra stock: %d"):format(extra[id] or 0) } }
        end
      end
    end
    for _, b in ipairs(ahBuys) do steps[#steps + 1] = b end
    local anyCamp = false
    for _, c in ipairs(crafts) do if R.needsCamp[c.rid] then anyCamp = true end end
    if anyCamp and ItemCount(279970) == 0 then
      steps[#steps + 1] = { type = "buy", itemID = 279970, target = 1, maxUnit = 1300 }
      rows[#rows + 1] = { kind = "buy", id = 279970, n = 1, price = 1000, total = 1000, tags = { "AH buy", "camp" }, tip = { "Fermenter for Shadow Oil" } }
      spend = spend + 1000
    end
    if #ahBuys > 0 or anyCamp then steps[#steps + 1] = { type = "note", text = "Mailbox: collect everything. Press." } end
    for _, v in ipairs(vend) do steps[#steps + 1] = v end
    local function place(c) return R.needsCamp[c.rid] and 2 or (c.prof == "Cooking" and 1 or 0) end
    table.sort(crafts, function(a, b) return place(a) < place(b) end)
    local fire, camp = false, false
    for _, c in ipairs(crafts) do
      if place(c) == 1 and not fire then steps[#steps + 1] = { type = "note", text = "Cooking needs a fire: the Pig and Whistle kitchen in Old Town, or a Basic Campfire Kit. Press." }; fire = true end
      if place(c) == 2 and not camp then steps[#steps + 1] = { type = "note", text = "Camp (outside the city): Basic Campfire Kit, then the Fermenter next to it. Craft here. Press." }; camp = true end
      steps[#steps + 1] = { type = "craft", prof = c.prof, recipeID = c.rid, itemID = c.pid, qty = c.units }
    end
    if #crafts > 0 then steps[#steps + 1] = { type = "note", text = "Back to the AH. Press." } end
    for _, c in ipairs(crafts) do
      local x = ns.ProdInfo(c.pid)
      local fl = math.floor((MedianOf(c.pid) or x.sell or 1) * R.floorPct)
      if x.cost then fl = math.max(fl, math.ceil(x.cost / 0.95 * 1.05)) end
      steps[#steps + 1] = { type = "post", itemID = c.pid, lot = (R.lot and R.lot > 0) and R.lot or nil, keep = (not (R.lot and R.lot > 0)) and 0 or nil, minUnit = fl }
      local p = (x.net or 0) * c.units
      profit = profit + p
      rows[#rows + 1] = { kind = "make", id = c.pid, n = c.units, price = x.sell, total = p, tags = { c.prof },
                          tip = { ("%d crafts. Posts at %s (matching the cheapest), cost %s each, net %s each; floor %s"):format(c.n, x.sell and money(x.sell) or "?", x.cost and money(math.floor(x.cost)) or "?", x.net and money(math.floor(x.net)) or "?", money(fl)) } }
    end
    if #steps == 0 then P("nothing selected: type quantities in Products (Make) or Herbs (Buy)"); return end
    steps[#steps + 1] = { type = "note", text = "Done. Pick the next batch in Products / Herbs." }
    DB.proposal = { id = "manual-" .. date("%m%d-%H%M%S"), title = ("manual %s: %d crafts, %d buys"):format(date("%H:%M"), #crafts, #ahBuys + #vend),
                    gold = GetMoney(), budget = GetMoney(), spend = spend, profit = profit, made = time(), manual = true,
                    note = "Your picks from Products and Herbs. Prices: live where searched in the last 10 min, otherwise the last full scan." .. (spend > GetMoney() and "  |cffff5555More than your gold!|r" or ""),
                    rows = rows, skipped = {}, steps = steps }
    Log(("manual plan %s: %d steps, spend %d, profit %d"):format(DB.proposal.id, #steps, math.floor(spend), math.floor(profit)))
    ns.ShowProposal()
  end
  -- deposit per unit: measured at your last post, else from sale mails (they report the deposit returned)
  function ns.DepUnit(id)
    local d = DB.dep and DB.dep[id]
    if d and d.u then return d.u, "posted" end
    local nm, tot, n = ItemName(id), 0, 0
    for _, m in ipairs(DB.sales or {}) do
      if (m.item == nm) and m.dep and m.dep > 0 then
        local q = tonumber((m.subj or ""):match("%((%d+)%)$")) or 1
        tot, n = tot + m.dep, n + q
      end
    end
    if n > 0 then return tot / n, "mails" end
  end
  -- deposits lost since t0: expired and cancelled auction mails x deposit per unit
  function ns.DepositLosses(t0)
    local byName = {}
    for id, m in pairs(DB.items) do if m.n then byName[m.n] = id end end
    local tot, exp, can, per = 0, 0, 0, {}
    local seen = {}
    for _, m in ipairs(DB.sales or {}) do
      local subj = m.subj or ""
      local kind = subj:match("^Auction (expired)") or subj:match("^Auction (cancelled)")
      if kind and m.t and m.t >= t0 and (m.char == nil or m.char == CharKey()) then
        local key = subj .. "|" .. math.floor(m.t / 300)
        if not seen[key] then
          seen[key] = true
          local name = subj:match("^Auction %a+: (.-) %(%d+%)$") or subj:match("^Auction %a+: (.+)$")
          local q = tonumber(subj:match("%((%d+)%)$")) or 1
          local id = name and byName[name]
          local u = id and ns.DepUnit(id) or 0
          local lost = q * u
          tot = tot + lost
          if kind == "expired" then exp = exp + q else can = can + q end
          if id then per[id] = (per[id] or 0) + lost end
        end
      end
    end
    return tot, exp, can, per
  end
  -- relist advice per product: compare the cheaper queue ahead of each of your listings with its time left
  function ns.RelistAdvice(pid, L, x)
    local R = PLRules()
    local o = DB.owned[CharKey()]
    local mk = Mkt(pid)
    local perH = mk and mk.h and math.max(1, mk.h[math.floor(UtcHour()) + 1] or 0) or (mk and mk.v and math.max(1, mk.v / 24)) or 1
    local dep = ns.DepUnit(pid) or 0
    local fl = MedianOf(pid) and math.floor(MedianOf(pid) * R.floorPct) or 0
    local stuckQ, stuckDep, waitQ, waitH = 0, 0, 0, 0
    for _, a in ipairs((o and o.list) or {}) do
      if a.id == pid and (a.st or 0) == 0 and a.b then
        local ahead = 0
        local au = ns.OwnU(a)
        for _, e in ipairs(L) do if e[1] < au then ahead = ahead + e[2] end end
        local hrs = ahead / perH
        local left = (a.tl or 0) / 3600
        if ahead > (R.lot or 20) then
          if hrs > left * 0.8 then stuckQ = stuckQ + (a.q or 0); stuckDep = stuckDep + (a.q or 0) * dep
          else waitQ = waitQ + (a.q or 0); waitH = math.max(waitH, hrs) end
        end
      end
    end
    if stuckQ > 0 then
      if x.sell and x.sell < fl then
        return ("|cffaaaaaahold %d|r"):format(stuckQ), ("%d stuck, but the market (%s) is below your floor %s: let them expire, relist later"):format(stuckQ, money(x.sell), money(fl))
      end
      return ("|cffff9933repost %d -%s|r"):format(stuckQ, money(math.floor(stuckDep))),
        ("Cancel %d (they won't sell before expiring: cheaper queue longer than their time left) and repost at %s in lots of %d. You give up %s of deposits (%s each); the new deposit is returned if they sell."):format(
          stuckQ, x.sell and money(x.sell) or "1c under", R.lot or 20, money(math.floor(stuckDep)), money(math.floor(dep)))
    elseif waitQ > 0 then
      return ("|cffffd100wait ~%dh|r"):format(math.max(1, math.floor(waitH + 0.5))), ("%d behind a cheaper queue that should clear in ~%dh, before they expire: keep them"):format(waitQ, math.floor(waitH + 0.5))
    end
    return "|cff66ff66ok|r", "Nothing stuck"
  end
  function ns.ProdInfo(pid)
    local R = PLRules()
    local x = { id = pid }
    local L, src, age = Ladder(pid)
    x.src, x.age = src, age
    -- old full-scan prices are not today's market: flag them instead of showing them as live
    x.stale = (src ~= "live") and (not age or age > 900)
    x.cheapest = L[1] and L[1][1]
    local got = 0
    for _, e in ipairs(L) do got = got + e[2]; if got >= 5 then x.level = e[1]; break end end
    x.level = x.level or x.cheapest
    x.sell = x.level and math.max(1, math.floor(x.level) - (R.matchPrice ~= false and 0 or 1))
    local r, _, _, unlearned = RecipeAny(pid)
    x.unlearned = unlearned
    if r then
      local per = ((r.outMin or 1) + (r.outMax or r.outMin or 1)) / 2
      -- 0.62.0: ingredients priced for the batch you would make (the Make box, else the suggested batch, else 1),
      -- like the Builder. Before, always 20 crafts deep, so it disagreed with the Builder's 1-flask cost.
      local want = math.floor(tonumber(ns.Sel().make[pid]) or 0)
      if want <= 0 then want = (ns.prodSug and ns.prodSug[pid]) or 0 end
      local nC = math.max(1, math.ceil(math.max(1, want) / per))
      x.costN = nC
      local cost, ok = 0, true
      for j = 1, #(r.reag or {}), 2 do
        local id, k = r.reag[j], r.reag[j + 1]
        local lc = LadderCost(id, 0, k * nC)
        local v = DB.vendor[id]
        local u = lc or v
        if v and u and v < u then u = v end   -- vendor items: the cheaper of vendor and AH (as the Builder does)
        if not u then ok = false; break end
        cost = cost + u * k
      end
      if ok then x.cost = cost / per end
    end
    if x.sell and x.cost then x.net = x.sell * 0.95 - x.cost; x.pct = x.net / x.cost end
    local nm = ItemName(pid)
    local s2 = ns.SoldSince(time() - 7200)
    local m = s2[nm] or (DB.items[pid] and s2[DB.items[pid].n or ""])
    x.sold2 = m and m.n or 0
    x.avg2 = (m and m.n > 0) and math.floor(m.net / 0.95 / m.n) or nil
    local mk = Mkt(pid)
    x.mkth = mk and mk.h and mk.h[math.floor(UtcHour()) + 1] or (mk and mk.v and mk.v / 24)
    x.mktlo = x.mkth and mk and mk.vl and mk.v and mk.v > 0 and x.mkth * mk.vl / mk.v or nil
    x.own24 = ns.OurDaily(pid)
    x.listed = ns.ListedByMe(pid); x.bags = ItemCount(pid)
    local mine = OurMin(pid)
    x.ourMin = mine
    if mine then
      local a, tie = 0, 0
      for _, e in ipairs(L) do if e[1] < mine then a = a + e[2] elseif e[1] == mine then tie = tie + e[2] end end
      x.ahead, x.tie = a, tie
      -- newest-first: others who matched your price after you sell before you; earlier ones sell after you
      local pt = DB.postTie and DB.postTie[pid]
      if src == "live" and pt and pt.p == mine then x.behind = ns.Behind(pid) end
      -- your listings, cheapest first: qty, price, hours left, units ahead of each
      x.mineList = {}
      local o = DB.owned[CharKey()]
      for _, au in ipairs((o and o.list) or {}) do
        if au.id == pid and (au.st or 0) == 0 and au.b then
          local ah = 0
          local uu = ns.OwnU(au)
          for _, e in ipairs(L) do if e[1] < uu then ah = ah + e[2] end end
          x.mineList[#x.mineList + 1] = { q = au.q or 0, b = uu, h = (au.tl or 0) / 3600, ahead = ah }
        end
      end
      table.sort(x.mineList, function(a2, b2) return a2.b < b2.b end)
      local fq = 0
      for _, m in ipairs(x.mineList) do if m.b == mine then fq = fq + m.q end end
      x.frontQ = fq
    end
    x.tr = mk and mk.tr
    x.relist, x.relistTip = ns.RelistAdvice(pid, L, x)
    if x.unlearned then x.tag, x.col = "|cffff9933NOT LEARNED|r", { 0.3, 0.2, 0, 0.15 }
    elseif x.net and x.net < 0 then x.tag, x.col = "|cffff5555LOSS|r", { 0.5, 0.1, 0.1, 0.20 }
    elseif x.listed == 0 and x.bags == 0 then x.tag, x.col = "|cffffd100OUT of stock|r", { 0.5, 0.4, 0, 0.15 }
    elseif x.ahead and x.ahead > (R.lot or 20) and x.listed > 0 then x.tag, x.col = ("|cffff9933UNDERCUT|r"), { 0.5, 0.25, 0, 0.15 }
    elseif x.listed > 0 and ((x.behind or 0) > 0 or (x.ahead or 0) > 0) and x.bags > 0 then x.tag, x.col = "|cffff9933REPOST|r", { 0.5, 0.3, 0, 0.15 }
    elseif x.sold2 > 0 then x.tag, x.col = "|cff33ff33SELLING|r", { 0.1, 0.5, 0.1, 0.20 }
    elseif x.listed > 0 then x.tag, x.col = "|cff99ff99at front|r", { 0, 0, 0, 0 }
    else x.tag, x.col = "|cff88ccffin bags|r", { 0, 0, 0, 0 } end
    return x
  end
  function ns.FillProdList(w)
    local ids = PLRules().work or {}
    for i, pid in ipairs(ids) do
      local r = w.rows[i]
      if not r then
        r = CreateFrame("Frame", nil, w.content)
        r:SetSize(806, 24); r:SetPoint("TOPLEFT", 0, -(i - 1) * 25); r:EnableMouse(true)
        r.box = NumBox(r, 728, function(v) if r.pid then ns.Sel().make[r.pid] = v end end)
        r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
        r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
        for _, c in ipairs(ns.PROD_COLS) do
          local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
          fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
        end
        r:SetScript("OnEnter", function(self)
          local x = ns.ProdInfo(self.pid)
          GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(self.pid); GameTooltip:AddLine(" ")
          local srcTxt = x.src == "live" and ("live search %d min ago"):format(math.floor((x.age or 0) / 60))
            or (x.age and ("full scan %s ago"):format(x.age >= 3600 and ("%.1fh"):format(x.age / 3600) or (math.floor(x.age / 60) .. " min")) or "no data")
          GameTooltip:AddLine(("Cheapest other listing %s (%s); first price level with 5+ units %s; you would post at %s"):format(x.cheapest and money(x.cheapest) or "?", srcTxt, x.level and money(x.level) or "?", x.sell and money(x.sell) or "?"), 1, 1, 1, true)
          if x.stale then GameTooltip:AddLine("|cffff9933Old prices (grey with ?): the market has moved since. Searching refreshes them (auto every 3 min while this window and the AH are open).|r", 1, 1, 1, true) end
          if x.cost then GameTooltip:AddLine(("Ingredients now %s per unit, priced for %d craft%s (the Make box, else the suggested batch; cheapest listings for that many, vendor items at the cheaper of vendor and AH)"):format(money(math.floor(x.cost)), x.costN or 1, (x.costN or 1) == 1 and "" or "s"), 0.9, 0.9, 0.9, true) end
          if x.net then GameTooltip:AddLine(("After the 5%% cut: %s%s each (%d%%)"):format(x.net >= 0 and "+" or "-", money(math.floor(math.abs(x.net))), math.floor(x.pct * 100)), 0.9, 0.9, 0.9) end
          GameTooltip:AddLine(("Your sales, last 2h: %d%s (from sale mails; they arrive ~1h after the sale)"):format(x.sold2, x.avg2 and (" at about " .. money(x.avg2)) or ""), 0.9, 0.9, 0.9, true)
          GameTooltip:AddLine(("Market at this hour: %d-%d sold/h. The low number is certain (units bought out of listings that stayed up); the high one also counts whole listings that vanished, which includes cancels from undercut wars."):format(math.floor(x.mktlo or 0), math.floor(x.mkth or 0)), 0.9, 0.9, 0.9, true)
          GameTooltip:AddLine(("You sold %d in the last 24h - this is what sizing uses when it is 10 or more"):format(x.own24 or 0), 0.6, 1, 0.6, true)
          GameTooltip:AddLine(("Your stock: %d listed, %d in bags"):format(x.listed, x.bags), 0.9, 0.9, 0.9, true)
          local fs = ns.FrontSellers(self.pid, 3)
          if fs then GameTooltip:AddLine("Cheapest levels (seller):", 0.7, 0.85, 1); GameTooltip:AddLine(fs, 0.85, 0.85, 0.85, true) end
          if x.ourMin then
            local pos = (x.ahead == 0 and (x.tie or 0) == 0) and "|cff33ff33you are on top (cheapest, nobody at your price)|r"
              or (x.ahead == 0 and x.behind == 0 and ("|cff33ff33you are first: %d others at %s were posted before you, and the newest sells first|r"):format(x.tie, money(x.ourMin)))
              or (x.ahead == 0 and (x.behind or 0) > 0 and ("|cffff9933%d units matched your price after you and sell first: post your next lot (same price) to jump back in front|r"):format(x.behind))
              or (x.ahead == 0 and ("|cffffd100tied: %d other units at your price %s (posting order unknown: post through the addon or any AH window with this addon loaded)|r"):format(x.tie, money(x.ourMin)))
              or ("|cffff9933%d cheaper units ahead of you|r"):format(x.ahead)
            GameTooltip:AddLine(("Front stack: %d at %s - %s"):format(x.frontQ or 0, money(x.ourMin), pos), 1, 1, 1, true)
          end
          for _, m in ipairs(x.mineList or {}) do
            GameTooltip:AddLine(("  %d @ %s, %.0fh left, %s"):format(m.q, money(m.b), m.h, m.ahead == 0 and "front" or (m.ahead .. " ahead")), 0.8, 0.8, 0.8)
          end
          if x.tr then GameTooltip:AddLine(("Price trend: %+d%% a day vs the same hours yesterday"):format(math.floor(x.tr * 100)), 0.8, 0.8, 0.8) end
          local du, dsrc = ns.DepUnit(self.pid)
          GameTooltip:AddLine(("Deposit: %s each (%s)"):format(du and money(math.floor(du + 0.5)) or "?", dsrc == "posted" and "measured at your last post" or (dsrc and "from your sale mails" or "unknown")), 0.8, 0.8, 0.8)
          local _, _, _, per = ns.DepositLosses(ns.TodayStart())
          if per[self.pid] then GameTooltip:AddLine(("Deposits lost today (expired/cancelled): %s"):format(money(math.floor(per[self.pid]))), 1, 0.6, 0.3) end
          if x.relistTip then GameTooltip:AddLine("Relist: " .. x.relistTip, 1, 0.85, 0.4, true) end
          GameTooltip:Show()
        end)
        r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        w.rows[i] = r
      end
      r.pid = pid
      local x = ns.ProdInfo(pid)
      r.icon:SetTexture(Icon(pid))
      r.name:SetText(ItemName(pid))
      local small = x.cheapest and x.level and x.cheapest < x.level   -- 1-4 cheaper units below the level we price at
      r.live:SetText(x.sell and (x.stale and ("|cff888888" .. money(x.sell) .. "?|r") or (money(x.sell) .. (small and "|cffffd100*|r" or ""))) or "-")
      r.cost:SetText(x.cost and money(math.floor(x.cost)) or "-")
      r.margin:SetText(x.net and (("%s%s %d%%"):format(x.stale and "|cff888888" .. (x.net >= 0 and "+" or "-") or (x.net >= 0 and "|cff66ff66+" or "|cffff5555-"), money(math.floor(math.abs(x.net))), math.floor(x.pct * 100)) .. (x.stale and "?" or "") .. "|r") or "-")
      r.sold:SetText(x.sold2 > 0 and tostring(x.sold2) or "|cff8888880|r")
      r.avg:SetText(x.avg2 and money(x.avg2) or "-")
      r.mkt:SetText(x.mkth and (x.mktlo and ("%d-%d"):format(math.floor(x.mktlo), math.floor(x.mkth)) or tostring(math.floor(x.mkth))) or "-")
      r.stock:SetText(("%d+%d"):format(x.listed, x.bags))
      if x.ahead == nil then r.ahead:SetText("-")
      elseif x.ahead == 0 and ((x.tie or 0) == 0 or x.behind == 0) then r.ahead:SetText("|cff33ff33top|r")
      elseif x.ahead == 0 and (x.behind or 0) > 0 then r.ahead:SetText("|cffff9933behind " .. x.behind .. "|r")
      elseif x.ahead == 0 then r.ahead:SetText("|cffffd100tie " .. x.tie .. "|r")
      else r.ahead:SetText(tostring(x.ahead)) end
      r.tag:SetText(x.tag)
      r.relist:SetText(x.relist or "-")
      local sug = ns.SuggestMake(pid)
      ns.prodSug = ns.prodSug or {}; ns.prodSug[pid] = sug
      r.sug:SetText(sug > 0 and ("|cff888888(" .. sug .. ")|r") or "")
      if not r.box:HasFocus() then r.box:SetText(tostring(ns.Sel().make[pid] or 0)) end
      r.bg:SetColorTexture(x.col[1], x.col[2], x.col[3], x.col[4])
      r:Show()
    end
    for i = #ids + 1, #w.rows do w.rows[i]:Hide() end
    w.content:SetHeight(math.max(10, #ids * 25))
  end
  local function ProdDecide(st)
    if ns.pc and ns.pc.tag == "prod" then return { label = "(searching)", text = ("Searching %d/%d..."):format(ns.pc.i, #ns.pc.ids) } end
    local t = ns.TodayLine()
    local lost, ne, nc = ns.DepositLosses(ns.TodayStart())
    t = t .. ("   |cffff9933Deposits lost today: %s|r (%d expired, %d cancelled)"):format(money(math.floor(lost)), ne, nc)
    if not ns.ahOpen then return { label = "(open the AH)", text = t .. "\nPrices from your last full scan; open the AH for live prices." } end
    local oldest
    for _, id in ipairs(PLRules().work or {}) do
      local sc = ns.searchCache and ns.searchCache[id]
      local age = (sc and sc.rows and not sc.pending) and (GetTime() - (sc.time or 0)) or nil
      if not age then oldest = nil; break end
      oldest = math.max(oldest or 0, age)
    end
    t = t .. (oldest and ("   |cff66ff66Prices live (oldest %ds)|r"):format(math.floor(oldest)) or "   |cffff9933Prices: searching... (grey ? = old scan)|r")
    return { label = "Search products", text = t .. "\nSell at = the first price level with 5+ units from others (matched: the newest listing at a price sells first). Cost = ingredients at today's prices. Stock = listed + bags. Ahead = cheaper units in front of your cheapest listing. Hover a row for details.",
             run = function() ns.PriceCheck(nil, ns.WorkIds(), "prod") end }
  end
  local w = MakeWin("prod", function(st) return ProdDecide(st) end, "ForeverPlanProdButton")
  local f = w.f
  f:SetSize(846, 300)
  if f.SetBackdropColor then f:SetBackdropColor(0.03, 0.03, 0.08, 0.88) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(44)
  for _, c in ipairs(ns.PROD_COLS) do
    if c.h and c.h ~= "" then
      local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
      h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
    end
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanProdScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 82)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(806, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.skipBtn:Hide()
  local mh = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); mh:SetPoint("TOPLEFT", 6 + 732, -24); mh:SetText("Make (sugg.)")
  -- read-only auto refresh while this window and the AH are open:
  -- your products are re-searched every 60s (starts within 10s of opening the AH), ingredients every 3 min
  local PROD_AGE, ING_AGE = 60, 180
  local function StaleIds()
    local prod, list = {}, {}
    for _, id in ipairs(PLRules().work or {}) do prod[id] = true end
    for _, id in ipairs(ns.WorkIds()) do
      local s = ns.searchCache and ns.searchCache[id]
      local age = (s and s.rows and not s.pending) and (GetTime() - (s.time or 0)) or 1e9
      if age >= (prod[id] and PROD_AGE or ING_AGE) then list[#list + 1] = id end
    end
    return list
  end
  C_Timer.NewTicker(10, function()
    if not DB or DB.ui.prodAuto == false or not ns.ahOpen or not f:IsShown() then return end
    if ns.pc or ns.quote or ns.quotePending or ns.pendingBuy or ns.scanning then return end
    local ids = StaleIds()
    if #ids > 0 then ns.PriceCheck(nil, ids, "prod", 5) end
  end)
  local bp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); bp:SetSize(110, 22); bp:SetPoint("LEFT", w.doBtn, "RIGHT", 4, 0); bp:SetText("Build plan")
  bp:SetScript("OnClick", function() ns.BuildManualPlan() end)
  local fs = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); fs:SetSize(110, 22); fs:SetPoint("LEFT", bp, "RIGHT", 4, 0); fs:SetText("Use suggested")
  fs:SetScript("OnClick", function() for _, pid in ipairs(PLRules().work or {}) do ns.Sel().make[pid] = ns.SuggestMake(pid) end; ns.Refresh() end)

  -- 0.43.9: "Choose products": a drop-down checklist of your products (Plan.lua list, ones you added, and every item
  -- your learned recipes make), with a filter box. Ticked = shown, priced and planned.
  local function IsOn(id)
    for _, x in ipairs(PLRules().work or {}) do if x == id then return true end end
    return false
  end
  local function SetOn(id, on)
    DB.prodOff = DB.prodOff or {}; DB.prodAddList = DB.prodAddList or {}
    local base = false
    for _, x in ipairs(PLRules().baseWork or {}) do if x == id then base = true end end
    if on then
      DB.prodOff[id] = nil
      if not base then
        local have = false
        for _, x in ipairs(DB.prodAddList) do if x == id then have = true end end
        if not have then DB.prodAddList[#DB.prodAddList + 1] = id end
      end
    else
      if base then DB.prodOff[id] = true end
      for i = #DB.prodAddList, 1, -1 do if DB.prodAddList[i] == id then table.remove(DB.prodAddList, i) end end
    end
    Log(("products: %s %s"):format(on and "+" or "-", ItemName(id)))
    ns.Refresh()
  end
  local function Candidates(filter)
    local R = PLRules()
    local seen, list = {}, {}
    local function add(id, src) if id and not seen[id] then seen[id] = true; list[#list + 1] = { id = id, src = src, on = IsOn(id), n = ItemName(id) } end end
    for _, id in ipairs(R.baseWork or {}) do add(id, "plan") end
    for _, id in ipairs(DB.prodAddList or {}) do add(id, "added") end
    for prof, pr in pairs(CharDB().recipes or {}) do
      for _, r in pairs(pr.list or {}) do if r.out and r.learned then add(r.out, prof) end end
    end
    local out = {}
    filter = (filter or ""):lower()
    for _, x in ipairs(list) do if filter == "" or tostring(x.n):lower():find(filter, 1, true) then out[#out + 1] = x end end
    table.sort(out, function(a, b) if a.on ~= b.on then return a.on end return tostring(a.n) < tostring(b.n) end)
    return out
  end
  local pick = CreateFrame("Frame", "ForeverPlanProdPicker", f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  pick:SetSize(320, 380); pick:SetFrameStrata("DIALOG"); pick:Hide()
  if pick.SetBackdrop then
    pick:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                       edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    pick:SetBackdropColor(0.02, 0.02, 0.06, 0.97)
  end
  local pt = pick:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); pt:SetPoint("TOPLEFT", 10, -8); pt:SetText("Products to analyse (ticked)")
  local px = CreateFrame("Button", nil, pick, "UIPanelCloseButton"); px:SetSize(20, 20); px:SetPoint("TOPRIGHT", 0, 0); px:SetScript("OnClick", function() pick:Hide() end)
  local filt = CreateFrame("EditBox", nil, pick, "InputBoxTemplate"); filt:SetSize(200, 18); filt:SetPoint("TOPLEFT", 14, -24); filt:SetAutoFocus(false)
  local fl = pick:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); fl:SetPoint("LEFT", filt, "RIGHT", 6, 0); fl:SetText("filter")
  local psf = CreateFrame("ScrollFrame", "ForeverPlanProdPickScroll", pick, "UIPanelScrollFrameTemplate")
  psf:SetPoint("TOPLEFT", 8, -48); psf:SetPoint("BOTTOMRIGHT", -28, 8)
  local pc = CreateFrame("Frame", nil, psf); pc:SetSize(280, 10); psf:SetScrollChild(pc)
  local prow = {}
  local function FillPick()
    if not pick:IsShown() then return end
    local list = Candidates(filt:GetText())
    for i, x in ipairs(list) do
      local r = prow[i]
      if not r then
        r = CreateFrame("Frame", nil, pc); r:SetSize(280, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 20)
        r.cb = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate"); r.cb:SetSize(20, 20); r.cb:SetPoint("LEFT", 0, 0)
        r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", 22, 0)
        r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.name:SetPoint("LEFT", 42, 0); r.name:SetWidth(170); r.name:SetJustifyH("LEFT"); NoWrap(r.name)
        r.src = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); r.src:SetPoint("LEFT", 214, 0); r.src:SetWidth(64); r.src:SetJustifyH("RIGHT"); NoWrap(r.src)
        r.cb:SetScript("OnClick", function(self) if r.id then SetOn(r.id, self:GetChecked() and true or false); FillPick() end end)
        prow[i] = r
      end
      r.id = x.id
      r.cb:SetChecked(x.on)
      r.icon:SetTexture(Icon(x.id))
      r.name:SetText(x.n)
      r.src:SetText(x.src == "plan" and "list" or x.src)
      r:Show()
    end
    for i = #list + 1, #prow do prow[i]:Hide() end
    pc:SetHeight(math.max(10, #list * 20))
  end
  filt:SetScript("OnTextChanged", function() FillPick() end)
  filt:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  pick:SetScript("OnShow", FillPick)
  local chooser = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); chooser:SetSize(140, 18); chooser:SetPoint("TOPRIGHT", -30, -3)
  chooser:SetText("Choose products  v")
  chooser:SetScript("OnClick", function()
    if pick:IsShown() then pick:Hide() else pick:ClearAllPoints(); pick:SetPoint("TOPRIGHT", chooser, "BOTTOMRIGHT", 0, -2); pick:Show() end
  end)
end

---------------------------------------------------------------- Writs window: Craftsman's Writs grouped by delivery zone
-- Data (customers, usual prices, sales) from Writs.lua; live prices from your searches. Each press buys ONE listing
-- (a writ or an item); bulk items (potions, ammo) take two presses: quote, then confirm.
do
  table.insert(ORDER, "writs")
  WIN_NAME.writs = "Writs"
  DEFAULT_POS.writs = { "CENTER", "CENTER", 0, 260 }
  BINDING_NAME_FOREVERPLAN_WRITS = "Writs: buy next"
  local UNKNOWN = "Customer not known yet"
  local COLS = {
    { k = "name", x = 44, w = 168, h = "Writ" },
    { k = "cust", x = 214, w = 112, h = "Customer" },
    { k = "wp", x = 328, w = 54, j = "RIGHT", h = "Writ" },
    { k = "ip", x = 384, w = 54, j = "RIGHT", h = "Item" },
    { k = "tot", x = 440, w = 58, j = "RIGHT", h = "Total" },
    { k = "rep", x = 500, w = 30, j = "RIGHT", h = "Rep" },
    { k = "per", x = 532, w = 46, j = "RIGHT", h = "per rep" },
    { k = "sd", x = 580, w = 40, j = "RIGHT", h = "Sold/d" },
    { k = "st", x = 628, w = 84, h = "Status" },
  }
  local STAND_NAME = { "Hated", "Hostile", "Unfriendly", "Neutral", "Friendly", "Honored", "Revered", "Exalted" }
  local ORDER_ST = { READY = 1, BUY = 2, ["PRICE?"] = 3, WAIT = 4, ["NO ITEM"] = 5, DONE = 6 }

  local function WD() return ForeverPlan_Writs or { list = {}, zones = {}, rules = {}, default = {} } end
  local function WR()
    DB.wr = DB.wr or {}
    local d = DB.wr
    for _, k in ipairs({ "sel", "open", "cust", "done", "got", "qid" }) do d[k] = d[k] or {} end
    d.ver = d.ver or 0
    return d
  end
  local function Bump() local d = WR(); d.ver = d.ver + 1 end
  local function Rules()
    local r = { maxPerRep = 90, itemOver = 1.15, refresh = 120, faction = "Azeroth Commerce Authority" }
    for k, v in pairs(WD().rules or {}) do r[k] = v end
    return r
  end
  local function Short(n) return (tostring(n or ""):gsub("^Craftsman's Writ%s*[:%-]%s*", "")) end
  local function Per(c) if not c then return "-" end; if c < 0 then return ("+%.2fs"):format(-c / 100) end; return ("%.2fs"):format(c / 100) end

  local byName, byWrit
  local function Index()
    if byName then return end
    byName, byWrit = {}, {}
    for _, x in ipairs(WD().list or {}) do byName[x.n:lower()] = x; byWrit[x.w] = x end
  end
  local function ByTitle(title)
    if not title then return end
    Index()
    local n = Short(title):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if byName[n] then return byName[n] end
    local best
    for k, x in pairs(byName) do if n:find(k, 1, true) and (not best or #k > #best.n) then best = x end end
    return best
  end

  -- start of the current quest day (writ quests are daily)
  local function ResetStart()
    local left
    if C_DateAndTime and C_DateAndTime.GetSecondsUntilDailyReset then left = C_DateAndTime.GetSecondsUntilDailyReset() end
    if (not left or left <= 0) and GetQuestResetTime then left = GetQuestResetTime() end
    if not left or left <= 0 or left > 86400 then return ns.TodayStart() end
    return time() + left - 86400
  end
  local function DoneToday(x) local d = WR().done[x.n]; return d and d.t >= ResetStart() end
  local function Cust(x)
    local c = WR().cust[x.n]
    if c then return c.npc or x.cust, c.zone or x.zone end
    return x.cust, x.zone
  end
  local function ZoneOf(x) local _, z = Cust(x); return z or UNKNOWN end
  local function XY(x)   -- "50.1, 37.7": your own delivery spot first, else the published one
    local c = WR().cust[x.n]
    if c and c.x and c.y then return ("%.1f, %.1f"):format(c.x, c.y) end
    return x.xy
  end
  -- bags + mail + listings bought in the last 2h that have not shown up in the mailbox yet
  local function HaveN(id)
    if not id then return 0 end
    local n = ns.Owned(id)
    local g = WR().got[id]
    if g and time() - g.t < 7200 and n < g.n then n = g.n end
    return n
  end
  local function OnQuest(x)
    local q = WR().qid[x.n]
    if not q then return false end
    if C_QuestLog and C_QuestLog.IsOnQuest then
      local ok, r = pcall(C_QuestLog.IsOnQuest, q)
      if ok then return r and true or false end
    end
    if GetQuestLogIndexByID then local ok, r = pcall(GetQuestLogIndexByID, q); return ok and r and r > 0 or false end
    return false
  end
  local function Selected(x)
    local s = WR().sel[x.n]
    if s == nil then return (WD().default or {})[ZoneOf(x)] == true end
    return s
  end
  -- cost of the cheapest n units listed by others, from a search up to maxAge seconds old
  local function LiveCost(id, n, maxAge)
    local s = id and Fresh(id, maxAge or 900, true)
    if not s then return nil end
    local got, cost, last = 0, 0, nil
    for _, r in ipairs(s.rows) do
      local o = Others(r)
      if o > 0 and r.unit and r.unit > 0 then
        local k = math.min(o, n - got)
        got, cost, last = got + k, cost + k * r.unit, r.unit
        if got >= n then return cost, last, math.floor((GetTime() - s.time) / 60) end
      end
    end
    return nil, last, nil, true   -- not enough listed
  end

  -- what a delivery pays: the Coin Pouch you get is opened later, so its money is recorded when you open it
  local function PouchAvg(tier)
    local n, m, an, am = 0, 0, 0, 0
    for _, p in ipairs(WR().pouch or {}) do
      if p.money and p.money > 0 then
        an, am = an + 1, am + p.money
        if p.tier == tier then n, m = n + 1, m + p.money end
      end
    end
    if n > 0 then return m / n, n end
    if an > 0 then return am / an, an, true end
  end
  ns.WritPouchAvg = PouchAvg
  local function Info(x)
    local R = Rules()
    local cust, zone = Cust(x)
    local i = { x = x, cust = cust, zone = zone or UNKNOWN }
    i.done = DoneToday(x)
    i.haveW = HaveN(x.w) > 0 or OnQuest(x)
    i.haveI = x.i and HaveN(x.i) or 0
    i.needI = math.max(0, (x.q or 1) - i.haveI)
    local wl, _, wage = LiveCost(x.w, 1)
    i.wLive, i.wAge = wl, wage
    if i.haveW then i.wCost = 0 else i.wCost = wl or x.med; i.wEst = not wl end
    if i.needI == 0 then i.iCost = 0
    elseif x.i then
      local c, last, _, short = LiveCost(x.i, i.needI)
      i.iLive, i.iLast, i.iShort = c, last, short
      i.iCost = c or (x.ic and math.floor(x.ic * i.needI / (x.q or 1)))
      i.iEst = not c
    end
    i.pay = PouchAvg(x.t)
    if i.wCost and i.iCost then i.total = i.wCost + i.iCost; i.net = i.total - (i.pay or 0); i.per = i.net / x.rep end
    if i.done then i.st = "DONE"
    elseif i.haveW and i.needI == 0 then i.st = "READY"
    elseif not x.i then i.st = "NO ITEM"
    elseif i.wEst or i.iEst then i.st = "PRICE?"
    elseif i.per and i.per > R.maxPerRep then i.st = "WAIT"
    else i.st = "BUY" end
    return i
  end

  local function Groups()
    local zl, seen = {}, {}
    for _, z in ipairs(WD().zones or {}) do zl[#zl + 1] = { zone = z[1], note = z[2] or "", rows = {} }; seen[z[1]] = zl[#zl] end
    local extra = {}
    for _, x in ipairs(WD().list or {}) do
      local i = Info(x)
      local g = seen[i.zone]
      if not g then
        g = { zone = i.zone, note = i.zone == UNKNOWN and "open a writ once and its customer is saved" or "", rows = {} }
        seen[i.zone] = g
        extra[#extra + 1] = g
      end
      g.rows[#g.rows + 1] = i
    end
    table.sort(extra, function(a, b)
      if a.zone == UNKNOWN then return false elseif b.zone == UNKNOWN then return true end
      return a.zone < b.zone
    end)
    local out = {}
    for _, g in ipairs(zl) do if #g.rows > 0 then out[#out + 1] = g end end
    for _, g in ipairs(extra) do out[#out + 1] = g end
    for _, g in ipairs(out) do
      table.sort(g.rows, function(a, b)
        local oa, ob = ORDER_ST[a.st] or 9, ORDER_ST[b.st] or 9
        if oa ~= ob then return oa < ob end
        return (a.per or 1e9) < (b.per or 1e9)
      end)
      local s = { buyN = 0, buyCost = 0, buyRep = 0, ready = 0, done = 0, sel = 0 }
      for _, i in ipairs(g.rows) do
        if Selected(i.x) then s.sel = s.sel + 1 end
        if i.st == "BUY" then s.buyN, s.buyCost, s.buyRep = s.buyN + 1, s.buyCost + i.net, s.buyRep + i.x.rep end
        if i.st == "READY" then s.ready = s.ready + 1 end
        if i.st == "DONE" then s.done = s.done + 1 end
      end
      g.sum = s
    end
    return out
  end
  ns.WritGroups = Groups

  -- queue: for each ticked BUY row, its writ (unless owned) then its item; the item is skipped if the writ wasn't bought
  local function BuildQueue(groups)
    local R = Rules()
    local q = {}
    for _, g in ipairs(groups) do
      for _, i in ipairs(g.rows) do
        local x = i.x
        if Selected(x) and i.st == "BUY" then
          local widx
          if not i.haveW then
            local maxW = math.floor(R.maxPerRep * x.rep - (i.iCost or 0) + (i.pay or 0))
            q[#q + 1] = { id = x.w, qty = 1, max = maxW, writ = true, why = ("%s - %s: the writ (%d rep)"):format(g.zone, i.cust or "?", x.rep), row = x.n }
            widx = #q
          end
          if i.needI > 0 and i.iLast then
            q[#q + 1] = { id = x.i, qty = i.needI, max = math.ceil(i.iLast * R.itemOver), dep = widx,
                          why = ("%s - %s: the item for %s"):format(g.zone, i.cust or "?", Short(x.n)), row = x.n }
          end
        end
      end
    end
    return q
  end

  -- ids to search: ticked rows not done (writ unless owned, item unless owned); onlyMissing = never searched/expired
  local function SearchIds(groups, all, maxAge)
    local ids, seen = {}, {}
    local function add(id)
      if not id or seen[id] then return end
      local s = ns.searchCache and ns.searchCache[id]
      local age = (s and s.rows and not s.pending) and (GetTime() - (s.time or 0)) or 1e9
      if age >= maxAge then seen[id] = true; ids[#ids + 1] = id end
    end
    for _, g in ipairs(groups) do
      local open = WR().open[g.zone]
      for _, i in ipairs(g.rows) do
        if i.st ~= "DONE" and (Selected(i.x) or (all and open)) then
          if not i.haveW then add(i.x.w) end
          if i.needI > 0 then add(i.x.i) end
        end
      end
    end
    return ids
  end

  local function TitleLine()
    local R = Rules()
    local react, cur, lo, hi = FactionStanding(R.faction)
    local rep
    if react and cur and lo and hi and hi > lo then
      rep = ("%s %d/%d, %d to %s"):format(STAND_NAME[react] or "?", cur - lo, hi - lo, hi - cur, STAND_NAME[react + 1] or "max")
    else
      local c = CharDB().rep
      if c and c.value and c.max then rep = ("%s %d/%d, %d to %s"):format(STAND_NAME[c.standing] or "?", c.value - (c.min or 0), c.max - (c.min or 0), c.max - c.value, STAND_NAME[(c.standing or 0) + 1] or "max") end
    end
    local n, m = 0, 0
    local t0 = ResetStart()
    for _, d in pairs(WR().done) do if d.t >= t0 then n = n + 1; m = m + (d.money or 0) end end
    return ("Writs   |cffffd100%s|r   delivered today: %d%s"):format(rep or "reputation: open the reputation panel once", n, m > 0 and (" (+" .. money(m) .. ")") or "")
  end

  local function Summary(groups)
    local n, cost, rep, ready, readyZ = 0, 0, 0, 0, {}
    for _, g in ipairs(groups) do
      for _, i in ipairs(g.rows) do
        if Selected(i.x) and i.st == "BUY" then n, cost, rep = n + 1, cost + i.net, rep + i.x.rep end
        if i.st == "READY" then ready = ready + 1; readyZ[g.zone] = (readyZ[g.zone] or 0) + 1 end
      end
    end
    local parts = {}
    for z, k in pairs(readyZ) do parts[#parts + 1] = ("%d %s"):format(k, z) end
    local s = n > 0 and ((cost >= 0 and "Ticked to buy: %d writs, net cost %s for %d rep (%s per rep). " or "Ticked to buy: %d writs, |cff33ff33net profit %s|r plus %d rep (%s per rep). "):format(n, money(math.abs(cost)), rep, Per(cost / rep))) or "Nothing ticked to buy right now. "
    local pj, pn, guess = PouchAvg("J")
    s = s .. (pj and ("Delivery pays ~%s (%d pouch%s%s, subtracted). "):format(money(pj), pn, pn == 1 and "" or "es", guess and ", other tiers" or "") or "Delivery payment not known yet: open the Coin Pouch after a delivery. ")
    s = s .. (ready > 0 and ("Ready to hand in: " .. table.concat(parts, ", ") .. ".") or "")
    return s .. ("\n|cff888888Limit %s per rep (writ + item). One press = one listing; potions/ammo: quote, then confirm.|r"):format(Per(Rules().maxPerRep))
  end

  local function ItemLabel(id)
    Index()
    local x = byWrit[id]
    if x then return "writ " .. Short(x.n) end
    return ItemName(id)
  end

  local function WritDecide(st)
    st.auto = true
    local groups = Groups()
    local foot = Summary(groups)
    if ns.pc and ns.pc.tag == "writs" then return { label = "(searching)", text = ("Searching prices %d/%d...\n"):format(ns.pc.i, #ns.pc.ids) .. foot } end
    if not ns.ahOpen then return { label = "(open the AH)", text = foot } end
    local busy = ns.quote or ns.quotePending or ns.pendingBuy
    if not busy and (not st.queue or st.ver ~= WR().ver or not st.queue[st.i]) then
      st.queue, st.i, st.sub, st.ver = BuildQueue(groups), 1, {}, WR().ver
    end
    -- an item whose writ was not bought (gone / got dearer) is skipped
    while st.queue[st.i] and st.queue[st.i].dep and not busy do
      local qd = st.queue[st.i]
      local ws = st.sub[qd.dep]
      if (ws and (ws.bought or 0) > 0) or HaveN(st.queue[qd.dep].id) > 0 then break end
      st.i = st.i + 1
    end
    if not st.queue[st.i] then
      local ids = SearchIds(groups, false, 900)
      if #ids > 0 then
        return { label = ("Check prices (%d)"):format(#ids), text = "Ticked writs need a price search first (searches only read the AH).\n" .. foot,
                 run = function() ns.PriceCheck(Bump, ids, "writs") end }
      end
      return { label = "(nothing to buy)", text = "Everything ticked is bought, delivered, or above the limit.\n" .. foot }
    end
    local d = RunQueue(st, "")
    if d.done then st.queue = nil; return { label = "(done)", text = "All ticked writs bought.\n" .. foot } end
    local qd = st.queue[st.i]
    if d.run and qd then
      local run, id = d.run, qd.id
      d.run = function()
        local lb = ns.lastBid
        run()
        local nb = ns.lastBid
        if nb and nb ~= lb and nb.id == id then
          nb.wr = true
          local g = WR().got[id]
          local base = (g and time() - g.t < 7200) and g.n or ns.Owned(id)
          WR().got[id] = { n = base + (nb.qty or 1), t = time() }
        end
      end
      local stackN = d.label and tonumber(d.label:match("stack of (%d+)"))
      if stackN and stackN > (qd.qty or 1) and qd.writ then d.label = ("Buy %s x%d (%d spare for another day)"):format(ItemLabel(id), stackN, stackN - (qd.qty or 1))
      elseif d.label and (d.label:find("^Buy") or d.label:find("^Quote")) then d.label = "Buy " .. ItemLabel(id)
      elseif d.label and d.label:find("^Confirm") then d.label = "Confirm " .. ItemLabel(id) end
    end
    d.text = (d.text or ""):gsub("\n+$", "") .. "\n" .. foot
    return d
  end

  -- customer + zone from the writ's quest text: "...to Kzixx in Duskwood." / "...to X at Place in the Zone."
  local function ParseCust(s)
    if not s or s == "" then return end
    s = s:gsub("\n", " ")
    local npc, zone = s:match(" to ([^%.]-) at [^%.]- in ([^%.]+)%.")
    if not npc then npc, zone = s:match(" to ([^%.]-) in ([^%.]+)%.") end
    if not npc then return end
    npc = npc:gsub("^.* to ", "")
    zone = zone:gsub("^the ", "")
    for _, z in ipairs(WD().zones or {}) do if zone:lower():find(z[1]:lower(), 1, true) then zone = z[1] break end end
    return npc, zone
  end
  local function QuestTitle(qid, idx)
    if C_QuestLog and C_QuestLog.GetTitleForQuestID then local ok, t = pcall(C_QuestLog.GetTitleForQuestID, qid); if ok and t then return t end end
    if idx and GetQuestLogTitle then local ok, t = pcall(GetQuestLogTitle, idx); if ok and t then return t end end
  end
  function ns.WritQuest(e, a1, a2, a3)
    if e == "QUEST_DETAIL" then
      local title = GetTitleText and GetTitleText()
      local x = ByTitle(title)
      if not x then return end
      local text = ((GetObjectiveText and GetObjectiveText()) or "") .. " " .. ((GetQuestText and GetQuestText()) or "")
      local npc, zone = ParseCust(text)
      local c = WR().cust[x.n] or {}
      c.npc, c.zone, c.text, c.t = npc or c.npc, zone or c.zone, text:sub(1, 300), time()
      WR().cust[x.n] = c
      Log(("writ customer %s: %s, %s"):format(x.n, tostring(npc), tostring(zone)))
      if npc and not x.cust then P(("writ %s goes to %s in %s (saved)"):format(Short(x.n), npc, zone or "?")) end
      Bump()
    elseif e == "QUEST_ACCEPTED" then
      local qid = (a2 and a2 > 0) and a2 or a1
      local x = ByTitle(QuestTitle(qid, a2 and a1))
      if x then
        WR().qid[x.n] = qid; Bump()
        -- the customer is only a map marker: read the quest's waypoint (zone + coordinates)
        C_Timer.After(1.5, function()
          local ok, mapID, wx, wy = pcall(function() if C_QuestLog and C_QuestLog.GetNextWaypoint then return C_QuestLog.GetNextWaypoint(qid) end end)
          if ok and mapID then
            local mi = C_Map and C_Map.GetMapInfo and C_Map.GetMapInfo(mapID)
            local c = WR().cust[x.n] or {}
            c.zone = (mi and mi.name) or c.zone
            if wx and wy then c.x, c.y = math.floor(wx * 1000 + 0.5) / 10, math.floor(wy * 1000 + 0.5) / 10 end
            c.t = time()
            WR().cust[x.n] = c
            Log(("writ waypoint %s: %s %s,%s"):format(x.n, tostring(c.zone), tostring(c.x), tostring(c.y)))
            P(("writ %s: deliver in %s%s"):format(Short(x.n), c.zone or "?", c.x and (" at " .. c.x .. ", " .. c.y) or ""))
            Bump()
          end
        end)
      end
    elseif e == "QUEST_COMPLETE" then
      local x = ByTitle(GetTitleText and GetTitleText())
      local npc = UnitName and UnitName("npc")
      if x and npc then local c = WR().cust[x.n] or {}; c.npc = npc; c.t = time(); WR().cust[x.n] = c; Log(("writ customer %s: %s"):format(x.n, npc)) end
    elseif e == "QUEST_TURNED_IN" then
      local qid = a1
      local x = ByTitle(QuestTitle(qid))
      if not x then for n, q in pairs(WR().qid) do if q == qid then Index(); x = byName[n:lower()] end end end
      if not x then return end
      -- remember who took it and where you stood: fills in customers no site has published yet
      pcall(function()
        local c = WR().cust[x.n] or {}
        local who = (UnitName and (UnitName("npc") or UnitName("target")))
        if who and who ~= UnitName("player") then c.npc = c.npc or who end
        c.zone = (GetZoneText and GetZoneText()) or c.zone
        local m = C_Map and C_Map.GetBestMapForUnit and C_Map.GetBestMapForUnit("player")
        local pos = m and C_Map.GetPlayerMapPosition and C_Map.GetPlayerMapPosition(m, "player")
        if pos and pos.x then c.x, c.y = math.floor(pos.x * 1000 + 0.5) / 10, math.floor(pos.y * 1000 + 0.5) / 10 end
        c.t = time(); WR().cust[x.n] = c
        Log(("writ hand-in %s: %s, %s %s,%s"):format(x.n, tostring(c.npc), tostring(c.zone), tostring(c.x), tostring(c.y)))
      end)
      WR().done[x.n] = { t = time(), q = qid, money = a3 }
      ns.writPaid = { t = GetTime(), writ = x.n, tier = x.t }   -- the next Coin Pouch you open is this delivery's payment
      WR().got[x.w], WR().got[x.i or 0] = nil, nil
      Log(("writ delivered %s (+%d rep, money %s)"):format(x.n, x.rep, tostring(a3)))
      P(("writ delivered: %s (+%d rep)"):format(Short(x.n), x.rep))
      Bump()
    end
  end

  pcall(function()
    hooksecurefunc(C_Container, "UseContainerItem", function(bag, slot)
      local pw = ns.writPaid
      if not pw or GetTime() - pw.t > 3600 then return end
      local info = C_Container.GetContainerItemInfo(bag, slot)
      local nm = info and info.itemID and ItemName(info.itemID) or ""
      if nm:find("Pouch") or nm:find("Purse") or nm:find("Coin") then
        ns.pouchOpen = { t = GetTime(), money = GetMoney(), writ = pw.writ, tier = pw.tier, item = nm }
      end
    end)
  end)
  function ns.WritMoney()
    local po = ns.pouchOpen
    if not po or GetTime() - po.t > 8 then return end
    local gain = GetMoney() - po.money
    if gain <= 0 then return end
    ns.pouchOpen, ns.writPaid = nil, nil
    local d = WR(); d.pouch = d.pouch or {}
    d.pouch[#d.pouch + 1] = { t = time(), writ = po.writ, tier = po.tier, money = gain, item = po.item }
    while #d.pouch > 200 do table.remove(d.pouch, 1) end
    Log(("writ payment %s: %s from %s"):format(po.writ, money(gain), po.item))
    P(("writ payment: %s (%s)"):format(money(gain), Short(po.writ)))
    Bump()
  end

  local function Row(w, k)
    local r = w.rows[k]
    if r then return r end
    r = CreateFrame("Button", nil, w.content)
    r:SetSize(720, 20); r:SetPoint("TOPLEFT", 0, -(k - 1) * 21)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.cb = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate"); r.cb:SetSize(20, 20); r.cb:SetPoint("LEFT", 20, 0)
    r.arrow = r:CreateFontString(nil, "OVERLAY", "GameFontNormal"); r.arrow:SetPoint("LEFT", 4, 0); r.arrow:SetWidth(14)
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r.head = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.head:SetPoint("LEFT", 44, 0); r.head:SetWidth(668); r.head:SetJustifyH("LEFT"); NoWrap(r.head)
    r.cb:SetScript("OnClick", function(self)
      local on = self:GetChecked() and true or false
      if r.group then for _, i in ipairs(r.group.rows) do WR().sel[i.x.n] = on end
      elseif r.info then WR().sel[r.info.x.n] = on end
      Bump(); ns.Refresh()
    end)
    r:SetScript("OnClick", function()
      if r.group then WR().open[r.group.zone] = not r.isOpen; ns.Refresh() end
    end)
    r:SetScript("OnEnter", function()
      local i = r.info
      GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
      if r.group then
        local g = r.group
        GameTooltip:AddLine(g.zone, 1, 0.82, 0)
        if g.note ~= "" then GameTooltip:AddLine(g.note, 0.9, 0.9, 0.9, true) end
        GameTooltip:AddLine("Click the row to open/close; tick to buy every writ here at or under the limit.", 0.7, 0.7, 0.7, true)
        GameTooltip:Show()
        return
      end
      if not i then return end
      local x = i.x
      GameTooltip:SetItemByID(x.w)
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine(("Deliver %s%s to %s, %s%s - %d rep, once per day"):format(x.q and x.q > 1 and (x.q .. "x ") or "", x.i and ItemName(x.i) or Short(x.n), i.cust or "?", i.zone, XY(x) and (" at " .. XY(x)) or "", x.rep), 1, 1, 1, true)
      GameTooltip:AddLine(("Writ: %s%s; usual overnight price %s, median %s; ~%.0f sold a day"):format(
        i.haveW and "you have it" or (i.wLive and money(i.wLive) or "not searched"), i.wAge and (" (" .. i.wAge .. " min ago)") or "",
        x.cap and money(x.cap) or "?", x.med and money(x.med) or "?", x.sd or 0), 0.9, 0.9, 0.9, true)
      if x.i then
        GameTooltip:AddLine(("Item: %s (you have %d of %d)%s"):format(i.needI == 0 and "have it" or (i.iLive and money(i.iLive) or ("~" .. money(i.iCost) .. " not searched")),
          i.haveI, x.q or 1, i.iShort and " - not enough listed" or ""), 0.9, 0.9, 0.9, true)
        local rr = ns.RecipeFor and ns.RecipeFor(x.i)
        if rr then GameTooltip:AddLine("You can craft the item yourself.", 0.6, 1, 0.6) end
      else
        GameTooltip:AddLine("Item id unknown (high-level item); price it yourself.", 1, 0.5, 0.5, true)
      end
      if i.total then GameTooltip:AddLine(("Writ + item %s%s = %s per rep (limit %s)"):format(money(i.total), i.pay and (", minus ~" .. money(i.pay) .. " payment") or "", Per(i.per), Per(Rules().maxPerRep)), 0.6, 1, 0.6, true) end
      local cc = WR().cust[x.n]
      if cc and cc.x then GameTooltip:AddLine(("Map marker: %s %s, %s"):format(cc.zone or "?", cc.x, cc.y), 0.9, 0.9, 0.5) end
      local c = WR().cust[x.n]
      if c and c.text then GameTooltip:AddLine(c.text, 0.6, 0.6, 0.6, true) end
      local dn = WR().done[x.n]
      if dn then GameTooltip:AddLine(("Last delivered %s"):format(date("%d %b %H:%M", dn.t)), 0.6, 0.6, 0.6) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[k] = r
    return r
  end

  local ST_COL = { READY = "|cff33ff33READY|r", BUY = "|cffffffffBUY|r", ["PRICE?"] = "|cff888888search|r",
                   WAIT = "|cffff8800WAIT|r", ["NO ITEM"] = "|cffff5555no item|r", DONE = "|cff66ccffDONE|r" }
  function ns.FillWritList(w)
    w.title:SetText(TitleLine())
    local groups = Groups()
    local k = 0
    for _, g in ipairs(groups) do
      if WR().open[g.zone] == nil then WR().open[g.zone] = g.zone ~= UNKNOWN end
      k = k + 1
      local r = Row(w, k)
      r.group, r.info, r.isOpen = g, nil, WR().open[g.zone]
      for _, c in ipairs(COLS) do r[c.k]:SetText("") end
      r.icon:Hide(); r.arrow:SetText(r.isOpen and "-" or "+"); r.arrow:Show()
      local s = g.sum
      local parts = { ("|cffffd100%s|r%s  %d writs"):format(g.zone, g.note ~= "" and (" |cff888888(" .. g.note .. ")|r") or "", #g.rows) }
      if s.buyN > 0 then parts[#parts + 1] = ("buy now %d: %s for %d rep, %s per rep"):format(s.buyN, money(s.buyCost), s.buyRep, Per(s.buyCost / s.buyRep)) end
      if s.ready > 0 then parts[#parts + 1] = ("|cff33ff33%d ready|r"):format(s.ready) end
      if s.done > 0 then parts[#parts + 1] = ("|cff66ccff%d done today|r"):format(s.done) end
      r.head:SetText(table.concat(parts, "  -  ")); r.head:Show()
      r.cb:SetChecked(s.sel > 0)
      r.bg:SetColorTexture(0.25, 0.2, 0.05, 0.35)
      r:Show()
      if r.isOpen then
        for _, i in ipairs(g.rows) do
          k = k + 1
          local rr = Row(w, k)
          rr.group, rr.info = nil, i
          rr.head:Hide(); rr.arrow:Hide()
          rr.icon:SetTexture(Icon(i.x.w)); rr.icon:Show()
          rr.cb:SetChecked(Selected(i.x))
          local x = i.x
          rr.name:SetText(Short(x.n) .. " |cff888888" .. (x.t or "") .. "|r")
          rr.cust:SetText(i.cust or "|cff888888?|r")
          local dear = i.wLive and x.cap and i.wLive > x.cap
          rr.wp:SetText(i.haveW and "|cff33ff33have|r" or (i.wLive and ((dear and "|cffff8800" or "") .. money(i.wLive) .. (dear and "|r" or "")) or (x.med and ("|cff888888~" .. money(x.med) .. "|r") or "-")))
          rr.ip:SetText(not x.i and "?" or (i.needI == 0 and "|cff33ff33have|r" or (i.iLive and money(i.iLive) or (i.iCost and ("|cff888888~" .. money(i.iCost) .. "|r") or "-"))))
          rr.tot:SetText(i.total and ((i.wEst or i.iEst) and ("|cff888888~" .. money(i.total) .. "|r") or money(i.total)) or "-")
          rr.rep:SetText(tostring(x.rep))
          rr.per:SetText(i.per and (((i.wEst or i.iEst) and "|cff888888" or (i.per > Rules().maxPerRep and "|cffff8800" or "|cff33ff33")) .. Per(i.per) .. "|r") or "-")
          rr.sd:SetText(x.sd and ("%.0f"):format(x.sd) or "-")
          rr.st:SetText(ST_COL[i.st] or i.st)
          local a = (i.st == "DONE") and 0 or (i.st == "READY" and 0.18 or 0)
          rr.bg:SetColorTexture(0.1, 0.5, 0.1, a)
          rr:Show()
        end
      end
    end
    for j = k + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, k * 21))
  end

  local w = MakeWin("writs", function(st) return WritDecide(st) end, "ForeverPlanWritsButton")
  local f = w.f
  f:SetSize(760, 420)
  if f.SetBackdropColor then f:SetBackdropColor(0.07, 0.05, 0.01, 0.9) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(52)
  for _, c in ipairs(COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanWritScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 90)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(720, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.doBtn:SetSize(300, 22)
  -- Skip: move past the current listing (the queue is rebuilt when you change ticks)
  local cp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); cp:SetSize(130, 22); cp:SetPoint("LEFT", w.skipBtn, "RIGHT", 4, 0); cp:SetText("Price open groups")
  cp:SetScript("OnClick", function()
    if not ns.ahOpen then P("open the AH first") return end
    if ns.pc then P("a price check is already running") return end
    local ids = SearchIds(Groups(), true, 60)
    if #ids == 0 then P("all shown writs were searched in the last minute") return end
    ns.PriceCheck(Bump, ids, "writs")
  end)
  -- read-only refresh: ticked rows are re-searched every rules.refresh seconds while this window and the AH are open
  C_Timer.NewTicker(10, function()
    if not DB or DB.ui.writAuto == false or not ns.ahOpen or not f:IsShown() then return end
    if ns.pc or ns.quote or ns.quotePending or ns.pendingBuy or ns.scanning then return end
    local ids = SearchIds(Groups(), false, Rules().refresh)
    if #ids > 0 then ns.PriceCheck(Bump, ids, "writs", 5) end
  end)
end
function ForeverPlan_WritsNext() ns.Press("writs") end

---------------------------------------------------------------- Repost window (0.42): cancel your lowest slot
-- Click one of your auctions in the AH "Auctions" tab (or search any item you have listed). The window lists the
-- rows of that item's price list that hold your units, by position (1 = front of the queue). Each press cancels
-- ONE of your listings: the one in the lowest row (furthest back). No thresholds, no floor, no judgement.
-- It does NOT repost: the units come back by mail (deposit lost) and you post them yourself.
-- Commodities only (stackables). Settings: /fp repost [auto on|off | debug]
do
  local RP = { gone = {}, skip = {}, pend = {} }
  ns.RP = RP
  -- 0.44.9: confirm each cancel with the server. AUCTION_CANCELED = done; a throttle drop or AH error right after
  -- a press = not done (the row comes back so the next press retries it). Once the server has confirmed one cancel
  -- this session, a cancel with no confirmation after 6s is also treated as not done.
  do
    local rf = CreateFrame("Frame")
    for _, ev2 in ipairs({ "AUCTION_CANCELED", "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", "AUCTION_HOUSE_SHOW_ERROR" }) do pcall(rf.RegisterEvent, rf, ev2) end
    local function Undo(why)
      local n = 0
      for aid, t in pairs(RP.pend) do
        if GetTime() - t < 3 then RP.pend[aid] = nil; RP.gone[aid] = nil; n = n + 1; Log(("repost: cancel %s not done (%s)"):format(tostring(aid), why)) end
      end
      if n > 0 then P(("|cffff5555cancel didn't go through (%s): press again|r"):format(why)); ns.Refresh() end
    end
    rf:SetScript("OnEvent", function(_, e, a1)
      if e == "AUCTION_CANCELED" then
        RP.confirmSeen = true
        if a1 and RP.pend[a1] then RP.pend[a1] = nil; Log(("repost: cancel %s confirmed"):format(tostring(a1)))
        else for aid, t in pairs(RP.pend) do if GetTime() - t < 6 then RP.pend[aid] = nil break end end end
      elseif e == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then Undo("AH throttle")
      else Undo("AH error " .. tostring(a1)) end
    end)
    C_Timer.NewTicker(0.5, function()
      if not RP.confirmSeen then return end
      for aid, t in pairs(RP.pend) do
        if GetTime() - t > 6 then
          RP.pend[aid] = nil; RP.gone[aid] = nil
          Log(("repost: cancel %s not confirmed after 6s"):format(tostring(aid)))
          P("|cffff5555a cancel wasn't confirmed by the server: press again|r"); ns.Refresh()
        end
      end
    end)
  end
  function RP.Cfg()
    DB.ui.repost = DB.ui.repost or {}
    local c = DB.ui.repost
    if c.auto == nil then c.auto = true end
    return c
  end
  -- your active listings of one item, from the server's owned list
  function RP.Mine(id)
    local out = {}
    local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
    for i = 1, n do
      local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
      if o and o.itemKey and o.itemKey.itemID == id and (o.status or 0) == 0 and o.buyoutAmount and o.auctionID and not RP.gone[o.auctionID] then
        -- buyoutAmount is the whole stack: compare per unit with the price list
        out[#out + 1] = { aid = o.auctionID, q = o.quantity or 1, p = math.floor(o.buyoutAmount / math.max(1, o.quantity or 1) + 0.5) }
      end
    end
    return out
  end
  -- the auction to cancel for one price-list row: its own auctionID if the row is all yours, otherwise one of
  -- your owned auctions at that unit price (a row shared with other sellers)
  local function RowTarget(r, mine, used)
    local own = r.own or 0
    if r.aid and own == (r.qty or own) then
      if RP.gone[r.aid] or RP.skip[r.aid] then return nil end
      return { aid = r.aid, q = own, p = r.unit }
    end
    for _, o in ipairs(mine) do
      if o.p == r.unit and not used[o.aid] and not RP.skip[o.aid] then used[o.aid] = true return { aid = o.aid, q = o.q, p = o.p, shared = true } end
    end
  end
  function RP.Eval(id)
    local s = Fresh(id, 120, true)
    if not (s and s.kind == "commodity" and s.rows) then return nil end
    -- a listing still in a price list fetched 20s+ after we cancelled it: that cancel didn't happen, offer it again
    for _, r in ipairs(s.rows) do
      if (r.own or 0) > 0 and r.aid and RP.gone[r.aid] and s.time > RP.gone[r.aid] + 20 then RP.gone[r.aid] = nil end
    end
    local mine, used = RP.Mine(id), {}
    local e = { rows = {}, age = GetTime() - s.time, total = #s.rows }
    for i, r in ipairs(s.rows) do
      if (r.own or 0) > 0 and r.unit then
        local t = RowTarget(r, mine, used)
        e.rows[#e.rows + 1] = { pos = i, q = r.own, qty = r.qty or r.own, p = r.unit, t = t, gone = r.aid and RP.gone[r.aid] }
      end
    end
    -- next = the lowest row (largest position) that still has something to cancel
    for k = #e.rows, 1, -1 do if e.rows[k].t then e.next = e.rows[k] break end end
    return e
  end
  function RP.Decide()
    local id = RP.item
    if not ns.ahOpen then return { label = "(AH closed)", text = "At the AH, click one of your auctions in the Auctions tab." } end
    if not id then return { label = "(pick an item)", text = "Click one of your auctions in the Auctions tab (or search an item you have listed)." } end
    local nm = ItemName(id)
    local e = RP.Eval(id)
    -- 0.44.9: keep the last list (and the button) while a re-search is in flight; the Trader re-searches every few s
    if not e and Searching(id) then return { label = "Searching...", text = nm } end
    if not e then return { label = "Search " .. nm, text = "No fresh price list for " .. nm .. " (commodities only).", run = function() DoSearch(id) end } end
    local L = { ("|cffffd100%s|r  your rows in the price list (%d rows, 1 = front)"):format(nm, e.total),
                "|cff888888stays on this item: click another of your auctions in the Auctions tab to switch|r" }
    for i = #e.rows, 1, -1 do
      local r = e.rows[i]
      local tag = (e.next == r) and "|cffff9933next >|r" or r.gone and "|cff888888cancelled|r" or (not r.t) and "|cff888888-|r" or "      "
      local shared = r.qty > r.q and (" (row has %d, %d others)"):format(r.qty, r.qty - r.q) or ""
      if #e.rows - i < 10 then L[#L + 1] = ("%s  row %d: %d @ %s%s"):format(tag, r.pos, r.q, money(r.p), shared) end
    end
    if #e.rows > 10 then L[#L + 1] = ("... and %d more rows of yours"):format(#e.rows - 10) end
    if #e.rows == 0 then L[#L + 1] = "You have no listings of this item in the price list." end
    local text = table.concat(L, "\n")
    local a = e.next and e.next.t
    if a then
      local dep = (ns.DepUnit and ns.DepUnit(id)) or 0
      return { label = ("Cancel lowest: %d @ %s"):format(a.q, money(a.p)),
        text = text .. ("\nCancels row %d (deposit ~%s lost, units come back by mail)."):format(e.next.pos, money(math.floor(dep * a.q))),
        run = function()
          RP.lastPress = GetTime()
          if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
            P("|cffff9900AH busy (throttle): press again in a moment|r"); Log("repost: press while AH throttled, not sent") return
          end
          if C_AuctionHouse.CanCancelAuction and not C_AuctionHouse.CanCancelAuction(a.aid) then P("that auction can't be cancelled right now"); RP.skip[a.aid] = true return end
          local ok = call(C_AuctionHouse.CancelAuction, a.aid)
          if ok then
            RP.gone[a.aid] = GetTime()
            RP.pend[a.aid] = GetTime()
            Log(("repost: cancel aid %s item %d x%d @%d row %d%s"):format(tostring(a.aid), id, a.q, a.p, e.next.pos, a.shared and " (shared row)" or ""))
            C_Timer.After(1, function()
              local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
              pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = po, reverseSort = false } })
            end)
            C_Timer.After(2, function() if ns.ahOpen and not (ns.search and ns.search.pending) then pcall(DoSearch, id) end end)
          end
        end }
    end
    if #e.rows > 0 then
      return { label = "(nothing to cancel)", text = text .. "\nAll your rows are cancelled or skipped. The AH list drops them when it searches again." }
    end
    return { label = "(no listings)", text = text }
  end
  -- called for every commodity price list: follow the item you open in the Auctions tab
  -- 0.62.2: once an item is picked it stays put: only a search YOU make (clicking one of your auctions, or searching
  -- it yourself) switches it. The addon's own searches (Trader, price checks, refreshes) never move it.
  function ns.RepostOnResults(id, ours)
    if not (DB and id) or ns.ahNeutral then return end
    if ours and RP.item and RP.item ~= id then return end
    local s = ns.searchCache[id]
    local mineHere = false
    for _, r in ipairs((s and s.rows) or {}) do if (r.own or 0) > 0 then mineHere = true break end end
    if not mineHere then return end
    local okM, onAuc = pcall(function() return AuctionHouseFrame.displayMode == AuctionHouseFrameDisplayMode.Auctions end)
    local w = WIN.repost
    if okM and onAuc == false and not (w and w.f:IsShown() and RP.item == id) then return end   -- Buy tab: leave it
    if RP.item ~= id then RP.skip = {} end
    RP.item = id
    if RP.Cfg().auto and w and not w.f:IsShown() then ns.ShowWin("repost", true) end
  end
  table.insert(ORDER, "repost")
  WIN_NAME.repost = "Repost"
  DEFAULT_POS.repost = { "CENTER", "CENTER", 360, 40 }
  BINDING_NAME_FOREVERPLAN_REPOST = "Repost: cancel your lowest listing"
  local w = MakeWin("repost", function(st) return RP.Decide(st) end, "ForeverPlanRepostButton")
  w.f:SetSize(440, 220)
  if w.f.SetBackdropColor then w.f:SetBackdropColor(0.10, 0.03, 0.03, 0.9) end
  w.skipBtn:SetScript("OnClick", function()
    local e = RP.item and RP.Eval(RP.item)
    if e and e.next and e.next.t then RP.skip[e.next.t.aid] = true end
    ns.Refresh()
  end)
  function RP.Command(arg)
    local c = RP.Cfg()
    local k, v = (arg or ""):match("^(%S*)%s*(.-)$")
    if k == "auto" and (v == "on" or v == "off") then c.auto = v == "on"
    elseif k == "debug" then
      local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
      P(("owned list: %d auctions"):format(n))
      for i = 1, n do
        local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
        if o and o.itemKey and (not RP.item or o.itemKey.itemID == RP.item) then
          P(("  #%d %s x%d buyout %s status %s id %s"):format(i, ItemName(o.itemKey.itemID), o.quantity or 0, money(o.buyoutAmount), tostring(o.status), tostring(o.auctionID)))
        end
      end
      return
    elseif k ~= "" and k ~= "show" then P("/fp repost [auto on|off | debug]") return end
    if k == "" or k == "show" then ns.ShowWin("repost", true) end
    P(("repost: each press cancels your lowest listing; auto-open %s"):format(c.auto and "on" or "off"))
    ns.Refresh()
  end
end
function ForeverPlan_RepostNext() ns.Press("repost") end

---------------------------------------------------------------- Trader window (0.44.2): watch one item, stay on top
-- Re-searches the item every few seconds while this window and the AH are open (every result goes on the tape,
-- /fp tape), and tells you when another seller is cheaper than your cheapest listing. One press posts a lot at the
-- cheapest other price (matching it: the newest listing at a price sells first) unless that is below your floor.
-- Default item: Flask of Distilled Wisdom. /fp trade [item id] | floor 23g | lot 1 | every 2 | sound on/off
do
  -- 0.45.1: who posts bait. Commodity price lists name the sellers on each price level (owners). Names are kept
  -- in your SavedVariables only (DB.baitLog); /fp baits shows the latest and who does it most.
  function ns.Who(r)
    local me, out, n = UnitName("player"), {}, 0
    for _, nm in ipairs((r and r.owners) or {}) do
      if nm ~= "player" and nm ~= me and nm ~= "" then n = n + 1; if #out < 2 then out[#out + 1] = nm end end
    end
    local extra = math.max(n, (r and r.nOwn or 0) - ((r and (r.own or 0) > 0) and 1 or 0)) - #out
    if #out == 0 then return nil end
    return table.concat(out, ", ") .. (extra > 0 and (" +" .. extra) or "")
  end
  local seenBait = {}
  function ns.LogBait(id, unit, q, who)
    if not (DB and id and unit) then return end
    local key = id .. "|" .. unit .. "|" .. tostring(who)
    if seenBait[key] and time() - seenBait[key] < 1800 then return end
    seenBait[key] = time()
    DB.baitLog = DB.baitLog or {}
    table.insert(DB.baitLog, { t = time(), id = id, p = math.floor(unit), q = q or 0, who = who or "?" })
    while #DB.baitLog > 2000 do table.remove(DB.baitLog, 1) end
  end
  function ns.BaitReport()
    local L = DB.baitLog or {}
    if #L == 0 then P("baits: none recorded yet") return end
    P(("baits: last %d of %d"):format(math.min(15, #L), #L))
    for i = #L, math.max(1, #L - 14), -1 do
      local b = L[i]
      P(("  %s  %s  %d @ %s  by %s"):format(date("%d %b %H:%M", b.t), ItemName(b.id), b.q, money(b.p), b.who))
    end
    local cnt, now = {}, time()
    for _, b in ipairs(L) do
      if now - b.t <= 86400 then for nm in tostring(b.who):gmatch("[^,]+") do nm = nm:gsub("^%s+", ""):gsub("%s*%+%d+$", ""); cnt[nm] = (cnt[nm] or 0) + 1 end end
    end
    local arr = {}
    for nm, k in pairs(cnt) do arr[#arr + 1] = { nm, k } end
    table.sort(arr, function(a, b) return a[2] > b[2] end)
    local top = {}
    for i = 1, math.min(5, #arr) do top[#top + 1] = ("%s %d"):format(arr[i][1], arr[i][2]) end
    if #top > 0 then P("baits in the last 24h by seller: " .. table.concat(top, ", ")) end
  end
  local TR = { last = {} }
  ns.TR = TR
  function TR.Cfg()
    DB.trade = DB.trade or {}
    local c = DB.trade
    c.id = c.id or 13511; c.every = c.every or 2; c.lot = c.lot or 1; c.floors = c.floors or { [13511] = 230000 }
    c.drop = c.drop or 5   -- 0.44.3: never post more than this % below your own previous listing (bait guard)
    if c.sound == nil then c.sound = true end
    if c.auto == nil then c.auto = true end
    -- 0.56.6: pick the product in the window; lot size is per product; Dreamfoil: lot 20, floor 0.70g (our snipe
    -- baits sit at ~0.62, so they stay under the floor and the Trader ignores them)
    c.products = c.products or { 13511, 13463 }
    c.lots = c.lots or {}
    if not c.v0566 then c.v0566 = true; if not c.floors[13463] then c.floors[13463] = 7000 end; if not c.lots[13463] then c.lots[13463] = 20 end end
    -- 0.56.8: two different prices: "ignore" = our own units under it are Snipe baits; floor = never sell below it.
    -- Lots of 20 at 0.770 sold in 3-10 s and 160 at 0.792 still sold: Dreamfoil floor 0.78
    c.ignore = c.ignore or {}
    if not c.v0568 then c.v0568 = true; c.ignore[13463] = 7000; c.floors[13463] = 7800 end
    -- 0.60.0: all products are traded at once. Add the other two flasks; their floors = craft cost from the 13:02
    -- 18 Dec snapshot after the 5% AH cut (Titans 16.62g -> 17.50g, Supreme Power 18.84g -> 19.80g)
    if not c.v0600 then
      c.v0600 = true
      for _, id in ipairs({ 13512, 13510 }) do
        local have = false
        for _, x in ipairs(c.products) do if x == id then have = true end end
        if not have then table.insert(c.products, 2, id) end
      end
      if not c.floors[13510] then c.floors[13510] = 175000 end
      if not c.floors[13512] then c.floors[13512] = 198000 end
    end
    c.st = c.st or {}
    -- 0.60.1: products can be switched off (kept in the list, not searched or posted); Dreamfoil starts off
    c.off = c.off or {}
    if not c.v0601 then c.v0601 = true; c.off[13463] = true end
    -- 0.61.3: Flask of Natural Accuracy. Floor 22.00g: craft cost 20.52g on 19 Dec 21:02 (Death Lotus 0.88,
    -- 12 Demonsage 1.52, 9 Golden Sansam 0.10, Imbued Vial 0.50) -> break-even 21.63g after the cut and deposit.
    -- Starts unticked: tick it in the window once you have some to sell.
    if not c.v0613 then
      c.v0613 = true
      local have = false
      for _, x in ipairs(c.products) do if x == 274273 then have = true end end
      if not have then table.insert(c.products, 4, 274273) end
      if not c.floors[274273] then c.floors[274273] = 220000 end
      c.off[274273] = true
    end
    return c
  end
  function TR.Lot(c, id) c = c or TR.Cfg(); return c.lots[id or c.id] or c.lot or 1 end
  -- per-product live state (not saved): last listed count, sold-out flag, last alert key
  TR.ps = {}
  function TR.PS(id) TR.ps[id] = TR.ps[id] or {}; return TR.ps[id] end
  -- products being traded now (ticked in the window)
  function TR.Active()
    local c, out = TR.Cfg(), {}
    for _, id in ipairs(c.products) do if not c.off[id] then out[#out + 1] = id end end
    return out
  end
  -- craft cost of one unit from the Builder's prices (nil if a reagent has no price)
  function TR.Cost(id)
    if not ns.BB then return nil end
    local ok, e = pcall(ns.BB.Cost, id, ns.BB.Makers(), 0, {})
    return ok and e and e.make or nil
  end
  function TR.Floor(id) return TR.Cfg().floors[id] end
  -- the picture from the newest price list
  function TR.Eval(id)
    local s = Fresh(id, 30, true)
    if not (s and s.rows) then return nil end
    local e = { age = GetTime() - s.time, s = s, mine = 0, myBest = nil, myPos = nil, other = nil, otherQ = 0, total = 0 }
    local flE = TR.Cfg().ignore[id] or TR.Floor(id)
    for i, r in ipairs(s.rows) do
      e.total = e.total + (r.qty or 0)
      local own = r.own or 0
      if flE and r.unit and r.unit < flE then own = 0 end   -- 0.56.6: our own units under the floor = Snipe baits, not stock for sale
      if own > 0 then
        e.mine = e.mine + own
        if not e.myBest then e.myBest, e.myPos = r.unit, i end
      end
      if Others(r) > 0 and not e.other then e.other, e.otherQ = r.unit, Others(r) end
    end
    -- units ahead of your first listing (the queue in front of you)
    e.ahead = 0
    if e.myPos then for i = 1, e.myPos - 1 do e.ahead = e.ahead + (s.rows[i].qty or 0) end end
    e.under = e.other and e.myBest and e.other < e.myBest
    -- 0.44.6: "on top" = your listing is the cheapest AND nobody else is on that price level. Same price shared with
    -- others: their newer listings sell before yours, so you're not on top (post again to be the newest).
    e.top = e.myPos == 1 and Others(s.rows[1]) == 0
    -- not top but nobody is cheaper: others' listings at your price are ahead of yours in the list (0.44.7: the
    -- list has one row per listing, so "ahead" counts them; a merged row counts its other units)
    if e.myBest and not e.top and not e.under then
      local n = e.ahead > 0 and e.ahead or Others(s.rows[e.myPos])
      e.shared = n > 0 and n or nil
    end
    e.state = e.top and "top" or (e.under and "under") or (e.shared and "shared") or (e.mine == 0 and "none") or "behind"
    -- bait guard (0.44.3): the reference is your cheapest listing, else your last post of this item; others more
    -- than `drop`% below it are treated as bait and not matched. target = cheapest other level inside the band.
    local ref = e.myBest
    if not ref and DB.posts then
      for i = #DB.posts, math.max(1, #DB.posts - 300), -1 do local x = DB.posts[i]; if x.id == id and x.p and x.p > 0 then ref = x.p break end end
    end
    e.ref = ref
    local drop = (TR.Cfg().drop or 5) / 100
    e.band = ref and math.floor(ref * (1 - drop)) or nil
    e.bait, e.baitQ = nil, 0
    for _, r in ipairs(s.rows) do
      local o = Others(r)
      if o > 0 and r.unit then
        if e.band and r.unit < e.band then
          e.baitQ = e.baitQ + o; e.bait = e.bait or r.unit
          local who = ns.Who(r)
          if who and not e.baitWho then e.baitWho = who end
          ns.LogBait(id, r.unit, o, who)
        elseif not e.target then e.target = r.unit end
      end
    end
    -- 0.60.3: bait is a unit or two far below the market. When more than TR.BAIT_MAX units sit below the band the
    -- market itself moved down (19 Dec: Wisdom 25.26 -> 20.54), so match the cheapest other listing again.
    if e.bait and e.baitQ > TR.BAIT_MAX then
      e.moved, e.bait, e.baitQ, e.baitWho, e.target = e.bait, nil, 0, nil, e.other
    end
    return e
  end
  TR.BAIT_MAX = 3
  -- the action for one product: { label, text, run, prio (0 = nothing to post), id, short }
  function TR.DecideFor(id)
    local c = TR.Cfg()
    local nm = ItemName(id)
    local fl = TR.Floor(id)
    local ps = TR.PS(id)
    local head = ("|cffffd100%s|r"):format(nm)
    local e = TR.Eval(id)
    if not e then
      if Searching(id) then return { label = "Searching...", text = head, prio = 0, id = id, short = "searching" } end
      return { label = "Search " .. nm, text = head, run = function() DoSearch(id) end, prio = 0, id = id, short = "|cff888888not searched|r" }
    end
    local inBags = ItemCount(id)
    local L = { head }
    L[#L + 1] = ("Cheapest other: %s (%d units)   You: %s%s   Listed: %d   In bags: %d   (%.0fs ago)"):format(
      e.other and money(e.other) or "none", e.otherQ, e.myBest and money(e.myBest) or "nothing listed",
      e.myBest and (" x%d, %d units ahead of you"):format(e.mine, e.ahead) or "", e.total, inBags, e.age)
    local target = e.target
    local status, short, base
    if e.top then
      status = ("|cff66ff66On top|r at %s."):format(money(e.myBest)); short = "|cff66ff66ON TOP|r"; base = 0
    elseif e.shared then
      status = ("|cffff5555NOT ON TOP|r: %d unit(s) from others at your price %s sell first. Post again to be the newest."):format(e.shared, money(e.myBest))
      short = "|cffff5555SHARED|r"; base = 4
    elseif e.under then
      status = ("|cffff5555UNDERCUT|r: %s is %s below you."):format(money(e.other), money(e.myBest - e.other)); short = "|cffff5555UNDERCUT|r"; base = 5
    elseif ps.soldOut then
      status = ("|cffffd100SOLD|r: all your listings sold%s. Post a new one."):format(ps.soldAt and (" (" .. date("%H:%M:%S", ps.soldAt) .. ")") or "")
      short = "|cffffd100SOLD OUT|r"; base = 3
    else
      status = "|cffffaa00You have nothing listed.|r"; short = "|cffffaa00NONE LISTED|r"; base = 3
    end
    L[#L + 1] = status
    if e.bait then
      L[#L + 1] = ("|cffff9933Bait? %d unit(s) from %s%s, more than %g%% below your %s: not matching.|r"):format(e.baitQ, money(e.bait), e.baitWho and (" by " .. e.baitWho) or "", c.drop, money(e.ref))
    end
    if e.moved then
      L[#L + 1] = ("|cffffaa00Market moved down|r: more than %d units below %g%% under your %s, so not treated as bait."):format(TR.BAIT_MAX, c.drop, money(e.ref))
    end
    local text = table.concat(L, "\n")
    local function hold(label, extra) return { label = label, text = text .. (extra or ""), run = function() DoSearch(id) end, prio = 0, id = id, short = short } end
    if e.top then return hold("Re-search (on top)") end
    if e.shared then target = e.myBest end
    if not target and not e.myBest and not e.bait and e.ref then target = e.ref end   -- nobody else selling: your last price
    if not target then return hold(e.bait and "Hold (bait below you)" or "Re-search", e.bait and "" or "\nNobody else is selling.") end
    if e.myBest and target >= e.myBest then return hold("Hold (bait only)", "\nThe only cheaper listings look like bait.") end
    if fl and target < fl then
      local r = hold(("Hold: %s is below floor"):format(money(target)), ("\nFloor %s: not posting below it."):format(money(fl)))
      r.short = short .. " |cff888888(floor)|r"
      return r
    end
    local bag, slot, info = FindInBags(id)
    if not bag then
      local r = hold("(none in bags)", "\nNothing in your bags to post.")
      if base > 0 then r.short = short .. " |cff888888(no stock)|r" end
      return r
    end
    local q = math.min(TR.Lot(c, id), inBags)
    return { label = ("Post %d @ %s"):format(q, money(target)), text = text, prio = base, id = id, short = short,
      run = function()
        e.s.stale = true
        PostNow({ duration = 1 }, id, bag, slot, info, q, math.floor(target))
        Log(("trade: post %d x%d @%d (other %d, mine %s)"):format(id, q, target, e.other or 0, tostring(e.myBest)))
      end }
  end
  -- 0.60.0: all products at once; the button (and its key) acts on the most urgent one:
  -- undercut 5 > not newest at your price 4 > sold out / nothing listed 3 > everything else 0
  function TR.Decide()
    local c = TR.Cfg()
    if not ns.ahOpen then return { label = "(AH closed)", text = "Open the auction house." } end
    local pc = ns.postConfirm
    if pc then
      return { label = "Confirm post", text = "The game asked to confirm the post.",
        run = function()
          ns.postConfirm = nil
          if pc.c then call(C_AuctionHouse.ConfirmPostCommodity, pc.loc, pc.dur, pc.qty, pc.price)
          else call(C_AuctionHouse.ConfirmPostItem, pc.loc, pc.dur, pc.qty, nil, pc.price) end
        end }
    end
    local best, all = nil, {}
    for _, id in ipairs(TR.Active()) do
      local ok, d = pcall(TR.DecideFor, id)
      if ok and d then all[id] = d; if not best or d.prio > best.prio then best = d end end
    end
    TR.decisions = all
    if not best then return { label = "Re-search", text = "", run = function() TR.SearchNext(true) end } end
    if best.prio == 0 then
      return { label = "Nothing to post: re-search", text = (c.auto and "" or "(auto-refresh off)\n") .. "All products are on top or held. Details on hover.",
        run = function() TR.SearchNext(true) end }
    end
    local short = ItemName(best.id) or tostring(best.id)
    short = short:gsub("^Flask of the ", ""):gsub("^Flask of ", "")
    return { label = short .. ": " .. best.label, text = best.text, run = best.run }
  end
  table.insert(ORDER, "trade")
  WIN_NAME.trade = "Trader"
  DEFAULT_POS.trade = { "CENTER", "CENTER", 360, -140 }
  BINDING_NAME_FOREVERPLAN_TRADE = "Trader: post on top / re-search"
  local w = MakeWin("trade", function(st) return TR.Decide(st) end, "ForeverPlanTradeButton")
  w.f:SetSize(720, 214)
  if w.f.SetBackdropColor then w.f:SetBackdropColor(0.03, 0.08, 0.04, 0.92) end
  w.skipBtn:Hide()
  w.doBtn:SetSize(300, 24)
  TR.w = w
  -- settings row (0.44.3): Refresh s | Floor g | Lot | Max drop %
  local fset = w.f
  local function Lbl(t, x) local l = fset:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); l:SetPoint("TOPLEFT", x, -26); l:SetText(t); return l end
  local function Box(x, wd, get, set)
    local e = CreateFrame("EditBox", nil, fset, "InputBoxTemplate")
    e:SetSize(wd, 18); e:SetPoint("TOPLEFT", x, -22); e:SetAutoFocus(false)
    local function apply(self) local v = tonumber(self:GetText()); if v then set(v) end; self:SetText(get()); self:ClearFocus(); ns.Refresh() end
    e:SetScript("OnEnterPressed", apply)
    e:SetScript("OnEditFocusLost", function(self) local v = tonumber(self:GetText()); if v then set(v) end; self:SetText(get()) end)
    e:SetScript("OnEscapePressed", function(self) self:SetText(get()); self:ClearFocus() end)
    e:SetScript("OnShow", function(self) if DB then self:SetText(get()) end end)
    TR.boxes = TR.boxes or {}; TR.boxes[#TR.boxes + 1] = e
    return e
  end
  local function G(c) local f2 = TR.Floor(c.id); return f2 and string.format("%.2f", f2 / 10000) or "" end
  Lbl("Refresh s", 10);  Box(66, 34, function() return tostring(TR.Cfg().every) end, function(v) TR.Cfg().every = math.max(0.5, v) end)
  Lbl("Max drop %", 112); Box(174, 28, function() return tostring(TR.Cfg().drop) end, function(v) TR.Cfg().drop = math.max(0, v) end)
  local au = CreateFrame("CheckButton", nil, fset, "UICheckButtonTemplate"); au:SetSize(20, 20); au:SetPoint("TOPLEFT", 214, -21)
  local aul = fset:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); aul:SetPoint("LEFT", au, "RIGHT", 0, 0); aul:SetText("auto")
  au:SetScript("OnClick", function(self) TR.Cfg().auto = self:GetChecked() and true or false; ns.Refresh() end)
  local sd = CreateFrame("CheckButton", nil, fset, "UICheckButtonTemplate"); sd:SetSize(20, 20); sd:SetPoint("TOPLEFT", 262, -21)
  local sdl = fset:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); sdl:SetPoint("LEFT", sd, "RIGHT", 0, 0); sdl:SetText("sound")
  sd:SetScript("OnClick", function(self) TR.Cfg().sound = self:GetChecked() and true or false end)
  fset:HookScript("OnShow", function() if DB then au:SetChecked(TR.Cfg().auto); sd:SetChecked(TR.Cfg().sound) end end)
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 50); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(52)
  -- 0.60.0 one row per product: name (right-click removes) | state | cheapest other | yours | bags | craft cost |
  -- floor | lot | its own Post button. Type an item ID and press + to add a product.
  TR.rows = {}
  local COLS = { name = 10, state = 150, other = 272, mine = 340, bags = 432, cost = 470, floor = 528, lot = 580, post = 616 }
  local addBox = CreateFrame("EditBox", nil, fset, "InputBoxTemplate")
  addBox:SetSize(56, 18); addBox:SetAutoFocus(false); addBox:SetNumeric(true)
  local addBtn = CreateFrame("Button", nil, fset, "UIPanelButtonTemplate"); addBtn:SetSize(22, 20); addBtn:SetText("+")
  local addLbl = fset:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); addLbl:SetText("add item ID")
  local hdr = {}
  for k, t in pairs({ name = "Product", state = "State", other = "Cheapest", mine = "Yours", bags = "Bags", cost = "Craft", floor = "Floor g", lot = "Lot" }) do
    local h = fset:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); h:SetPoint("TOPLEFT", COLS[k], -48); h:SetText(t); hdr[k] = h
  end
  local function RowBox(row, x, wd, get, set)
    local e = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    e:SetSize(wd, 16); e:SetPoint("LEFT", x - COLS.name + 6, 0); e:SetAutoFocus(false)
    local function apply(self) local v = tonumber(self:GetText()); if v and row.id then set(row.id, v) end; if row.id then self:SetText(get(row.id)) end; self:ClearFocus(); ns.Refresh() end
    e:SetScript("OnEnterPressed", apply)
    e:SetScript("OnEditFocusLost", function(self) local v = tonumber(self:GetText()); if v and row.id then set(row.id, v) end; if row.id then self:SetText(get(row.id)) end end)
    e:SetScript("OnEscapePressed", function(self) if row.id then self:SetText(get(row.id)) end; self:ClearFocus() end)
    return e
  end
  local function FloorG(id) local f2 = TR.Floor(id); return f2 and string.format("%.2f", f2 / 10000) or "" end
  function TR.Select(id)   -- the product /fp trade floor|lot apply to
    local c = TR.Cfg()
    c.id = id
    pcall(TR.BuildRows); ns.Refresh()
  end
  function TR.BuildRows()
    local c = TR.Cfg()
    for i, id in ipairs(c.products) do
      local row = TR.rows[i]
      if not row then
        row = CreateFrame("Frame", nil, fset); row:SetSize(700, 20)
        row.bg = row:CreateTexture(nil, "BACKGROUND"); row.bg:SetAllPoints(); row.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.05 or 0)
        row.on = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate"); row.on:SetSize(18, 18); row.on:SetPoint("LEFT", -2, 0)
        row.on:SetScript("OnClick", function(b)
          if not row.id then return end
          if b:GetChecked() then c.off[row.id] = nil else c.off[row.id] = true end
          pcall(TR.BuildRows); ns.Refresh()
        end)
        row.on:SetScript("OnEnter", function(b) GameTooltip:SetOwner(b, "ANCHOR_LEFT"); GameTooltip:AddLine("Trade this product"); GameTooltip:AddLine("Unticked: not searched, not posted, not counted for the big button.", 0.9, 0.9, 0.9, true); GameTooltip:Show() end)
        row.on:SetScript("OnLeave", function() GameTooltip:Hide() end)
        row.nameB = CreateFrame("Button", nil, row); row.nameB:SetSize(120, 18); row.nameB:SetPoint("LEFT", 16, 0)
        row.nameB:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        row.name = row.nameB:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); row.name:SetAllPoints(); row.name:SetJustifyH("LEFT")
        local function F(k, wd, j)
          local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); fs:SetPoint("LEFT", COLS[k] - COLS.name, 0)
          fs:SetWidth(wd); fs:SetJustifyH(j or "LEFT"); if fs.SetWordWrap then fs:SetWordWrap(false) end
          return fs
        end
        row.state = F("state", 120); row.other = F("other", 64, "RIGHT"); row.mine = F("mine", 88, "RIGHT")
        row.bags = F("bags", 32, "RIGHT"); row.cost = F("cost", 52, "RIGHT")
        row.floor = RowBox(row, COLS.floor, 44, FloorG, function(id2, v) c.floors[id2] = v > 0 and math.floor(v * 10000) or nil end)
        row.lot = RowBox(row, COLS.lot, 28, function(id2) return tostring(TR.Lot(c, id2)) end, function(id2, v) c.lots[id2] = math.max(1, math.floor(v)) end)
        row.post = CreateFrame("Button", nil, row, "UIPanelButtonTemplate"); row.post:SetSize(96, 18); row.post:SetPoint("LEFT", COLS.post - COLS.name, 0)
        row.post:SetScript("OnClick", function() if row.id then TR.PostNowFor(row.id) end end)
        row.nameB:SetScript("OnEnter", function(b)
          local d = TR.decisions and row.id and TR.decisions[row.id]
          GameTooltip:SetOwner(b, "ANCHOR_RIGHT"); GameTooltip:AddLine(ItemName(row.id) or tostring(row.id))
          if d and d.text then for ln in d.text:gmatch("[^\n]+") do GameTooltip:AddLine(ln, 1, 1, 1, true) end end
          GameTooltip:AddLine("Right-click: stop trading this product.", 0.6, 0.6, 0.6)
          GameTooltip:Show()
        end)
        row.nameB:SetScript("OnLeave", function() GameTooltip:Hide() end)
        TR.rows[i] = row
      end
      row.id = id
      row:ClearAllPoints(); row:SetPoint("TOPLEFT", COLS.name - 4, -60 - (i - 1) * 20)
      local nm = ItemName(id) or tostring(id)
      row.on:SetChecked(not c.off[id])
      row:SetAlpha(c.off[id] and 0.45 or 1)
      row.name:SetText((id == c.id and "|cffffd100" or "") .. nm:gsub("^Flask of the ", "Fl. "):gsub("^Flask of ", "Fl. "))
      row.nameB:SetScript("OnClick", function(_, btn)
        if btn == "RightButton" then
          if #c.products > 1 then
            for k, x in ipairs(c.products) do if x == id then table.remove(c.products, k) break end end
            if c.id == id then c.id = c.products[1] end
            pcall(TR.BuildRows)
          end
        else TR.Select(id) end
      end)
      if not row.floor:HasFocus() then row.floor:SetText(FloorG(id)) end
      if not row.lot:HasFocus() then row.lot:SetText(tostring(TR.Lot(c, id))) end
      row:Show()
    end
    for i = #c.products + 1, #TR.rows do TR.rows[i]:Hide(); TR.rows[i].id = nil end
    local y = -60 - #c.products * 20
    addBox:ClearAllPoints(); addBox:SetPoint("TOPLEFT", COLS.name + 6, y - 2)
    addBtn:ClearAllPoints(); addBtn:SetPoint("LEFT", addBox, "RIGHT", 2, 0)
    addLbl:ClearAllPoints(); addLbl:SetPoint("LEFT", addBtn, "RIGHT", 4, 0)
    w.f:SetHeight(60 + #c.products * 20 + 26 + 104)
  end
  addBtn:SetScript("OnClick", function()
    local id = tonumber(addBox:GetText())
    addBox:SetText(""); addBox:ClearFocus()
    if not id or id <= 0 then return end
    local c = TR.Cfg()
    for _, x in ipairs(c.products) do if x == id then return end end
    c.products[#c.products + 1] = id
    pcall(TR.BuildRows)
    if ns.ahOpen then pcall(DoSearch, id) end
  end)
  addBox:SetScript("OnEnterPressed", function() addBtn:Click() end)
  fset:HookScript("OnShow", function() if DB then pcall(TR.BuildRows) end end)
  -- row contents, every refresh
  function TR.UpdateRows()
    local c = TR.Cfg()
    for _, row in ipairs(TR.rows) do
      local id = row.id
      if id and row:IsShown() and c.off[id] then
        row.state:SetText("|cff888888not trading|r"); row.post:SetText("off"); row.post:Disable()
      elseif id and row:IsShown() then
        local e = ns.ahOpen and TR.Eval(id)
        local d = TR.decisions and TR.decisions[id]
        row.state:SetText(d and d.short or "")
        row.other:SetText(e and e.other and money(e.other) or "")
        row.mine:SetText(e and e.myBest and ("%s x%d"):format(money(e.myBest), e.mine) or (e and "|cff888888-|r" or ""))
        row.bags:SetText(tostring(ItemCount(id)))
        local cost = TR.Cost(id)
        local fl = TR.Floor(id)
        row.cost:SetText(cost and ((fl and cost > fl) and "|cffff5555" or "|cffaaaaaa") .. ("%.2f"):format(cost / 10000) .. "|r" or "")
        local n = math.min(TR.Lot(c, id), ItemCount(id))
        if not e then row.post:SetText("search first"); row.post:Disable()
        else
          local price, why = TR.PostPrice(e, id)
          if n <= 0 then row.post:SetText("none in bags"); row.post:Disable()
          elseif not price then row.post:SetText(why); row.post:Disable()
          else row.post:SetText(("Post %d @ %s"):format(n, money(price))); row.post:Enable() end
        end
      end
    end
  end
  -- 0.44.8: live status line (refreshed Ns ago / paused: why)
  TR.status = fset:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  TR.status:SetPoint("BOTTOMLEFT", 10, 34); TR.status:SetJustifyH("LEFT")
  -- 0.44.5: a Post button that is always there (posts one lot at the price the window would use)
  function TR.PostPrice(e, id)
    local c = TR.Cfg()
    local p
    if e.target and (not e.myBest or e.target < e.myBest) then p = e.target
    elseif e.bait then return nil, "only bait below"
    elseif e.myBest then p = e.myBest
    else p = e.ref end
    if not p then return nil, "no price yet" end
    if e.band and p < e.band and not e.moved then return nil, "bait band" end
    local fl = TR.Floor(id or c.id)
    if fl and p < fl then return nil, "below floor" end
    return math.floor(p)
  end
  w.doBtn:SetSize(330, 24)
  function TR.PostNowFor(id)
    local c = TR.Cfg()
    if not ns.ahOpen then P("trader: open the AH") return end
    if ns.postConfirm then P("trader: confirm the pending post first (big button)") return end
    local e = TR.Eval(id)
    if not e then pcall(DoSearch, id) return end
    local price, why = TR.PostPrice(e, id)
    if not price then P("trader: not posting " .. ItemName(id) .. " (" .. tostring(why) .. ")") return end
    local bag, slot, info = FindInBags(id)
    if not bag then P("trader: none in bags") return end
    local q = math.min(TR.Lot(c, id), ItemCount(id))
    e.s.stale = true
    PostNow({ duration = 1 }, id, bag, slot, info, q, price)
    Log(("trade: post button %d x%d @%d"):format(id, q, price))
  end
  -- the stalest product gets the next search (all products refresh in turn)
  function TR.SearchNext(force)
    local c = TR.Cfg()
    local pick, oldest
    for _, id in ipairs(TR.Active()) do
      local s0 = ns.searchCache and ns.searchCache[id]
      local t = s0 and s0.time or 0
      if not oldest or t < oldest then pick, oldest = id, t end
    end
    if pick then pcall(DoSearch, pick) end
  end
  -- auto-refresh + undercut alert
  local lastSearch, lastAlert = 0, nil
  TR.nSearch = 0
  local function SetStatus(t) if TR.status then TR.status:SetText(t) end end
  -- 0.44.8: never stay paused on a stale state left behind by another window
  local function PauseReason()
    if ns.quote and C_AuctionHouse.GetQuoteDurationRemaining then
      local left = C_AuctionHouse.GetQuoteDurationRemaining()
      if not left or left <= 0 then ns.quote = nil end
    end
    local qp = ns.quotePending
    if qp and (not qp.t or GetTime() - qp.t > 10) then ns.quotePending = nil end
    local pb = ns.pendingBuy
    if pb and (not pb.t or GetTime() - pb.t > 25) then ns.pendingBuy = nil; Log("trade: cleared a stuck pending buy") end
    if ns.SN and ns.SN.Hunting and ns.SN.Hunting() then return "Snipe is hunting" end
    if ns.quote or ns.quotePending then return "a buy quote is open" end
    if ns.pendingBuy then return "waiting for a purchase" end
    if ns.pc then return "price check running" end
    if ns.scanning then return "full scan running" end
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
      -- 0.60.3: the flag can stick (19 Dec: paused for minutes, state never refreshed). After 8 s go on anyway.
      TR.thrSince = TR.thrSince or GetTime()
      if GetTime() - TR.thrSince < 8 then return "AH throttle" end
      if not TR.thrLogged then TR.thrLogged = true; Log("trade: AH throttle flag stuck > 8 s, searching anyway") end
      return nil
    end
    TR.thrSince, TR.thrLogged = nil, nil
  end
  C_Timer.NewTicker(0.25, function()
    if not (DB and ns.ahOpen and w.f:IsShown()) or ns.ahNeutral then return end
    local c = TR.Cfg()
    local why = PauseReason()
    if not why and ns.RP and ns.RP.lastPress and GetTime() - ns.RP.lastPress < 3 then why = "cancelling (Repost)" end
    if why then SetStatus(("|cffff9900Paused:|r %s"):format(why)) return end
    local nP = #TR.Active()
    if not c.auto then SetStatus("|cff888888Auto-refresh off|r")
    else SetStatus(("|cff33ff33Live|r: %d products, one search every %gs (each refreshed every ~%.0fs), %d searches"):format(nP, c.every, nP * c.every, TR.nSearch)) end
    local anyUnder, anyTop, allTop, anySold = false, false, true, false
    for _, id in ipairs(TR.Active()) do
      local e = TR.Eval(id)
      local ps = TR.PS(id)
      if e and (e.under or e.shared) then
        local key = e.state .. ":" .. tostring(e.other) .. ":" .. tostring(e.myBest)
        if key ~= ps.alert then
          ps.alert = key
          if c.sound then PlaySound(8959) end
          Log(("trade: %s %d other %s mine %s%s"):format(e.state, id, tostring(e.other), tostring(e.myBest), e.bait and " bait?" or ""))
        end
      elseif e and e.top then ps.alert = nil end
      -- sales (0.44.4): your listed units went down without a cancel from the Repost window -> sold
      if e then
        local cancelled = false
        for _, tc in pairs((ns.RP and ns.RP.gone) or {}) do if GetTime() - tc < 10 then cancelled = true end end
        if ps.prevMine and e.mine < ps.prevMine and not cancelled and not (ns.lastPostAt and GetTime() - ns.lastPostAt < 3) then
          Log(("trade: sold %d x%d (listed %d -> %d)"):format(id, ps.prevMine - e.mine, ps.prevMine, e.mine))
          if e.mine == 0 then ps.soldOut, ps.soldAt = true, time(); if c.sound then PlaySound(8960) end end
        end
        if e.mine > 0 then ps.soldOut = nil end
        ps.prevMine = e.mine
        if (e.under and e.target and e.target < (e.myBest or 0)) or e.shared then anyUnder = true end
        if e.top then anyTop = true else allTop = false end
        if e.mine == 0 and ItemCount(id) > 0 then anySold = true end
      else allTop = false end
    end
    pcall(TR.UpdateRows)
    if not TR.inited then
      TR.inited = true
      for _, b in ipairs(TR.boxes or {}) do pcall(function() b:GetScript("OnShow")(b) end) end
      au:SetChecked(c.auto); sd:SetChecked(c.sound)
      pcall(TR.BuildRows)
    end
    -- red while any product is undercut, amber while one is sold out with stock in bags, green when all are on top
    if w.f.SetBackdropColor then
      if anyUnder then w.f:SetBackdropColor(0.35, 0.04, 0.04, 0.95)
      elseif anySold then w.f:SetBackdropColor(0.30, 0.22, 0.02, 0.95)
      elseif allTop and anyTop then w.f:SetBackdropColor(0.03, 0.12, 0.05, 0.92)
      else w.f:SetBackdropColor(0.06, 0.06, 0.06, 0.92) end
    end
    -- one search every c.every seconds, the stalest product first; a search with no answer in 4s is sent again
    if c.auto and GetTime() - lastSearch >= c.every and not (ns.search and ns.search.pending and GetTime() - ns.search.time < 4) then
      lastSearch = GetTime()
      TR.nSearch = TR.nSearch + 1
      TR.SearchNext()
    end
  end)
  function TR.Command(arg)
    local c = TR.Cfg()
    local k, v = (arg or ""):match("^(%S*)%s*(.-)$")
    if tonumber(k) then
      local id = tonumber(k); local have = false
      for _, x in ipairs(c.products) do if x == id then have = true end end
      if not have then c.products[#c.products + 1] = id; pcall(TR.BuildRows) end
      TR.Select(id)
    elseif k == "floor" then local g = tonumber((v or ""):match("^([%d%.]+)")); if g then c.floors[c.id] = math.floor(g * 10000) else c.floors[c.id] = nil end
    elseif k == "lot" then c.lots[c.id] = math.max(1, tonumber(v) or 1); pcall(TR.BuildRows)
    elseif k == "every" then c.every = math.max(0.5, tonumber(v) or 2)
    elseif k == "sound" then c.sound = v ~= "off"
    elseif k == "auto" then c.auto = v ~= "off"
    elseif k == "drop" then c.drop = math.max(0, tonumber(v) or 5)
    elseif k ~= "" and k ~= "show" then P("/fp trade [itemID] | floor 23g | lot 1 | every 2 | drop 5 | sound on/off | auto on/off") return end
    ns.ShowWin("trade", true)
    P(("trader: %s, floor %s, lot %d, refresh %gs, sound %s, auto %s"):format(ItemName(c.id), TR.Floor(c.id) and money(TR.Floor(c.id)) or "none", TR.Lot(c), c.every, c.sound and "on" or "off", c.auto and "on" or "off"))
    ns.Refresh()
  end
end
function ForeverPlan_TradeNext() ns.Press("trade") end

---------------------------------------------------------------- VuhDo only in dungeons and raids (0.34)
-- auto: VuhDo's frames show inside a dungeon or raid and hide everywhere else; on/off force it. Uses VuhDo's own
-- /vd show|hide. The game forbids showing or hiding these frames in combat, so a switch waits for combat to end.
do
  local VD = {}
  ns.VD = VD
  -- 0.61.5: default "manual" (ForeverPlan leaves VuhDo alone): calling /vd hide from addon code is now blocked by the
  -- game ("ForeverPlan has been blocked from an action...") on every reload. /fp vuhdo auto brings the old switch back.
  function VD.Mode() return (DB and DB.ui and DB.ui.vuhdo) or "manual" end
  function VD.Want()
    local m = VD.Mode()
    if m == "on" then return true elseif m == "off" then return false elseif m == "manual" then return nil end
    local inInst, t = IsInInstance()
    return (inInst and (t == "party" or t == "raid")) and true or false
  end
  function VD.Apply()
    if not (DB and VUHDO_CONFIG and SlashCmdList and SlashCmdList.VUHDO) then return end
    local want = VD.Want()
    if want == nil then return end
    if (VUHDO_CONFIG.SHOW_PANELS and true or false) == want then return end
    if InCombatLockdown() then VD.pending = true return end
    VD.pending = nil
    local ok, err = pcall(SlashCmdList.VUHDO, want and "show" or "hide")
    if not ok then Log("vuhdo toggle: " .. tostring(err)) end
  end
  local f = CreateFrame("Frame")
  for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "PLAYER_REGEN_ENABLED" }) do pcall(f.RegisterEvent, f, e) end
  f:SetScript("OnEvent", function(_, e)
    if e == "PLAYER_REGEN_ENABLED" and not VD.pending then return end
    C_Timer.After(e == "PLAYER_ENTERING_WORLD" and 3 or 0.5, function() pcall(VD.Apply) end)
  end)
  function VD.Command(arg)
    if arg == "on" or arg == "off" or arg == "auto" or arg == "manual" then DB.ui.vuhdo = arg end
    if not (SlashCmdList and SlashCmdList.VUHDO) then P("VuhDo isn't loaded (enable it on the character screen's AddOns list)") return end
    P(("VuhDo: %s (%s)"):format(VD.Mode(), VD.Mode() == "auto" and "shown in dungeons and raids only" or VD.Mode() == "manual" and "ForeverPlan doesn't touch it" or "forced"))
    pcall(VD.Apply)
  end
end

-- auto combat log: turns /combatlog on when you enter a dungeon or raid, and off again when you leave
-- (only if the addon turned it on). Also switches on Advanced Combat Logging so the log has mana and HP.
-- /fp clog on|off|auto. The file is Logs\WoWCombatLog*.txt.
do
  local CL = {}
  ns.CL = CL
  function CL.Mode() return (DB and DB.ui and DB.ui.clog) or "auto" end
  function CL.Apply()
    if not (DB and DB.ui and LoggingCombat) then return end
    local m = CL.Mode()
    local inInst, t = IsInInstance()
    local want = (m == "on") or (m == "auto" and inInst and (t == "party" or t == "raid"))
    local on = LoggingCombat() and true or false
    if want and not on then
      if GetCVar and GetCVar("advancedCombatLogging") ~= "1" then pcall(SetCVar, "advancedCombatLogging", "1") end
      LoggingCombat(true); DB.ui.clogMine = true
      P("combat log ON (" .. (inInst and (GetInstanceInfo and GetInstanceInfo() or t) or "forced") .. ")")
    elseif not want and on and DB.ui.clogMine then
      LoggingCombat(false); DB.ui.clogMine = nil
      P("combat log off (left the instance)")
    end
  end
  local f = CreateFrame("Frame")
  for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA" }) do pcall(f.RegisterEvent, f, e) end
  f:SetScript("OnEvent", function(_, e)
    C_Timer.After(e == "PLAYER_ENTERING_WORLD" and 2 or 0.5, function()
      local ok, err = pcall(CL.Apply); if not ok then Log("clog: " .. tostring(err)) end
    end)
  end)
  function CL.Command(arg)
    if arg == "on" or arg == "off" or arg == "auto" then
      DB.ui.clog = arg
      if arg == "off" and LoggingCombat and LoggingCombat() then LoggingCombat(false); DB.ui.clogMine = nil end
    end
    P(("combat log: %s (%s), now %s"):format(CL.Mode(), ({ auto = "on in dungeons and raids", on = "always on", off = "never" })[CL.Mode()] or "?",
      (LoggingCombat and LoggingCombat()) and "recording" or "not recording"))
    pcall(CL.Apply)
  end
end

---------------------------------------------------------------- Flips window: craft from cheap AH ingredients, sell to a vendor
-- Every recipe you can learn in your professions (and, as information, every recipe the addon knows) is priced:
-- vendor price of the output vs the ingredients (vendor items at the vendor, the rest from your live searches or the
-- last full scan). "Crafts" = how many crafts stay profitable while climbing the AH price ladder.
-- Build plan -> Workhorse: buy (with limits at break-even), craft, then sell the output to any vendor, one press per step.
do
  table.insert(ORDER, "flips")
  WIN_NAME.flips = "Flips"
  DEFAULT_POS.flips = { "CENTER", "CENTER", 0, -40 }
  local COLS = {
    { k = "name", x = 26, w = 150, h = "Recipe" },
    { k = "prof", x = 178, w = 60, h = "Prof" },
    { k = "vend", x = 240, w = 52, j = "RIGHT", h = "Vendor" },
    { k = "cost", x = 294, w = 52, j = "RIGHT", h = "Cost" },
    { k = "first", x = 348, w = 48, j = "RIGHT", h = "Profit" },
    { k = "n", x = 398, w = 40, j = "RIGHT", h = "Crafts" },
    { k = "tot", x = 440, w = 56, j = "RIGHT", h = "Total" },
    { k = "st", x = 500, w = 120, h = "Status" },
  }
  local function FD() return ForeverPlan_Flips or {} end
  local function FR()
    local r = { maxCrafts = 200, minProfit = 5, keepSlots = 2, minTotal = 100, refresh = 180 }
    for k, v in pairs(FD().rules or {}) do r[k] = v end
    return r
  end
  local function FS() DB.flips = DB.flips or {}; DB.flips.make = DB.flips.make or {}; return DB.flips end
  -- recipes with a cooldown (one craft a day): transmutes, salt, mooncloth, plus any listed in Flips.lua
  local function Cooldown(name)
    if not name then return false end
    if name:find("^Transmute") or name == "Salt Shaker" or name == "Mooncloth" or name == "Refined Deeprock Salt" then return true end
    return (FD().cooldown or {})[name] == true
  end

  -- vendor payout per unit of an item: what a vendor actually paid you (sv), else the client's sell price
  local function VendOf(id) local m = DB.items[id]; return m and ((m.sv and m.sv > 0) and m.sv or m.s) or nil end
  -- unlimited vendor stock of a reagent (seen at a merchant)
  local function VendBuy(id)
    local p = DB.vendor and DB.vendor[id]
    if not p then return nil end
    local at = DB.vendorAt and DB.vendorAt[id]
    if at and at.avail and at.avail ~= -1 then return nil end
    return p
  end
  local function FreeSlots()
    local n = 0
    for bag = 0, BAG_LAST do
      local ok, f = pcall(C_Container.GetContainerNumFreeSlots, bag)
      if ok and f then n = n + f end
    end
    return n
  end

  -- price one recipe: reag = {id, n, id, n, ...}, out item, per = units per craft
  -- returns crafts (profitable), profit total, first-craft cost & profit, per-reagent need and max unit price, source age
  local function Price(reag, out, per, capN)
    local V = VendOf(out)
    if not V or V <= 0 then return nil, "no vendor price" end
    local value = V * per
    local L, pos, fixed, ahIds = {}, {}, 0, {}
    for j = 1, #reag, 2 do
      local id, q = reag[j], reag[j + 1]
      local vb = VendBuy(id)
      local lad = Ladder(id)
      local cheapAH = lad[1] and lad[1][1]
      if vb and (not cheapAH or cheapAH >= vb) then
        fixed = fixed + vb * q
      else
        if not lad[1] then return nil, "no AH price: " .. ItemName(id) end
        L[id] = { q = q, lad = lad, vb = vb }
        pos[id] = { i = 1, left = lad[1][2], used = 0, max = 0, vend = 0 }
        ahIds[#ahIds + 1] = id
      end
    end
    local crafts, profit, first, firstCost = 0, 0, nil, nil
    while crafts < capN do
      local c = fixed
      local snap = {}
      for _, id in ipairs(ahIds) do
        local x, p = L[id], pos[id]
        snap[id] = { i = p.i, left = p.left, used = p.used, max = p.max, vend = p.vend }
        local need = x.q
        while need > 0 do
          local lv = x.lad[p.i]
          if not lv then
            if x.vb then c = c + x.vb * need; p.vend = p.vend + need; need = 0; break end
            c = 1e12; break
          end
          local u = lv[1]
          if x.vb and u >= x.vb then c = c + x.vb * need; p.vend = p.vend + need; need = 0; break end
          local t = math.min(p.left, need)
          c = c + t * u; need = need - t; p.left = p.left - t; p.used = p.used + t
          if u > p.max then p.max = u end
          if p.left <= 0 then p.i = p.i + 1; p.left = x.lad[p.i] and x.lad[p.i][2] or 0 end
        end
      end
      local gain = value - c
      if gain < FR().minProfit then
        for id, s in pairs(snap) do pos[id] = s end   -- this craft is not bought
        break
      end
      if not first then first, firstCost = gain, c end
      crafts, profit = crafts + 1, profit + gain
    end
    local need, maxU = {}, {}
    for _, id in ipairs(ahIds) do need[id] = pos[id].used; maxU[id] = pos[id].max end
    local vneed = {}
    for j = 1, #reag, 2 do if not L[reag[j]] then vneed[reag[j]] = (vneed[reag[j]] or 0) + reag[j + 1] * crafts end end
    for _, id in ipairs(ahIds) do if pos[id].vend > 0 then vneed[id] = (vneed[id] or 0) + pos[id].vend end end
    return { crafts = crafts, profit = profit, first = first, cost = firstCost, value = value, need = need, maxU = maxU, vneed = vneed, ahIds = ahIds }
  end

  -- candidates: your professions (learned or learnable) from the profession windows, plus every recipe the addon knows
  local function Candidates(withOthers)
    local list, seen = {}, {}
    local cap = FR().maxCrafts
    for prof, pr in pairs(CharDB().recipes or {}) do
      for sid, r in pairs(pr.list or {}) do
        if r.out and r.reag and #r.reag > 0 and not seen[r.name or sid] then
          seen[r.name or sid] = true
          local per = ((r.outMin or 1) + (r.outMax or r.outMin or 1)) / 2
          local x, why = Price(r.reag, r.out, per, Cooldown(r.name) and 1 or cap)
          list[#list + 1] = { name = r.name, prof = prof, sid = tonumber(sid), out = r.out, per = per, reag = r.reag, learned = r.learned, mine = true, p = x, why = why }
        end
      end
    end
    if withOthers then
      for sid, r in pairs(DB.recipeDB or {}) do
        local nm = r.n
        if r.o and r.r and #r.r > 0 and nm and not seen[nm] then
          seen[nm] = true
          local per = ((r.mn or 1) + (r.mx or r.mn or 1)) / 2
          local x, why = Price(r.r, r.o, per, Cooldown(nm) and 1 or cap)
          if x and x.crafts > 0 then
            list[#list + 1] = { name = nm, prof = r.l or "?", out = r.o, per = per, reag = r.r, learned = false, mine = false, p = x }
          end
        end
      end
    end
    return list
  end

  -- daily research: price everything once a day (and after each full scan) and keep the ranking
  function ns.FlipResearch(force)
    local fs = FS()
    local scan = DB.scans[AHKey()]
    if not force and fs.t and time() - fs.t < 86400 and not (scan and scan.time and scan.time > fs.t) then return end
    local list = Candidates(true)
    local top = {}
    for _, c in ipairs(list) do
      if c.p and c.p.crafts > 0 and c.p.profit >= FR().minTotal then
        top[#top + 1] = { name = c.name, prof = c.prof, out = c.out, crafts = c.p.crafts, profit = math.floor(c.p.profit), first = math.floor(c.p.first or 0), learned = c.learned, mine = c.mine }
      end
    end
    table.sort(top, function(a, b) return a.profit > b.profit end)
    while #top > 60 do table.remove(top) end
    local old = {}
    for _, x in ipairs(fs.top or {}) do old[x.name] = true end
    local new = {}
    for _, x in ipairs(top) do if not old[x.name] then new[#new + 1] = x.name end end
    fs.top, fs.t = top, time()
    Log(("flip research: %d profitable recipes%s"):format(#top, #new > 0 and ("; new: " .. table.concat(new, ", ")) or ""))
    if #new > 0 and fs.prevT then P(("flips: new vendor-flip recipes today: %s"):format(table.concat(new, ", "):sub(1, 200))) end
    fs.prevT = fs.t
    return top
  end

  local function Status(c)
    if not c.mine then return "|cff888888learn " .. c.prof .. "|r" end
    if not c.p then return "|cff888888" .. (c.why or "-") .. "|r" end
    if not c.learned then
      local src = FD().sources and FD().sources[c.name]
      return "|cffffd100recipe:|r " .. (src and src.short or "not learned")
    end
    if c.p.crafts == 0 then return "|cff888888not profitable now|r" end
    return "|cff33ff33ready|r"
  end

  local cache, cacheT
  local function Rows()
    if cache and GetTime() - cacheT < 2 then return cache end
    local list = Candidates(DB.ui.flipOthers == true)
    local out = {}
    for _, c in ipairs(list) do
      if (c.p and c.p.crafts > 0) or (c.mine and c.learned and c.p and (c.p.first or 0) > 0) then out[#out + 1] = c end
    end
    -- strictly by total profit (the "Total" column), highest first; rows with no profitable batch go last, by profit per craft
    table.sort(out, function(a, b)
      local pa, pb = a.p and math.max(0, a.p.profit or 0) or 0, b.p and math.max(0, b.p.profit or 0) or 0
      if pa ~= pb then return pa > pb end
      return (a.p and a.p.first or 0) > (b.p and b.p.first or 0)
    end)
    cache, cacheT = out, GetTime()
    return out
  end
  ns.FlipRows = Rows

  -- ids worth a live search: AH ingredients of learned recipes that look profitable (or nearly) on the last scan
  local function FlipIds()
    local ids, seen = {}, {}
    for _, c in ipairs(Rows()) do
      if c.mine and c.learned and c.p then
        for _, id in ipairs(c.p.ahIds or {}) do if not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
      end
    end
    return ids
  end

  function ns.BuildFlipPlan()
    local fs = FS()
    local steps, rows, spend, profit = {}, {}, 0, 0
    local ahNeed, ahMax, vNeed, crafts = {}, {}, {}, {}
    local slots = FreeSlots() - FR().keepSlots
    for _, c in ipairs(Rows()) do
      local want = fs.make[c.name] or 0
      if want > 0 and c.mine and c.learned and c.p and c.p.crafts > 0 then
        local stack = (DB.items[c.out] and DB.items[c.out].st) or 20
        local fit = math.floor(math.max(0, slots) * stack / c.per)
        local n = math.min(want, c.p.crafts, fit)
        if n < want then P(("%s: %d crafts planned (profitable %d, bag room %d)"):format(c.name, n, c.p.crafts, fit)) end
        if n > 0 then
          slots = slots - math.ceil(n * c.per / stack)
          local x = Price(c.reag, c.out, c.per, n)   -- re-price for exactly n crafts
          for id, q in pairs(x.need) do ahNeed[id] = (ahNeed[id] or 0) + q; ahMax[id] = math.max(ahMax[id] or 0, x.maxU[id] or 0) end
          for id, q in pairs(x.vneed) do vNeed[id] = (vNeed[id] or 0) + q end
          crafts[#crafts + 1] = { c = c, n = n, units = math.floor(n * c.per), profit = x.profit, value = x.value }
          spend = spend + (x.value * n - x.profit)
          profit = profit + x.profit
        end
      end
    end
    if #crafts == 0 then P("Flips: type how many crafts in the Make box of a ready recipe, then Build plan"); return end
    for id, q in pairs(ahNeed) do
      if q > 0 then
        local short = q - ns.Owned(id)
        if short > 0 then
          steps[#steps + 1] = { type = "buy", itemID = id, target = ItemCount(id) + short, maxUnit = math.ceil(ahMax[id]), fast = true }
          rows[#rows + 1] = { kind = "buy", id = id, n = short, price = ahMax[id], total = nil, tags = { "AH buy" }, tip = { ("Limit %s (the dearest unit still profitable)"):format(money(math.ceil(ahMax[id]))) } }
        end
      end
    end
    if next(ahNeed) then steps[#steps + 1] = { type = "note", text = "Mailbox: collect everything. Press." } end
    for id, q in pairs(vNeed) do
      steps[#steps + 1] = { type = "vendor", itemID = id, target = q, where = "Buy at " .. ((DB.vendorAt and DB.vendorAt[id] and DB.vendorAt[id].npc) or "a vendor that sells it") }
      rows[#rows + 1] = { kind = "vendor", id = id, n = q, price = DB.vendor[id], total = DB.vendor[id] * q, tags = { "vendor" }, tip = { "Vendor item" } }
    end
    local fire = false
    for _, k in ipairs(crafts) do
      if k.c.prof == "Cooking" and not fire then steps[#steps + 1] = { type = "note", text = "Cooking needs a fire: the Pig and Whistle kitchen in Old Town, or a Basic Campfire Kit. Press." }; fire = true end
      steps[#steps + 1] = { type = "craft", prof = k.c.prof, recipeID = k.c.sid, itemID = k.c.out, qty = k.units }
    end
    steps[#steps + 1] = { type = "note", text = "Open any vendor. Press." }
    for _, k in ipairs(crafts) do
      steps[#steps + 1] = { type = "vsell", itemID = k.c.out, qty = k.units, unit = VendOf(k.c.out) }
      rows[#rows + 1] = { kind = "make", id = k.c.out, n = k.units, price = VendOf(k.c.out), total = k.profit, tags = { k.c.prof, "vendor flip" },
                          tip = { ("%d crafts, sell %d to a vendor at %s each"):format(k.n, k.units, money(VendOf(k.c.out))) } }
    end
    steps[#steps + 1] = { type = "note", text = "Flip done. Check the chat: the vendor payout is compared with the expected price." }
    DB.proposal = { id = "flip-" .. date("%m%d-%H%M%S"), title = ("vendor flip %s: %d recipes"):format(date("%H:%M"), #crafts),
                    gold = GetMoney(), budget = GetMoney(), spend = spend, profit = profit, made = time(), manual = true,
                    note = "Craft and sell to a vendor. AH buys stop at the break-even price per ingredient." .. (spend > GetMoney() and "  |cffff5555More than your gold!|r" or ""),
                    rows = rows, skipped = {}, steps = steps }
    Log(("flip plan %s: %d steps, spend %d, profit %d"):format(DB.proposal.id, #steps, math.floor(spend), math.floor(profit)))
    for _, k in ipairs(crafts) do fs.make[k.c.name] = nil end
    ns.ShowProposal()
  end

  -- sell exactly the planned units of an item to the open vendor, one stack per press
  D.vsell = function(step, st)
    local id = step.itemID
    st.sold = st.sold or 0
    local rem = (step.qty or 0) - st.sold
    local head = ("Sell %s to the vendor: %d left%s"):format(ItemName(id), math.max(rem, 0), step.unit and (" (expect " .. money(step.unit) .. " each)") or "")
    if rem <= 0 or ItemCount(id) == 0 then return { done = true } end
    if not ns.merchantOpen then return { label = "(open a vendor)", text = head } end
    for bag = 0, BAG_LAST do
      local ok, n = pcall(C_Container.GetContainerNumSlots, bag)
      if ok and n then
        for slot = 1, n do
          local info = C_Container.GetContainerItemInfo(bag, slot)
          if info and info.itemID == id and not info.isLocked and (info.stackCount or 1) <= rem then
            local k = info.stackCount or 1
            return { label = ("Sell %s x%d"):format(ItemName(id), k), text = head,
              run = function()
                local before = GetMoney()
                if call(C_Container.UseContainerItem, bag, slot) then
                  st.sold = st.sold + k
                  ns.pendingSale = { id = id, n = k, money = before, t = GetTime() }
                  Log(("vsell %d x%d"):format(id, k))
                end
              end }
          end
        end
      end
    end
    return { label = "Done", text = head .. "\nThe rest is in stacks bigger than what's left (your own stock). Press to finish.", run = function() st.sold = step.qty end }
  end

  local function Row(w, i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, w.content)
    r:SetSize(700, 22); r:SetPoint("TOPLEFT", 0, -(i - 1) * 23); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r.box = ns.NumBox(r, 624, function(v) if r.c then FS().make[r.c.name] = v end end)
    r:SetScript("OnEnter", function()
      local c = r.c; if not c then return end
      GameTooltip:SetOwner(r, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(c.out); GameTooltip:AddLine(" ")
      GameTooltip:AddLine(("%s (%s) - makes %s x%g, vendor pays %s each"):format(c.name, c.prof, ItemName(c.out), c.per, money(VendOf(c.out))), 1, 1, 1, true)
      for j = 1, #c.reag, 2 do
        local id, q = c.reag[j], c.reag[j + 1]
        local vb = VendBuy(id)
        local L, src, age = Ladder(id)
        local lo = L[1] and L[1][1]
        GameTooltip:AddLine(("  %d x %s: %s%s"):format(q, ItemName(id), vb and ("vendor " .. money(vb)) or "",
          lo and ((vb and ", " or "") .. "AH from " .. money(math.floor(lo)) .. " (" .. (src or "?") .. (age and (" " .. math.floor(age / 60) .. " min") or "") .. ")") or (vb and "" or "no AH price")), 0.9, 0.9, 0.9, true)
      end
      if c.p and c.p.crafts > 0 then
        GameTooltip:AddLine(("Profitable crafts: %d, profit %s in total (first craft %s). Buy limits:"):format(c.p.crafts, money(math.floor(c.p.profit)), money(math.floor(c.p.first or 0))), 0.6, 1, 0.6, true)
        for id, m in pairs(c.p.maxU) do if m > 0 then GameTooltip:AddLine(("  %s up to %s each (%d units)"):format(ItemName(id), money(math.ceil(m)), c.p.need[id] or 0), 0.6, 1, 0.6) end end
      end
      local src = FD().sources and FD().sources[c.name]
      if src then GameTooltip:AddLine("Recipe: " .. (src.long or src.short or ""), 1, 0.82, 0, true) end
      local m = DB.items[c.out]
      if m and not m.sv then GameTooltip:AddLine("Vendor price not confirmed yet: sell a few first, the addon records what the vendor paid.", 1, 0.5, 0.3, true) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end

  function ns.FillFlipList(w)
    local rows = Rows()
    local k = 0
    for _, c in ipairs(rows) do
      k = k + 1
      local r = Row(w, k)
      r.c = c
      r.icon:SetTexture(Icon(c.out))
      r.name:SetText(c.name)
      r.prof:SetText(c.prof)
      r.vend:SetText(money(math.floor((VendOf(c.out) or 0) * c.per)))
      r.cost:SetText(c.p and c.p.cost and money(math.floor(c.p.cost)) or "-")
      r.first:SetText(c.p and c.p.first and ("|cff33ff33+" .. money(math.floor(c.p.first)) .. "|r") or "-")
      r.n:SetText(c.p and tostring(c.p.crafts) or "-")
      r.tot:SetText(c.p and c.p.profit > 0 and money(math.floor(c.p.profit)) or "-")
      r.st:SetText(Status(c))
      local can = c.mine and c.learned
      if can then r.box:Show(); if not r.box:HasFocus() then r.box:SetText(tostring(FS().make[c.name] or 0)) end else r.box:Hide() end
      r.bg:SetColorTexture(0.1, 0.4, 0.1, can and (c.p and c.p.crafts > 0) and 0.18 or 0)
      r:Show()
    end
    for j = k + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, k * 23))
  end

  local function FlipDecide(st)
    if ns.pc and ns.pc.tag == "flips" then return { label = "(searching)", text = ("Searching ingredient prices %d/%d..."):format(ns.pc.i, #ns.pc.ids) } end
    local fs = FS()
    local n, tot = 0, 0
    for _, c in ipairs(Rows()) do if c.mine and c.learned and c.p and c.p.crafts > 0 then n = n + 1; tot = tot + c.p.profit end end
    local res = fs.t and ("Research %s: %d profitable recipes across all professions (/fp flips all shows them). "):format(date("%d %b %H:%M", fs.t), #(fs.top or {})) or ""
    local text = ("%d recipes you know are profitable now, %s in total. Type crafts in Make, then Build plan. %sFree bag slots: %d."):format(n, money(math.floor(tot)), res, FreeSlots())
    if not ns.ahOpen then return { label = "(open the AH for live prices)", text = text } end
    local ids = FlipIds()
    return { label = ("Search ingredients (%d)"):format(#ids), text = text, run = function() cache = nil; ns.PriceCheck(function() cache = nil end, ids, "flips") end }
  end

  local w = MakeWin("flips", function(st) return FlipDecide(st) end, "ForeverPlanFlipButton")
  local f = w.f
  f:SetSize(740, 320)
  if f.SetBackdropColor then f:SetBackdropColor(0.06, 0.04, 0.0, 0.9) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(44)
  for _, c in ipairs(COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local mh = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); mh:SetPoint("TOPLEFT", 6 + 628, -24); mh:SetText("Make")
  local sf = CreateFrame("ScrollFrame", "ForeverPlanFlipScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 82)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(700, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.skipBtn:Hide()
  local bp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); bp:SetSize(110, 22); bp:SetPoint("LEFT", w.doBtn, "RIGHT", 4, 0); bp:SetText("Build plan")
  bp:SetScript("OnClick", function() cache = nil; ns.BuildFlipPlan() end)
  local mx = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); mx:SetSize(110, 22); mx:SetPoint("LEFT", bp, "RIGHT", 4, 0); mx:SetText("Make = max")
  mx:SetScript("OnClick", function()
    for _, c in ipairs(Rows()) do if c.mine and c.learned and c.p and c.p.crafts > 0 then FS().make[c.name] = c.p.crafts end end
    ns.Refresh()
  end)
  -- daily research (and after each new full scan): out of combat, at most once a minute check
  C_Timer.NewTicker(60, function()
    if not DB or DB.ui.flipResearch == false or (InCombatLockdown and InCombatLockdown()) then return end
    local ok, err = pcall(ns.FlipResearch)
    if not ok then Log("flip research error: " .. tostring(err)) end
  end)
  -- read-only refresh of ingredient prices while this window and the AH are open
  C_Timer.NewTicker(15, function()
    if not DB or DB.ui.flipAuto == false or not ns.ahOpen or not f:IsShown() then return end
    if ns.pc or ns.quote or ns.quotePending or ns.pendingBuy or ns.scanning then return end
    local stale = {}
    for _, id in ipairs(FlipIds()) do
      local s = ns.searchCache and ns.searchCache[id]
      local age = (s and s.rows and not s.pending) and (GetTime() - (s.time or 0)) or 1e9
      if age >= FR().refresh then stale[#stale + 1] = id end
    end
    if #stale > 0 then cache = nil; ns.PriceCheck(function() cache = nil end, stale, "flips", 5) end
  end)
end

---------------------------------------------------------------- Patterns window (0.36): recipes you DON'T know yet that are worth buying
-- For one profession (default Tailoring; /fp patterns <Profession>): every pattern item seen on the AH whose recipe you
-- haven't learned. Cost = ingredients at their 3-day typical price (Market.lua m1 = median of the cheapest listing over
-- the last 72 hourly API snapshots), or a vendor price, or made from cloth if you know the bolt recipe - whichever is
-- cheapest. Sells = 3-day typical price after the 5% AH cut (or what a vendor pays, if more). Pattern price: live search,
-- else the last full scan, compared with its own 3-day typical. Read-only: nothing is bought from this window.
do
  local PT = {}
  ns.PT = PT
  table.insert(ORDER, "pats")
  WIN_NAME.pats = "Patterns"
  DEFAULT_POS.pats = { "CENTER", "CENTER", 0, 60 }
  PT.COLS = {
    { k = "name", x = 22, w = 170, h = "Recipe (not known)" },
    { k = "req", x = 194, w = 34, j = "RIGHT", h = "Req" },
    { k = "pnow", x = 230, w = 58, j = "RIGHT", h = "Pattern" },
    { k = "p3d", x = 290, w = 58, j = "RIGHT", h = "Pat 3d" },
    { k = "cost", x = 350, w = 58, j = "RIGHT", h = "Cost 3d" },
    { k = "sell", x = 410, w = 58, j = "RIGHT", h = "Sells 3d" },
    { k = "prof", x = 470, w = 58, j = "RIGHT", h = "Profit" },
    { k = "vol", x = 530, w = 42, j = "RIGHT", h = "Sold/d" },
    { k = "pay", x = 574, w = 44, j = "RIGHT", h = "Payback" },
    { k = "tag", x = 622, w = 110, h = "Note" },
  }
  PT.PREFIX = { "Pattern: ", "Recipe: ", "Formula: ", "Plans: ", "Schematic: ", "Design: ", "Manual: ", "Blueprint: " }
  function PT.Prof() return (DB.ui and DB.ui.patProf) or "Tailoring" end
  function PT.Typical(id) local m = Mkt(id); return m and (m.m1 or m.m) or nil end
  function PT.VendorBuy(id)
    local p = DB.vendor and DB.vendor[id]
    if not p then return nil end
    local at = DB.vendorAt and DB.vendorAt[id]
    if at and at.avail and at.avail ~= -1 then return nil end   -- limited stock: don't count on it
    return p
  end
  -- known single-ingredient recipes (bolts etc.): output id -> { reagent id, qty per unit of output }
  function PT.MadeFrom()
    if PT.mf and PT.mfT and GetTime() - PT.mfT < 60 then return PT.mf end
    local mf = {}
    for _, pr in pairs(CharDB().recipes or {}) do
      for _, r in pairs(pr.list or {}) do
        if r.learned and r.out and r.reag and #r.reag == 2 then
          local per = ((r.outMin or 1) + (r.outMax or 1)) / 2
          mf[r.out] = { r.reag[1], r.reag[2] / per }
        end
      end
    end
    PT.mf, PT.mfT = mf, GetTime()
    return mf
  end
  -- cheapest unit price for an ingredient + where it comes from
  function PT.Unit(id)
    local best, src = nil, nil
    local v = PT.VendorBuy(id)
    if v then best, src = v, "vendor" end
    local t = PT.Typical(id)
    if t and (not best or t < best) then best, src = t, "AH 3d" end
    local mk = PT.MadeFrom()[id]
    if mk then
      local u = PT.Typical(mk[1]) or PT.VendorBuy(mk[1])
      if u and (not best or u * mk[2] < best) then best, src = u * mk[2], "made from " .. ItemName(mk[1]) end
    end
    return best, src
  end
  function PT.PatNow(pid)
    local L = Ladder(pid)
    return L and L[1] and math.floor(L[1][1]) or nil, L and #L or 0
  end
  function PT.Rows()
    if PT.cache and PT.cacheT and GetTime() - PT.cacheT < 5 then return PT.cache end
    local prof = PT.Prof()
    local known = {}
    local pl = CharDB().recipes and CharDB().recipes[prof]
    for _, r in pairs((pl and pl.list) or {}) do if r.learned and r.name then known[r.name] = true end end
    local byName = {}
    for _, e in pairs(DB.recipeDB or {}) do
      if e.l == prof and e.n and not byName[e.n] then byName[e.n] = e end
    end
    local out, seen = {}, {}
    for pid, it in pairs(DB.recipeItems or {}) do
      pid = tonumber(pid) or pid
      if it.prof == prof and it.n then
        local rn = it.n
        for _, pre in ipairs(PT.PREFIX) do if rn:sub(1, #pre) == pre then rn = rn:sub(#pre + 1); break end end
        local e = byName[rn]
        if e and not known[rn] and not seen[rn] then
          local now, nList = PT.PatNow(pid)
          local p3 = PT.Typical(pid)
          if now or p3 then
            seen[rn] = true
            local per = ((e.mn or 1) + (e.mx or 1)) / 2
            local cost, missing, parts = 0, nil, {}
            for j = 1, #(e.r or {}), 2 do
              local id, q = e.r[j], e.r[j + 1]
              local u, src = PT.Unit(id)
              if not u then missing = ItemName(id); break end
              cost = cost + u * q
              parts[#parts + 1] = { id = id, q = q, u = u, src = src }
            end
            local m = Mkt(e.o)
            local sellAH = m and (m.m1 or m.m) and (m.m1 or m.m) * 0.95 * per or nil
            local im = DB.items[e.o]
            local vend = im and ((im.sv and im.sv > 0) and im.sv or im.s) or nil
            local value = math.max(sellAH or 0, (vend or 0) * per)
            local profit = (not missing and value > 0) and (value - cost) or nil
            local pat = now or p3
            out[#out + 1] = { name = rn, pid = pid, out = e.o, req = it.req, now = now, nList = nList, p3 = p3, cost = not missing and cost or nil,
                              missing = missing, parts = parts, sell = value > 0 and value or nil, ah = sellAH ~= nil and sellAH >= (vend or 0) * per,
                              profit = profit, vol = m and m.v or 0, tr = m and m.tr, pat = pat,
                              pay = (profit and profit > 0 and pat) and math.ceil(pat / profit) or nil }
          end
        end
      end
    end
    -- profitable with buyers first (profit x what you could sell a day), then the rest by profit
    local function score(r)
      if not (r.profit and r.profit > 0) then return (r.profit or -1e12) - 1e12 end
      if (r.vol or 0) < 1 then return r.profit * 0.01 end   -- earns on paper, but nobody bought one in 3 days
      return r.profit * math.min(r.vol, 40)
    end
    table.sort(out, function(a, b) return score(a) > score(b) end)
    PT.cache, PT.cacheT = out, GetTime()
    return out
  end
  function PT.Tag(r)
    local skill = ProfSkill(PT.Prof()) or 0
    local t = {}
    if r.missing then t[#t + 1] = "|cff888888no price: " .. r.missing .. "|r"
    elseif not r.profit or r.profit <= 0 then t[#t + 1] = "|cffff5555loses|r"
    elseif (r.vol or 0) < 3 then t[#t + 1] = "|cffffaa00few buyers|r"
    else t[#t + 1] = "|cff33ff33earns|r" end
    if r.now and r.p3 then
      if r.now <= r.p3 * 0.85 then t[#t + 1] = "|cff33ff33pattern cheap|r" elseif r.now >= r.p3 * 1.3 then t[#t + 1] = "|cffff9933pattern dear|r" end
    end
    if r.req and r.req > skill then t[#t + 1] = ("|cff888888at %d|r"):format(r.req) end
    return table.concat(t, " ")
  end
  function PT.Row(w, i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, w.content)
    r:SetSize(736, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 21); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(PT.COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r:SetScript("OnEnter", function(self)
      local x = self.x; if not x then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      if x.out then GameTooltip:SetItemByID(x.out) end
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine(("Pattern: %s now (%d listed), %s typical over 3 days%s"):format(x.now and money(x.now) or "not listed",
        x.nList or 0, x.p3 and money(math.floor(x.p3)) or "?", x.req and (", requires " .. x.req) or ""), 1, 0.82, 0, true)
      for _, p in ipairs(x.parts or {}) do
        GameTooltip:AddLine(("  %dx %s @ %s (%s) = %s"):format(p.q, ItemName(p.id), money(math.floor(p.u)), p.src or "?", money(math.floor(p.u * p.q))), 0.85, 0.85, 0.85)
      end
      GameTooltip:AddLine(("Cost %s, sells %s (%s, after the 5%% cut), ~%d sold a day%s"):format(x.cost and money(math.floor(x.cost)) or "?",
        x.sell and money(math.floor(x.sell)) or "?", x.ah and "AH 3-day typical" or "vendor", x.vol or 0,
        x.tr and (", price %+d%%/day"):format(math.floor(x.tr * 100 + 0.5)) or ""), 0.9, 0.9, 0.9, true)
      if x.pay then GameTooltip:AddLine(("The pattern pays for itself after %d craft%s."):format(x.pay, x.pay == 1 and "" or "s"), 0.6, 1, 0.6) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end
  function ns.FillPatList(w)
    local rows = PT.Rows()
    for i, x in ipairs(rows) do
      local r = PT.Row(w, i)
      r.x = x
      r.icon:SetTexture(Icon(x.out or x.pid))
      r.name:SetText(x.name)
      r.req:SetText(x.req and tostring(x.req) or "?")
      r.pnow:SetText(x.now and money(x.now) or "-")
      r.p3d:SetText(x.p3 and money(math.floor(x.p3)) or "-")
      r.cost:SetText(x.cost and money(math.floor(x.cost)) or "-")
      r.sell:SetText(x.sell and money(math.floor(x.sell)) or "-")
      r.prof:SetText(x.profit and ((x.profit >= 0 and "|cff33ff33+" or "|cffff5555-") .. money(math.floor(math.abs(x.profit))) .. "|r") or "-")
      r.vol:SetText(tostring(x.vol or 0))
      r.pay:SetText(x.pay and tostring(x.pay) or "-")
      r.tag:SetText(PT.Tag(x))
      local good = x.profit and x.profit > 0 and (x.vol or 0) >= 3
      r.bg:SetColorTexture(0.1, 0.4, 0.1, good and 0.18 or 0)
      r:Show()
    end
    for j = #rows + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, #rows * 21))
  end
  function PT.Decide(st)
    if ns.pc and ns.pc.tag == "pats" then return { label = "(searching)", text = ("Searching pattern prices %d/%d..."):format(ns.pc.i, #ns.pc.ids) } end
    local rows = PT.Rows()
    local n = 0
    for _, x in ipairs(rows) do if x.profit and x.profit > 0 and (x.vol or 0) >= 3 then n = n + 1 end end
    local MK = ForeverPlan_Market
    local age = MK and MK.t and math.floor((time() - MK.t) / 3600) or nil
    local text = ("%s patterns you don't know: %d listed, %d earn with buyers (green). Your skill %s. 3-day prices from %s%s. Hover a row for the ingredient breakdown. /fp patterns <Profession> to switch."):format(
      PT.Prof(), #rows, n, tostring(ProfSkill(PT.Prof()) or "?"), MK and MK.src or "Market.lua (missing)", age and (" (" .. age .. "h old)") or "")
    if not ns.ahOpen then return { label = "(open the AH to refresh pattern prices)", text = text } end
    local ids = {}
    for _, x in ipairs(rows) do ids[#ids + 1] = x.pid end
    return { label = ("Search pattern prices (%d)"):format(#ids), text = text, run = function() PT.cache = nil; ns.PriceCheck(function() PT.cache = nil end, ids, "pats") end }
  end
  local w = MakeWin("pats", function(st) return PT.Decide(st) end, "ForeverPlanPatButton")
  local f = w.f
  f:SetSize(770, 340)
  if f.SetBackdropColor then f:SetBackdropColor(0.03, 0.03, 0.08, 0.9) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(44)
  for _, c in ipairs(PT.COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanPatScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 82)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(736, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.skipBtn:Hide()
  w.doBtn:SetSize(300, 22)
end

---------------------------------------------------------------- Builder (0.38): price a crafted item's whole chain, buy it, craft it
-- /fp bags (or /fp builder, or the launcher's Builder button). Pick the item (Runecloth Bag, Felcloth Boots, Runecloth Shoulders, Mooncloth Bag) and how many.
-- 1 Price: searches the AH for every item in the chain (raw herbs/cloth, vials, bolts, dyes, the bag itself) and for
--   each ingredient picks the cheapest of: buy on the AH (live price), buy from a vendor, or craft it yourself.
-- 2 Buy: one button press at a time, buys what the chain needs on the AH (then vendor items, if a vendor is cheaper).
--   A price that moved above the step's max holds the step (raise it or Skip).
-- 3 Craft: deepest first (bolts, dyes), then the bags; then post them with a break-even floor.
-- What you already have in bags is used first.
do
  local BB = {}
  ns.BB = BB
  local CUT = 0.95
  local LIVE_AGE = 900   -- live prices younger than 15 minutes count as "now"
  BB.ITEMS = { "Runecloth Bag", "Felcloth Boots", "Runecloth Shoulders", "Mooncloth Bag", "Gilded Gloves", "Flask of Distilled Wisdom", "Flask of Supreme Power", "Flask of the Titans", "Flask of Natural Accuracy", "Leggings of Conviction", "Belt of the Archmage", "Truefaith Vestments", "Greater Mageblood Elixir", "Greater Cleric's Elixir" }   -- default picker list; the picker adds any recipe you know (0.44.0)

  local function Typ(id) return ns.PT and ns.PT.Typical(id) end
  local function Vend(id) return ns.PT and ns.PT.VendorBuy(id) end
  local function LiveAge(id)
    local s = ns.searchCache and ns.searchCache[id]
    if s and s.rows and not s.pending then return GetTime() - (s.time or 0) end
  end
  -- AH price for one unit (0.42.5): live (cheapest listing by others, searched in the last 15 min), else the last
  -- price you saw (this session's search, else the last search saved in DB.samples), else the old market file.
  -- Returns price, source ("live" | "seen" | "old" | "none listed"), age in seconds for "seen".
  function BB.AH(id)
    local age = LiveAge(id)
    if age and age < LIVE_AGE then
      local L = Ladder(id)
      if L and L[1] then return L[1][1], "live" end
      return nil, "none listed"
    end
    local s = ns.searchCache and ns.searchCache[id]
    if s and s.rows and not s.pending and #s.rows > 0 then
      for _, x in ipairs(s.rows) do if (x.qty or 0) > (x.own or 0) then return x.unit, "seen", GetTime() - (s.time or 0) end end
    end
    local sm = DB and DB.samples and DB.samples[id]
    if sm and sm.r and #sm.r >= 4 then
      local tAge = time() - (sm.t or 0)
      for i = 1, #sm.r, 4 do if (sm.r[i + 3] or 0) == 0 and (sm.r[i + 1] or 0) > 0 then return sm.r[i + 1], "seen", tAge end end
      if (sm.r[2] or 0) > 0 then return sm.r[2], "seen", tAge end
    end
    local t = Typ(id)
    if t then return t, "old" end
  end
  function BB.SrcText(src, age)
    if src == "live" then return "now" end
    if src == "seen" then
      age = math.max(0, math.floor(age or 0))
      local a = age < 3600 and (math.floor(age / 60) .. "m") or (age < 86400 and (("%dh %02dm"):format(math.floor(age / 3600), math.floor(age % 3600 / 60))) or (math.floor(age / 86400) .. "d"))
      return "last seen " .. a .. " ago"
    end
    if src == "old" then return "old market file" end
    return src or "no price"
  end
  -- learned recipes by output item
  -- cooldown crafts (Mooncloth needs a moonwell, Arcanite a 2-day cooldown): never planned as a craft step;
  -- the Builder uses what's in your bags, else buys on the AH
  BB.NOMAKE = { [14342] = true, [12360] = true }
  function BB.Makers()
    local m = {}
    for pname, pr in pairs(CharDB().recipes or {}) do
      for rid, r in pairs(pr.list or {}) do
        if r.learned and r.out and r.reag and #r.reag >= 2 and not m[r.out] and not BB.NOMAKE[r.out] then
          m[r.out] = { rid = tonumber(rid) or rid, prof = pname, reag = r.reag, name = r.name,
                       per = ((r.outMin or 1) + (r.outMax or 1)) / 2 }
        end
      end
    end
    return m
  end
  -- 0.60.2: an unlearned copy on this character can be stale (Blizzard changed the flask recipes on 11 Dec), so
  -- use this character's learned copy, else any character's learned copy (reagents shown, still "not learned" here)
  function BB.Find(name)
    local lname = name:lower()
    local fb
    local function scan(c, mine)
      for pname, pr in pairs((c and c.recipes) or {}) do
        for rid, r in pairs(pr.list or {}) do
          if r.name and r.name:lower() == lname then
            if r.learned and mine then return { tonumber(rid) or rid, pname, r } end
            if r.learned and not mine then
              local copy = {}
              for k, v in pairs(r) do copy[k] = v end
              copy.learned = false
              return { tonumber(rid) or rid, pname, copy }
            end
            if mine then fb = fb or { tonumber(rid) or rid, pname, r } end
          end
        end
      end
    end
    local hit = scan(CharDB(), true)
    if not hit then
      local me = CharKey()
      for k, c in pairs(DB.chars or {}) do
        if k ~= me then hit = scan(c, false); if hit then break end end
      end
    end
    hit = hit or fb
    if hit then return hit[1], hit[2], hit[3] end
  end
  -- every item in the chain (all options, not just the chosen ones): for the live price search
  function BB.ChainIds(r, makers)
    local seen, ids = {}, {}
    local function walk(id, depth)
      if seen[id] or depth > 4 then return end
      seen[id] = true
      if not (Vend(id) and not Typ(id)) then ids[#ids + 1] = id end   -- vendor-only items have no AH price to search
      local mk = makers[id]
      if mk then for i = 1, #mk.reag, 2 do walk(mk.reag[i], depth + 1) end end
    end
    ids[#ids + 1] = r.out
    seen[r.out] = true
    for i = 1, #r.reag, 2 do walk(r.reag[i], 1) end
    return ids
  end
  -- cheapest way to get one unit: { c, how = "ah"|"vendor"|"make", ah, ahSrc, vend, make, mk }
  function BB.Cost(id, makers, depth, memo)
    if memo[id] then return memo[id] end
    local e = {}
    e.ah, e.ahSrc, e.ahAge = BB.AH(id)
    e.vend = Vend(id)
    if e.ah then e.c, e.how = e.ah, "ah" end
    if e.vend and (not e.c or e.vend < e.c) then e.c, e.how = e.vend, "vendor" end
    local mk = makers[id]
    if mk and depth < 4 then
      local sum = 0
      for i = 1, #mk.reag, 2 do
        local sub = BB.Cost(mk.reag[i], makers, depth + 1, memo)
        if not sub.c then sum = nil; break end
        sum = sum + sub.c * mk.reag[i + 1]
      end
      if sum then
        e.make, e.mk = sum / mk.per, mk
        if not e.c or e.make <= e.c then e.c, e.how = e.make, "make" end
      end
    end
    memo[id] = e
    return e
  end
  -- bill of materials for n; bags first
  function BB.Plan(rid, prof, r, n)
    local makers, memo = BB.Makers(), {}
    local per = ((r.outMin or 1) + (r.outMax or 1)) / 2
    local casts = math.ceil(n / per)
    local avail, init, need = {}, {}, {}
    local buy, vend, crafts, missing = {}, {}, {}, {}
    local function Have(id)
      if avail[id] == nil then avail[id] = ItemCount(id); init[id] = avail[id] end
      return avail[id]
    end
    local function Need(id, q, depth)
      need[id] = (need[id] or 0) + q
      local use = math.min(Have(id), q)
      avail[id] = avail[id] - use
      q = q - use
      if q <= 0 then return end
      local b = BB.Cost(id, makers, depth, memo)
      if b.how == "make" then
        local c = math.ceil(q / b.mk.per)
        local e = crafts[id] or { mk = b.mk, casts = 0, depth = depth }
        e.casts, e.depth = e.casts + c, math.max(e.depth, depth)
        crafts[id] = e
        for i = 1, #b.mk.reag, 2 do Need(b.mk.reag[i], b.mk.reag[i + 1] * c, depth + 1) end
      elseif b.how == "vendor" then vend[id] = (vend[id] or 0) + q
      elseif b.how == "ah" then buy[id] = (buy[id] or 0) + q
      else missing[id] = (missing[id] or 0) + q end
    end
    for i = 1, #r.reag, 2 do Need(r.reag[i], r.reag[i + 1] * casts, 1) end
    -- cash for the buys, walking the live price list for the WHOLE quantity (600 Dreamfoil cost more each than the
    -- cheapest listing); if fewer are listed than needed, the rest is priced at the last listed price
    local cash, maxU, avgU, short = 0, {}, {}, {}
    for id, q in pairs(buy) do
      local avg, last
      local age = LiveAge(id)
      if age and age < LIVE_AGE then
        avg, last = LadderCost(id, 0, q)
        if not avg then
          local got, c, lu = 0, 0, nil
          for _, row in ipairs(Ladder(id) or {}) do local t = math.min(row[2], q - got); got, c, lu = got + t, c + t * row[1], row[1]; if got >= q then break end end
          if lu then avg, last, short[id] = (c + (q - got) * lu) / q, lu, q - got end
        end
      end
      local u = avg or BB.AH(id) or 0
      avgU[id] = avg
      cash = cash + u * q
      maxU[id] = last and math.ceil(last * 1.03) + 1 or math.ceil(u * 1.15) + 1
    end
    for id, q in pairs(vend) do cash = cash + (Vend(id) or 0) * q end
    -- cost per item for THIS batch: everything you pay (at the depth-weighted price) plus what comes out of your
    -- bags, valued at its unit price
    local bagValue = 0
    for id, n0 in pairs(init) do
      local used = n0 - (avail[id] or n0)
      if used > 0 then bagValue = bagValue + used * ((BB.Cost(id, makers, 1, memo).c) or 0) end
    end
    local made = casts * per
    local unit = (cash + bagValue) / math.max(1, made)
    local unit1 = 0   -- the old way: cheapest listing per ingredient, for comparison
    for i = 1, #r.reag, 2 do unit1 = unit1 + (BB.Cost(r.reag[i], makers, 1, memo).c or 0) * r.reag[i + 1] end
    unit1 = unit1 / per
    return { rid = rid, prof = prof, r = r, n = n, casts = casts, per = per, buy = buy, vend = vend, crafts = crafts,
             missing = missing, init = init, need = need, unit = unit, unit1 = unit1, cash = cash, maxU = maxU, avgU = avgU,
             short = short, bagValue = bagValue, memo = memo, makers = makers }
  end
  local function Where(id)
    local a = DB.vendorAt and DB.vendorAt[id]
    if not a then return "Open a vendor that sells it (trade, alchemy or tailoring supplies)." end
    return ("Last seen at %s, %s%s. Any vendor that sells it works."):format(a.npc or "?", a.sub and (a.sub .. ", ") or "", a.zone or "?")
  end

  ---------------------------------------------------------------- state: DB.bb = { phase, name, n, steps, i, st }
  local function S() DB.bb = DB.bb or { phase = "price" }; return DB.bb end
  -- the picker's ticked list (0.44.0): BB.ITEMS minus what you unticked, plus what you ticked or built
  function BB.Favs()
    local off, add = (DB and DB.bbOff) or {}, (DB and DB.bbAdd) or {}
    local t, seen = {}, {}
    for _, n in ipairs(BB.ITEMS) do if not off[n] and not seen[n] then seen[n] = true; t[#t + 1] = n end end
    for _, n in ipairs(add) do if not off[n] and not seen[n] then seen[n] = true; t[#t + 1] = n end end
    return t
  end
  function BB.SetFav(n, on)
    DB.bbOff = DB.bbOff or {}; DB.bbAdd = DB.bbAdd or {}
    local base = false
    for _, x in ipairs(BB.ITEMS) do if x == n then base = true end end
    if on then
      DB.bbOff[n] = nil
      if not base then
        local have = false
        for _, x in ipairs(DB.bbAdd) do if x == n then have = true end end
        if not have then DB.bbAdd[#DB.bbAdd + 1] = n end
      end
    else
      if base then DB.bbOff[n] = true end
      for i = #DB.bbAdd, 1, -1 do if DB.bbAdd[i] == n then table.remove(DB.bbAdd, i) end end
    end
  end
  function BB.Name()
    local s = DB and DB.bb; local n = s and s.name
    if n and BB.Find(n) then return n end
    return BB.Favs()[1] or BB.ITEMS[1]
  end
  function BB.Qty() local s = DB and DB.bb; return math.max(1, math.floor(tonumber(s and s.n) or 5)) end
  function BB.Current()
    local key = BB.Name() .. ":" .. BB.Qty()
    if BB.cur and BB.curKey == key and GetTime() - (BB.curT or 0) < 2 then return BB.cur end
    local rid, prof, r = BB.Find(BB.Name())
    local res
    if not rid then res = { err = ("No recipe called '%s' in your exported recipes (open the profession window once)."):format(BB.Name()) }
    elseif not (r.reag and r.out) then res = { err = "No reagent data for this recipe yet (open the profession window once)." }
    else res = { p = BB.Plan(rid, prof, r, BB.Qty()) }
      if not r.learned then res.warn = ("You haven't learned %s yet: prices and buying only, no crafting."):format(r.name) end
    end
    BB.cur, BB.curKey, BB.curT = res, key, GetTime()
    return res
  end
  function BB.Reset() local s = S(); s.phase, s.steps, s.i, s.st, s.mix = "price", nil, nil, nil, nil; BB.cur = nil; ns.Refresh() end

  -- steps for one phase
  function BB.BuySteps(p)
    local steps = {}
    local ids = {}
    for id in pairs(p.buy) do ids[#ids + 1] = id end
    -- 0.62.1: vials last (herbs first, they move), then by name
    table.sort(ids, function(a, b)
      local va, vb = BB.IsVial(a), BB.IsVial(b)
      if va ~= vb then return vb end
      return ItemName(a) < ItemName(b)
    end)
    for _, id in ipairs(ids) do
      steps[#steps + 1] = { type = "buy", itemID = id, target = (p.init[id] or 0) + p.buy[id], maxUnit = p.maxU[id], fast = true }
    end
    for id, q in pairs(p.vend) do
      steps[#steps + 1] = { type = "vendor", itemID = id, target = (p.init[id] or 0) + q, where = Where(id) }
    end
    return steps
  end
  function BB.CraftSteps(p)
    local steps = { { type = "note", text = "Mailbox: collect what you bought (AH purchases arrive by mail). Then press." } }
    local cr = {}
    for id, e in pairs(p.crafts) do cr[#cr + 1] = { id = id, e = e } end
    table.sort(cr, function(a, b) if a.e.depth ~= b.e.depth then return a.e.depth > b.e.depth end return a.id < b.id end)
    for _, c in ipairs(cr) do
      steps[#steps + 1] = { type = "craft", prof = c.e.mk.prof, recipeID = c.e.mk.rid, itemID = c.id, name = c.e.mk.name,
                            qty = math.floor(c.e.casts * c.e.mk.per) }
    end
    steps[#steps + 1] = { type = "craft", prof = p.prof, recipeID = p.rid, itemID = p.r.out, name = p.r.name, qty = p.n }
    local bind = select(14, ItemInfo(p.r.out))   -- the global GetItemInfo is gone in Forever
    if bind ~= 1 then steps[#steps + 1] = { type = "post", itemID = p.r.out, qty = p.n, minUnit = math.ceil(p.unit / CUT) } end
    return steps
  end
  function BB.Start(phase, steps, p)
    local s = S()
    -- build everything first: if it fails, the old batch is left as it was instead of half-replaced
    local cs = p and BB.CraftSteps(p)
    s.phase, s.steps, s.i, s.st = phase, steps, 1, {}
    if p then s.unit, s.out, s.made, s.craftSteps, s.cash, s.spent = p.unit, p.r.out, time(), cs, p.cash, {} end
    Log(("builder: %s phase, %d steps, %d x %s"):format(phase, #steps, BB.Qty(), BB.Name()))
    ns.Refresh()
  end
  function BB.Next()
    local s = S()
    s.i, s.st = (s.i or 1) + 1, {}
    ns.quote, ns.quotePending, ns.postConfirm = nil, nil, nil
    ns.Refresh()
  end
  -- what this batch actually paid (confirmed AH buys + vendor buys), by item
  function BB.Spend(id, qty, total)
    local s = DB and DB.bb
    if not (s and s.phase == "buy" and s.spent) then return end
    local e = s.spent[id] or { q = 0, c = 0 }
    e.q, e.c = e.q + (qty or 0), e.c + (total or 0)
    s.spent[id] = e
  end
  function BB.Paid()
    local s = DB and DB.bb
    local q, c = 0, 0
    for _, e in pairs((s and s.spent) or {}) do q, c = q + e.q, c + e.c end
    return c, q
  end
  -- the always-visible money line: total cost of the batch vs what it sells for
  function BB.SummaryText()
    local s = DB and DB.bb or {}
    if s.mix then
      local t = BB.MixSummary(s.mix)
      local paid = BB.Paid()
      if (s.phase == "buy" or s.phase == "craft") and paid > 0 then t = t .. ("   |cffffd100Paid so far|r %s"):format(money(math.floor(paid))) end
      return t
    end
    local cur = BB.Current()
    local p = cur.p
    local inBatch = s.phase == "buy" or s.phase == "craft"
    local unit = inBatch and s.unit or (p and p.unit)
    local out = inBatch and s.out or (p and p.r.out)
    if not (unit and out) then return cur.err or "" end
    local n = BB.Qty()
    local sell, src, sage = BB.AH(out)
    local total = unit * n
    local G = function(c) return money(math.floor(c)) end
    local depthNote = ""
    if not inBatch and p and p.unit1 and p.unit > p.unit1 * 1.005 then
      depthNote = (" |cff888888(cheapest listings would be %s each)|r"):format(G(p.unit1))
    end
    local line1 = ("|cffffd100Cost|r |cffffffff%s|r for %d (%s each%s)      |cffffd100Sells|r %s each%s -> |cffffffff%s|r for %d after the 5%% cut"):format(
      G(total), n, G(unit), depthNote, sell and G(sell) or "?", src and (" (" .. BB.SrcText(src, sage) .. ")") or "",
      sell and G(sell * n * CUT) or "?", n)
    local line2 = ""
    if sell then
      local d = sell * n * CUT - total
      line2 = ("|cffffd100Profit|r %s%s|r (%s%s|r each)      |cffffd100Break-even|r %s each"):format(d >= 0 and "|cff33ff33+" or "|cffff5555-", G(math.abs(d)),
        d >= 0 and "|cff33ff33+" or "|cffff5555-", G(math.abs(d / n)), G(math.ceil(unit / CUT)))
    end
    local paid = BB.Paid()
    if inBatch and paid > 0 then
      line2 = line2 .. ("   |cffffd100Paid so far|r %s (plan %s)"):format(G(paid), G(s.cash or 0))
    end
    return line1 .. "\n" .. line2
  end

  -- run the current phase's step through the shared step deciders (one press = one action)
  local function RunStep()
    local s = S()
    local step = s.steps and s.steps[s.i]
    if not step then return nil end
    s.st = s.st or {}
    local f = D[step.type]
    if not f then return { label = "(?)", text = "unknown step " .. tostring(step.type) } end
    local d
    if step.type == "note" then d = { label = "OK", text = step.text, run = function() BB.Next() end }
    else d = f(step, s.st) end
    if d and d.done then BB.Next(); return RunStep() end
    if d and d.run and step.type == "vendor" then   -- count vendor spending too
      local r, st, id = d.run, s.st, step.itemID
      d.run = function() local b0 = st.bought or 0; r(); local got = (st.bought or 0) - b0; if got > 0 then BB.Spend(id, got, got * (Vend(id) or 0)) end end
    end
    d = d or {}
    d.text = ("[%d/%d] "):format(s.i, #s.steps) .. (d.text or "") .. (step.where and not ns.merchantOpen and step.type == "vendor" and ("\n" .. step.where) or "")
    return d
  end

  function BB.Decide(st)
    local s = S()
    if s.phase == "buy" or s.phase == "craft" then
      local d = RunStep()
      if d then return d end
      if s.phase == "buy" then
        local cs = s.craftSteps
        if not cs then local cur = BB.Current(); if not cur.p then return { label = "-", text = cur.err } end; cs = BB.CraftSteps(cur.p) end
        local cur2 = BB.Current()
        if s.mix then return { label = "3. Start craft phase", text = "Buy phase done. Next: collect mail, then craft the flasks.", run = function() BB.Start("craft", cs) end } end
        if cur2.warn then return { label = "New batch", text = "Buy phase done. " .. cur2.warn, run = function() BB.Reset() end } end
        return { label = "3. Start craft phase", text = "Buy phase done. Next: collect mail, craft the chain, then the item, then post (Skip the post step to keep them).",
                 run = function() BB.Start("craft", cs) end }
      end
      if s.mix then return { label = "New batch", text = "Done: the mix is crafted. Sell it with the Trader.", run = function() BB.Reset() end } end
      return { label = "New batch", text = ("Done: %d %s made and posted."):format(BB.Qty(), BB.Name()), run = function() BB.Reset() end }
    end
    -- price phase
    if s.mix then
      local m = s.mix
      local any = false
      for _, pr in ipairs(m.prods) do if pr.n > 0 then any = true end end
      local text = "Flask mix planned " .. date("%H:%M", m.t) .. ". Clear it (x next to Mix) to go back to single items."
      if not any then return { label = "(nothing profitable at these prices)", text = text } end
      if not ns.ahOpen then return { label = "(open the AH to buy)", text = text } end
      return { label = ("2. Start buy phase: flask mix (%s)"):format(money(math.floor(m.spent))), text = text, run = function() BB.StartMix(m) end }
    end
    local cur = BB.Current()
    if cur.err then return { label = "(pick an item you know)", text = cur.err } end
    local p = cur.p
    local warnLine = cur.warn and ("\n|cffffd100" .. cur.warn .. "|r") or ""
    if ns.pc and ns.pc.tag == "build" then
      return { label = "(searching)", text = ("Searching live prices %d/%d..."):format(ns.pc.i, #ns.pc.ids) }
    end
    local ids = BB.ChainIds(p.r, p.makers)
    local stale = {}
    for _, id in ipairs(ids) do local a = LiveAge(id); if not a or a >= LIVE_AGE then stale[#stale + 1] = id end end
    local now, nsrc, nage = BB.AH(p.r.out)
    local typ = now
    local function pr(sell, k) if not sell then return "?" end local d = (sell * CUT - p.unit) * (k or 1)
      return (d >= 0 and "|cff33ff33+" or "|cffff5555-") .. money(math.floor(math.abs(d))) .. "|r" end
    local m = Mkt(p.r.out) or {}
    local text = ("Cash for the buys: %s (what's in your bags is used first). Sells %s (%s) -> %s each.%s"):format(
      money(math.floor(p.cash)), typ and money(typ) or "?", BB.SrcText(nsrc, nage), pr(typ),
      nsrc == "live" and "" or "\nPrices marked ~ are the last price you saw (age in the tooltip), * are from the old market file: press Refresh at the AH.") .. warnLine
    if next(p.missing) then text = text .. "\n|cffff5555Some items have no price: get them yourself or search again.|r" end
    if #stale > 0 then
      if not ns.ahOpen then return { label = ("(open the AH: %d prices to check)"):format(#stale), text = text } end
      return { label = ("1. Check live prices (%d)"):format(#stale), text = text,
               run = function() ns.PriceCheck(function() BB.cur = nil; ns.Refresh() end, stale, "build") end }
    end
    return { label = ("2. Start buy phase: %d x %s (%s)"):format(p.n, p.r.name, money(math.floor(p.cash))), text = text,
             run = function() BB.Start("buy", BB.BuySteps(p), p) end }
  end


  ---------------------------------------------------------------- 0.61.0 flask mix: spread a gold budget over several flasks
  -- Greedy: add one flask at a time, always the kind with the most profit on that next flask. Its cost walks the live
  -- AH listings of its herbs (Black Lotus and Dreamfoil are shared, so each kind makes the others' herbs dearer); its
  -- sell price is the cheapest listing now, lowered MIX_STEP per flask of that kind you already hold, list or plan
  -- (more of one kind moves its market and sells slower). Herbs in your bags are used first (no cash, valued at the
  -- cheapest listing). Stops when the budget is spent or no kind makes a profit on its next flask.
  BB.MIX = { 13511, 13512, 13510, 274273 }   -- Distilled Wisdom, Supreme Power, Titans, Natural Accuracy (0.61.3)
  BB.MIX_STEP = 0          -- 0.61.1: no price drop per flask by default (/fp mix <gold> <step%> to add one)
  BB.MIX_GAP = 10           -- most made minus fewest made, among kinds still worth making
  BB.MIX_DEP = 250                   -- 1-hour flask deposit (refunded on sale, lost when it doesn't sell)
  BB.LiveAge, BB.LIVE_AGE, BB.S = LiveAge, LIVE_AGE, S
  function BB.MixIds(list)
    local makers, ids, seen = BB.Makers(), {}, {}
    for _, out in ipairs(list or BB.MIX) do
      local mk = makers[out]
      if mk then
        if not seen[out] then seen[out] = true; ids[#ids + 1] = out end
        for i = 1, #mk.reag, 2 do local id = mk.reag[i]; if not seen[id] and not (Vend(id) and not Typ(id)) then seen[id] = true; ids[#ids + 1] = id end end
      end
    end
    return ids
  end
  -- 0.62.0 opts (Flask mix window): ids = flasks to consider (default BB.MIX); max[id] = cap in flasks;
  -- minProfit = smallest profit per flask worth making (copper); gap = balance rule (0 = off);
  -- fixed[id] = exact counts to price instead of optimising (one craft of each kind in turn, budget and losses ignored)
  function BB.Mix(budget, step, opts)
    opts = opts or {}
    step = step or BB.MIX_STEP
    local list, fixed, maxQ, minP = opts.ids or BB.MIX, opts.fixed, opts.max or {}, opts.minProfit
    local makers = BB.Makers()
    local pools, prods, missing = {}, {}, {}
    local function Pool(id)
      if pools[id] then return pools[id] end
      local pl = { id = id, bag = ItemCount(id), bag0 = ItemCount(id), i = 1, used = 0, buy = 0, cash = 0, need = 0 }
      local v = Vend(id)
      local age = LiveAge(id)
      local L = (age and age < LIVE_AGE) and Ladder(id) or nil
      if L and #L > 0 and not (v and v <= L[1][1]) then
        pl.L, pl.src = L, "live"
        pl.ref, pl.tail = L[1][1], L[#L][1]
      elseif v then
        pl.L, pl.src, pl.vendor, pl.ref, pl.tail = {}, "vendor", true, v, v
      else
        local a, src = BB.AH(id)
        pl.L, pl.src, pl.ref, pl.tail = {}, src or "none", a, a
      end
      pools[id] = pl
      return pl
    end
    -- cash and full cost (cash + herbs from bags at their price) of q units; commit = really take them
    local function Take(pl, q, commit)
      local bag, i, used, last = pl.bag, pl.i, pl.used, pl.last
      local cash, val = 0, 0
      local fromBag = math.min(bag, q)
      bag, q = bag - fromBag, q - fromBag
      val = fromBag * (pl.ref or 0)
      local bought = q
      local short = 0
      while q > 0 do
        local row = pl.L[i]
        if not row then
          if not pl.tail then return nil end
          cash, last = cash + q * pl.tail, pl.tail
          if not pl.vendor then short = short + q end
          q = 0
        else
          local a = math.min(row[2] - used, q)
          cash, q, used, last = cash + a * row[1], q - a, used + a, row[1]
          if used >= row[2] then i, used = i + 1, 0 end
        end
      end
      if commit then
        pl.bag, pl.i, pl.used, pl.last = bag, i, used, last
        pl.buy, pl.cash, pl.need = pl.buy + bought, pl.cash + cash, pl.need + fromBag + bought
        pl.short = (pl.short or 0) + short
      end
      return cash, cash + val
    end
    for _, out in ipairs(list) do
      local mk = makers[out]
      if not mk then missing[#missing + 1] = ItemName(out)
      else
        local sell, src = BB.AH(out)
        local stock = ItemCount(out) + ListedByMe(out)
        local pr = { id = out, mk = mk, sell = sell, src = src, stock = stock, n = 0, casts = 0, cash = 0, cost = 0, profit = 0 }
        for i = 1, #mk.reag, 2 do Pool(mk.reag[i]) end
        prods[#prods + 1] = pr
      end
    end
    -- 0.61.2: balance rule: the most made of one kind may be at most BB.MIX_GAP above the fewest made (every kind you
    -- know that has a price). So when one kind stops paying, the others stop at most GAP flasks above it.
    local gap = opts.gap or BB.MIX_GAP
    if gap <= 0 then gap = math.huge end
    local spent, guard = 0, 0
    while guard < 2000 do
      guard = guard + 1
      local cands, minN = {}, nil
      for _, pr in ipairs(prods) do
        local per = pr.mk.per
        local capped
        if fixed then capped = pr.n >= (fixed[pr.id] or 0)
        else capped = maxQ[pr.id] and pr.n + per > maxQ[pr.id]; if capped then pr.stop = "max" end end
        if not capped and (pr.sell or fixed) then
          local cash, full = 0, 0
          for i = 1, #pr.mk.reag, 2 do
            local c, f = Take(pools[pr.mk.reag[i]], pr.mk.reag[i + 1], false)
            if not c then cash = nil; break end
            cash, full = cash + c, full + f
          end
          if cash and (fixed or spent + cash <= budget) then
            local price = (pr.sell or 0) * math.max(0.5, 1 - step * (pr.stock + pr.n))
            local profit = (price * CUT - BB.MIX_DEP) * per - full
            if fixed or (profit > 0 and (not minP or profit >= minP * per)) then cands[#cands + 1] = { pr = pr, cash = cash, full = full, profit = profit, price = price }
            else pr.stop = "loss" end
          elseif cash then pr.stop = "budget"
          else pr.stop = "noprice" end
          if not minN or pr.n < minN then minN = pr.n end
        end
      end
      local best
      for _, c in ipairs(cands) do
        local per = c.pr.mk.per
        if fixed then
          if not best or c.pr.n < best.pr.n then best = c end
        elseif c.pr.n + per - minN <= gap and (not best or c.profit / per > best.profit / best.pr.mk.per) then best = c end
      end
      if not best then
        if not fixed then for _, c in ipairs(cands) do c.pr.stop = "gap" end end
        break
      end
      best.pr.stop = nil
      local pr = best.pr
      for i = 1, #pr.mk.reag, 2 do Take(pools[pr.mk.reag[i]], pr.mk.reag[i + 1], true) end
      pr.casts, pr.n = pr.casts + 1, pr.n + pr.mk.per
      pr.cash, pr.cost, pr.profit, pr.lastPrice = pr.cash + best.cash, pr.cost + best.full, pr.profit + best.profit, best.price
      spent = spent + best.cash
    end
    local herbs = {}
    for id, pl in pairs(pools) do if pl.need > 0 then herbs[#herbs + 1] = pl end end
    table.sort(herbs, function(a, b) return a.cash > b.cash end)
    local profit = 0
    for _, pr in ipairs(prods) do profit = profit + pr.profit end
    return { budget = budget, step = step, spent = spent, profit = profit, prods = prods, herbs = herbs, pools = pools, missing = missing, t = time(),
             gap = gap, fixed = fixed and true or nil }
  end
  function BB.MixSummary(m)
    local G = function(c) return money(math.floor(c)) end
    local parts = {}
    for _, pr in ipairs(m.prods) do
      local nm = ItemName(pr.id):gsub("^Flask of ", "")
      if pr.n > 0 then parts[#parts + 1] = ("%d %s (%s each)"):format(pr.n, nm, G(pr.cost / pr.n))
      else parts[#parts + 1] = ("|cff8888880 %s (%s)|r"):format(nm, pr.sell and "not profitable now" or "no price") end
    end
    local l1 = ("|cffffd100Mix|r for %s: %s"):format(G(m.budget), #parts > 0 and table.concat(parts, ", ") or "|cffff5555nothing profitable|r")
    local l2 = ("|cffffd100Cash|r %s   |cffffd100Expected profit|r %s%s|r after the 5%% cut, at today's cheapest listing%s"):format(
      G(m.spent), m.profit >= 0 and "|cff33ff33+" or "|cffff5555-", G(math.abs(m.profit)),
      m.step > 0 and ("   |cff888888(sell price -%.1f%% per flask of a kind you hold or plan)|r"):format(m.step * 100) or "")
    if m.budget - m.spent > 20000 then
      local why = {}
      for _, pr in ipairs(m.prods) do
        local nm = ItemName(pr.id):gsub("^Flask of ", "")
        if pr.stop == "loss" then why[#why + 1] = nm .. ": next one would lose money"
        elseif pr.stop == "gap" then why[#why + 1] = nm .. (": held by the %d-flask rule"):format(m.gap or BB.MIX_GAP)
        elseif pr.stop == "budget" then why[#why + 1] = nm .. ": next one doesn't fit the budget" end
      end
      if #why > 0 then l2 = l2 .. "\n|cffffd100Stopped|r " .. G(m.budget - m.spent) .. " short: " .. table.concat(why, "; ") end
    end
    return l1 .. "\n" .. l2
  end
  -- rows for the Builder list: the flasks, then each herb with what to buy
  function BB.MixRows(m)
    local rows = {}
    for _, pr in ipairs(m.prods) do
      rows[#rows + 1] = { id = pr.id, depth = 0, q = pr.n, have = pr.stock, how = pr.n > 0 and "make" or "-", get = pr.n, tot = nil,
                          e = { ah = pr.sell, ahSrc = pr.src, make = pr.n > 0 and pr.cost / pr.n or nil } }
    end
    for _, pl in ipairs(m.herbs) do
      rows[#rows + 1] = { id = pl.id, depth = 1, q = pl.need, have = pl.bag0, how = pl.buy == 0 and "-" or (pl.vendor and "vendor" or "ah"), get = pl.buy,
                          tot = pl.cash, avg = pl.buy > 0 and pl.cash / pl.buy or nil, short = (pl.short or 0) > 0 and pl.short or nil,
                          e = { ah = (not pl.vendor) and pl.ref or nil, ahSrc = pl.src, vend = pl.vendor and pl.ref or nil } }
    end
    return rows
  end
  -- 0.62.1: buy order = AH herbs first (most cash first), then vials on the AH, then vendor items
  function BB.IsVial(id) local n = ItemName(id) or ""; return n:find("Vial", 1, true) ~= nil end
  function BB.StartMix(m)
    local steps = {}
    local function pass(want)
      for _, pl in ipairs(m.herbs) do
        if pl.buy > 0 then
          local kind = pl.vendor and 3 or (BB.IsVial(pl.id) and 2 or 1)
          if kind == want then
            if pl.vendor then steps[#steps + 1] = { type = "vendor", itemID = pl.id, target = pl.bag0 + pl.buy, where = Where(pl.id) }
            else steps[#steps + 1] = { type = "buy", itemID = pl.id, target = pl.bag0 + pl.buy, maxUnit = math.ceil((pl.last or pl.ref) * 1.03) + 1, fast = true } end
          end
        end
      end
    end
    pass(1); pass(2); pass(3)
    local cs = { { type = "note", text = "Mailbox: collect what you bought (AH purchases arrive by mail). Then press." } }
    for _, pr in ipairs(m.prods) do
      if pr.n > 0 then cs[#cs + 1] = { type = "craft", prof = pr.mk.prof, recipeID = pr.mk.rid, itemID = pr.id, name = pr.mk.name, qty = pr.n } end
    end
    local s = S()
    s.phase, s.steps, s.i, s.st = "buy", steps, 1, {}
    s.craftSteps, s.cash, s.spent, s.made = cs, m.spent, {}, time()
    s.unit, s.out = nil, nil
    Log(("builder: mix buy phase, %d steps, budget %d, plan %s"):format(#steps, m.budget,
      table.concat((function() local t = {} for _, pr in ipairs(m.prods) do t[#t + 1] = pr.id .. "x" .. pr.n end return t end)(), " ")))
    ns.Refresh()
  end
  -- price check what the mix needs, then plan it
  function BB.PlanMix(budget, step)
    local s = S()
    if s.phase ~= "price" then P("builder: finish or reset the current batch first") return end
    local function go()
      local ok, m = pcall(BB.Mix, budget, step)
      if not ok then P("|cffff5555mix error:|r " .. tostring(m)) return end
      s.mix = m; BB.cur = nil
      P(BB.MixSummary(m))
      for _, pl in ipairs(m.herbs) do
        if pl.buy > 0 then P(("  buy %d %s for %s (up to %s each)%s"):format(pl.buy, ItemName(pl.id), money(math.floor(pl.cash)), money(pl.last or pl.ref or 0), pl.src ~= "live" and pl.src ~= "vendor" and (" |cffff8800(" .. pl.src .. " price)|r") or "")) end
      end
      if #m.missing > 0 then P("  not learned: " .. table.concat(m.missing, ", ")) end
      ns.ShowWin("build", true); ns.Refresh()
    end
    local stale = {}
    for _, id in ipairs(BB.MixIds()) do local a = LiveAge(id); if not a or a >= LIVE_AGE then stale[#stale + 1] = id end end
    if #stale > 0 and ns.ahOpen then
      if ns.pc then P("a price check is already running") return end
      P(("mix: checking %d live prices first..."):format(#stale))
      ns.PriceCheck(go, stale, "build")
    else
      if #stale > 0 then P("|cffff8800mix: AH closed, using the last prices seen|r") end
      go()
    end
  end
  ---------------------------------------------------------------- window
  table.insert(ORDER, "build")
  WIN_NAME.build = "Builder"
  DEFAULT_POS.build = { "CENTER", "CENTER", 0, 20 }
  BB.COLS = {
    { k = "name", x = 22, w = 150, h = "Item" },
    { k = "q", x = 174, w = 40, j = "RIGHT", h = "Need" },
    { k = "have", x = 216, w = 36, j = "RIGHT", h = "Have" },
    { k = "ah", x = 256, w = 66, j = "RIGHT", h = "AH" },
    { k = "vend", x = 324, w = 54, j = "RIGHT", h = "Vendor" },
    { k = "make", x = 380, w = 66, j = "RIGHT", h = "Craft" },
    { k = "pick", x = 452, w = 70, h = "Choice" },
    { k = "get", x = 524, w = 44, j = "RIGHT", h = "To get" },
    { k = "tot", x = 570, w = 70, j = "RIGHT", h = "Cash" },
  }
  function BB.Rows(p)
    local rows = {}
    local function walk(id, depth)
      for _, x in ipairs(rows) do if x.id == id then return end end
      local e = p.memo[id] or BB.Cost(id, p.makers, depth + 1, p.memo)
      local get, how = 0, e.how
      if p.buy[id] then get = p.buy[id] elseif p.vend[id] then get = p.vend[id]
      elseif p.crafts[id] then get = math.floor(p.crafts[id].casts * p.crafts[id].mk.per)
      elseif p.missing[id] then get, how = p.missing[id], "missing" end
      local tot
      if p.buy[id] then tot = (p.avgU[id] or BB.AH(id) or 0) * get elseif p.vend[id] then tot = (Vend(id) or 0) * get end
      rows[#rows + 1] = { id = id, depth = depth, q = p.need[id] or 0, have = p.init[id] or ItemCount(id), e = e, how = how, get = get, tot = tot,
                          avg = p.buy[id] and p.avgU[id], short = p.short[id] }
      local mk = e.mk
      if mk and how == "make" then for i = 1, #mk.reag, 2 do walk(mk.reag[i], depth + 1) end end
    end
    for i = 1, #p.r.reag, 2 do walk(p.r.reag[i], 0) end
    return rows
  end
  function BB.Row(w, i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, w.content)
    r:SetSize(640, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 21); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(BB.COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r:SetScript("OnEnter", function(self)
      local x = self.x; if not x then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(x.id)
      local e = x.e or {}
      GameTooltip:AddLine(("AH %s (%s), vendor %s, craft %s per unit."):format(e.ah and money(math.floor(e.ah)) or "-", BB.SrcText(e.ahSrc, e.ahAge),
        e.vend and money(e.vend) or "-", e.make and money(math.floor(e.make)) or "-"), 1, 0.82, 0, true)
      if x.avg and x.get > 0 then
        GameTooltip:AddLine(("Buying %d: average %s each (cheapest %s)."):format(x.get, money(math.floor(x.avg)), e.ah and money(math.floor(e.ah)) or "-"), 1, 1, 1, true)
      end
      if x.short then GameTooltip:AddLine(("Only %d listed: the other %d are priced at the last listing."):format(x.get - x.short, x.short), 1, 0.33, 0.33, true) end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end
  local function M(c) return c and money(math.floor(c)) or "-" end
  local function Mark(v, pick) if not v then return "-" end return pick and ("|cff33ff33" .. M(v) .. "|r") or M(v) end
  function ns.FillBuildList(w)
    if w.pick then w.pick:SetText(BB.Name() .. "  v") end
    local cur = BB.Current()
    local mx = DB.bb and DB.bb.mix
    local rows = (mx and BB.MixRows(mx)) or (cur.p and BB.Rows(cur.p)) or {}
    for i, x in ipairs(rows) do
      local r = BB.Row(w, i)
      r.x = x
      r.icon:SetTexture(Icon(x.id))
      r.icon:ClearAllPoints(); r.icon:SetPoint("LEFT", 2 + x.depth * 10, 0)
      r.name:ClearAllPoints(); r.name:SetPoint("LEFT", 22 + x.depth * 10, 0); r.name:SetWidth(150 - x.depth * 10)
      r.name:SetText(ItemName(x.id))
      r.q:SetText(tostring(x.q)); r.have:SetText(tostring(x.have or 0))
      local e = x.e or {}
      -- for what you buy: the average price you'll pay for the whole quantity (tooltip has the cheapest listing)
      local shown = (x.avg and x.get > 0) and x.avg or e.ah
      local ah = shown and (Mark(shown, x.how == "ah") .. (e.ahSrc == "seen" and "|cffaaaaaa~|r" or (e.ahSrc == "old" and "|cffff8800*|r" or "")) .. (x.short and "|cffff5555!|r" or "")) or "-"
      r.ah:SetText(ah)
      r.vend:SetText(Mark(e.vend, x.how == "vendor"))
      r.make:SetText(Mark(e.make, x.how == "make"))
      local pick = ({ ah = "buy AH", vendor = "vendor", make = "craft", missing = "|cffff5555no price|r" })[x.how or ""] or "-"
      if x.get == 0 then pick = "|cff888888have|r" end
      r.pick:SetText(pick)
      r.get:SetText(x.get > 0 and tostring(x.get) or "")
      r.tot:SetText(x.tot and x.get > 0 and M(x.tot) or "")
      r.bg:SetColorTexture(0, 0, 0, i % 2 == 0 and 0.15 or 0)
      r:Show()
    end
    for j = #rows + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, #rows * 21))
    local okS, txt = pcall(BB.SummaryText)
    w.sum:SetText(okS and txt or ("summary error: " .. tostring(txt)))
    local s = DB.bb or {}
    w.phase:SetText(("Phase: %s%s"):format(
      s.phase == "buy" and "|cffffd1002. Buy|r" or s.phase == "craft" and "|cffffd1003. Craft|r" or "|cffffd1001. Price|r",
      (s.steps and s.i) and ("  step %d/%d"):format(math.min(s.i, #s.steps), #s.steps) or ""))
    local locked = s.phase == "buy" or s.phase == "craft"
    if locked then w.qtyBox:Disable() else w.qtyBox:Enable() end
    if s.phase ~= "price" then w.skipBtn:Show(); w.resetBtn:Show() else w.skipBtn:Hide(); w.resetBtn:Hide() end
  end

  local w = MakeWin("build", function(st) return BB.Decide(st) end, "ForeverPlanBuildButton")
  local f = w.f
  f:SetSize(940, 400)
  if f.SetBackdropColor then f:SetBackdropColor(0.03, 0.03, 0.08, 0.9) end
  local function Txt(t, x, y, font)
    local l = f:CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall"); l:SetPoint("TOPLEFT", x, y); l:SetText(t); return l
  end
  Txt("Make", 10, -27)
  -- picker (0.44.0): one button showing the current item; click opens a list with a filter box. Ticked items (your
  -- list) come first, then every recipe you know. Click a name to build it; the tick keeps it on your list.
  local pick = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  pick:SetSize(200, 20); pick:SetPoint("TOPLEFT", 44, -22)
  local list = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  list:SetPoint("TOPLEFT", pick, "BOTTOMLEFT", 0, -2)
  list:SetSize(300, 360)
  list:SetFrameStrata("DIALOG")
  if list.SetBackdrop then
    list:SetBackdrop({ bgFile = "Interface/Tooltips/UI-Tooltip-Background", edgeFile = "Interface/Tooltips/UI-Tooltip-Border", edgeSize = 12,
                       insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    list:SetBackdropColor(0.05, 0.05, 0.1, 0.97)
  end
  list:Hide()
  local filt = CreateFrame("EditBox", nil, list, "InputBoxTemplate"); filt:SetSize(180, 18); filt:SetPoint("TOPLEFT", 12, -8); filt:SetAutoFocus(false)
  local fl = list:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); fl:SetPoint("LEFT", filt, "RIGHT", 6, 0); fl:SetText("filter")
  local lsf = CreateFrame("ScrollFrame", "ForeverPlanBuildPickScroll", list, "UIPanelScrollFrameTemplate")
  lsf:SetPoint("TOPLEFT", 6, -30); lsf:SetPoint("BOTTOMRIGHT", -28, 6)
  local lc = CreateFrame("Frame", nil, lsf); lc:SetSize(262, 10); lsf:SetScrollChild(lc)
  local lrows = {}
  local function Cands()
    local favs, on, seen, out = BB.Favs(), {}, {}, {}
    for _, n in ipairs(favs) do on[n] = true end
    local q = (filt:GetText() or ""):lower()
    local function add(n, prof) if n and not seen[n] and (q == "" or n:lower():find(q, 1, true)) then seen[n] = true; out[#out + 1] = { n = n, on = on[n], prof = prof } end end
    for _, n in ipairs(favs) do add(n, "list") end
    local rest = {}
    for prof, pr in pairs(CharDB().recipes or {}) do
      for _, r in pairs(pr.list or {}) do if r.learned and r.name and r.out then rest[#rest + 1] = { n = r.name, prof = prof } end end
    end
    table.sort(rest, function(a, b) return a.n < b.n end)
    for _, x in ipairs(rest) do add(x.n, x.prof) end
    return out
  end
  local function FillList()
    if not list:IsShown() then return end
    local c = Cands()
    for i, x in ipairs(c) do
      local r = lrows[i]
      if not r then
        r = CreateFrame("Frame", nil, lc); r:SetSize(262, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 20)
        r.cb = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate"); r.cb:SetSize(20, 20); r.cb:SetPoint("LEFT", 0, 0)
        r.b = CreateFrame("Button", nil, r); r.b:SetPoint("LEFT", 22, 0); r.b:SetSize(238, 20)
        r.b:SetHighlightTexture("Interface/QuestFrame/UI-QuestTitleHighlight", "ADD")
        r.t = r.b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); r.t:SetPoint("LEFT", 4, 0); r.t:SetWidth(170); r.t:SetJustifyH("LEFT"); NoWrap(r.t)
        r.p = r.b:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"); r.p:SetPoint("RIGHT", -4, 0); r.p:SetWidth(62); r.p:SetJustifyH("RIGHT"); NoWrap(r.p)
        r.cb:SetScript("OnClick", function(self) if r.n then BB.SetFav(r.n, self:GetChecked() and true or false); FillList() end end)
        r.b:SetScript("OnClick", function()
          if not r.n then return end
          local st = S()
          if st.phase ~= "price" then P("builder: finish or reset the current batch first") return end
          BB.SetFav(r.n, true)
          list:Hide()
          st.name = r.n; BB.cur = nil; ns.Refresh()
        end)
        lrows[i] = r
      end
      r.n = x.n
      r.cb:SetChecked(x.on and true or false)
      r.t:SetText(x.n)
      r.p:SetText(x.prof)
      r:Show()
    end
    for i = #c + 1, #lrows do lrows[i]:Hide() end
    lc:SetHeight(math.max(10, #c * 20))
  end
  filt:SetScript("OnTextChanged", function() FillList() end)
  filt:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  list:SetScript("OnShow", FillList)
  pick:SetScript("OnClick", function() if list:IsShown() then list:Hide() else list:Show() end end)
  w.pick = pick
  local qx = 44 + 200 + 10
  Txt("How many", qx, -27)
  local e = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  e:SetSize(36, 18); e:SetPoint("TOPLEFT", qx + 62, -23); e:SetAutoFocus(false)
  if e.SetNumeric then e:SetNumeric(true) end
  local function commit() local n = tonumber(e:GetText()); if n and n > 0 then S().n = math.floor(n) end; e:SetText(tostring(BB.Qty())); BB.cur = nil; ns.Refresh() end
  e:SetScript("OnEnterPressed", function() commit(); e:ClearFocus() end)
  e:SetScript("OnEditFocusLost", commit)
  e:SetScript("OnEscapePressed", function() e:SetText(tostring(BB.Qty())); e:ClearFocus() end)
  w.qtyBox = e
  for k, d in ipairs({ -1, 1 }) do
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetSize(22, 20); b:SetPoint("TOPLEFT", qx + 100 + (k - 1) * 23, -22); b:SetText(d < 0 and "-" or "+")
    b:SetScript("OnClick", function() if S().phase ~= "price" then return end S().n = math.max(1, BB.Qty() + d); e:SetText(tostring(BB.Qty())); BB.cur = nil; ns.Refresh() end)
  end
  w.phase = Txt("", qx + 154, -27, "GameFontHighlightSmall")
  -- 0.61.0: flask mix: gold to spend -> how many of each flask (greedy, see BB.Mix)
  local mxX = 640
  Txt("Mix g", mxX, -27)
  local mb = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  mb:SetSize(50, 18); mb:SetPoint("TOPLEFT", mxX + 38, -23); mb:SetAutoFocus(false)
  if mb.SetNumeric then mb:SetNumeric(true) end
  local function planMix()
    local g = tonumber(mb:GetText())
    if not g or g <= 0 then P("builder: type how much gold to spend on the flask mix") return end
    S().mixG = g
    BB.PlanMix(g * 10000, S().mixStep)
    mb:ClearFocus()
  end
  mb:SetScript("OnEnterPressed", planMix)
  mb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  local mp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  mp:SetSize(70, 20); mp:SetPoint("TOPLEFT", mxX + 94, -22); mp:SetText("Plan mix")
  mp:SetScript("OnClick", planMix)
  mp:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
    GameTooltip:AddLine("Flask mix", 1, 0.82, 0)
    GameTooltip:AddLine("How many of each flask you know (Wisdom, Supreme Power, Titans, Natural Accuracy) to make with this much gold. One flask at a time goes to the kind with the most profit on that next flask: herb costs walk the live listings (shared herbs get dearer for all); each flask sells at today's cheapest listing. It stops when the budget is spent or the next flask of every kind would lose money. The most made of one kind is at most 10 above the fewest made of any kind you know.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  mp:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local mc = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  mc:SetSize(22, 20); mc:SetPoint("LEFT", mp, "RIGHT", 2, 0); mc:SetText("x")
  mc:SetScript("OnClick", function() local st = S(); if st.phase ~= "price" then P("builder: finish or reset the batch first") return end st.mix = nil; BB.cur = nil; ns.Refresh() end)
  f:HookScript("OnShow", function() if S().mixG then mb:SetText(tostring(S().mixG)) end end)
  for _, c in ipairs(BB.COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -48); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanBuildScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -60); sf:SetPoint("BOTTOMRIGHT", -28, 116)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(640, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  local sum = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  sum:SetPoint("BOTTOMLEFT", 8, 72); sum:SetPoint("RIGHT", -8, 0); sum:SetHeight(38); sum:SetJustifyH("LEFT"); sum:SetJustifyV("TOP")
  w.sum = sum
  local sep = f:CreateTexture(nil, "ARTWORK"); sep:SetColorTexture(1, 0.82, 0, 0.25); sep:SetHeight(1)
  sep:SetPoint("BOTTOMLEFT", 8, 112); sep:SetPoint("RIGHT", -8, 0)
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(38)
  w.doBtn:SetSize(330, 22)
  -- Skip = skip this step (also in the buy and craft phases); Reset = drop the batch, back to pricing
  w.skipBtn:SetScript("OnClick", function() if S().phase ~= "price" then Log("builder: skip step " .. tostring(S().i)); BB.Next() end end)
  local rb = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  rb:SetSize(70, 22); rb:SetPoint("LEFT", w.skipBtn, "RIGHT", 4, 0); rb:SetText("Reset")
  rb:SetScript("OnClick", function() Log("builder: reset"); BB.Reset() end)
  w.resetBtn = rb
  -- Refresh (0.42.3): re-search every item in the chain now, even prices still inside the 15-minute window
  local fb = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  fb:SetSize(70, 22); fb:SetPoint("LEFT", rb, "RIGHT", 4, 0); fb:SetText("Refresh")
  fb:SetScript("OnClick", function()
    if S().phase ~= "price" then P("builder: Refresh is for the pricing step (buy steps check live prices themselves)") return end
    if not ns.ahOpen then P("builder: open the AH to refresh prices") return end
    if ns.pc then P("a price check is already running") return end
    local cur = BB.Current()
    if not cur.p then P("builder: pick an item you know first") return end
    ns.PriceCheck(function() BB.cur = nil; ns.Refresh() end, BB.ChainIds(cur.p.r, cur.p.makers), "build", 0)
  end)
  w.refreshBtn = fb
  f:HookScript("OnShow", function() e:SetText(tostring(BB.Qty())) end)
end

---------------------------------------------------------------- 0.62.0 Flask mix window: pick flasks, set limits, one press for the best mix, then tweak
-- /fp mix (or the launcher's Mix button). Tick the flasks that take part and set the limits on the top row:
--   Budget g       gold to spend (herbs in your bags are used first and cost no cash)
--   Min profit g   smallest profit per flask worth making (0 = any profit)
--   Balance        most made minus fewest made among the ticked kinds (0 = off)
--   Drop %         sell price lowered this much per flask of a kind you already hold, list or plan
--   Max            per flask: never more than this many (empty = no cap)
-- Optimise = the Builder's greedy mix (one flask at a time to the kind with the most profit on that next flask; shared
-- herbs walk the live listings, so each kind makes the others' herbs dearer). Then change any count with - / + or by
-- typing: every number re-prices those exact counts. "Next" = profit of one more of that kind on top of the counts.
-- The big button hands the counts to the Builder: buy phase, mailbox, craft phase.
do
  local BB = ns.BB
  local MX = {}
  ns.MX = MX
  table.insert(ORDER, "mix")
  WIN_NAME.mix = "Flask mix"
  DEFAULT_POS.mix = { "CENTER", "CENTER", 0, -40 }
  local function C()
    DB.mixw = DB.mixw or {}
    local c = DB.mixw
    c.sel, c.max, c.qty, c.extra, c.manual = c.sel or {}, c.max or {}, c.qty or {}, c.extra or {}, c.manual or {}
    if not c.v then
      c.v = 1
      for _, id in ipairs(BB.MIX) do c.sel[id] = true end
      c.budget = (DB.bb and tonumber(DB.bb.mixG)) or 1000
      c.minP, c.gap, c.step = 0, BB.MIX_GAP, 0
    end
    return c
  end
  MX.C = C
  function MX.Ids()
    local c, out, seen = C(), {}, {}
    for _, id in ipairs(BB.MIX) do if not seen[id] then seen[id] = true; out[#out + 1] = id end end
    for _, id in ipairs(c.extra) do if not seen[id] then seen[id] = true; out[#out + 1] = id end end
    return out
  end
  function MX.Sel()
    local c, out = C(), {}
    for _, id in ipairs(MX.Ids()) do if c.sel[id] then out[#out + 1] = id end end
    return out
  end
  local function Opts(fixed)
    local c = C()
    local mx = {}
    for id, v in pairs(c.max) do if tonumber(v) and v > 0 then mx[id] = v end end
    return { ids = MX.Sel(), max = mx, minProfit = (c.minP or 0) > 0 and c.minP or nil, gap = c.gap or 0, fixed = fixed }
  end
  local function Run(fixed)
    local c = C()
    return pcall(BB.Mix, (c.budget or 0) * 10000, (c.step or 0) / 100, Opts(fixed))
  end
  -- the counts you have now, priced (cached for 2 s: the window refreshes often)
  function MX.Eval()
    local c = C()
    local fixed, key = {}, {}
    for _, id in ipairs(MX.Sel()) do
      fixed[id] = math.max(0, math.floor(tonumber(c.qty[id]) or 0)); key[#key + 1] = id .. "=" .. fixed[id]
    end
    key = table.concat(key, ",") .. "|" .. (c.budget or 0) .. "|" .. (c.step or 0)
    local cc = MX.cache
    if cc and cc.key == key and GetTime() - cc.t < 2 then return cc.m, cc.nxt end
    local ok, m = Run(fixed)
    if not ok then return nil, nil, m end
    -- "Next": profit of one more flask of each kind on top of these counts
    local nxt = {}
    local makers = BB.Makers()
    for _, id in ipairs(MX.Sel()) do
      local mk = makers[id]
      if mk then
        local f2 = {}
        for k, v in pairs(fixed) do f2[k] = v end
        f2[id] = (f2[id] or 0) + mk.per
        local ok2, m2 = Run(f2)
        if ok2 and m2 then
          local d
          for _, pr in ipairs(m2.prods) do if pr.id == id then d = pr end end
          local before
          for _, pr in ipairs(m.prods) do if pr.id == id then before = pr end end
          -- the other kinds' profit moves too (shared herbs): count the whole change
          if d and before and d.n > before.n then nxt[id] = { profit = (m2.profit - m.profit) / mk.per, cash = (m2.spent - m.spent) / mk.per } end
        end
      end
    end
    MX.cache = { key = key, t = GetTime(), m = m, nxt = nxt }
    return m, nxt
  end
  local function Stale(force)
    local stale = {}
    for _, id in ipairs(BB.MixIds(MX.Sel())) do
      local a = BB.LiveAge(id)
      if force or not a or a >= BB.LIVE_AGE then stale[#stale + 1] = id end
    end
    return stale
  end
  local function Check(go, force)
    local stale = Stale(force)
    if #stale > 0 and ns.ahOpen then
      if ns.pc then P("a price check is already running") return end
      P(("mix: checking %d live prices first..."):format(#stale))
      ns.PriceCheck(function() MX.cache = nil; go() end, stale, "mix", force and 0 or nil)
    else
      if #stale > 0 then P("|cffff8800mix: AH closed, using the last prices seen|r") end
      MX.cache = nil; go()
    end
  end
  function MX.Optimise()
    Check(function()
      local c = C()
      local ok, m = Run(nil)
      if not ok then P("|cffff5555mix error:|r " .. tostring(m)) return end
      for _, id in ipairs(MX.Ids()) do c.qty[id] = 0 end
      for _, pr in ipairs(m.prods) do c.qty[pr.id] = pr.n end
      c.manual, c.stop = {}, {}
      for _, pr in ipairs(m.prods) do c.stop[pr.id] = pr.stop end
      MX.cache = nil
      P(BB.MixSummary(m))
      Log(("mix window: optimise budget %dg, minP %d, gap %s, step %s -> %s"):format(c.budget or 0, c.minP or 0, tostring(c.gap), tostring(c.step),
        table.concat((function() local t = {} for _, pr in ipairs(m.prods) do t[#t + 1] = pr.id .. "x" .. pr.n end return t end)(), " ")))
      ns.Refresh()
    end)
  end
  function MX.Reprice() Check(function() ns.Refresh() end, true) end
  function MX.Start()
    local st = BB.S()
    if st.phase ~= "price" then P("mix: the Builder is in the middle of a batch: finish it or press Reset there first"); ns.ShowWin("build", true); ns.Refresh() return end
    local m = MX.Eval()
    if not m or m.spent <= 0 then
      local any = false
      for _, pr in ipairs((m and m.prods) or {}) do if pr.n > 0 then any = true end end
      if not any then P("mix: no flasks to make: set some counts or press Optimise") return end
    end
    st.mix = m; BB.cur = nil
    BB.StartMix(m)
    ns.ShowWin("build", true); ns.Refresh()
  end

  local G = function(c) return money(math.floor(math.abs(c or 0) + 0.5)) end
  local function Signed(c) if not c then return "-" end return (c >= 0 and "|cff66ff66+" or "|cffff5555-") .. G(c) .. "|r" end
  local WHY = { loss = "next loses / below min", gap = "held by balance", budget = "budget spent", max = "at your max", noprice = "no herb price" }
  MX.COLS = {
    { k = "name", x = 42, w = 150, h = "Flask" },
    { k = "sell", x = 194, w = 64, j = "RIGHT", h = "Sells at" },
    { k = "cost", x = 260, w = 64, j = "RIGHT", h = "Cost each" },
    { k = "each", x = 326, w = 64, j = "RIGHT", h = "Profit each" },
    { k = "next", x = 392, w = 64, j = "RIGHT", h = "Next +1" },
    { k = "mkt", x = 458, w = 46, j = "RIGHT", h = "Mkt/day" },
    { k = "maxh", x = 510, w = 40, h = "Max" },
    { k = "qtyh", x = 560, w = 80, h = "Make" },
    { k = "tot", x = 646, w = 72, j = "RIGHT", h = "Profit" },
    { k = "why", x = 724, w = 120, h = "" },
  }
  MX.HCOLS = {
    { k = "name", x = 42, w = 150, h = "Herb / reagent" },
    { k = "need", x = 194, w = 44, j = "RIGHT", h = "Need" },
    { k = "bag", x = 240, w = 44, j = "RIGHT", h = "Bags" },
    { k = "buy", x = 286, w = 44, j = "RIGHT", h = "Buy" },
    { k = "cash", x = 332, w = 72, j = "RIGHT", h = "Cash" },
    { k = "avg", x = 406, w = 64, j = "RIGHT", h = "Average" },
    { k = "upto", x = 472, w = 64, j = "RIGHT", h = "Up to" },
    { k = "src", x = 544, w = 200, h = "Price" },
  }
  local w = MakeWin("mix", function(st) return MX.Decide(st) end, "ForeverPlanMixButton")
  local f = w.f
  f:SetSize(860, 420)
  if f.SetBackdropColor then f:SetBackdropColor(0.03, 0.05, 0.08, 0.9) end
  f:Hide()   -- new window: closed until you open it from the bar or with /fp mix
  w.skipBtn:Hide()
  w.doBtn:SetSize(330, 22)
  local function Txt(t, x, y, font, parent)
    local l = (parent or f):CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall"); l:SetPoint("TOPLEFT", x, y); l:SetText(t); return l
  end
  local function Box(x, y, wd, get, set, numeric)
    local b = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    b:SetSize(wd, 18); b:SetPoint("TOPLEFT", x, y); b:SetAutoFocus(false)
    if numeric and b.SetNumeric then b:SetNumeric(true) end
    local function commit() local v = tonumber(b:GetText()); if v then set(v) end; b:SetText(get()); MX.cache = nil; ns.Refresh() end
    b:SetScript("OnEnterPressed", function(self) commit(); self:ClearFocus() end)
    b:SetScript("OnEditFocusLost", commit)
    b:SetScript("OnEscapePressed", function(self) self:SetText(get()); self:ClearFocus() end)
    b.reset = function() if not b:HasFocus() then b:SetText(get()) end end
    return b
  end
  local function Btn(x, y, wd, label, tip, fn)
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetSize(wd, 20); b:SetPoint("TOPLEFT", x, y); b:SetText(label)
    b:SetScript("OnClick", fn)
    if tip then
      b:SetScript("OnEnter", function(self) GameTooltip:SetOwner(self, "ANCHOR_BOTTOM"); GameTooltip:AddLine(label, 1, 0.82, 0); GameTooltip:AddLine(tip, 1, 1, 1, true); GameTooltip:Show() end)
      b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    return b
  end
  -- top row: the limits
  local Y = -24
  local boxes = {}
  Txt("Budget g", 10, Y - 4)
  boxes[#boxes + 1] = Box(62, Y, 48, function() return tostring(C().budget or 0) end, function(v) C().budget = math.max(0, math.floor(v)) end, true)
  Txt("Min profit g", 118, Y - 4)
  boxes[#boxes + 1] = Box(190, Y, 38, function() return ("%g"):format((C().minP or 0) / 10000) end, function(v) C().minP = math.max(0, math.floor(v * 10000 + 0.5)) end)
  Txt("Balance", 236, Y - 4)
  boxes[#boxes + 1] = Box(284, Y, 28, function() return tostring(C().gap or 0) end, function(v) C().gap = math.max(0, math.floor(v)) end, true)
  Txt("Drop %", 320, Y - 4)
  boxes[#boxes + 1] = Box(362, Y, 30, function() return ("%g"):format(C().step or 0) end, function(v) C().step = math.max(0, math.min(20, v)) end)
  Btn(402, Y + 1, 82, "Optimise", "Fill the counts with the best mix for these limits. Checks live prices first (AH open).", function() MX.Optimise() end)
  Btn(488, Y + 1, 70, "Re-price", "Search every flask and herb in the mix again now, then re-price your counts.", function() MX.Reprice() end)
  Btn(562, Y + 1, 50, "Clear", "Set every count to 0.", function() local c = C(); for _, id in ipairs(MX.Ids()) do c.qty[id] = 0 end; c.stop = {}; MX.cache = nil; ns.Refresh() end)
  Txt("Add item ID", 626, Y - 4)
  local addB = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  addB:SetSize(58, 18); addB:SetPoint("TOPLEFT", 700, Y); addB:SetAutoFocus(false)
  if addB.SetNumeric then addB:SetNumeric(true) end
  local function add()
    local id = tonumber(addB:GetText()); addB:SetText(""); addB:ClearFocus()
    if not id then return end
    local c = C()
    for _, x in ipairs(MX.Ids()) do if x == id then c.sel[id] = true; ns.Refresh() return end end
    c.extra[#c.extra + 1] = id; c.sel[id] = true
    if not BB.Makers()[id] then P(("mix: %s added, but you don't know its recipe on this character: it can't be planned"):format(ItemName(id))) end
    MX.cache = nil; ns.Refresh()
  end
  addB:SetScript("OnEnterPressed", add)
  addB:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  Btn(762, Y + 1, 22, "+", "Add a crafted item to the mix by its item ID (right-click its name to take it off again).", add)
  w.boxes = boxes
  -- column heads
  for _, c in ipairs(MX.COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -50); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local TOP = -64
  w.rows, w.hrows = {}, {}
  local function FRow(i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, f)
    r:SetSize(840, 22); r:SetPoint("TOPLEFT", 6, TOP - (i - 1) * 23); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.cb = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate"); r.cb:SetSize(20, 20); r.cb:SetPoint("LEFT", 0, 0)
    r.cb:SetScript("OnClick", function(self) if r.id then C().sel[r.id] = self:GetChecked() and true or false; MX.cache = nil; ns.Refresh() end end)
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(18, 18); r.icon:SetPoint("LEFT", 22, 0)
    for _, c in ipairs(MX.COLS) do
      if c.k ~= "maxh" and c.k ~= "qtyh" then
        local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
      end
    end
    local function box(x, wd, onv)
      local b = CreateFrame("EditBox", nil, r, "InputBoxTemplate")
      b:SetSize(wd, 18); b:SetPoint("LEFT", x + 4, 0); b:SetAutoFocus(false)
      if b.SetNumeric then b:SetNumeric(true) end
      if b.SetMaxLetters then b:SetMaxLetters(4) end
      local function commit() if r.id then onv(math.max(0, math.floor(tonumber(b:GetText()) or 0))); MX.cache = nil; ns.Refresh() end end
      b:SetScript("OnEnterPressed", function(self) commit(); self:ClearFocus() end)
      b:SetScript("OnEditFocusLost", commit)
      b:SetScript("OnEscapePressed", function(self) self:ClearFocus(); ns.Refresh() end)
      return b
    end
    r.maxB = box(506, 32, function(v) C().max[r.id] = v > 0 and v or nil end)
    local function step(d)
      if not r.id then return end
      local c = C(); local mk = BB.Makers()[r.id]; local per = mk and mk.per or 1
      local k = IsShiftKeyDown() and 5 or 1
      c.qty[r.id] = math.max(0, (tonumber(c.qty[r.id]) or 0) + d * per * k); c.manual[r.id] = true
      MX.cache = nil; ns.Refresh()
    end
    r.minus = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.minus:SetSize(20, 18); r.minus:SetPoint("LEFT", 556, 0); r.minus:SetText("-")
    r.minus:SetScript("OnClick", function() step(-1) end)
    r.qtyB = box(574, 34, function(v) C().qty[r.id] = v; C().manual[r.id] = true end)
    r.plus = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.plus:SetSize(20, 18); r.plus:SetPoint("LEFT", 616, 0); r.plus:SetText("+")
    r.plus:SetScript("OnClick", function() step(1) end)
    r:SetScript("OnMouseUp", function(self, btn)
      if btn ~= "RightButton" or not self.id then return end
      local c = C()
      for k, x in ipairs(c.extra) do if x == self.id then table.remove(c.extra, k); c.sel[x] = nil; c.qty[x] = nil; MX.cache = nil; ns.Refresh() return end end
    end)
    r:SetScript("OnEnter", function(self)
      if not self.id then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(self.id); GameTooltip:AddLine(" ")
      local x = self.x or {}
      if x.sell then GameTooltip:AddLine(("Sells at %s (%s), %s after the 5%% cut and the %s deposit you lose if it doesn't sell"):format(G(x.sell), BB.SrcText(x.src), G(x.sell * 0.95 - BB.MIX_DEP), G(BB.MIX_DEP)), 1, 1, 1, true) end
      if x.n and x.n > 0 then GameTooltip:AddLine(("%d planned: cost %s each (herbs from bags valued at the cheapest listing), cash %s"):format(x.n, G(x.cost / x.n), G(x.cash)), 0.9, 0.9, 0.9, true) end
      if x.next then GameTooltip:AddLine(("One more: %s profit for the whole mix (shared herbs make the other flasks dearer too), %s cash"):format(Signed(x.next.profit), G(x.next.cash)), 0.9, 0.9, 0.9, true) end
      if x.stock and x.stock > 0 then GameTooltip:AddLine(("You hold %d (bags + listed)"):format(x.stock), 0.8, 0.8, 0.8) end
      if x.why then GameTooltip:AddLine("Optimise stopped here: " .. x.why, 1, 0.82, 0, true) end
      GameTooltip:AddLine("Shift-click - / + for 5 at a time.", 0.6, 0.6, 0.6)
      for _, y in ipairs(C().extra) do if y == self.id then GameTooltip:AddLine("Right-click: take it off the list.", 0.6, 0.6, 0.6) end end
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end
  local hhead = {}
  for _, c in ipairs(MX.HCOLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h); hhead[#hhead + 1] = { fs = h, c = c }
  end
  local function HRow(i)
    local r = w.hrows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, f); r:SetSize(840, 17); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(15, 15); r.icon:SetPoint("LEFT", 22, 0)
    for _, c in ipairs(MX.HCOLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r:SetScript("OnEnter", function(self) if self.id then GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(self.id); GameTooltip:Show() end end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.hrows[i] = r
    return r
  end
  local sum = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  sum:SetPoint("BOTTOMLEFT", 8, 34); sum:SetPoint("RIGHT", -8, 0); sum:SetHeight(44); sum:SetJustifyH("LEFT"); sum:SetJustifyV("TOP")
  w.body:Hide()
  w.sum = sum

  function ns.FillMixList(w2)
    local c = C()
    for _, b in ipairs(w2.boxes) do b.reset() end
    local m, nxt, err = MX.Eval()
    if not m then w2.sum:SetText("|cffff5555mix error:|r " .. tostring(err)); return end
    local byId = {}
    for _, pr in ipairs(m.prods) do byId[pr.id] = pr end
    local makers = BB.Makers()
    local ids = MX.Ids()
    local flasks = 0
    for i, id in ipairs(ids) do
      local r = FRow(i)
      r.id = id
      local pr = byId[id]
      local on = c.sel[id] and true or false
      local mk = makers[id]
      r.cb:SetChecked(on)
      r.icon:SetTexture(Icon(id))
      r.name:SetText((on and "" or "|cff888888") .. ItemName(id) .. (on and "" or "|r"))
      local x = { n = pr and pr.n or 0 }
      if pr then
        x.sell, x.src, x.cost, x.cash, x.stock = pr.sell, pr.src, pr.cost, pr.cash, pr.stock
      else
        x.sell, x.src = BB.AH(id)
      end
      x.next = nxt and nxt[id]
      local st = c.stop and c.stop[id]
      x.why = (not c.manual[id]) and st and WHY[st] or nil
      r.x = x
      r.sell:SetText(x.sell and G(x.sell) .. (x.src ~= "live" and "|cffff8800*|r" or "") or "-")
      r.cost:SetText((x.n > 0) and G(x.cost / x.n) or "-")
      r.each:SetText((x.n > 0) and Signed(pr.profit / x.n) or "-")
      r.next:SetText(on and x.next and Signed(x.next.profit) or "-")
      local mkd = Mkt(id)
      r.mkt:SetText(mkd and mkd.v and tostring(math.floor(mkd.v)) or "-")
      if not r.maxB:HasFocus() then r.maxB:SetText(c.max[id] and tostring(c.max[id]) or "") end
      if not r.qtyB:HasFocus() then r.qtyB:SetText(tostring(math.floor(tonumber(c.qty[id]) or 0))) end
      r.tot:SetText((x.n > 0) and Signed(pr.profit) or "-")
      local why = not mk and "|cffff9933not learned|r" or (not x.sell and "|cffff5555no price|r") or (c.manual[id] and "|cff88ccffyour count|r") or (x.why and ("|cff888888" .. x.why .. "|r")) or ""
      r.why:SetText(why)
      local en = on and mk
      for _, b in ipairs({ r.minus, r.plus }) do if en then b:Enable() else b:Disable() end end
      if en then r.qtyB:Enable(); r.maxB:Enable() else r.qtyB:Disable(); r.maxB:Disable() end
      local good = x.n > 0 and pr.profit > 0
      r.bg:SetColorTexture(good and 0.1 or 0, good and 0.25 or 0, good and 0.1 or 0, (good and 0.25) or (i % 2 == 0 and 0.15 or 0))
      r:Show()
      if on then flasks = flasks + x.n end
    end
    for j = #ids + 1, #w2.rows do w2.rows[j]:Hide(); w2.rows[j].id = nil end
    -- herbs for these counts
    local hy = TOP - #ids * 23 - 10
    for _, h in ipairs(hhead) do h.fs:ClearAllPoints(); h.fs:SetPoint("TOPLEFT", 6 + h.c.x, hy) end
    local shortN = {}
    for i, pl in ipairs(m.herbs) do
      local r = HRow(i)
      r.id = pl.id
      r:ClearAllPoints(); r:SetPoint("TOPLEFT", 6, hy - 14 - (i - 1) * 18)
      r.icon:SetTexture(Icon(pl.id))
      r.name:SetText(ItemName(pl.id))
      r.need:SetText(tostring(pl.need)); r.bag:SetText(tostring(pl.bag0)); r.buy:SetText(pl.buy > 0 and tostring(pl.buy) or "|cff888888-|r")
      r.cash:SetText(pl.buy > 0 and G(pl.cash) or "")
      r.avg:SetText(pl.buy > 0 and G(pl.cash / pl.buy) or "")
      r.upto:SetText(pl.buy > 0 and G(pl.last or pl.ref) or "")
      local src = pl.vendor and "vendor" or pl.src == "live" and "live listings" or (pl.src == "seen" and "|cffff8800last seen (not live)|r") or (pl.src == "old" and "|cffff8800old market file|r") or ("|cffff5555" .. tostring(pl.src) .. "|r")
      if (pl.short or 0) > 0 then src = src .. (" |cffff5555only %d listed|r"):format(pl.buy - pl.short); shortN[#shortN + 1] = ItemName(pl.id) end
      r.src:SetText(src)
      r.bg:SetColorTexture(0, 0, 0, i % 2 == 0 and 0.15 or 0)
      r:Show()
    end
    for j = #m.herbs + 1, #w2.hrows do w2.hrows[j]:Hide() end
    local hEnd = hy - 14 - #m.herbs * 18
    f:SetHeight(math.max(260, -hEnd + 112))
    -- summary
    local over = m.spent - (c.budget or 0) * 10000
    local l1 = ("|cffffd100%d flasks|r   Cash %s of %s%s   |cffffd100Expected profit|r %s after the 5%% cut and the deposit, at today's cheapest listing"):format(
      flasks, G(m.spent), G((c.budget or 0) * 10000), over > 0 and (" |cffff5555(over by " .. G(over) .. ")|r") or "", Signed(m.profit))
    local l2 = "Herbs in your bags are used first (no cash; valued at the cheapest listing in the cost)."
    if #shortN > 0 then l2 = "|cffff5555Not enough listed:|r " .. table.concat(shortN, ", ") .. " (the rest priced at the last listing). " .. l2 end
    if #m.missing > 0 then l2 = l2 .. "  |cffff9933Not learned:|r " .. table.concat(m.missing, ", ") end
    local oldest
    for _, id in ipairs(BB.MixIds(MX.Sel())) do local a = BB.LiveAge(id); if not a then oldest = nil; break end; oldest = math.max(oldest or 0, a) end
    local l3 = (oldest and oldest < BB.LIVE_AGE) and ("|cff66ff66Prices live (oldest %ds)|r"):format(math.floor(oldest)) or "|cffff9933Some prices are not live (* / orange): press Re-price with the AH open|r"
    w2.sum:SetText(l1 .. "\n" .. l2 .. "\n" .. l3)
  end
  function MX.Decide()
    if ns.pc and ns.pc.tag == "mix" then return { label = "(searching)", text = ("Searching %d/%d..."):format(ns.pc.i, #ns.pc.ids) } end
    local st = BB.S()
    if st.phase ~= "price" then return { label = "Builder busy: open it", text = "", run = function() ns.ShowWin("build", true); ns.Refresh() end } end
    local m = MX.Eval()
    local n, cash = 0, 0
    for _, pr in ipairs((m and m.prods) or {}) do n = n + pr.n end
    if m then cash = m.spent end
    if n == 0 then return { label = "Optimise", text = "", run = function() MX.Optimise() end } end
    return { label = ("Start buy phase: %d flasks (%s)"):format(n, G(cash)), text = "", run = function() MX.Start() end }
  end
end

---------------------------------------------------------------- Watch (0.40): raid-ingredient watchlist, buy only at or below your limit
-- /fp watch (or the launcher's Watch button). Each row = an ingredient, your buy limit and how many you want to hold.
-- One press scans the list (live AH searches); when a listing is at or below the limit, the button walks you through
-- the buy (search, quote, confirm), never more than "Max hold" minus what you already have (bags + bank + mail).
-- Edit: /fp watch <item> <limit> [max]   e.g.  /fp watch Dreamfoil 26s 150   /fp watch Black Lotus 12.5g 6
--       /fp watch off <item> | on <item> | reset (back to the defaults)
do
  local WT = {}
  ns.WT = WT
  local AGE = 300            -- a search older than 5 minutes is rescanned
  local VER = 1
  WT.DEFAULTS = {
    { id = 13468, lim = 125000, max = 6 },     -- Black Lotus 12.50g: every flask
    { id = 13463, lim = 2600, max = 150 },     -- Dreamfoil 26s: caster/healer flasks, Owl, protection potions
    { id = 8846, lim = 3000, max = 120 },      -- Gromsblood 30s: Titans, melee/tank elixirs
    { id = 13464, lim = 1100, max = 60 },      -- Golden Sansam 11s: Elixir of the Phalanx (known)
    { id = 8838, lim = 1450, max = 120 },      -- Sungrass 14.5s: Elixir of the Phalanx (known)
    { id = 13465, lim = 1200, max = 60 },      -- Mountain Silversage 12s: Supreme Power, Mongoose, Owl
    { id = 13467, lim = 1250, max = 60 },      -- Icecap 12.5s: Distilled Wisdom
    { id = 13466, lim = 1850, max = 60 },      -- Plaguebloom 18.5s: Mongoose, Brute Force
    { id = 8839, lim = 1700, max = 40 },       -- Blindweed 17s: Grizzly, Mageblood, Arcane Elixir
  }
  function WT.List()
    if not DB.watch or DB.watchVer ~= VER then
      DB.watch = {}
      for _, e in ipairs(WT.DEFAULTS) do DB.watch[#DB.watch + 1] = { id = e.id, lim = e.lim, max = e.max, on = true } end
      DB.watchVer = VER
    end
    return DB.watch
  end
  -- what you hold: bags + bank + bought but still in the mailbox
  function WT.Held(id)
    local n = 0
    if C_Item and C_Item.GetItemCount then n = C_Item.GetItemCount(id, true, false) or 0
    elseif GetItemCount then n = GetItemCount(id, true) or 0 end
    return n + ((DB.mailIn and DB.mailIn[id]) or 0)
  end
  local function Age(id)
    local s = ns.searchCache and ns.searchCache[id]
    if s and s.rows and not s.pending then return GetTime() - (s.time or 0) end
  end
  -- from the last live search: cheapest unit by others, units at or below the limit and their average
  function WT.Look(e)
    local s = ns.searchCache and ns.searchCache[e.id]
    if not (s and s.rows and not s.pending) then return nil end
    local lo, q, c = nil, 0, 0
    for _, r in ipairs(s.rows) do
      local o = Others(r)
      if o > 0 and r.unit and r.unit > 0 then
        lo = lo or r.unit
        if r.unit <= e.lim then q, c = q + o, c + o * r.unit end
      end
    end
    return { lo = lo, q = q, avg = q > 0 and c / q or nil, age = GetTime() - (s.time or 0) }
  end
  function WT.Room(e) return math.max(0, (e.max or 0) - WT.Held(e.id)) end
  function WT.Deal(e)
    if not e.on or (ns.watchSkip and ns.watchSkip[e.id]) then return 0 end
    local l = WT.Look(e)
    if not l or l.age > AGE then return 0 end
    return math.min(l.q, WT.Room(e))
  end
  -- what you paid for watch buys (for selling them later)
  function WT.Spend(id, qty, total)
    for _, e in ipairs(WT.List()) do
      if e.id == id then
        DB.watchPaid = DB.watchPaid or {}
        local p = DB.watchPaid[id] or { q = 0, c = 0 }
        p.q, p.c, p.t = p.q + (qty or 0), p.c + (total or 0), time()
        DB.watchPaid[id] = p
        return
      end
    end
  end

  local function StepFor(e, n)
    ns.watchSt = ns.watchSt or {}
    local x = ns.watchSt[e.id]
    local key = e.lim .. ":" .. (e.max or 0)
    if not x or x.key ~= key or x.done then
      x = { key = key, step = { type = "buy", itemID = e.id, target = ItemCount(e.id) + n, maxUnit = e.lim, fast = false }, st = {} }
      ns.watchSt[e.id] = x
    end
    return x
  end

  function WT.Decide()
    local list = WT.List()
    if not ns.ahOpen then
      local n = 0
      for _, e in ipairs(list) do if WT.Deal(e) > 0 then n = n + 1 end end
      return { label = "(open the AH)", text = n > 0 and ("%d item(s) were under your limit at the last scan. Open the AH to buy."):format(n)
                                                       or "Open the AH to scan your watchlist." }
    end
    if ns.pc and ns.pc.tag == "watch" then
      local id = ns.pc.ids[ns.pc.i]
      return { label = "(scanning)", text = ("Scanning %d/%d: %s"):format(ns.pc.i, #ns.pc.ids, id and ItemName(id) or "") }
    end
    if ns.pc then return { label = "(wait)", text = "Another window is checking prices." } end
    -- an open buy (quote or server confirm) for a watch item keeps the button on it
    local pb, q, qp = ns.pendingBuy, ns.quote, ns.quotePending
    local busy = (pb and pb.itemID) or (q and q.itemID) or (qp and qp.itemID)
    -- stale searches: one press rescans them all
    local stale = {}
    for _, e in ipairs(list) do
      if e.on and WT.Room(e) > 0 then local a = Age(e.id); if not a or a > AGE then stale[#stale + 1] = e.id end end
    end
    for _, e in ipairs(list) do
      local n = WT.Deal(e)
      if n > 0 or busy == e.id then
        local x = StepFor(e, math.max(n, 1))
        local d = D.buy(x.step, x.st)
        if d and d.done then
          x.done = true
          local s = ns.searchCache[e.id]; if s then s.stale = true; s.time = 0 end
        elseif d and d.label and d.label:find("^Still buy") then
          -- price moved above the limit since the scan: never raise the limit from here
          local s = ns.searchCache[e.id]; if s then s.time = 0 end
          x.done = true
        else
          d = d or {}
          d.text = ("|cff33ff33%s at or below %s|r: %d to buy (you hold %d of %d).\n"):format(ItemName(e.id), money(e.lim), n, WT.Held(e.id), e.max)
                   .. (d.text or "")
          return d
        end
      end
    end
    if #stale > 0 then
      return { label = ("Scan watchlist (%d)"):format(#stale), text = "Searches each item once and shows anything at or below your limit.",
               run = function() ns.PriceCheck(function() ns.Refresh() end, stale, "watch", 0) end }
    end
    local oldest = 0
    for _, e in ipairs(list) do local a = Age(e.id); if a and a > oldest then oldest = a end end
    local all = {}
    for _, e in ipairs(list) do if e.on and WT.Room(e) > 0 then all[#all + 1] = e.id end end
    if #all == 0 then return { label = "(all full)", text = "You hold the max of everything on the list. /fp watch <item> <limit> <max> to change it." } end
    return { label = "Rescan now", text = ("Nothing at or below your limits (last scan %d min ago). Rescans by itself after 5 min; press to rescan now."):format(math.floor(oldest / 60)),
             run = function() ns.PriceCheck(function() ns.Refresh() end, all, "watch", 0) end }
  end

  ---------------------------------------------------------------- slash: /fp watch <item> <limit> [max]
  local function ParseMoney(s)
    s = (s or ""):lower():gsub("%s", "")
    if s:match("^%d+$") then return tonumber(s) end
    local g = tonumber(s:match("([%d%.]+)g")) or 0
    local sv = tonumber(s:match("([%d%.]+)s")) or 0
    local c = tonumber(s:match("([%d%.]+)c")) or 0
    if g == 0 and sv == 0 and c == 0 then return nil end
    return math.floor(g * 10000 + sv * 100 + c + 0.5)
  end
  local function FindEntry(name)
    local lname = (name or ""):lower()
    for _, e in ipairs(WT.List()) do if ItemName(e.id):lower() == lname or tostring(e.id) == lname then return e end end
    for _, e in ipairs(WT.List()) do if ItemName(e.id):lower():find(lname, 1, true) then return e end end
  end
  function WT.Command(arg)
    arg = arg or ""
    if arg == "" then ns.ShowWin("watch", true) return end
    if arg == "reset" then DB.watch = nil; WT.List(); P("watchlist back to the defaults"); ns.Refresh() return end
    local onoff, rest = arg:match("^(o[nf]f?)%s+(.+)$")
    if onoff then
      local e = FindEntry(rest)
      if not e then P("watch: no item like '" .. rest .. "' on the list") return end
      e.on = onoff == "on"; P(("watch: %s %s"):format(ItemName(e.id), e.on and "on" or "off")); ns.Refresh() return
    end
    -- "<item name> <limit> [max]": the last one or two words are numbers
    local name, lim, mx = arg:match("^(.-)%s+([%d%.]+[gsc%d%.]*)%s+(%d+)$")
    if not name then name, lim = arg:match("^(.-)%s+([%d%.]+[gsc%d%.]*)$") end
    local limit = lim and ParseMoney(lim)
    if not (name and limit) then P("usage: /fp watch <item> <limit> [max]   e.g. /fp watch Dreamfoil 26s 150") return end
    local e = FindEntry(name)
    if not e then
      local id = tonumber(name)
      if not id then
        for k, v in pairs(DB.items or {}) do if v.n and v.n:lower() == name:lower() then id = tonumber(k) break end end
      end
      if not id then P("watch: don't know an item called '" .. name .. "' (use its item id)") return end
      e = { id = id, lim = limit, max = tonumber(mx) or 20, on = true }
      table.insert(WT.List(), e)
    end
    e.lim, e.max, e.on = limit, tonumber(mx) or e.max, true
    if ns.watchSt then ns.watchSt[e.id] = nil end
    P(("watch: %s at or below %s, hold up to %d"):format(ItemName(e.id), money(e.lim), e.max))
    ns.Refresh()
  end

  ---------------------------------------------------------------- window
  table.insert(ORDER, "watch")
  WIN_NAME.watch = "Watch"
  DEFAULT_POS.watch = { "CENTER", "CENTER", 360, 60 }
  local COLS = {
    { k = "name", x = 22, w = 140, h = "Item" },
    { k = "lim", x = 164, w = 60, j = "RIGHT", h = "Limit" },
    { k = "lo", x = 226, w = 62, j = "RIGHT", h = "Cheapest" },
    { k = "under", x = 290, w = 52, j = "RIGHT", h = "At limit" },
    { k = "held", x = 344, w = 60, j = "RIGHT", h = "Held/max" },
    { k = "buy", x = 406, w = 40, j = "RIGHT", h = "Buy" },
    { k = "paid", x = 448, w = 60, j = "RIGHT", h = "Avg paid" },
    { k = "age", x = 510, w = 36, j = "RIGHT", h = "Age" },
  }
  local function Row(w, i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, w.content)
    r:SetSize(550, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 21); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r:SetScript("OnEnter", function(self)
      local e = self.e; if not e then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT"); GameTooltip:SetItemByID(e.id)
      GameTooltip:AddLine(("Watch: buy at or below %s, hold up to %d.\nChange: /fp watch %s <limit> <max>"):format(money(e.lim), e.max, ItemName(e.id)), 1, 0.82, 0, true)
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end
  function ns.FillWatchList(w)
    local list = WT.List()
    for i, e in ipairs(list) do
      local r = Row(w, i)
      r.e = e
      r.icon:SetTexture(Icon(e.id))
      r.name:SetText((e.on and "" or "|cff888888") .. ItemName(e.id))
      r.lim:SetText(money(e.lim))
      local l = WT.Look(e)
      local fresh = l and l.age <= AGE
      r.lo:SetText(l and l.lo and ((l.lo <= e.lim and "|cff33ff33" or "") .. money(math.floor(l.lo)) .. "|r") or "-")
      r.under:SetText(l and l.q > 0 and ("|cff33ff33" .. l.q .. "|r") or (l and "0" or "-"))
      local held = WT.Held(e.id)
      r.held:SetText(("%d/%d"):format(held, e.max))
      local n = WT.Deal(e)
      r.buy:SetText(n > 0 and ("|cff33ff33" .. n .. "|r") or "")
      local p = DB.watchPaid and DB.watchPaid[e.id]
      r.paid:SetText(p and p.q > 0 and money(math.floor(p.c / p.q)) or "")
      r.age:SetText(l and ((fresh and "" or "|cff888888") .. math.floor(l.age / 60) .. "m|r") or "")
      if n > 0 then r.bg:SetColorTexture(0, 0.35, 0, 0.35) else r.bg:SetColorTexture(0, 0, 0, i % 2 == 0 and 0.15 or 0) end
      r:Show()
    end
    for j = #list + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, #list * 21))
  end

  local w = MakeWin("watch", function() return WT.Decide() end, "ForeverPlanWatchButton")
  local f = w.f
  f:SetSize(580, 330)
  if f.SetBackdropColor then f:SetBackdropColor(0.02, 0.06, 0.03, 0.9) end
  for _, c in ipairs(COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -26); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanWatchScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -40); sf:SetPoint("BOTTOMRIGHT", -28, 80)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(550, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(40)
  w.doBtn:SetSize(300, 22)
  -- Skip = leave this item alone until you reload (e.g. you don't want to buy right now)
  w.skipBtn:SetScript("OnClick", function()
    for _, e in ipairs(WT.List()) do
      if WT.Deal(e) > 0 then
        ns.watchSkip = ns.watchSkip or {}; ns.watchSkip[e.id] = true
        ns.quote, ns.quotePending = nil, nil
        Log("watch: skip " .. e.id); P(("watch: skipping %s until /reload"):format(ItemName(e.id)))
        break
      end
    end
    ns.Refresh()
  end)
  w.skipBtn:Show()
end

---------------------------------------------------------------- Snipe (0.42.6): catch cheap herb listings for a flask batch
-- One button (key "Snipe: next action"); each press does ONE thing:
--   Refresh <herb>    searches the herb you still need whose last search is oldest;
--   Buy N <herb>      when that search (under 5 s old) has units from other sellers at or below the limit:
--                     asks the server for the price of N (never more than the batch still needs), leaving 1 cheap
--                     unit up as bait for undercutters (/fp snipe leave1 off to take everything);
--   Confirm N @ price buys them (the game always needs this second click). A quote above the limit is cancelled.
-- Limit per herb = baseline x (1 - discount), never above the herb's cap. Baseline = median over the last 60 min of
-- the cheapest price backed by real depth (20 Dreamfoil/Icecap, 3 Lotus from other sellers; bait singles ignored), from every search you make (DB.floors) plus the 5-minute history (DB.shist).
-- Need = per-flask amount x batch size - what you hold (bags + bank + mail).
-- /fp snipe | batch 25 | disc 5 | win 60 | cap <herb> 0.54g
do
  local SN = {}
  ns.SN = SN
  local FRESH, MINPTS, MINSPAN = 5, 6, 300
  SN.HERBS = {   -- Flask of Distilled Wisdom: per flask (fallback; the learned recipe wins, 0.44.1), default cap (copper)
    { id = 13463, per = 20, cap = 5400, depth = 20, leave = true },     -- Dreamfoil 0.54g, leave 1 up as bait (11 Dec hotfix: 20, was 30)
    { id = 13467, per = 6, cap = 2000, depth = 20, leave = true },      -- Icecap 0.20g, leave 1 up as bait (11 Dec hotfix: 6, was 10)
    { id = 13468, per = 1, cap = 140000, depth = 3, leave = false },    -- Black Lotus 14g, buy every cheap one
  }
  function SN.Cfg()
    DB.snipe = DB.snipe or {}
    local c = DB.snipe
    c.batch = c.batch or 25; c.disc = c.disc or 0.05; c.win = c.win or 3600; c.caps = c.caps or {}; c.every = c.every or 0.5
    c.target = c.target or {}; c.leave = c.leave or {}
    -- 0.53.0: back to searching every 0.5 s (probes off), and Snipe events shown in chat
    if not c.v0530 then c.v0530 = true; c.probe = false; c.every = 0.5; c.fast = 0.5; c.chat = true end
    if not c.v0540 then c.v0540 = true; c.baitQs = nil; c.baitQ = 1; c.gate = true; c.flowMin = 1.5; c.flowGood = 3; c.flowMeasure = 60 end
    if not c.v0541 then c.v0541 = true; c.flowMinU = 25; c.flowGoodU = 50 end
    if not c.v0542 then c.v0542 = true; c.flowMin = 1.5; c.flowGood = 3 end
    -- 0.54.4: at ~1.5 posts/min, 60 s holds ~1-2 posts (pure luck); 180 s holds ~5, enough to tell slow from busy
    if not c.v0544 then c.v0544 = true; c.flowMeasure = 180 end
    -- 0.55.2: bait at 20% (+-3%) under the usual price, a fresh random price for every bait (0.51 was ~27% under)
    if not c.v0552 then c.v0552 = true; c.baitDisc = 0.20; c.baitVar = 0.03 end
    -- 0.55.7: split test ended (whole lot 65/80 units caught vs half first 92/210): always ask for the whole lot
    if not c.v0557 then c.v0557 = true; c.splitTest = false end
    -- 0.56.0 quote mode A/B: each bait cycle is randomly a "probe" cycle (price checks for 15 find the dump, a
    -- cheap average is confirmed at once, a smaller dump is sized from the drop and quoted exactly) or a "search"
    -- cycle (search -> price check -> confirm as before). Probes run only in the 8 s after our bait sells.
    if not c.v0560 then c.v0560 = true; c.probe = true; c.probeN = 15; c.probeWin = 8; c.modeAB = true; SN.pr = nil end
    -- 0.56.1: A/B off, every cycle probes; probe window 10 s after the sale or the last deal (8-9 s held 12% of dumped units)
    if not c.v0561 then c.v0561 = true; c.modeAB = false; c.probe = true; c.probeWin = 10 end
    -- 0.56.3: a probe quote whose AVERAGE is <= 85% of the usual price is confirmed at once, even if it mixes dumped
    -- and market units (15 Dec: 3 of 4 lost dumps were mixed quotes we re-sized instead, ~1.2 s too late)
    if not c.v0563 then c.v0563 = true; c.mixAvg = 0.85 end
    -- 0.56.5: the 15 Dec database loss reset these to defaults: bait cycle on, market gate off, bait 19% (+-1.5%)
    -- under the usual price, no cancel, Dreamfoil focus, 1000 target, 0.52 ceiling
    -- 0.56.7: test baiting at a fixed ~0.41g (+-0.01): do dumps follow a much lower bait, for a bigger margin?
    if not c.v0567 then c.v0567 = true; c.baitFix = 4100; c.baitFixVar = 100 end
    -- 0.56.8: 0.41 lost (27% of races won vs 70% at ~0.68, -11g vs +15g): back to 19% under. Price checks of 30
    -- (from 71 recorded dumps: +21% expected vs 15, flat beyond 30); a check is a hit when ~80% of it is cheap;
    -- profit counted at the resale price after the cut; never buy closer than 5c to that resale price
    if not c.v0568 then c.v0568 = true; c.probeN = 30; c.resaleK = 0.97; c.minMargin = 500; SN.pr = nil end
    -- 0.56.9: 0.41 again: 16 Dec 00:12-00:32 at 0.41 made +26.3g real over 86 baits (0.31g/bait, 59% of races won):
    -- the 27% at 20:20 was a fast competitor, not the price. The hit share is now worked out from the bait price
    -- 0.57.1: cancel test: every other bait is cancelled 1.0 s after the AH created it (dumps come ~5 s after the post,
    -- whether or not the bait sold): does a cancelled bait still draw dumps, for ~0.05g instead of ~0.35g a bait?
    if not c.v0571 then c.v0571 = true; c.cancelAB = true; c.cancelMs = 1000 end
    -- 0.57.3: /fpc test 16 Dec 16:2x: the client ignores CancelAuction (no message sent, canCancel false) until the
    -- auction is in its owned list. Post + owned-list query at once -> cancel possible ~0.9 s after the press, cancelled
    -- ~1.9 s after it. So: query right after the post, cancel as soon as canCancel says yes (no extra wait)
    if not c.v0573 then c.v0573 = true; c.cancelMs = 0 end
    -- 0.57.5: off again. With the owned list loaded the cancel does go out, but the AH answers error 9 (ItemHasQuote):
    -- a buyer's price check already covers our cheap unit by ~1.2 s after it is created, and a quoted unit can't be
    -- cancelled. 16 Dec 16:57: both cancels -> error 9, then sold. Baits are kept (no cancel), as before 0.57.1
    if not c.v0575 then c.v0575 = true; c.cancelAB = false; c.cancelMs = 0 end
    if not c.v0569 then c.v0569 = true; c.baitFix = c.baitFix or 4100; c.baitFixVar = c.baitFixVar or 100; c.hitFrac = nil; SN.nextBait = nil end
    if not c.v0565 then
      c.v0565 = true
      if c.cycle == nil then c.cycle = true end
      c.gate = false; c.baitDisc = 0.19; c.baitVar = 0.015; c.cancelMs = c.cancelMs or 0
      c.focus = c.focus or 13463
      c.target = c.target or {}; if not c.target[13463] then c.target[13463] = 1000 end
      c.caps = c.caps or {}; if not c.caps[13463] then c.caps[13463] = 5200 end
    end
    return c
  end
  -- 0.53.0: Snipe events in the chat window, with a millisecond clock, so you can watch each race as it happens
  do
    local SKIP = { "wheel idle", "deposit ", "owned after", "FORMATTED_NOTIFICATION", "probe stats", "bait press while",
                   "commodity dur", "wheel bind", "wheel: first tick", "wheel session", "ARM ", "meter " }
    local SHOW = { "snipe", "wheel:", "timing:", "precise:", "probe", "bought ", "FAILED", "AH error", "cycle #", "price check" }
    local function clock()
      local t = (GetTimePreciseSec and GetTimePreciseSec()) or GetTime()
      return date("%H:%M:%S") .. ("." .. ("%03d"):format(math.floor((t % 1) * 1000)))
    end
    ns.LogHook = function(msg)
      if not DB or not DB.snipe or not DB.snipe.chat then return end
      for _, k in ipairs(SKIP) do if msg:find(k, 1, true) then return end end
      local show = false
      for _, k in ipairs(SHOW) do if msg:find(k, 1, true) then show = true break end end
      if not show then return end
      local col = "|cffdddddd"
      if msg:find("bought ", 1, true) or msg:find("HIT", 1, true) or msg:find("confirm answered", 1, true) then col = "|cff33ff33"
      elseif msg:find("FAILED", 1, true) or msg:find("failed", 1, true) or msg:find("AH error", 1, true) or msg:find("MISS", 1, true)
          or msg:find("dropped", 1, true) or msg:find("> max", 1, true) or msg:find("no answer", 1, true) then col = "|cffff5555"
      elseif msg:find("DEAL", 1, true) or msg:find("dump", 1, true) then col = "|cffffd100"
      elseif msg:find("bait", 1, true) or msg:find("cycle #", 1, true) or msg:find("BOUGHT", 1, true) then col = "|cff88aaff" end
      msg = msg:gsub("^snipe: ", ""):gsub("|", "/")
      DEFAULT_CHAT_FRAME:AddMessage("|cff888888" .. clock() .. "|r " .. col .. msg .. "|r")
    end
  end
  -- baseline price = the cheapest price with at least `depth` units from other sellers at or below it, so a bait
  -- listing (1 unit posted cheap to lure undercutters) doesn't drag the baseline down
  local tracked = {}
  for _, h in ipairs(SN.HERBS) do tracked[h.id] = h end
  -- 0.46.0: how long each of your own listings of a Snipe herb stays up. Every search: your units per price; when
  -- they drop at a price the search still reaches, that many were bought (or cancelled) -> DB.baitLife.
  SN.own = {}
  function SN.OwnWatch(id, rows)
    if not tracked[id] or not DB then return end
    local now, cur, deepest = GetTime(), {}, 0
    for _, r in ipairs(rows) do
      local p = math.floor(r.unit or 0)
      if p > deepest then deepest = p end
      local o = r.own or (r.mine and (r.qty or 1)) or 0
      if o > 0 then cur[p] = (cur[p] or 0) + o end
    end
    local prev = SN.own[id] or {}
    for p, x in pairs(prev) do
      local nowQ = cur[p] or 0
      if nowQ < x.q and (p <= deepest or nowQ > 0) then
        local gone = x.q - nowQ
        local life = time() - (x.post or x.wall)
        DB.baitLife = DB.baitLife or {}
        local canc = SN.cancelDone and SN.cancelDone[p] and GetTime() - SN.cancelDone[p] < 15
        local pend = SN.lastCancel and SN.lastCancel.p == p
        if canc and SN.cancelDone then SN.cancelDone[p] = nil end
        for _ = 1, gone do table.insert(DB.baitLife, { t = time(), id = id, p = p, life = life, posted = x.post ~= nil, cancel = canc or nil }) end
        while #DB.baitLife > 3000 do table.remove(DB.baitLife, 1) end
        local lifeMs = SN.lastPostG and SN.lastPostG.p == p and math.floor((GetTime() - SN.lastPostG.t) * 1000 + 0.5) or nil
        Log(("snipe: your %d @%d gone after %ds (x%d, %d left%s)%s"):format(id, p, life, gone, nowQ,
          lifeMs and (", %d ms after the post"):format(lifeMs) or "", canc and " (your cancel)" or ""))
        if SN.cb and SN.cb.id == id and SN.cb.p == p and not SN.cb.sent then
          Log(("snipe: bait %d @%d bought before cancel (%.1fs up)"):format(id, p, GetTime() - SN.cb.t)); SN.cb = nil
        end
        if SN.w and not canc and not pend then P(("|cffffcc66bait %s bought after %ds|r"):format(money(p), life)) end
      end
    end
    local nxt = {}
    for p, q in pairs(cur) do
      local x = prev[p]
      local post
      for _, b in ipairs((DB.snipe and DB.snipe.baits) or {}) do if b.id == id and b.p == p and time() - b.t < 7200 then post = b.t end end
      nxt[p] = { q = q, wall = (x and x.wall) or time(), post = post or (x and x.post) }
    end
    SN.own[id] = nxt
  end
  function SN.LifeReport()
    local L = DB.baitLife or {}
    if #L == 0 then P("bait life: nothing recorded yet") return end
    P(("bait life: last %d"):format(math.min(15, #L)))
    for i = #L, math.max(1, #L - 14), -1 do
      local b = L[i]; P(("  %s  %s @ %s: gone after %ds"):format(date("%H:%M:%S", b.t), ItemName(b.id), money(b.p), b.life))
    end
    local by = {}
    for _, b in ipairs(L) do if time() - b.t < 86400 and not b.cancel then local k = b.id .. ":" .. b.p; by[k] = by[k] or { id = b.id, p = b.p, n = 0, fast = 0 }; by[k].n = by[k].n + 1; if b.life <= 10 then by[k].fast = by[k].fast + 1 end end end
    local arr = {}
    for _, v in pairs(by) do arr[#arr + 1] = v end
    table.sort(arr, function(a, b) return a.p > b.p end)
    for _, v in ipairs(arr) do P(("  %s @ %s: %d gone, %d within 10 s"):format(ItemName(v.id), money(v.p), v.n, v.fast)) end
  end
  -- every search of a tracked herb: note the cheapest price from other sellers (one point per 10 s, 48 h kept)
  function SN.Note(id, rows)
    if not tracked[id] or not DB or ns.ahNeutral then return end
    local lo, cum = nil, 0
    for _, r in ipairs(rows) do
      if (r.unit or 0) > 0 then cum = cum + Others(r); if cum >= tracked[id].depth then lo = r.unit break end end
    end
    if not lo then return end
    DB.floors = DB.floors or {}
    local L = DB.floors[id]; if not L then L = {}; DB.floors[id] = L end
    local now = time()
    local last = L[#L]
    if last and now - last[1] < 10 then last[2] = math.min(last[2], math.floor(lo)) return end
    L[#L + 1] = { now, math.floor(lo) }
    if #L > 20000 or now - L[1][1] > 48 * 3600 then
      local keep = {}
      for _, p in ipairs(L) do if now - p[1] <= 48 * 3600 then keep[#keep + 1] = p end end
      DB.floors[id] = keep
    end
  end
  -- median cheapest price over the window, from DB.floors and the 5-minute DB.shist snapshots
  -- 0.45.3: after a break from the AH (a raid, a night) the 60-min window is empty and Snipe sat in "Learning"
  -- for 5 minutes. Now it falls back to the median of the last 24 h until the 60-min window has enough points.
  local function BaselineIn(id, win)
    local now, v, t0 = time(), {}, nil
    for _, p in ipairs((DB.floors and DB.floors[id]) or {}) do
      if now - p[1] <= win then v[#v + 1] = p[2]; t0 = t0 and math.min(t0, p[1]) or p[1] end
    end
    for _, line in ipairs((DB.shist and DB.shist[id]) or {}) do
      local t, body = line:match("^(%d+)|(.*)$")
      t = tonumber(t)
      if t and now - t <= win then
        local cum, depth = 0, tracked[id] and tracked[id].depth or 1
        for lvl in body:gmatch("[^;]+") do
          local p, q, own = lvl:match("^(%d+):(%d+):(%d+)")
          p, q, own = tonumber(p), tonumber(q), tonumber(own)
          if p and q and own then cum = cum + (q - own); if cum >= depth then v[#v + 1] = p; t0 = t0 and math.min(t0, t) or t break end end
        end
      end
    end
    if #v < MINPTS or not t0 or now - t0 < MINSPAN then return nil, #v end
    table.sort(v)
    return v[math.floor((#v + 1) / 2)], #v
  end
  function SN.Baseline(id)
    local b, n = BaselineIn(id, SN.Cfg().win)
    if b then return b, n, false end
    local b2, n2 = BaselineIn(id, 24 * 3600)
    if b2 then return b2, n2, true end
    return nil, n
  end
  function SN.Cap(h) return SN.Cfg().caps[h.id] or h.cap end
  -- 0.56.8: what a unit really brings back: relisted a bit under the usual floor (resaleK), minus the 5% AH cut
  function SN.Resale(b) return math.floor(b * (SN.Cfg().resaleK or 0.97) * 0.95) end
  -- 0.56.9: buy straight from a price check when at least this share of it is cheap. Buying now wins ~1.4x as often
  -- as a second exact check (88% vs 61% at 0.68 baits, 67% vs 47% at 0.41), but every market unit in it loses
  -- (usual - resale). Break-even share = m / (g x (1 - r) + m), g = resale - bait, m = usual - resale, r = 0.7:
  -- ~0.76 at 0.68 baits, ~0.40 at 0.41 baits. c.hitFrac overrides.
  function SN.HitFrac(usual, bait)
    local c = SN.Cfg()
    if c.hitFrac then return c.hitFrac end
    local v = SN.Resale(usual)
    local g, m, r = v - bait, usual - v, c.reqRatio or 0.7
    if g <= 0 then return 1 end
    return math.max(0.2, math.min(0.95, m / (g * (1 - r) + m)))
  end
  function SN.Limit(h)
    local b = SN.Baseline(h.id)
    if not b then return nil end
    local c = SN.Cfg()
    local lim = math.min(SN.Cap(h), math.floor(b * (1 - c.disc)))
    -- 0.55.2: with auto bait prices, buy what sellers dump at or under our bait (current or last posted), never above 90%
    if c.baitDisc and c.cycle then
      local bp = math.max((c.bait and c.bait[h.id]) or 0, (SN.lastBaitP and SN.lastBaitP[h.id]) or 0)
      lim = math.max(lim, math.min(bp, math.floor(b * 0.9)))
    end
    -- 0.56.8: never pay more than the resale price after the cut minus c.minMargin (48 units at 0.70-0.74 made 1.8g)
    lim = math.min(lim, SN.Resale(b) - (c.minMargin or 500))
    return lim
  end
  -- how many to hold in total: set per herb in the window, else per-flask amount x batch
  -- herbs per flask from your learned Flask of Distilled Wisdom recipe (follows Blizzard's recipe changes)
  function SN.Per(h)
    local r = ns.RecipeFor and ns.RecipeFor(13511)
    if r and r.reag then
      for i = 1, #r.reag - 1, 2 do if r.reag[i] == h.id then return r.reag[i + 1] end end
    end
    return h.per
  end
  function SN.Target(h) local c = SN.Cfg(); return c.target[h.id] or SN.Per(h) * c.batch end
  -- 0.51.0: cheap units past the target are still worth buying (resell at the market price): keep buying up to
  -- c.extra units over the target, only at or under the limit, and never below c.reserve copper in the bag
  function SN.Need(h) return math.max(0, SN.Target(h) + (SN.Cfg().extra or 1000) - ns.WT.Held(h.id)) end
  function SN.Afford(unit)
    if not unit or unit <= 0 then return 1e9 end
    return math.max(0, math.floor((GetMoney() - (SN.Cfg().reserve or 1000000)) / unit))
  end
  -- leave 1 cheap unit up as bait (per herb, set in the window)
  function SN.Leave(h) local v = SN.Cfg().leave[h.id]; if v == nil then return h.leave end return v end
  local function Look(h)
    local s = ns.searchCache and ns.searchCache[h.id]
    -- 0.45.8: keep using the last list while the next search is in flight (the Buy button used to vanish on every refresh)
    if not (s and s.rows) then return nil end
    local lim, lo, q = SN.Limit(h), nil, 0
    for _, r in ipairs(s.rows) do
      local o = Others(r)
      if o > 0 and (r.unit or 0) > 0 then
        lo = lo or r.unit
        if lim and r.unit <= lim then q = q + o end
      end
    end
    return { lo = lo, q = q, age = GetTime() - (s.time or 0) }
  end
  -- 0.48.0: if the cheap units are already gone when our Start reaches the AH, what would n units cost? The highest
  -- unit price among the next n units above the limit (nil = not enough units listed to say)
  function SN.WorstCase(h, n)
    local s = ns.searchCache and ns.searchCache[h.id]
    local lim = SN.Limit(h)
    if not (s and s.rows and lim) then return nil end
    local got, wc = 0, nil
    for _, r in ipairs(s.rows) do
      local o = Others(r)
      if o > 0 and (r.unit or 0) > lim then
        got = got + o; wc = r.unit
        if got >= n then return wc end
      end
    end
  end
  function SN.Spend(id, qty, total, fromSnipe)
    if not tracked[id] then return end
    DB.snipePaid = DB.snipePaid or {}
    local p = DB.snipePaid[id] or { q = 0, c = 0 }
    p.q, p.c, p.t = p.q + (qty or 0), p.c + (total or 0), time()
    DB.snipePaid[id] = p
    -- 0.45.2: profit log. A snipe buy gains (usual price - paid) per unit.
    if fromSnipe and SN.cyc then SN.cyc.bought = (SN.cyc.bought or 0) + (qty or 0); SN.cyc.buys = (SN.cyc.buys or 0) + 1 end
    if fromSnipe then
      DB.snipeLog = DB.snipeLog or {}
      table.insert(DB.snipeLog, { t = time(), id = id, q = qty or 0, c = total or 0, base = SN.Baseline(id) })
      while #DB.snipeLog > 5000 do table.remove(DB.snipeLog, 1) end
    end
  end
  -- 0.45.2: your own bait. Sold = minus (usual price - what you got after the cut); expired = the deposit lost.
  -- Resolved from your mailbox: "Auction successful" at the bait's price, or "Auction expired" for that herb.
  function SN.OnMail(subject, itype, itemName, bid, qty, cut, money)
    local B = DB.snipe and DB.snipe.baits
    if not B or #B == 0 then return end
    local id
    for _, h in ipairs(SN.HERBS) do if ItemName(h.id) == itemName or (subject or ""):find(ItemName(h.id), 1, true) then id = h.id end end
    if not id then return end
    if itype == "seller" and bid and (qty or 0) > 0 then
      -- 0.45.6: one mail can carry several bait sales (the AH groups them: "Dreamfoil (16)"), and the same mail is
      -- seen again with 0 gold after you take it: count each unit once, from the mail with the gold in it
      if (money or 0) <= 0 then return end
      local unit = math.floor(bid / qty + 0.5)
      local left = qty
      for _, b in ipairs(B) do
        if left <= 0 then break end
        if not b.st and b.id == id and b.p == unit then
          b.st, b.net, b.done = "sold", (bid - (cut or 0)) / qty, time()
          left = left - 1
        end
      end
      if left < qty then Log(("snipe: bait sold %d x%d @%d"):format(id, qty - left, unit)) end
    elseif (subject or ""):find("expired", 1, true) then
      for _, b in ipairs(B) do
        if not b.st and b.id == id and time() - b.t > 3600 then b.st, b.done = "expired", time(); Log(("snipe: bait expired %d @%d"):format(id, b.p)) return end
      end
    end
  end
  -- 0.45.6: redo the sold/unsold status of every bait from the sale mails on record (fixes counts from 0.45.2-0.45.5)
  function SN.Reconcile()
    local B = DB.snipe and DB.snipe.baits
    if not B or #B == 0 then return end
    for _, b in ipairs(B) do if b.st == "sold" then b.st, b.net, b.done = nil, nil, nil end end
    for _, h in ipairs(SN.HERBS) do
      local nm, t0 = ItemName(h.id), nil
      for _, b in ipairs(B) do if b.id == h.id then t0 = t0 and math.min(t0, b.t) or b.t end end
      if t0 then
        local mails = {}
        for _, r in ipairs(DB.sales or {}) do
          if r.type == "seller" and r.item == nm and (r.money or 0) > 0 and r.bid and (r.buyout or 0) > 0 and r.t >= t0 then mails[#mails + 1] = r end
        end
        table.sort(mails, function(a, b) return a.t < b.t end)
        for _, r in ipairs(mails) do
          local unit, left = math.floor(r.bid / r.buyout + 0.5), r.buyout
          for _, b in ipairs(B) do
            if left <= 0 then break end
            if not b.st and b.id == h.id and b.p == unit and b.t <= r.t then
              b.st, b.net, b.done = "sold", (r.bid - (r.cut or 0)) / r.buyout, r.t
              left = left - 1
            end
          end
        end
      end
    end
  end
  -- totals since t0 (nil = all time): gain from buys, loss from sold bait, deposits lost on expired bait
  function SN.Profit(t0, onlyId)
    local r = { buyQ = 0, gain = 0, soldQ = 0, soldLoss = 0, expQ = 0, expLoss = 0, open = 0 }
    for _, x in ipairs(DB.snipeLog or {}) do
      if (not t0 or x.t >= t0) and (not onlyId or x.id == onlyId) and x.base then
        r.buyQ = r.buyQ + x.q; r.gain = r.gain + (SN.Resale(x.base) * x.q - x.c)   -- 0.56.8: at the resale price
      end
    end
    -- 0.45.6: bait sold = every sale mail of a Snipe herb priced under its ceiling (you only list that low as bait),
    -- counted per unit, whether or not the post itself was recorded. Usual price = the bait's own record when it has
    -- one, else the median cheapest price in the hour before the sale.
    local B = (DB.snipe and DB.snipe.baits) or {}
    for _, h in ipairs(SN.HERBS) do
      if not onlyId or h.id == onlyId then
        local nm, cap = ItemName(h.id), SN.Cap(h)
        for _, m in ipairs(DB.sales or {}) do
          if m.type == "seller" and m.item == nm and (m.money or 0) > 0 and m.bid and (m.buyout or 0) > 0 and (not t0 or m.t >= t0) then
            local unit = m.bid / m.buyout
            if unit < cap then
              local base
              for _, b in ipairs(B) do if b.id == h.id and math.abs(b.p - unit) < 1 and b.base and b.t <= m.t then base = b.base end end
              if not base then
                local v = {}
                for _, pt in ipairs((DB.floors and DB.floors[h.id]) or {}) do
                  if pt[1] <= m.t - 3600 and pt[1] >= m.t - 3600 - SN.Cfg().win then v[#v + 1] = pt[2] end
                end
                table.sort(v); base = v[math.floor((#v + 1) / 2)] or cap
              end
              r.soldQ = r.soldQ + m.buyout
              r.soldLoss = r.soldLoss + (SN.Resale(base) * m.buyout - (m.bid - (m.cut or 0)))
            end
          end
        end
      end
    end
    for _, b in ipairs(B) do
      if (not t0 or b.t >= t0) and (not onlyId or b.id == onlyId) then
        if b.st == "expired" then r.expQ = r.expQ + 1; r.expLoss = r.expLoss + (b.dep or 0)
        elseif not b.st and time() - b.t < 7200 then r.open = r.open + 1 end   -- a 2 h listing that hasn't sold or expired
      end
    end
    r.net = r.gain - r.soldLoss - r.expLoss
    return r
  end
  function SN.ProfitText()
    local t = date("*t"); t.hour, t.min, t.sec = 0, 0, 0
    local d, a = SN.Profit(time(t)), SN.Profit(nil)
    local function sg(c) c = math.floor(c + 0.5); return (c < 0 and "|cffff5555-" or "|cff33ff33+") .. money(math.abs(c)) .. "|r" end
    return ("Today %s (bought %d under usual %s, bait sold %d %s, expired %d %s%s)   All time %s"):format(
      sg(d.net), d.buyQ, sg(d.gain), d.soldQ, sg(-d.soldLoss), d.expQ, sg(-d.expLoss), d.open > 0 and (", " .. d.open .. " bait up") or "", sg(a.net))
  end
  local function Lines()
    if SN.w then return "" end   -- the window shows them as rows
    local out = {}
    for _, h in ipairs(SN.HERBS) do
      local b, n = SN.Baseline(h.id)
      local lim, l, need = SN.Limit(h), Look(h), SN.Need(h)
      local p = DB.snipePaid and DB.snipePaid[h.id]
      out[#out + 1] = ("%s%s|r  need %d  base %s  limit %s  now %s%s"):format(need > 0 and "|cffffffff" or "|cff888888", ItemName(h.id), need,
        b and money(b) or ("learning " .. (n or 0) .. "/" .. MINPTS), lim and ("|cff33ff33" .. money(lim) .. "|r") or "-",
        l and l.lo and money(math.floor(l.lo)) or "-", (p and p.q > 0) and ("  paid avg " .. money(math.floor(p.c / p.q))) or "")
    end
    return table.concat(out, "\n")
  end
  -- one herb at a time (0.43.1): the tab you picked in the window
  function SN.Focus()
    local id = SN.Cfg().focus
    for _, h in ipairs(SN.HERBS) do if h.id == id then return h end end
    return SN.HERBS[1]
  end
  -- 0.55.1 decision tape DB.whyTape: every buy decision (FindDeal and the button's early exits), one line each time
  -- the outcome or the cheapest price changes: "precise wall code need=.. lim=.. lo=.. cheapQ=.. age=.. afford=.."
  function SN.Why(code, h, need, l, lim, extra)
    if not DB then return end
    local key = code .. "|" .. tostring(l and l.lo) .. "|" .. tostring(l and l.q) .. "|" .. tostring(lim) .. "|" .. tostring(need)
    if key == SN.whyKey then return end
    SN.whyKey = key
    local T = DB.whyTape; if not T then T = {}; DB.whyTape = T end
    local tp = (GetTimePreciseSec and GetTimePreciseSec()) or GetTime()
    T[#T + 1] = ("%.3f %d %s need=%s lim=%s lo=%s cheapQ=%s age=%s afford=%s%s"):format(tp, time(), code, tostring(need), tostring(lim),
      tostring(l and l.lo and math.floor(l.lo)), tostring(l and l.q), l and ("%.2f"):format(l.age) or "nil",
      lim and tostring(SN.Afford(lim)) or "nil", extra and (" " .. extra) or "")
    if #T > 12000 then local K = {}; for i = #T - 9999, #T do K[#K + 1] = T[i] end; DB.whyTape = K end
  end
  local function FindDeal()
    local h = SN.Focus()
    local need = SN.Need(h)
    local keep = SN.Leave(h) and 1 or 0
    if need > 0 then
      local l, lim = Look(h), SN.Limit(h)
      -- 0.45.8 optimistic: the quote checks the price anyway, so a list up to 30 s old is good enough to ask for one
      local c = SN.Cfg()
      local fresh = (c.optimistic ~= false) and 30 or FRESH
      if l and lim and l.age <= fresh and l.q - keep > 0 then
        local n = math.min(l.q - keep, need, SN.Afford(lim))
        if (c.maxPer or 0) > 0 then n = math.min(n, c.maxPer) end
        -- 0.55.4 split test: on a big dump (>= c.splitMin, default 15) the first ask of each bait cycle is the whole lot
        -- ("full") or half of it ("half"), at random per cycle; later asks take what is left
        local cy = SN.cyc
        if cy and c.splitTest ~= false and not cy.splitUsed and n >= (c.splitMin or 15) then
          if cy.split == nil then cy.split = (math.random() < 0.5) and "half" or "full" end
          if cy.split == "half" then n = math.ceil(n / 2) end
        end
        if n < 1 then pcall(SN.Why, "n<1", h, need, l, lim, "keep=" .. keep .. " maxPer=" .. tostring(c.maxPer)) return end
        pcall(SN.Why, "DEAL", h, need, l, lim, "n=" .. n)
        return h, n, lim
      end
      pcall(SN.Why, (not l and "no-list") or (not lim and "no-limit") or (l.age > fresh and "list-old") or "nothing-cheap", h, need, l, lim, "keep=" .. keep)
    else
      pcall(SN.Why, "need-0", h, need, nil, nil, "held=" .. tostring(ns.WT.Held(h.id)) .. " target=" .. tostring(SN.Target(h)))
    end
  end
  local function Oldest()
    local h = SN.Focus()
    if SN.Need(h) > 0 then return h end
  end
  -- 0.54.9: why the buy path did or didn't fire, logged whenever a dump is seen (2 dumps on 14 Dec 11:53-11:54
  -- sat on the list for 1-2 s and the addon never sent a price check)
  -- 0.55.6 HUNT: one deal = one hunt, a strict sequence: list shows cheap units -> price check -> quote -> confirm ->
  -- result. While a hunt runs nothing else of ours enters the AH queue (no search, no bait), because the queue holds
  -- one message and a new one knocks the waiting one out. Each hunt ends in one log line with every step's time
  -- from the moment the list arrived, plus any other message that went into the queue meanwhile (should be none).
  function SN.HTP() return (GetTimePreciseSec and GetTimePreciseSec()) or GetTime() end
  function SN.HuntOn()
    local h = SN.hunt
    if not h then return false end
    if GetTime() - h.t > 4 then pcall(SN.HuntEnd, "timeout 4 s") return false end
    return true
  end
  function SN.HuntStart(id, n, lim, cheapQ)
    if SN.hunt then pcall(SN.HuntEnd, "replaced by a new ask") end
    local tp = SN.HTP()
    local sc = ns.searchCache and ns.searchCache[id]
    SN.huntN = (SN.huntN or 0) + 1
    SN.hunt = { n = SN.huntN, id = id, ask = n, lim = lim, cheap = cheapQ, seen = (sc and sc.rTP) or tp, run = tp, t = GetTime(), intr = {} }
  end
  function SN.HuntNote(kind, v)
    local h = SN.hunt
    if not h then return end
    local tp = SN.HTP()
    if kind == "quote" then h.q = v; h.qT = h.qT or tp
    elseif kind == "confirm" then h.cRun = h.cRun or tp end
  end
  -- from the queue model: every QUEUED/SENT/RESPONSE/DROPPED of our messages while a hunt runs
  function SN.HuntAQ(ev, k)
    local h = SN.hunt
    if not h then return end
    local tp = SN.HTP()
    if k == "p" or k == "c" then
      local key = k .. ev
      if ev == "D" then h.intr[#h.intr + 1] = ("%s DROPPED %+d"):format(k == "p" and "price check" or "confirm", math.floor((tp - h.seen) * 1000 + 0.5))
      elseif not h[key] then h[key] = tp end
    elseif ev == "Q" or ev == "S" then
      h.intr[#h.intr + 1] = ("%s %s %+d"):format(({ s = "search", b = "post", x = "cancel" })[k] or "unknown", ev == "Q" and "queued" or "sent", math.floor((tp - h.seen) * 1000 + 0.5))
    end
  end
  function SN.HuntEnd(out, v)
    local h = SN.hunt
    if not h then return end
    SN.hunt = nil
    local function ms(x) return x and ("%+d"):format(math.floor((x - h.seen) * 1000 + 0.5)) or "-" end
    Log((h.mode and ("[" .. h.mode .. "] ") or "") .. ("hunt #%d x%d of %s cheap @<=%s | list +0, wheel %s | price check queued %s, sent %s, answered %s%s | confirm pressed %s, queued %s, sent %s, answered %s | %s%s | other messages: %s"):format(
      h.n, h.ask or 0, tostring(h.cheap), tostring(h.lim), ms(h.run), ms(h.pQ), ms(h.pS), ms(h.pR), h.q and (" @" .. h.q) or "",
      ms(h.cRun), ms(h.cQ), ms(h.cS), ms(h.cR), out, v and (" " .. tostring(v)) or "", #h.intr > 0 and table.concat(h.intr, ", ") or "none"))
    DB.hunts = DB.hunts or {}
    local function r(x) return x and math.floor((x - h.seen) * 1000 + 0.5) or nil end
    table.insert(DB.hunts, { t = time(), n = h.n, ask = h.ask, cheap = h.cheap, lim = h.lim, run = r(h.run), pQ = r(h.pQ), pS = r(h.pS), pR = r(h.pR),
      q = h.q, cRun = r(h.cRun), cQ = r(h.cQ), cS = r(h.cS), cR = r(h.cR), out = out, mode = h.mode or (SN.cyc and SN.cyc.mode), intr = #h.intr > 0 and table.concat(h.intr, ", ") or nil })
    while #DB.hunts > 2000 do table.remove(DB.hunts, 1) end
  end
  function SN.WhyNoBuy()
    local h = SN.Focus()
    local l, lim = Look(h), SN.Limit(h)
    local okD, d = pcall(FindDeal)
    local pb, q, qp = ns.pendingBuy, ns.quote, ns.quotePending
    local t = GetTime()
    return ("why-buy: deal=%s need=%s keep=%d lim=%s cheapQ=%s listAge=%s afford=%s maxPer=%s ahOpen=%s pendingBuy=%s quote=%s priceCheck=%s pc=%s"):format(
      okD and (d and "yes" or "no") or ("error " .. tostring(d)), tostring(SN.Need(h)), SN.Leave(h) and 1 or 0, tostring(lim),
      l and tostring(l.q) or "nil", l and ("%.2f"):format(l.age) or "nil", lim and tostring(SN.Afford(lim)) or "nil",
      tostring(SN.Cfg().maxPer), tostring(ns.ahOpen), pb and ("%d x%d %.1fs old"):format(pb.itemID or 0, pb.qty or 0, t - (pb.t or t)) or "-",
      q and ("%d %.1fs old"):format(q.itemID or 0, t - (q.qT or t)) or "-", qp and ("%d %.1fs old"):format(qp.itemID or 0, t - (qp.t or t)) or "-",
      ns.pc and tostring(ns.pc.tag or "?") or "-")
  end
  function SN.Decide()
    local c = SN.Cfg()
    local head = SN.w and "" or ("Batch %d flasks, buy at %d%% under the %d-min median.\n"):format(c.batch, math.floor(c.disc * 100 + 0.5), math.floor(c.win / 60))
    if SN.w then pcall(SN.Fill); local okP, pt = pcall(SN.ProfitText); head = okP and pt or "" end
    if not ns.ahOpen then pcall(SN.Why, "exit-ah-closed"); return { label = "(open the AH)", text = head .. Lines() } end
    local pb, q, qp = ns.pendingBuy, ns.quote, ns.quotePending
    -- 0.55.3: a Confirm the AH throttle dropped (14 Dec: 2 of 6 confirms, 15 units lost while the dump was still up):
    -- confirm again on the next tick while the quote is alive, else forget it so the next tick asks for a new price
    if pb and tracked[pb.itemID] and pb.dropped then
      local left = C_AuctionHouse.GetQuoteDurationRemaining and C_AuctionHouse.GetQuoteDurationRemaining()
      local ready = not (C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady())
      if (pb.retries or 0) < 2 and left and left > 0 then
        if ready then
          return { label = ("Confirm %d %s again (dropped)"):format(pb.qty or 0, ItemName(pb.itemID)), text = head .. Lines(),
                   run = function()
                     pb.dropped = nil; pb.retries = (pb.retries or 0) + 1; pb.t = GetTime()
                     local okC = call(C_AuctionHouse.ConfirmCommoditiesPurchase, pb.itemID, pb.qty)
                     Log(("snipe confirm AGAIN %d x%d (try %d, quote %.1fs left): %s"):format(pb.itemID, pb.qty or 0, pb.retries, left, tostring(okC)))
                     pcall(SN.TR, "c")
                     if not okC then ns.pendingBuy = nil end
                   end }
        end
      else
        Log(("snipe: dropped confirm %d x%d, quote gone (%s s left): asking for a new price"):format(pb.itemID, pb.qty or 0, tostring(left)))
        pcall(SN.HuntEnd, "confirm dropped, quote gone")
        ns.pendingBuy = nil; pb = nil
      end
    end
    if pb and tracked[pb.itemID] then pcall(SN.Why, "exit-buying", nil, nil, nil, nil, ("%d x%d %.1fs old"):format(pb.itemID or 0, pb.qty or 0, GetTime() - (pb.t or 0))); return { label = "Buying...", text = head .. Lines() } end
    if q and tracked[q.itemID] then
      local h; for _, x in ipairs(SN.HERBS) do if x.id == q.itemID then h = x end end
      local lim = h and SN.Limit(h)
      local left = C_AuctionHouse.GetQuoteDurationRemaining and C_AuctionHouse.GetQuoteDurationRemaining()
      local okL = lim and math.max(lim, q.okMax or 0)   -- 0.56.3: a mixed probe quote may be over the limit
      if (left and left <= 0) or not lim or q.unit > okL then
        if not lim or q.unit > okL then pcall(SN.HuntEnd, "quote over limit", q.unit) end   -- 0.55.6: no Cancel message
        ns.quote = nil
      else
        return { label = ("Confirm %d %s @ %s"):format(q.qty, ItemName(q.itemID), money(math.floor(q.unit))),
                 text = head .. ("%d for %s in total.\n"):format(q.qty, money(q.total)) .. Lines(),
                 run = function()
                   ns.quote = nil
                   local sc = ns.searchCache and ns.searchCache[q.itemID]; if sc then sc.time = 0 end
                   local t0 = GetTime()
                   ns.snipeSt = ns.snipeSt or {}
                   ns.pendingBuy = { st = ns.snipeSt, itemID = q.itemID, qty = q.qty, unit = q.unit, t = t0 }
                   pcall(SN.HuntNote, "confirm")
                   if call(C_AuctionHouse.ConfirmCommoditiesPurchase, q.itemID, q.qty) then
                     Log(("snipe confirm %d x%d @%d, quote %s ms old"):format(q.itemID, q.qty, math.floor(q.unit), q.qT and tostring(math.floor((t0 - q.qT) * 1000 + 0.5)) or "?"))
                     pcall(SN.TR, "c")
                     C_Timer.After(20, function() local p = ns.pendingBuy; if p and p.t == t0 then ns.pendingBuy = nil end end)
                   else ns.pendingBuy = nil end
                 end }
      end
    end
    if qp and tracked[qp.itemID] then
      if GetTime() - (qp.t or 0) > 5 then ns.quotePending = nil else pcall(SN.Why, "exit-pricecheck", nil, nil, nil, nil, ("%.1fs old"):format(GetTime() - (qp.t or 0))); return { label = "(price check...)", text = head .. Lines() } end
    end
    if ns.pc then pcall(SN.Why, "exit-otherwindow", nil, nil, nil, nil, tostring(ns.pc.tag)); return { label = "(wait)", text = "Another window is checking prices.\n" .. Lines() } end
    -- a fresh search with cheap units (leaving 1 up as bait, 0.42.7): buy them
    local h, n, lim = FindDeal()
    if h then
      return { label = ("%sBuy %d %s at <= %s"):format(SN.huntT and "HUNT: " or "", n, ItemName(h.id), money(lim)), text = head .. Lines(),
               run = function()
                 ns.snipeSt = ns.snipeSt or {}
                 -- 0.48.0 race mode: send Start and Confirm on the same key press when the list is fresh and even the
                 -- worst case (cheap units already gone) costs no more than the usual price. Saves the quote round trip.
                 local l = Look(h)
                 local wc = SN.WorstCase(h, n)
                 local cap = c.fbCap or SN.Baseline(h.id) or lim
                 local both = c.fireBoth == true and l and l.age <= (c.fbAge or 1.5) and wc and wc <= cap
                 local busy
                 if ns.search and ns.search.pending then busy = ("search in flight %.1fs"):format(GetTime() - (ns.search.time or GetTime())) end
                 if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then busy = (busy and busy .. ", " or "") .. "AH busy" end
                 ns.quotePending = { itemID = h.id, qty = n, maxUnit = lim, strict = true, t = GetTime(), st = ns.snipeSt, busy = busy, both = both }
                 pcall(SN.HuntStart, h.id, n, lim, l and l.q)
                 if not call(C_AuctionHouse.StartCommoditiesPurchase, h.id, n) then ns.quotePending = nil; pcall(SN.HuntEnd, "price check call refused") return end
                 local cyS = SN.cyc
                 if cyS and cyS.split and not cyS.splitUsed then
                   cyS.splitUsed = true; cyS.splitAsk = n; cyS.splitOf = l and (l.q - (SN.Leave(h) and 1 or 0)) or nil
                   Log(("split test: %s, asking %d of %s cheap"):format(cyS.split, n, tostring(cyS.splitOf)))
                 end
                 pcall(SN.TR, "p")
                 Log(("timing: price check sent %d x%d, list %d ms old%s%s"):format(h.id, n, math.floor((l and l.age or 0) * 1000 + 0.5),
                   busy and (" (" .. busy .. ")") or "", both and (", START+CONFIRM (worst case %d <= %d)"):format(wc, cap)
                   or (c.fireBoth ~= true and "")
                   or ((l and l.age > (c.fbAge or 1.5)) and (", start only: list older than %.1fs"):format(c.fbAge or 1.5))
                   or (wc and (", start only: worst case %d > %d"):format(wc, cap)) or ", start only: worst case unknown"))
                 if both then
                   local t0 = GetTime()
                   ns.pendingBuy = { st = ns.snipeSt, itemID = h.id, qty = n, unit = lim, t = t0, both = true }
                   if call(C_AuctionHouse.ConfirmCommoditiesPurchase, h.id, n) then
                     Log(("snipe confirm %d x%d @<=%d (same press as Start)"):format(h.id, n, lim))
                     C_Timer.After(20, function() local p = ns.pendingBuy; if p and p.t == t0 then ns.pendingBuy = nil end end)
                   else
                     ns.pendingBuy = nil
                     Log("race: Confirm on the same press was refused by the game")
                   end
                 end
               end }
    end
    local pick = Oldest()
    if not pick then return { label = "(" .. ItemName(SN.Focus().id) .. " done)", text = head .. ItemName(SN.Focus().id) .. ": you hold the target. Pick the next herb above.\n" .. Lines() } end
    if c.auto ~= false then
      return { label = "(watching: auto-refresh)", text = head .. Lines(), run = function() DoSearch(pick.id) end }
    end
    return { label = "Refresh " .. ItemName(pick.id), text = head .. Lines(), run = function() DoSearch(pick.id) end }
  end
  -- auto-refresh (0.42.8): while the Snipe window is open at the AH, search one herb about every second (the one
  -- with a deal on the button to keep it fresh, else the oldest), paused during a quote or a purchase and whenever
  -- the AH says its message queue is busy. Buying stays two key presses: the game requires them.
  local lastAuto, hadDeal, lastQuote = 0, false, 0
  -- 0.45.4: search again right away after a purchase or a refused price check
  function SN.Hunting()
    local w = WIN and WIN.snipe
    if not (w and w.f and w.f:IsShown()) then SN.huntT = nil return false end
    return SN.huntT ~= nil or (ns.quotePending ~= nil and tracked[ns.quotePending.itemID] ~= nil) or (ns.quote ~= nil and tracked[ns.quote.itemID] ~= nil)
  end
  -- 0.50.3: the wheel is probing (ticked in the last 2 s): extra searches only steal the AH queue from the probes
  -- 0.56.2: inside the probe window (from our bait's sale or the last deal, c.probeWin s) no searches at all: each one
  -- blocks the AH for ~0.65 s that a price check or a confirm needs. Probes find the dumps there.
  function SN.WinOpen()
    local cy, c = SN.cyc, SN.Cfg()
    if not cy then return false end
    return GetTime() - math.max(cy.soldG or cy.tG or 0, SN.lastDealT or 0) <= (c.probeWin or 10)
  end
  function SN.InProbeWin()
    local c = SN.Cfg()
    if not (c.probe and c.cycle) then return false end
    if c.modeAB and not (SN.cyc and SN.cyc.mode == "probe") then return false end
    -- 0.57.0: no searches at all while the wheel is price-checking (16 Dec 12:00: 26 searches in 10 min, and races
    -- started from a search won 9 of 36 vs 53-63% for price checks). The usual price now comes from clean price
    -- checks (SN.NotePrice). Searches still run while learning (no usual price yet) or with c.noSearch = false.
    if c.noSearch ~= false and SN.Probing() and SN.Baseline(SN.Focus().id) then return true end
    if not SN.WinOpen() then return false end
    -- 0.56.4: the window now covers almost all the time while cycling, so let one search through every
    -- c.winSearch s (30) to keep the usual price, bait price and limit fresh
    local st = ns.searchCache and ns.searchCache[SN.Focus().id]
    if not (st and st.time) or GetTime() - st.time > (SN.Cfg().winSearch or 30) then return false end
    return true
  end
  function SN.Probing() local c = SN.Cfg(); return c.probe and (not c.modeAB or (SN.cyc and SN.cyc.mode == "probe")) and SN.wst and SN.wst.lastTick and GetTime() - SN.wst.lastTick < 2 end
  function SN.Kick(id)
    if SN.Probing() or SN.InProbeWin() then return end
    lastAuto = 0
    SN.huntT = nil
    C_Timer.After(0.05, function()
      if ns.search and ns.search.pending and GetTime() - (ns.search.time or 0) < 1 then return end   -- 0.55.4: Step already searched
      if ns.ahOpen and not ns.quotePending and not ns.pendingBuy then pcall(DoSearch, id) end
    end)
  end
  -- 0.53.3: the snipe step is a function: the 0.1 s ticker runs it, and so do a fresh search result and the AH's
  -- "ready" event, so the next search goes out the moment it is allowed instead of up to 0.1 s later
  function SN.Step()
    if SN.WheelSync then pcall(SN.WheelSync) end
    if DB and not SN.reconciled then SN.reconciled = true; local okR, eR = pcall(SN.Reconcile); if not okR then Log("snipe reconcile: " .. tostring(eR)) end end
    if not DB or not ns.ahOpen then hadDeal = false return end
    if SN.cb or SN.cbShown then SN.cbShown = SN.CbActive() ~= nil; if SN.UpdateBait then pcall(SN.UpdateBait) end end
    local c = SN.Cfg()
    local w = WIN and WIN.snipe
    if c.auto == false or not (w and w.f and w.f:IsShown()) then return end
    if c.test and c.test.on then pcall(SN.TestTick, c) end
    -- 0.45.4: never sit on a dead state
    -- 0.45.7: a Snipe purchase the AH never answered (no "done", no "failed") is cleared after 4 s, not 20
    local pb0 = ns.pendingBuy
    if pb0 and ns.snipeSt and pb0.st == ns.snipeSt and GetTime() - (pb0.t or 0) > 4 then
      ns.pendingBuy = nil
      Log(("snipe: purchase %d x%d got no answer in 4 s, cleared (check your bags/mail)"):format(pb0.itemID or 0, pb0.qty or 0))
      pcall(SN.HuntEnd, "confirm: no answer in 4 s")
      SN.Kick(pb0.itemID); ns.Refresh()
    end
    local qp = ns.quotePending
    if qp and tracked[qp.itemID] and GetTime() - (qp.t or 0) > 2.5 then
      ns.quotePending = nil; Log("snipe: price check got no answer in 2.5 s, cleared"); pcall(SN.HuntEnd, "price check: no answer in 2.5 s"); ns.Refresh()
    end
    local q = ns.quote
    if q and tracked[q.itemID] and C_AuctionHouse.GetQuoteDurationRemaining then
      local left = C_AuctionHouse.GetQuoteDurationRemaining()
      if not left or left <= 0 then ns.quote = nil; ns.Refresh() end
    end
    local deal, n, lim = FindDeal()
    if deal and not hadDeal and c.sound ~= false and PlaySound then pcall(PlaySound, 8959) end
    if deal and not hadDeal then
      -- 0.53.3: how long since the last wheel tick when the deal showed up (a deal during a pause can't be raced)
      local lt = SN.wst and SN.wst.lastTick
      local gapMs = lt and math.floor((GetTime() - lt) * 1000 + 0.5)
      local fair = gapMs ~= nil and gapMs <= 150
      SN.dealRec = { t = GetTime(), n = n, fair = fair, arm = c.test and c.test.on and c.test.cur }
      pcall(SN.TestCount, "deal", n)
      local sAge = ns.search and ns.search.time and math.floor((GetTime() - ns.search.time) * 1000 + 0.5)
      Log(("snipe: DEAL on the list: %d %s at <= %.4fg, list %s ms old, last tick %s ms ago%s%s"):format(n or 0, ItemName(deal.id), (lim or 0) / 10000,
        tostring(sAge or "?"), tostring(gapMs or "none"), fair and "" or " (not spinning)", SN.dealRec.arm and (", test arm " .. SN.dealRec.arm .. " s") or ""))
    elseif hadDeal and not deal then
      Log("snipe: deal gone, refreshing again")
    end
    hadDeal = deal and true or false
    -- 0.45.4: fetch the price for a deal by itself, so your one press is the Confirm (the game requires a key press
    -- for the Confirm only). If the game refuses that without a key press, Snipe goes back to two presses.
    -- 0.45.5: the game blocks this without a key press (ADDON_ACTION_BLOCKED), so it is off unless c.prequote = true
    if deal and c.prequote == true and SN.preOK ~= false and not (ns.pc or ns.quote or ns.quotePending or ns.pendingBuy)
       and GetTime() - lastQuote > 0.4
       and not (C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady()) then
      lastQuote = GetTime()
      ns.snipeSt = ns.snipeSt or {}
      ns.quotePending = { itemID = deal.id, qty = n, maxUnit = lim, strict = true, t = GetTime(), st = ns.snipeSt, pre = true }
      local ok, err = pcall(C_AuctionHouse.StartCommoditiesPurchase, deal.id, n)
      if not ok then
        ns.quotePending = nil; SN.preOK = false
        Log("snipe: automatic price check not allowed (" .. tostring(err) .. "); buying stays two presses")
      end
      ns.Refresh()
      return
    end
    if ns.pc or ns.quote or ns.quotePending or ns.pendingBuy then return end
    if SN.holdUntil and GetTime() < SN.holdUntil then return end
    if c.cycle and SN.cb and not SN.cb.done and GetTime() - SN.cb.t < 6 then return end
    if not c.cycle and SN.BaitHover and SN.BaitHover() and not deal then return end   -- 0.46.3: keep the AH queue free for your bait press
    -- 0.45.9 hunt mode: once a deal is on the button, stop searching so the AH's message allowance is free for your
    -- Buy and Confirm. One check-search every c.hunt seconds (default 3) to see whether the deal is still there.
    if deal then
      SN.lastDealT = GetTime()
      SN.huntT = SN.huntT or GetTime()
      if GetTime() - SN.huntT < (c.hunt or 3) then return end
      SN.huntT = GetTime()
    else
      SN.huntT = nil
    end
    if SN.InProbeWin() then return end
    if ns.search and ns.search.pending and GetTime() - (ns.search.time or 0) < 3 then return end
    local every = c.every or 0.5
    if SN.fastUntil and GetTime() < SN.fastUntil then every = math.min(every, c.fast or 0.6) end
    -- 0.50.0: while the wheel is probing, searches only refresh the picture now and then (the probes find the dumps)
    if SN.Probing() then every = math.max(every, c.probeSearch or 5); if deal and GetTime() - lastAuto < every then return end end
    if GetTime() - lastAuto < every then return end
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then return end
    local pick = deal or Oldest()
    if not pick then return end
    lastAuto = GetTime()
    DoSearch(pick.id)
  end
  C_Timer.NewTicker(0.1, function()
    local ok, e = pcall(SN.Step)
    if not ok and tostring(e) ~= SN.stepErr then SN.stepErr = tostring(e); Log("snipe step error: " .. tostring(e)) end
  end)
  function SN.Command(arg)
    local c = SN.Cfg()
    local verb, rest = (arg or ""):lower():match("^(%S*)%s*(.-)%s*$")
    if verb == "" then ns.ShowWin("snipe", true) return end
    -- 0.55.0: /fp snipe why [price in g]: why the Buy button is or isn't offered on the current list; with a price,
    -- pretend the limit is that price (e.g. the current cheapest) to test the buy path without waiting for a dump
    if verb == "why" then
      local g = tonumber(rest)
      local real = SN.Limit
      if g and g > 0 then SN.Limit = function() return math.floor(g * 10000 + 0.5) end end
      local okW, sW = pcall(SN.WhyNoBuy)
      local okD, d = pcall(SN.Decide)
      SN.Limit = real
      local line = (okW and sW or ("why-buy error: " .. tostring(sW))) .. (g and (" [limit forced to %.4fg]"):format(g) or "")
      local lab = okD and d and tostring(d.label):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or ("decide error: " .. tostring(d))
      P(line); P("button would show: " .. lab); Log(line); Log("why: button would show: " .. lab)
      return
    end
    local n = tonumber(rest)
    if verb == "batch" and n and n > 0 then c.batch = math.floor(n); c.target = {}
    elseif verb == "disc" and n and n >= 0 and n < 50 then c.disc = n / 100
    elseif verb == "win" and n and n >= 5 then c.win = math.floor(n * 60)
    elseif verb == "auto" then c.auto = rest ~= "off"; P("snipe: auto-refresh " .. (c.auto and "on" or "off"))
    elseif verb == "every" and n and n >= 0.2 then c.every = n; P(("snipe: one search every %.2f s"):format(n))
    elseif verb == "sound" then c.sound = rest ~= "off"; P("snipe: sound on a deal " .. (c.sound and "on" or "off"))
    elseif verb == "life" or verb == "baitlife" then SN.LifeReport() return
    elseif verb == "cycles" then SN.CycReport(tonumber(rest)) return
    elseif verb == "chat" then c.chat = rest ~= "off"; P("snipe events in chat " .. (c.chat and "ON" or "off") .. " (/fp snipe chat on|off)") return
    elseif verb == "test" then
      -- 0.53.3: /fp snipe test on|off|report|reset|per N|need N|arms 0.5,0.8,1.2
      local a, b = rest:match("^(%S*)%s*(%S*)$")
      c.test = c.test or { arms = { 0.5, 0.8, 1.2 }, per = 180, need = 30 }
      local T = c.test
      if a == "on" then
        if not T.on then T.save = { every = c.every, fast = c.fast }; T.on = true; T.cur = nil; T.order = nil; T.doneMsg = nil end
        P(("test ON: search gap rotates %s s, %d s each, until each has %d fair deals. Just spin."):format(table.concat(T.arms, "/"), T.per, T.need))
      elseif a == "off" then
        if T.on and T.cur and T.t0 and GetTime() >= T.t0 then local s = SN.TestStats(T.cur); s.sec = s.sec + math.floor(GetTime() - T.t0) end
        T.on = false; T.cur = nil
        if T.save then c.every, c.fast = T.save.every, T.save.fast; T.save = nil end
        P(("test off, search gap back to %.2f s"):format(c.every or 0.5)); SN.TestReport()
      elseif a == "report" then SN.TestReport()
      elseif a == "reset" then DB.snipeTest = {}; T.doneMsg = nil; P("test counts cleared")
      elseif a == "per" and tonumber(b) and tonumber(b) >= 30 then T.per = math.floor(tonumber(b)); P("test: " .. T.per .. " s per setting")
      elseif a == "need" and tonumber(b) then T.need = math.floor(tonumber(b)); P("test: " .. T.need .. " fair deals per setting")
      elseif a == "arms" and b ~= "" then
        local t = {}; for x in b:gmatch("[^,]+") do local y = tonumber(x); if y and y >= 0.2 then t[#t + 1] = y end end
        if #t >= 2 then T.arms = t; T.order = nil; P("test arms: " .. table.concat(t, "/") .. " s") end
      else P("/fp snipe test on|off|report|reset|per N|need N|arms 0.5,0.8,1.2") end
      return
    elseif verb == "probe" then
      local a, b = rest:match("^(%S*)%s*(%S*)$")
      local v = tonumber(b)
      if a == "on" or a == "off" then c.probe = a == "on"
      elseif a == "n" and v and v >= 1 then c.probeN = math.floor(v); SN.pr = nil
      elseif a == "search" and v and v >= 0.5 then c.probeSearch = v
      elseif a == "ab" then c.modeAB = b ~= "off"; P("snipe: probe/search A/B per bait " .. (c.modeAB and "ON" or "off"))
      elseif a == "qtest" then c.probe = true; SN.pr = SN.pr or {}; SN.pr.qtest = true; P("probe: next tick quotes 5 and the one after confirms 1")
      elseif a == "stats" then pcall(SN.ProbeSum, true)
      elseif a == "debug" then c.probeDebug = b ~= "off"
      elseif a == "cancel" then c.probeCancel = b == "on"
      elseif a == "window" and v and v >= 1 then c.probeWin = v
      elseif a == "extra" and v and v >= 0 then c.extra = math.floor(v)
      elseif a == "reserve" and v and v >= 0 then c.reserve = math.floor(v * 10000) end
      P(("snipe probe %s: %d units per check, a search every %gs while the wheel ticks"):format(c.probe and "ON" or "off", c.probeN or 50, c.probeSearch or 5))
      Log(("ARM probe %s n=%d search=%g every=%g fast=%g"):format(c.probe and "on" or "off", c.probeN or 50, c.probeSearch or 5, c.every or 0.5, c.fast or 0.6))
      return
    elseif verb == "cycle" then
      if rest == "on" or rest == "off" then c.cycle = rest == "on" end
      local a, b = rest:match("^(%S+)%s+(%S+)$")
      local v = tonumber(b)
      if a == "every" and v and v >= 3 then c.baitEvery = v
      elseif a == "cancel" and v and v >= 0 then c.cancelMs = v
      elseif a == "fast" and v and v >= 0.1 then c.fast = v
      elseif a == "fastfor" and v and v >= 0 then c.fastFor = v
      elseif a == "retry" and v and v >= 0.2 then c.retry = v
      elseif a == "both" then c.fireBoth = b == "on"
      elseif a == "age" and v and v > 0 then c.fbAge = v
      elseif a == "wait" and v and v >= 0 then c.baitWait = v; c.experiment = nil
      elseif a == "experiment" then c.experiment = b == "on"
      elseif a == "arms" then local t = {}; for x in b:gmatch("[^,]+") do local y = tonumber(x); if y then t[#t + 1] = y end end; if #t > 0 then c.arms = t end
      elseif a == "maxwait" and v then c.maxWait = v
      elseif a == "gate" then c.gate = b ~= "off"; P("snipe: market gate " .. (c.gate and "ON (bait only when the market is fast enough)" or "off (bait regardless)"))
      elseif a == "flowmin" and v then c.flowMin = v
      elseif a == "flowgood" and v then c.flowGood = v
      elseif a == "measure" and v and v >= 10 then c.flowMeasure = math.floor(v)
      elseif a == "speed" then SN.FlowReport(v or 48) return
      elseif a == "split" then
        c.splitTest = (b == "on"); P("snipe split test " .. (c.splitTest and "ON (first ask on a 15+ dump: whole lot or half, random)" or "off (always the whole lot)"))
      elseif a == "baitprice" then
        if b == "off" then c.baitFix = nil; SN.nextBait = nil; P("snipe bait price: back to % under the usual price")
        else
          local g, vg = b:match("^([%d%.]+)[/,]?([%d%.]*)$")
          g, vg = tonumber(g), tonumber(vg)
          if g and g > 0 then c.baitFix = math.floor(g * 10000 + 0.5); c.baitFixVar = vg and math.floor(vg * 10000 + 0.5) or (c.baitFixVar or 0); SN.nextBait = nil end
          P(("snipe bait price: fixed %s +- %s"):format(money(c.baitFix or 0), money(c.baitFixVar or 0)))
        end
      elseif a == "baitdisc" then
        if b == "off" then c.baitDisc = nil; P("snipe bait price: fixed (type it in the box)")
        else
          local d, vv = b:match("^([%d%.]+)[/,]?([%d%.]*)$")
          d, vv = tonumber(d), tonumber(vv)
          -- 0.59.1: a % under the usual price also leaves fixed-price mode (baitFix would otherwise win)
          if d and d > 0 and d < 50 then c.baitDisc = d / 100; c.baitFix = nil; if vv then c.baitVar = vv / 100 end; SN.nextBait = nil end
          P(("snipe bait price: %.0f%% +- %.0f%% under the usual price, new price each bait"):format(100 * (c.baitDisc or 0), 100 * (c.baitVar or 0)))
        end
      elseif a == "qty" then
        local t = {}; for x in b:gmatch("[^,]+") do local y = tonumber(x); if y and y >= 1 then t[#t + 1] = math.floor(y) end end
        if #t == 1 then c.baitQ = t[1]; c.baitQs = nil elseif #t > 1 then c.baitQs = t; c.baitQ = nil end
        P("snipe bait size: " .. (c.baitQs and (table.concat(c.baitQs, "/") .. " at random") or tostring(c.baitQ or 1)))
      elseif a == "key" then c.tickKey = (b ~= "off") and b:upper() or nil; SN.wheelOn = nil; pcall(ClearOverrideBindings, _G.ForeverPlanSnipeWheel)
      elseif a == "cap" and v then c.fbCap = (v > 0) and math.floor(v * 10000 + 0.5) or nil end
      P(("snipe cycle %s: bait every %ds, %s, search every %.2fs for %ds after; start+confirm %s (list <= %.1fs old)"):format(c.cycle and "ON" or "off",
        c.baitEvery or 30, (c.cancelMs or 300) <= 0 and "no cancel" or ("cancel %d ms after created"):format(c.cancelMs or 300), c.fast or 0.6, c.fastFor or 10,
        c.fireBoth == true and "ON" or "off", c.fbAge or 1.5))
      return
    elseif verb == "timing" then
      for _, k in ipairs({ "search", "price", "confirm" }) do
        local L, v = (DB.tm and DB.tm[k]) or {}, {}
        for i = math.max(1, #L - 49), #L do v[#v + 1] = L[i].ms end
        table.sort(v)
        if #v > 0 then P(("timing %s: last %d, median %d ms, fastest %d, slowest %d"):format(k, #v, v[math.ceil(#v / 2)], v[1], v[#v]))
        else P("timing " .. k .. ": nothing yet") end
      end
      return
    elseif verb == "profit" then
      for _, h in ipairs(SN.HERBS) do
        local r = SN.Profit(nil, h.id)
        P(("snipe %s: bought %d under usual price %s; bait sold %d -%s, expired %d -%s, %d up; net %s%s"):format(ItemName(h.id), r.buyQ, money(math.floor(math.max(0, r.gain))),
          r.soldQ, money(math.floor(math.max(0, r.soldLoss))), r.expQ, money(math.floor(r.expLoss)), r.open, r.net < 0 and "-" or "+", money(math.floor(math.abs(r.net)))))
      end
      return
    elseif verb == "leave1" then for _, h in ipairs(SN.HERBS) do c.leave[h.id] = rest ~= "off" end; P("snipe: leave 1 cheap unit up " .. (rest ~= "off" and "on" or "off") .. " for all herbs")
    elseif verb == "cap" then
      local name, price = rest:match("^(.-)%s+(%S+)$")
      local g = price and tonumber(price:match("([%d%.]+)g")) or 0
      local sv = price and tonumber(price:match("([%d%.]+)s")) or 0
      local v = math.floor(g * 10000 + sv * 100 + 0.5)
      local hit
      for _, h in ipairs(SN.HERBS) do if name and ItemName(h.id):lower():find(name, 1, true) then hit = h end end
      if not hit or v <= 0 then P("usage: /fp snipe cap dreamfoil 0.54g") return end
      c.caps[hit.id] = v
    else
      P("snipe: /fp snipe | batch 25 | disc 5 (%) | win 60 (minutes) | cap dreamfoil 0.54g | leave1 on|off | auto on|off | every 1 | sound on|off")
    end
    for _, h in ipairs(SN.HERBS) do
      P(("snipe: %s need %d, cap %s, limit %s"):format(ItemName(h.id), SN.Need(h), money(SN.Cap(h)), SN.Limit(h) and money(SN.Limit(h)) or "learning"))
    end
    ns.Refresh()
  end
  table.insert(ORDER, "snipe")
  WIN_NAME.snipe = "Snipe"
  DEFAULT_POS.snipe = { "CENTER", "CENTER", -360, -40 }
  BINDING_NAME_FOREVERPLAN_SNIPE = "Snipe: next action"
  function ForeverPlan_Snipe() ns.Press("snipe") end
  local w = MakeWin("snipe", function() return SN.Decide() end, "ForeverPlanSnipeButton")
  SN.w = w
  local f = w.f
  f:SetSize(430, 436)
  if f.SetBackdropColor then f:SetBackdropColor(0.02, 0.05, 0.06, 0.92) end
  w.doBtn:SetSize(290, 28)
  local function G(c) return ("%.2fg"):format((c or 0) / 10000) end   -- copper -> "0.54g"
  -- 0.58.0: every widget goes into a group (SN.UIG) so the clean layout can hide unused rows and move the rest up
  SN.UIW, SN.UIG = { main = {} }, "main"
  function SN.Reg(wd)
    local g = SN.UIW[SN.UIG]; if not g then g = {}; SN.UIW[SN.UIG] = g end
    g[#g + 1] = { w = wd, pt = { wd:GetPoint(1) } }
    return wd
  end
  local function Txt(t, x, y, font, width, just)
    local l = f:CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall")
    l:SetPoint("TOPLEFT", x, y); l:SetText(t or ""); SN.Reg(l)
    if width then l:SetWidth(width); l:SetJustifyH(just or "LEFT") end
    return l
  end
  local function Line(y)
    local t = f:CreateTexture(nil, "ARTWORK"); t:SetColorTexture(1, 0.82, 0, 0.18); t:SetHeight(1)
    t:SetPoint("TOPLEFT", 10, y); t:SetPoint("RIGHT", -10, 0); SN.Reg(t)
  end
  local boxes = {}
  local function Box(x, y, wd, get, set)
    local e = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    e:SetSize(wd, 18); e:SetPoint("TOPLEFT", x, y); e:SetAutoFocus(false); SN.Reg(e)
    local function show() if not e:HasFocus() then e:SetText(get()) end end
    e:SetScript("OnEnterPressed", function() set(e:GetText()); e:ClearFocus(); e:SetText(get()); ns.Refresh() end)
    e:SetScript("OnEditFocusLost", function() set(e:GetText()); e:SetText(get()); ns.Refresh() end)
    e:SetScript("OnEscapePressed", function() e:ClearFocus(); e:SetText(get()) end)
    boxes[#boxes + 1] = show
    return e
  end
  local function ParseG(t)
    t = tostring(t or ""):lower():gsub("%s", "")
    local g = tonumber(t:match("^([%d%.]+)g?$"))
    if g then return math.floor(g * 10000 + 0.5) end
    local gg = tonumber(t:match("([%d%.]+)g")) or 0
    local sv = tonumber(t:match("([%d%.]+)s")) or 0
    local v = math.floor(gg * 10000 + sv * 100 + 0.5)
    return v > 0 and v or nil
  end
  local function Check(x, y, label, get, set)
    local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    cb:SetSize(22, 22); cb:SetPoint("TOPLEFT", x, y + 3); SN.Reg(cb)
    Txt(label, x + 22, y)
    cb:SetScript("OnClick", function(self) set(self:GetChecked() and true or false); ns.Refresh() end)
    boxes[#boxes + 1] = function() cb:SetChecked(get() and true or false) end
    return cb
  end

  -- tabs: one herb at a time
  local tabs = {}
  for i, h in ipairs(SN.HERBS) do
    local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    b:SetSize(100, 22); b:SetPoint("TOPLEFT", 10 + (i - 1) * 104, -24); b:SetText(ItemName(h.id))
    if i > 1 then SN.UIG = "adv"; SN.Reg(b); SN.UIG = "main" end   -- 0.58.1: only Dreamfoil in the clean layout
    b:SetScript("OnClick", function()
      SN.Cfg().focus = h.id
      if ns.quote and tracked[ns.quote.itemID] then pcall(C_AuctionHouse.CancelCommoditiesPurchase); ns.quote = nil end
      ns.Refresh()
    end)
    tabs[i] = b
  end

  -- headline: the price we buy at, and why
  local buyAt = Txt("", 10, -56, "GameFontNormalLarge", 410)
  local why = Txt("", 10, -78, "GameFontHighlightSmall", 410)
  SN.UIG = "adv"   -- 0.58.1: "You have x of target" line: full layout only (the usual-price line wraps into its place)
  local hold = Txt("", 10, -94, "GameFontHighlightSmall", 410)
  SN.UIG = "main"
  Line(-110)

  -- the price list from the last search (0.58.0: shown in the full layout only; the clean one shows live stats here)
  SN.UIG = "list"
  local LX = { 14, 110, 190, 270 }
  Txt("Price", LX[1], -116, "GameFontDisableSmall")
  Txt("Units", LX[2], -116, "GameFontDisableSmall", 60, "RIGHT")
  Txt("Total", LX[3], -116, "GameFontDisableSmall", 60, "RIGHT")
  local age = Txt("", LX[4], -116, "GameFontDisableSmall", 140, "RIGHT")
  local NL = 7
  local lad = {}
  for i = 1, NL do
    local y = -130 - (i - 1) * 15
    lad[i] = { p = Txt("", LX[1], y, "GameFontHighlightSmall", 90),
               q = Txt("", LX[2], y, "GameFontHighlightSmall", 60, "RIGHT"),
               c = Txt("", LX[3], y, "GameFontHighlightSmall", 60, "RIGHT"),
               n = Txt("", LX[4], y, "GameFontHighlightSmall", 140, "LEFT") }
  end
  SN.UIG = "main"
  Line(-238)

  -- settings for this herb, then for the whole window
  local yS = -246
  Txt("Target", 10, yS); Box(52, yS + 2, 44, function() return tostring(SN.Target(SN.Focus())) end,
    function(t) local v = tonumber(t); local h = SN.Focus(); if v and v >= 0 and math.floor(v) ~= SN.Target(h) then SN.Cfg().target[h.id] = math.floor(v) end end)
  Txt("Ceiling", 108, yS); Box(152, yS + 2, 48, function() return ("%.2f"):format(SN.Cap(SN.Focus()) / 10000) end,
    function(t) local v = ParseG(t); if v then SN.Cfg().caps[SN.Focus().id] = v end end)
  Txt("g", 202, yS)
  SN.UIG = "adv"
  Check(222, yS, "Leave 1 up as bait", function() return SN.Leave(SN.Focus()) end, function(v) SN.Cfg().leave[SN.Focus().id] = v end)
  local yG = -270
  Txt("Buy", 10, yG); Box(36, yG + 2, 26, function() return tostring(math.floor(SN.Cfg().disc * 100 + 0.5)) end,
    function(t) local v = tonumber(t); if v and v >= 0 and v < 50 then SN.Cfg().disc = v / 100 end end)
  Txt("% under the", 66, yG); Box(136, yG + 2, 26, function() return tostring(math.floor(SN.Cfg().win / 60)) end,
    function(t) local v = tonumber(t); if v and v >= 5 then SN.Cfg().win = math.floor(v * 60) end end)
  Txt("min median", 166, yG)
  Txt("Refresh", 238, yG); Box(282, yG + 2, 30, function() return ("%.1f"):format(SN.Cfg().every or 0.5) end,
    function(t) local v = tonumber(t); if v then SN.Cfg().every = math.max(0.2, math.min(10, math.floor(v * 10 + 0.5) / 10)) end end)
  Txt("s", 316, yG)
  Check(330, yG, "auto", function() return SN.Cfg().auto ~= false end, function(v) SN.Cfg().auto = v end)
  local yB = -294
  Txt("Flask batch", 10, yB); Box(82, yB + 2, 34, function() return tostring(SN.Cfg().batch) end,
    function(t) local v = tonumber(t); if v and v >= 1 and math.floor(v) ~= SN.Cfg().batch then SN.Cfg().batch = math.floor(v); SN.Cfg().target = {} end end)
  -- 0.45.8: optimistic Buy (ask for a quote from a list up to 30 s old) and a cap on units per purchase
  Txt("Max/buy", 124, yB); Box(172, yB + 2, 30, function() local v = SN.Cfg().maxPer or 0; return v > 0 and tostring(v) or "all" end,
    function(t) local v = tonumber(t); SN.Cfg().maxPer = (v and v > 0) and math.floor(v) or 0 end)
  Check(214, yB, "Optimistic Buy", function() return SN.Cfg().optimistic ~= false end, function(v) SN.Cfg().optimistic = v end)
  -- 0.45.0: place your own bait: post 1 unit of this herb at a price you type (below your ceiling) to pull
  -- undercutters under your buy limit. Snipe never buys your own units (it only counts other sellers').
  local yP = -318
  SN.UIG = "bait"
  Txt("Bait price", 10, yP)
  Box(72, yP + 2, 56, function() local b = SN.Cfg().bait; local v = b and b[SN.Focus().id]; return v and ("%.4f"):format(v / 10000) or "" end,
    function(t) local c = SN.Cfg(); c.bait = c.bait or {}; c.bait[SN.Focus().id] = ParseG(t) end)
  Txt("g", 130, yP)
  local bb = CreateFrame("Button", "ForeverPlanSnipeBaitButton", f, "UIPanelButtonTemplate")
  bb:SetSize(270, 20); bb:SetPoint("TOPLEFT", 144, yP + 4); SN.Reg(bb); SN.UIG = "main"
  -- 0.46.1: after a bait post the button turns into "Cancel bait" for 15 s (or until the bait sells). The bait is seen
  -- by the sellers' bots, then pulled before the buyer bot takes it; only the 5c deposit is lost. Right-click = back.
  -- 0.57.3: the client only sends a cancel for an auction in its owned list (CanCancelAuction true). If the list hasn't
  -- caught up 1 s after the last query, ask again. A cancel may be queued while the AH is busy (probes are paused then).
  function SN.CanCxl(cb)
    local ok, can = pcall(C_AuctionHouse.CanCancelAuction, cb.aid)
    if ok and can then return true end
    local rdy = not (C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady())
    if rdy and GetTime() - (cb.qT or 0) > 1.0 then
      pcall(SN.QueryOwn); Log(("snipe: bait %d @%d owned-list query %s (%.1fs after the post)"):format(cb.id, cb.p, (cb.qT or 0) > 0 and "again" or "sent", GetTime() - cb.t)); cb.qT = GetTime()
    end
    return false
  end
  function SN.CbActive()
    local cb = SN.cb
    if cb and cb.sent and cb.sentT and GetTime() - cb.sentT > (SN.Cfg().retry or 0.7) and not cb.done then
      if (cb.tries or 0) >= 6 then Log(("snipe: bait %d @%d cancel never confirmed after %d tries"):format(cb.id, cb.p, cb.tries)); SN.cb = nil; return nil end
      cb.sent = nil   -- allow another cancel
      Log(("snipe: bait %d @%d cancel not confirmed in %.1fs, will send again (try %d)"):format(cb.id, cb.p, SN.Cfg().retry or 0.7, (cb.tries or 0) + 1))
    end
    if cb and not cb.ok and GetTime() - cb.t > 2.5 then
      Log(("snipe: bait post %d @%d not accepted by the AH after 2.5s (no deposit)"):format(cb.id, cb.p))
      P("|cffff5555bait post didn't go through (no deposit taken): place it again|r")
      SN.cb = nil
    end
    if cb and (GetTime() - cb.t > (cb.sentT and 30 or 15) or not ns.ahOpen) then
      if not cb.sent then Log(("snipe: bait %d @%d cancel window closed (%.0fs)"):format(cb.id, cb.p, GetTime() - cb.t)) end
      SN.cb = nil
    end
    return SN.cb
  end
  function SN.QueryOwn()
    local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
    pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = po, reverseSort = false } })
  end
  -- the newest owned auction matching the bait (1 unit at its price) that we haven't cancelled
  function SN.FindBaitAid()
    local cb = SN.cb
    if not cb then return end
    SN.cancelled = SN.cancelled or {}
    local best
    local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
    for i = 1, n do
      local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
      if o and o.itemKey and o.itemKey.itemID == cb.id and (o.status or 0) == 0 and o.auctionID and not SN.cancelled[o.auctionID]
         and (o.quantity or 1) == 1 and o.buyoutAmount == cb.p and (not best or o.auctionID > best) then best = o.auctionID end
    end
    if best and best ~= cb.aid then cb.aid = best; cb.aidT = GetTime(); ns.Refresh() end
    -- accepted, but not among your active auctions in two owned lists: it was already bought
    if not best and cb.ok and GetTime() - cb.ok > 0.1 then
      cb.miss = (cb.miss or 0) + 1
      if cb.miss >= 2 and GetTime() - cb.ok < 2 then C_Timer.After(1, function() if SN.cb == cb and not cb.aid then SN.QueryOwn() end end) end
      if cb.miss >= 3 and GetTime() - cb.ok >= 2 then
        Log(("snipe: bait %d @%d bought before cancel (%.1fs up, not in active list)"):format(cb.id, cb.p, GetTime() - cb.t))
        P(("|cffffcc66bait %s bought before you could cancel|r"):format(money(cb.p)))
        SN.cb = nil; ns.Refresh()
      end
    end
  end
  -- refresh the price list 4, 6 and 8 s after any bait or ladder post: the sellers' dumps land 5-8 s after it
  -- 0.46.9: precise timing of the rival's behaviour, in ms (GetTimePreciseSec):
  --   post press -> auction created -> "A buyer has been found" (their buy)  -> cheap stock seen in our next search
  local function Now() return (GetTimePreciseSec and GetTimePreciseSec()) or GetTime() end
  SN.Now = Now
  SN.pt = {}
  local function PTLog(rec)
    DB.pt = DB.pt or {}
    rec.at = time()
    table.insert(DB.pt, rec)
    while #DB.pt > 1000 do table.remove(DB.pt, 1) end
  end
  do
    local pf = CreateFrame("Frame")
    pf:RegisterEvent("CHAT_MSG_SYSTEM")
    pcall(pf.RegisterEvent, pf, "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION")
    pcall(pf.RegisterEvent, pf, "AUCTION_HOUSE_SHOW_NOTIFICATION")
    local pat
    local function Sold(x, t, how)
      x.ts = t
      local fromC = x.tc and math.floor((t - x.tc) * 1000 + 0.5)
      local fromP = math.floor((t - x.tp) * 1000 + 0.5)
      Log(("precise: %d @%d BOUGHT %s ms after created (%d ms after press; created took %s ms) [%s]"):format(x.id, x.p, tostring(fromC), fromP,
        x.tc and tostring(math.floor((x.tc - x.tp) * 1000 + 0.5)) or "?", how))
      P(("|cffffcc66%s @ %s bought %s ms after it went up|r"):format(x.name or "?", money(x.p), tostring(fromC or fromP)))
      SN.lastSale = { t = t, p = x.p, id = x.id, k = "sold" }
      if SN.cyc and x.bait and not SN.cyc.soldAt and x.tp >= (SN.cyc.tP or 0) then SN.cyc.soldAt = GetTime() - SN.cyc.tG; SN.cyc.soldG = GetTime() end
      if SN.cb and SN.cb.aid == x.aid then SN.cb.done = true; SN.cb = nil end
      SN.holdUntil = 0
      SN.fastUntil = GetTime() + (SN.Cfg().fastFor or 10)
      PTLog({ k = "sold", id = x.id, p = x.p, created = x.tc and math.floor((x.tc - x.tp) * 1000 + 0.5), life = fromC, press = fromP, how = how })
    end
    pf:SetScript("OnEvent", function(_, e, msg, a2, a3)
      if not DB then return end
      if e ~= "CHAT_MSG_SYSTEM" then
        local t = Now()
        SN.ntfN = (SN.ntfN or 0) + 1
        if SN.ntfN <= 40 then Log(("precise: %s %s | %s | %s"):format(e, tostring(msg), tostring(a2), tostring(a3))) end
        -- formatted notification: (notification, text, auctionID)
        local aid = (e == "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION") and tonumber(a3) or nil
        if aid then
          for i = #SN.pt, 1, -1 do
            local x = SN.pt[i]
            if x.aid == aid and not x.ts then
              if type(a2) == "string" and (a2:find("buyer") or (Enum and Enum.AuctionHouseNotification and msg == Enum.AuctionHouseNotification.AuctionSold)) then Sold(x, t, "notification") end
              return
            end
          end
        end
        return
      end
      if type(msg) ~= "string" then return end
      if issecretvalue and issecretvalue(msg) then return end -- 0.61.4: system messages are hidden in instances
      if msg:find("buyer") then Log("precise: system msg: " .. msg) end
      if not pat then
        local f = ERR_AUCTION_SOLD_S or "A buyer has been found for your auction of %s."
        local e = f:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
        e = e:gsub("%%s", "(.+)")
        pat = "^" .. e .. "$"
      end
      local name = msg:match(pat)
      if not name then return end
      local t = Now()
      -- newest open post of that item sells first (LIFO at the same price)
      local best
      for i = #SN.pt, 1, -1 do
        local x = SN.pt[i]
        if not x.ts and x.name == name and t - x.tp < 120 then best = x break end
      end
      if not best then Log("precise: sold message for " .. name .. " (no open post)") return end
      Sold(best, t, "chat")
    end)
  end
  function SN.PTCreated(aid)
    for i = #SN.pt, 1, -1 do
      local x = SN.pt[i]
      if not x.tc then
        x.tc = Now(); x.aid = aid
        if x.bait then SN.fastUntil = GetTime() + (SN.Cfg().fastFor or 10) end
        return x
      end
    end
  end
  -- cheap units from other sellers that appear after a bait sale: when do we first see them?
  -- 0.49.0 experiment: one record per bait cycle. Each cycle gets a setting (arm) at random from c.arms (seconds of
  -- quiet after the bait sold / the last deal vanished before the next bait), so all arms see the same market.
  function SN.CycEnd()
    local cy = SN.cyc
    if not cy then return end
    SN.cyc = nil
    local rec = { at = time(), mode = cy.mode, arm = cy.arm, sold = cy.soldAt and math.floor(cy.soldAt * 1000 + 0.5), dumpQ = cy.dumpQ or 0,
                  dumpAt = cy.dumpAt and math.floor(cy.dumpAt * 1000 + 0.5), bought = cy.bought or 0, lost = cy.lost or 0,
                  dur = math.floor((GetTime() - cy.tG) * 10 + 0.5) / 10, buys = cy.buys or 0,
                  gap = cy.gap and math.floor(cy.gap * 100 + 0.5) / 100, q = cy.q,
                  fpm = cy.fpm and math.floor(cy.fpm * 10 + 0.5) / 10, fupm = cy.fupm and math.floor(cy.fupm + 0.5),
                  p = cy.p, base = cy.base, disc = cy.disc and math.floor(cy.disc * 1000 + 0.5) / 1000,
                  split = cy.split, splitAsk = cy.splitAsk, splitOf = cy.splitOf,
                  cxl = cy.cxl, cxlRes = cy.cxlRes, cxlMs = cy.cxlMs, cxlTries = cy.cxlTries, cxlErr = cy.cxlErr }
    DB.cycles = DB.cycles or {}
    table.insert(DB.cycles, rec)
    while #DB.cycles > 3000 do table.remove(DB.cycles, 1) end
    Log(("cycle #%d [" .. tostring(cy.mode) .. "] bait x%d @%s (%s under %s) arm %ss (max tick gap %.2fs): dur %.1fs, bait sold %s, dump %d units (first +%s ms), bought %d in %d buys, lost %d, market %s posts/min"):format(cy.n, cy.q or 1, tostring(cy.p), cy.base and cy.p and ("%.1f%%"):format(100 * (1 - cy.p / cy.base)) or "?", tostring(cy.base), tostring(cy.arm), cy.gap or 0, rec.dur,
      rec.sold and (rec.sold .. " ms") or "no", rec.dumpQ, tostring(rec.dumpAt), rec.bought, rec.buys, rec.lost, tostring(rec.fpm or "?")) .. (cy.split and (", split %s %s/%s"):format(cy.split, tostring(cy.splitAsk), tostring(cy.splitOf)) or ""))
  end
  function SN.CycStart(id, p)
    SN.CycEnd()
    local c = SN.Cfg()
    -- 0.49.4: fixed 10 s wait after the last deal/sale (the experiment arms only apply with c.experiment = true)
    local arms = (c.experiment and c.arms) or { c.baitWait or 10 }
    SN.cycN = (SN.cycN or 0) + 1
    local ppm, upm = SN.FlowRate()
    local nb = SN.nextBait
    local mode = c.modeAB and (math.random(2) == 1 and "probe" or "search") or (c.probe and "probe" or "search")
    SN.cyc = { n = SN.cycN, mode = mode, arm = arms[math.random(#arms)], tG = GetTime(), id = id, p = p, prevQ = nil, q = SN.lastBaitQ or 1, fpm = ppm, fupm = upm,
               disc = nb and nb.p == p and nb.d or nil, base = nb and nb.p == p and nb.b or SN.Baseline(id) }
    SN.lastBaitP = SN.lastBaitP or {}; SN.lastBaitP[id] = p
    SN.cyc.cxl = SN.cxlMode; SN.cxlMode = nil   -- 0.57.1
    SN.nextBait = nil   -- 0.55.2: next bait gets a fresh price
  end
  -- seconds until the next bait may go up (nil = now). Quiet point = when the bait sold or the last deal vanished,
  -- whichever is later; a bait nobody buys is replaced after c.maxWait s. Never closer than c.minGap s.
  function SN.CycLeft()
    local c, now, cy = SN.Cfg(), GetTime(), SN.cyc
    if not cy then
      local l = (c.minGap or 8) - (now - (SN.lastBaitT or 0))
      return l > 0 and l or nil
    end
    local l
    if cy.soldG then
      local quiet = math.max(cy.soldG, SN.lastDealT or 0)
      l = (cy.arm or 10) - (now - quiet)
    else
      l = (c.maxWait or 40) - (now - cy.tG)
    end
    l = math.max(l, (c.minGap or 8) - (now - (SN.lastBaitT or 0)))
    -- 0.53.1: a bigger bait isn't replaced while some of it is still up (until c.maxWait)
    local own = SN.own and SN.own[cy.id] and SN.own[cy.id][cy.p]
    if own and own.q and own.q > 0 and now - cy.tG < (c.maxWait or 40) then l = math.max(l, 0.5) end
    return l > 0 and l or nil
  end
  function SN.CycReady() return SN.CycLeft() == nil end
  function SN.CycReport(sinceMin)
    local L = DB.cycles or {}
    local from = time() - (sinceMin or 600) * 60
    local A = {}
    for _, r in ipairs(L) do
      if r.at >= from and r.gap and r.gap <= 1 then
        local a = A[r.arm or "?"] or { n = 0, sold = 0, dump = 0, dumpQ = 0, bought = 0, won = 0, lost = 0, dur = 0 }
        A[r.arm or "?"] = a
        a.n = a.n + 1; a.dur = a.dur + (r.dur or 0)
        if r.sold then a.sold = a.sold + 1 end
        if (r.dumpQ or 0) > 0 then a.dump = a.dump + 1 end
        a.dumpQ = a.dumpQ + (r.dumpQ or 0); a.bought = a.bought + (r.bought or 0); a.lost = a.lost + (r.lost or 0)
        if (r.bought or 0) > 0 then a.won = a.won + 1 end
      end
    end
    for arm, a in pairs(A) do
      P(("arm %ss: %d cycles, %.0fs each, bait sold %d%%, dump in %d%%, won %d of %d dumps, bought %d of %d dumped units, lost races %d, %.1f units/min"):format(tostring(arm), a.n,
        a.dur / a.n, 100 * a.sold / a.n, 100 * a.dump / a.n, a.won, a.dump, a.bought, a.dumpQ, a.lost, a.dur > 0 and 60 * a.bought / a.dur or 0))
    end
  end
  function SN.CycWatch(id, rows)
    local cy = SN.cyc
    if not cy or cy.id ~= id then return end
    local q = 0
    for _, r in ipairs(rows) do if r.unit <= cy.p and (r.qty or 0) > (r.own or 0) then q = q + (r.qty - (r.own or 0)) end end
    if cy.prevQ and q > cy.prevQ then
      cy.dumpQ = (cy.dumpQ or 0) + (q - cy.prevQ)
      cy.dumpAt = cy.dumpAt or (GetTime() - cy.tG)
      -- a dump that appears while no ticks are coming can't be raced: mark the gap
      local lt = SN.wst and SN.wst.lastTick
      if lt and GetTime() - lt > 1 then cy.gap = math.max(cy.gap or 0, GetTime() - lt) end
    end
    cy.prevQ = q
  end
  -- 0.54.0 market speed: how often other sellers post at the front of the list (the cheapest price, which is what a
  -- gatherer's price box is prefilled with, so these are exactly the people a bait pulls in). From each pair of
  -- searches <= 3 s apart: a new cheapest price level, or more units at an existing one, is a post. A level that is
  -- new to us only counts if its newest auction is fresh (time left within 60 s of a full 8/24/48 h listing).
  function SN.AgeOf(tl)   -- not a local: the main chunk is at Lua's 200-locals limit
    if not tl then return nil end
    for _, d in ipairs({ 7200, 28800, 86400, 172800 }) do if tl <= d then return d - tl end end
  end
  -- 0.54.6: a post = more units at the cheapest price level (or a new cheapest level). The 0.54.5 tape showed these
  -- rises are real: 35 of 36 stayed (a flicker would fall back to the old number), and the level's auction ID does NOT
  -- change when someone adds to it, so counting new IDs (0.54.3) missed most posts. A rise that falls back to exactly
  -- the old number within 3 searches is taken back. Only the front counts (<= cheapest x1.01): people typing their
  -- own higher price aren't the ones a bait catches.
  function SN.FlowWatch(id, rows)
    local h = SN.Focus()
    if not h or id ~= h.id then return end
    local F = SN.flow
    if not F or F.id ~= id then F = { id = id, ev = {}, cov = {}, pend = {} }; SN.flow = F end
    local now = GetTime()
    local front
    for _, r in ipairs(rows) do if (r.qty or 0) - (r.own or 0) > 0 then front = r.unit break end end
    local cur = {}
    for _, r in ipairs(rows) do
      local o = (r.qty or 0) - (r.own or 0)
      if o > 0 then cur[r.unit] = o end
    end
    -- flow tape (0.54.5, restored in 0.54.7): 6 cheapest levels per search as price:others:own:auctionID:age
    if DB then
      local T = DB.flowTape; if not T then T = {}; DB.flowTape = T end
      local parts, k = {}, 0
      for _, r in ipairs(rows) do
        k = k + 1; if k > 6 then break end
        parts[#parts + 1] = ("%d:%d:%d:%s:%s"):format(r.unit or 0, (r.qty or 0) - (r.own or 0), r.own or 0, tostring(r.aid or "-"), tostring(SN.AgeOf(r.tl) or "-"))
      end
      T[#T + 1] = ("%.3f %d %s"):format(GetTimePreciseSec and GetTimePreciseSec() or now, time(), table.concat(parts, " "))
      if #T > 12000 then local K = {}; for i = #T - 9999, #T do K[#K + 1] = T[i] end; DB.flowTape = K end
    end
    F.prev, F.t, F.front = cur, now, front
  end
  -- 0.54.8: exact lots from the market meter (MT.Record): a new lot at or near the cheapest price (<= cheapest x1.02)
  -- is a post a bait could have caught. Coverage = time between meter looks <= 3 s.
  function SN.FlowLots(id, L, gap, cur)
    local h = SN.Focus()
    if not h or id ~= h.id then return end
    local F = SN.flow
    if not F or F.id ~= id then F = { id = id, ev = {}, cov = {} }; SN.flow = F end
    local now = GetTime()
    if not gap or gap > 3 then return end
    local cheap
    for p, c in pairs(cur) do if (c.q or 0) > 0 and (not cheap or p < cheap) then cheap = p end end
    for _, l in ipairs(L) do if not cheap or l.p < cheap then cheap = l.p end end
    local ev = { t = now, n = 0, u = 0 }
    for _, l in ipairs(L) do if cheap and l.p <= cheap * 1.02 then ev.n = ev.n + 1; ev.u = ev.u + l.q end end
    F.cov[#F.cov + 1] = { t = now, dt = gap }
    if ev.n > 0 then F.ev[#F.ev + 1] = ev end
    while F.cov[1] and now - F.cov[1].t > 300 do table.remove(F.cov, 1) end
    while F.ev[1] and now - F.ev[1].t > 300 do table.remove(F.ev, 1) end
  end
  -- posts/min and units/min over the last 5 min of searching, and how many seconds that covers
  function SN.FlowRate()
    local F = SN.flow
    if not F then return nil, nil, 0 end
    local cov = 0; for _, x in ipairs(F.cov) do cov = cov + x.dt end
    local n, u = 0, 0; for _, x in ipairs(F.ev) do n = n + math.max(0, x.n); u = u + math.max(0, x.u) end
    if cov < 1 then return nil, nil, cov end
    return 60 * n / cov, 60 * u / cov, cov
  end
  -- median units per post over the window: what a typical catch is worth (robust to one huge dump)
  function SN.FlowMedian()
    local F = SN.flow
    if not F or #F.ev == 0 then return nil end
    local t = {}
    for _, x in ipairs(F.ev) do if x.n > 0 and x.u > 0 then t[#t + 1] = math.floor(x.u / x.n + 0.5) end end
    if #t == 0 then return nil end
    table.sort(t)
    return t[math.floor((#t + 1) / 2)]
  end
  -- may a bait go up? (c.gate off = always). Measure first (c.flowMeasure s of searching), then need c.flowMin posts/min.
  function SN.FlowOK()
    local c = SN.Cfg()
    if c.gate == false then return true end
    local ppm, upm, cov = SN.FlowRate()
    if cov < (c.flowMeasure or 60) then return false, ("measuring the market first: %d of %d s"):format(cov, c.flowMeasure or 60) end
    -- 0.54.2: the chance a bait catches someone is how OFTEN people post (one 1000-unit post is one chance, not many)
    if (ppm or 0) < (c.flowMin or 1.5) then return false, ("market slow: %.1f posts/min at market price (need %.1f), not baiting"):format(ppm or 0, c.flowMin or 1.5) end
    return true
  end
  function SN.FlowText()
    local c = SN.Cfg()
    local ppm, upm, cov = SN.FlowRate()
    if not ppm or cov < (c.flowMeasure or 60) then return ("Market: measuring %d/%ds"):format(cov, c.flowMeasure or 60) end
    local v = ppm >= (c.flowGood or 3) and "|cff33ff33GOOD|r" or (ppm >= (c.flowMin or 1.5) and "|cffffff00OK|r" or "|cffff5555SLOW|r")
    return ("Market: %.1f posts/min, typical post %s u (%ds) %s%s"):format(ppm, tostring(SN.FlowMedian() or "-"), math.floor(cov), v, c.gate == false and " |cff888888gate off|r" or "")
  end
  -- cycles grouped by the posting speed when their bait went up: this is how the thresholds get checked
  function SN.FlowReport(hours)
    local L = DB.cycles or {}
    local from = time() - (hours or 48) * 3600
    local B = { { 0, 1.5 }, { 1.5, 3 }, { 3, 6 }, { 6, 1e9 } }
    local A = {}
    for _, r in ipairs(L) do
      if r.at >= from and r.fpm and r.gap and r.gap <= 1 then
        for i, b in ipairs(B) do if r.fpm >= b[1] and r.fpm < b[2] then
          local a = A[i] or { n = 0, dump = 0, dq = 0, bought = 0, bq = 0 }; A[i] = a
          a.n = a.n + 1; if (r.dumpQ or 0) > 0 then a.dump = a.dump + 1 end
          a.dq = a.dq + (r.dumpQ or 0); a.bought = a.bought + (r.bought or 0); a.bq = a.bq + (r.q or 1)
        end end
      end
    end
    P("bait cycles by market speed when the bait went up (gap-free cycles only):")
    for i, b in ipairs(B) do
      local a = A[i]
      if a then P(("  %s posts/min: %d cycles, dump in %d%%, %d units dumped, bought %d = %.2f per bait unit (break-even ~1)%s"):format(
        b[2] > 1e8 and (b[1] .. "+") or (b[1] .. "-" .. b[2]), a.n, math.floor(100 * a.dump / a.n + 0.5), a.dq, a.bought, a.bought / a.bq, a.n < 30 and " |cff888888(under 30 cycles)|r" or "")) end
    end
  end
  function SN.DumpWatch(id, rows)
    pcall(SN.FlowWatch, id, rows)
    pcall(SN.CycWatch, id, rows)
    local ls = SN.lastSale
    if not ls or ls.id ~= id then return end
    local t = Now()
    if t - ls.t > 60 then SN.lastSale = nil return end
    local q = 0
    for _, r in ipairs(rows) do if r.unit <= ls.p and (r.qty or 0) > (r.own or 0) then q = q + (r.qty - (r.own or 0)) end end
    local st = ns.search and ns.search.tp
    if q > (ls.q or 0) then
      Log(("precise: dump seen %d units <= %d, %d ms after the bait %s (search sent %s ms after)"):format(q - (ls.q or 0), ls.p,
        math.floor((t - ls.t) * 1000 + 0.5), ls.k or "sale", st and tostring(math.floor((st - ls.t) * 1000 + 0.5)) or "?"))
      do local okW, sW = pcall(SN.WhyNoBuy); Log(okW and sW or ("why-buy error: " .. tostring(sW))) end
      SN.dumpFlag = 3   -- the next 3 wheel ticks log what the button decided
      PTLog({ k = "dump", id = id, p = ls.p, q = q - (ls.q or 0), after = math.floor((t - ls.t) * 1000 + 0.5), sent = st and math.floor((st - ls.t) * 1000 + 0.5) })
    end
    ls.q = math.max(ls.q or 0, q)
  end
  function SN.AfterPost(id, p, isBait)
    table.insert(SN.pt, { id = id, p = p, tp = Now(), name = ItemName(id), bait = isBait })
    while #SN.pt > 50 do table.remove(SN.pt, 1) end
    SN.holdUntil = GetTime() + 1.5   -- 0.46.2: no Snipe searches right after a post, so the post isn't dropped
    local cc = SN.Cfg()
    -- 0.57.1: with c.cancelAB, baits alternate: cancel / keep (strictly every other one, so both see the same market)
    local wantCxl
    if isBait and cc.cycle and cc.cancelAB then SN.cxlFlip = not SN.cxlFlip; wantCxl = SN.cxlFlip
    else wantCxl = isBait and not (cc.cycle and (cc.cancelMs or 300) <= 0) end
    if isBait then
      SN.cxlMode = wantCxl and "cancel" or "keep"
      if SN.cyc and SN.cyc.cxl == nil and GetTime() - SN.cyc.tG < 3 then SN.cyc.cxl = SN.cxlMode; SN.cxlMode = nil end
    end
    if isBait and wantCxl then
      -- 0.57.4: the owned-list query is NOT sent here: when the post is still queued it replaces the post (the client
      -- queue holds one message) and the post is dropped. SN.CanCxl asks on the first wheel tick after the AH created it.
      SN.cb = { id = id, p = p, t = GetTime(), money = GetMoney(), qT = 0 }
    end
    for _, d in ipairs({ 4, 6, 8 }) do
      C_Timer.After(d, function()
        if not ns.ahOpen or ns.quotePending or ns.pendingBuy or ns.postConfirm or SN.huntT or SN.Probing() then return end
        if SN.cb and SN.BaitHover and SN.BaitHover() then return end   -- a cancel press is coming: keep the queue free
        if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then return end
        if Searching(id) then return end
        pcall(DoSearch, id)
      end)
    end
  end
  do
    local ef = CreateFrame("Frame")
    for _, ev in ipairs({ "AUCTION_HOUSE_AUCTION_CREATED", "OWNED_AUCTIONS_UPDATED", "AUCTION_HOUSE_SHOW_ERROR", "AUCTION_CANCELED",
                          "PLAYER_MONEY", "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION" }) do pcall(ef.RegisterEvent, ef, ev) end
    ef:SetScript("OnEvent", function(_, e, a1, a2, a3)
      local cb = SN.cb
      -- 0.57.1: "sold" notification (4, name, auction id) comes right before AUCTION_CANCELED for a sale, so a cancel
      -- answer can be told apart from a sale without asking for the owned list (2 more AH messages)
      if e == "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION" then
        if a1 == 4 and type(a3) == "number" then SN.soldAid = SN.soldAid or {}; SN.soldAid[a3] = GetTime() end
        return
      end
      if SN.Cfg().cancelAB and SN.lastCancel and not SN.lastCancel.ack and GetTime() - SN.lastCancel.t < 3
         and (e == "AUCTION_CANCELED" or e == "AUCTION_HOUSE_SHOW_ERROR") then
        local lc, cy = SN.lastCancel, SN.cyc
        local ms = math.floor((GetTime() - lc.t) * 1000 + 0.5)
        if e == "AUCTION_HOUSE_SHOW_ERROR" then
          if cy then cy.cxlErr = (cy.cxlErr and (cy.cxlErr .. ",") or "") .. tostring(a1) end
          Log(("snipe: bait cancel %d @%d try %d answered with error %s after %d ms"):format(lc.id, lc.p, (cb and cb.tries) or 0, tostring(a1), ms))
          return   -- SN.CbActive sends it again after c.retry
        end
        if a1 == lc.aid then
          local res = (SN.soldAid and SN.soldAid[a1]) and "sold" or "cancelled"
          lc.ack = e; SN.lastCancel = nil
          if cy then cy.cxlRes = res; cy.cxlMs = math.floor(((lc.up or 0) * 1000) + ms) end
          if SN.cb and SN.cb.aid == a1 then SN.cb.done = true; SN.cb = nil end
          Log(("snipe: bait cancel %s %d @%d: %s %d ms after the cancel was sent, %.1fs after the post"):format(res == "sold" and "LOST (sold first)" or "CONFIRMED", lc.id, lc.p, res, ms, (lc.up or 0) + ms / 1000))
          return
        end
      end
      -- 0.46.5: the created event carries the new auction's ID: no owned-list lookup needed
      if e == "AUCTION_HOUSE_AUCTION_CREATED" then pcall(SN.PTCreated, a1) end
      if cb and e == "AUCTION_HOUSE_AUCTION_CREATED" and type(a1) == "number" and not cb.aid then
        cb.aid = a1; cb.aidT = GetTime(); Log(("snipe: bait %d @%d auction id %d from created event (%.1fs)"):format(cb.id, cb.p, a1, GetTime() - cb.t)); ns.Refresh()
      end
      -- the server took the bait: deposit charged or auction created. Then look up its auction ID.
      if cb and not cb.ok and (e == "AUCTION_HOUSE_AUCTION_CREATED" or (e == "PLAYER_MONEY" and GetMoney() < (cb.money or 0))) then
        cb.ok = GetTime()
        if cb.aid then return end
        Log(("snipe: bait %d @%d accepted by AH in %.1fs (%s)"):format(cb.id, cb.p, GetTime() - cb.t, e == "PLAYER_MONEY" and "deposit" or "created"))
        C_Timer.After(0.2, SN.QueryOwn)
        C_Timer.After(1.2, function() if SN.cb == cb and not cb.aid then SN.QueryOwn() end end)
        return
      end
      if e == "PLAYER_MONEY" then return end
      if e == "AUCTION_HOUSE_AUCTION_CREATED" then return
      elseif e == "OWNED_AUCTIONS_UPDATED" then
        if cb and not cb.sent and not cb.aid then pcall(SN.FindBaitAid) end
        if SN.lastCancel and SN.lastCancel.ack then pcall(SN.VerifyCancel) end
      elseif SN.lastCancel and GetTime() - SN.lastCancel.t < 3 and not SN.lastCancel.ack and not SN.Cfg().cancelAB then
        -- 0.46.5: AUCTION_CANCELED also fires when the bait had already sold. Check the owned list: sold (status 1)
        -- or gone (cancelled).
        local lc = SN.lastCancel
        lc.ack = e
        if e == "AUCTION_CANCELED" and SN.cb and SN.cb.aid == lc.aid then SN.cb.done = true; SN.cb = nil end
        Log(("snipe: bait cancel answer %s for %d @%d, checking owned list"):format(e, lc.id, lc.p))
        C_Timer.After(0.3, SN.QueryOwn)
        C_Timer.After(1.5, function() if SN.lastCancel == lc then SN.QueryOwn() end end)
        C_Timer.After(4, function()
          if SN.lastCancel == lc then Log(("snipe: bait cancel result unknown %d @%d (%s)"):format(lc.id, lc.p, tostring(lc.ack))); SN.lastCancel = nil end
        end)
      end
    end)
  end
  function SN.VerifyCancel()
    local lc = SN.lastCancel
    if not (lc and lc.aid) then return end
    local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
    local st
    for i = 1, n do
      local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
      if o and o.auctionID == lc.aid then st = o.status or 0 break end
    end
    local res
    if st == nil then res = "cancelled" elseif st ~= 0 then res = "sold" else return end   -- still active: wait for the next list
    SN.lastCancel = nil
    DB.baitCancel = DB.baitCancel or {}
    local rec = DB.baitCancel[#DB.baitCancel]
    if rec and rec.aid == lc.aid then rec.res = res end
    if SN.cb and SN.cb.aid == lc.aid then SN.cb.done = true; SN.cb = nil end
    if res == "cancelled" then
      Log(("snipe: bait cancel CONFIRMED %d @%d after %.1fs (not in owned list)"):format(lc.id, lc.p, lc.up or 0))
      P(("|cff33ff33bait %s cancelled after %.1fs|r (comes back by mail)"):format(money(lc.p), lc.up or 0))
      SN.cancelDone = SN.cancelDone or {}; SN.cancelDone[lc.p] = GetTime()
    else
      Log(("snipe: bait %d @%d SOLD before the cancel (pressed at %.1fs)"):format(lc.id, lc.p, lc.up or 0))
      P(("|cffff9900bait %s was bought before your cancel (%.1fs)|r"):format(money(lc.p), lc.up or 0))
    end
  end
  -- 0.55.2: bait price from the usual price: baseline x (1 - baitDisc +- baitVar), rolled once per bait
  function SN.AutoBait(h)
    local c = SN.Cfg()
    if not (c.baitDisc or c.baitFix) then return end
    local nb = SN.nextBait
    if nb and nb.id == h.id then return end
    local b = SN.Baseline(h.id)
    if not b then return end
    -- 0.56.7: fixed bait price (c.baitFix copper, +- c.baitFixVar) instead of a % under the usual price
    if c.baitFix then
      local p = math.floor(c.baitFix + (math.random() * 2 - 1) * (c.baitFixVar or 0))
      c.bait = c.bait or {}
      c.bait[h.id] = p
      SN.nextBait = { id = h.id, p = p, d = 1 - p / b, b = b }
      return
    end
    local d = c.baitDisc + (math.random() * 2 - 1) * (c.baitVar or 0)
    c.bait = c.bait or {}
    c.bait[h.id] = math.floor(b * (1 - d))
    SN.nextBait = { id = h.id, p = c.bait[h.id], d = d, b = b }
  end
  -- 0.55.5: a message the AH throttle dropped, with its kind from the queue model (the old guess blamed whatever
  -- price check or confirm was pending, cleared it and sent it again, which knocked the next one out, 2-4x a deal)
  function SN.OnDropped(k)
    local cb = SN.cb
    Log(("snipe: AH dropped a message (throttle): %s"):format(({ s = "search", p = "price check", c = "confirm", b = "post", x = "cancel" })[k] or "unknown")
      .. ((cb and cb.sent) and " during bait cancel" or ""))
    SN.dropT = GetTime()
    if cb and cb.sent and (k == "x" or k == "?") then cb.sent = nil end
    local qpD = ns.quotePending
    if k == "p" and qpD and qpD.t and GetTime() - qpD.t < 2 then
      ns.quotePending = nil
      if qpD.probe == "req" and SN.pr then SN.pr.req = SN.pr.req or qpD.qty end
      Log(("snipe: price check %s x%d dropped (sent %d ms ago), asking again"):format(tostring(qpD.probe or "buy"), qpD.qty or 0, math.floor((GetTime() - qpD.t) * 1000)))
      ns.Refresh()
    end
    local pbD = ns.pendingBuy
    if k == "c" and pbD and pbD.t and GetTime() - pbD.t < 1.5 and not pbD.both and tracked[pbD.itemID] then
      pbD.dropped = true
      Log(("snipe: confirm %d x%d dropped (sent %d ms ago): confirming again"):format(pbD.itemID, pbD.qty or 0, math.floor((GetTime() - pbD.t) * 1000)))
      ns.Refresh()
    end
    if k == "s" and ns.search and ns.search.pending then ns.search.pending = nil end
    if k == "b" and cb and not cb.ok and GetTime() - cb.t < 3 then
      Log(("snipe: bait post %d @%d DROPPED by AH throttle"):format(cb.id, cb.p)); P("|cffff5555bait post dropped: AH busy, place it again|r"); SN.cb = nil; ns.Refresh()
    end
  end
  function SN.BaitState()
    local h, c = SN.Focus(), SN.Cfg()
    pcall(SN.AutoBait, h)
    local p = c.bait and c.bait[h.id]
    if not ns.ahOpen then return nil, "open the AH" end
    if ns.postConfirm then return "confirm" end
    local cb = SN.CbActive()
    if cb then
      if cb.sent then return "cancelling", nil, cb.p end
      return cb.aid and "cancel" or (cb.ok and "finding" or "posting"), nil, cb.p
    end
    if not p then return nil, "type a price" end
    if c.baitDisc then
      local b = SN.Baseline(h.id)
      if not b then return nil, "learning the usual price" end
      if p >= b * 0.9 then return nil, ("must be under 90%% of the usual %s"):format(G(b)) end
    elseif p >= SN.Cap(h) then return nil, ("must be under ceiling %s"):format(G(SN.Cap(h))) end
    if ItemCount(h.id) < 1 then return nil, "no " .. ItemName(h.id) .. " in bags" end
    return "post", nil, p
  end
  function SN.UpdateBait()
    local st, why, p = SN.BaitState()
    if st == "confirm" then bb:SetText("Confirm bait post"); bb:Enable()
    elseif st == "cancel" then bb:SetText(("|cffff6666Cancel bait|r @ %s (%.1fs up)"):format(money(p), GetTime() - SN.cb.t)); bb:Enable()
    elseif st == "cancelling" then bb:SetText(("Cancelling bait @ %s... (%.1fs up)"):format(money(p), GetTime() - SN.cb.t)); bb:Disable()
    elseif st == "finding" then bb:SetText(("Cancel bait @ %s: finding it... (%.1fs)"):format(money(p), GetTime() - SN.cb.t)); bb:Enable()
    elseif st == "posting" then bb:SetText(("Bait @ %s: waiting for the AH... (%.1fs)"):format(money(p), GetTime() - SN.cb.t)); bb:Disable()
    elseif st == "post" then bb:SetText(("Place bait: 1 %s @ %s"):format(ItemName(SN.Focus().id), money(p))); bb:Enable()
    else bb:SetText("Bait: " .. tostring(why)); bb:Disable() end
  end
  bb:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  function SN.BaitHover() return (bb:IsMouseOver() or (SN.ladBtn and SN.ladBtn:IsMouseOver())) and true or false end
  bb:SetScript("OnClick", function(_, btn)
    if btn == "RightButton" then
      if SN.cb then Log(("snipe: bait %d @%d kept (right-click)"):format(SN.cb.id, SN.cb.p)); SN.cb = nil end
      ns.Refresh() return
    end
    SN.BaitPress()
  end)
  -- one press of the bait button (also used by the wheel cycle); returns what it did
  function SN.BaitPress()
    local st, why, p = SN.BaitState()
    if st == "confirm" then
      local pc = ns.postConfirm
      ns.postConfirm = nil
      if pc.c then call(C_AuctionHouse.ConfirmPostCommodity, pc.loc, pc.dur, pc.qty, pc.price)
      else call(C_AuctionHouse.ConfirmPostItem, pc.loc, pc.dur, pc.qty, nil, pc.price) end
      if SN.cbPend then SN.AfterPost(SN.cbPend.id, SN.cbPend.p, true); SN.cbPend = nil end
      ns.Refresh()
      return "confirm"
    end
    if st == "posting" or st == "cancelling" then return end
    if st == "finding" then SN.QueryOwn(); P("bait cancel: still looking up the listing, press again"); return "find" end
    if st == "cancel" then
      local cb = SN.cb
      if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
        Log("snipe: bait cancel press while AH busy, sending anyway")
      end
      local up = GetTime() - cb.t
      local ok = call(C_AuctionHouse.CancelAuction, cb.aid)
      Log(("snipe: bait cancel %s aid %s %d @%d after %.1fs"):format(ok and "sent" or "FAILED", tostring(cb.aid), cb.id, cb.p, up))
      if ok then
        cb.sent = true
        SN.cancelled = SN.cancelled or {}; SN.cancelled[cb.aid] = true
        SN.lastCancel = { t = GetTime(), id = cb.id, p = cb.p, up = up, aid = cb.aid }
        DB.baitCancel = DB.baitCancel or {}
        table.insert(DB.baitCancel, { t = time(), id = cb.id, p = cb.p, up = math.floor(up * 10 + 0.5) / 10, aid = cb.aid })
        while #DB.baitCancel > 2000 do table.remove(DB.baitCancel, 1) end
        for _, b in ipairs(SN.Cfg().baits or {}) do if b.id == cb.id and b.p == cb.p and time() - b.t < 30 then b.cancel = true end end
        -- 0.47.1: keep the bait in cancel mode until the AH confirms (AUCTION_CANCELED) or it sells; a cancel can be
        -- dropped silently when the AH is busy, so it may be sent again after 1.5 s
        cb.sentT = GetTime(); cb.tries = (cb.tries or 0) + 1
        if SN.cyc then SN.cyc.cxlTries = cb.tries end
        -- 0.47.0: search fast right after the cancel: the sellers' dumps come within seconds
        local c = SN.Cfg()
        SN.holdUntil = 0
        SN.fastUntil = GetTime() + (c.fastFor or 10)
        SN.lastSale = { t = SN.Now(), p = cb.p, id = cb.id, k = "cancel" }
        if SN.cyc then SN.cyc.cancelAt = SN.Now() end
      end
      ns.Refresh() return ok and "cancel" or nil
    end
    if st ~= "post" then P("snipe bait: " .. tostring(why)) return end
    SN.lastBaitT = GetTime()
    -- 0.46.3: no refusal when the AH is busy (Snipe's own 0.5 s search was in flight on almost every press). Searches
    -- stop while the mouse is on this button, so the queue is empty by the time you click.
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
      Log("snipe: bait press while AH busy, posting anyway")
    end
    local h = SN.Focus()
    local bag, slot, info = FindInBags(h.id)
    if not bag then P("snipe bait: none in bags") return end
    -- 0.53.1: bait size experiment: c.baitQs = {1,2,3} picks one at random per bait (or c.baitQ fixed). The buyer bot
    -- may take one unit per pass; the units left keep the cheap price on the list (and in sellers' price fields) longer.
    local cq = SN.Cfg()
    local q = cq.baitQ or 1
    if cq.baitQs and #cq.baitQs > 0 then q = cq.baitQs[math.random(#cq.baitQs)] end
    q = math.max(1, math.min(q, ItemCount(h.id)))
    PostNow({ duration = 1 }, h.id, bag, slot, info, q, p)
    SN.lastBaitQ = q
    SN.lastPostG = { t = GetTime(), p = p, q = q }
    pcall(SN.TR, "b")
    Log(("snipe: bait post %d x%d @%d (ceiling %d)"):format(h.id, q, p, SN.Cap(h)))
    if ns.postConfirm then SN.cbPend = { id = h.id, p = p } else SN.AfterPost(h.id, p, true) end
    local c = SN.Cfg(); c.baits = c.baits or {}
    table.insert(c.baits, { t = time(), id = h.id, p = p, base = SN.Baseline(h.id) or SN.Cap(h), dep = (ns.DepUnit and ns.DepUnit(h.id)) or 0 })
    while #c.baits > 1000 do table.remove(c.baits, 1) end
    local sc = ns.searchCache and ns.searchCache[h.id]; if sc then sc.time = 0 end
    ns.Refresh()
    return "post"
  end
  -- 0.46.0: bait ladder: 1 unit per rung, from a start price down by a step %, one key press per rung
  local yL = -342
  SN.UIG = "adv"
  Txt("Ladder", 10, yL)
  Box(52, yL + 2, 50, function() local l = SN.Cfg().ladder; local v = l and l.start and l.start[SN.Focus().id]; return v and ("%.4f"):format(v / 10000) or "" end,
    function(t) local c = SN.Cfg(); c.ladder = c.ladder or {}; c.ladder.start = c.ladder.start or {}; c.ladder.start[SN.Focus().id] = ParseG(t); SN.lad = nil end)
  Txt("g -", 104, yL)
  Box(122, yL + 2, 24, function() local l = SN.Cfg().ladder; return tostring((l and l.step) or 5) end,
    function(t) local v = tonumber(t); local c = SN.Cfg(); c.ladder = c.ladder or {}; if v and v > 0 and v < 50 then c.ladder.step = v end; SN.lad = nil end)
  Txt("% x", 148, yL)
  Box(168, yL + 2, 20, function() local l = SN.Cfg().ladder; return tostring((l and l.n) or 4) end,
    function(t) local v = tonumber(t); local c = SN.Cfg(); c.ladder = c.ladder or {}; if v and v >= 1 and v <= 10 then c.ladder.n = math.floor(v) end; SN.lad = nil end)
  local lb = CreateFrame("Button", "ForeverPlanSnipeLadderButton", f, "UIPanelButtonTemplate")
  lb:SetSize(222, 20); lb:SetPoint("TOPLEFT", 194, yL + 4); SN.Reg(lb); SN.UIG = "main"
  SN.ladBtn = lb
  local function LadderPrices()
    local h, c = SN.Focus(), SN.Cfg()
    local l = c.ladder or {}
    local start = l.start and l.start[h.id]
    if not start then
      local lk = Look(h)
      local s0 = ns.searchCache and ns.searchCache[h.id]
      local lo
      for _, r in ipairs((s0 and s0.rows) or {}) do if Others(r) > 0 and (r.unit or 0) > 0 then lo = r.unit break end end
      if not lo then return nil end
      start = math.floor(lo * (1 - (l.step or 5) / 100))
    end
    local out, p = {}, start
    for i = 1, (l.n or 4) do out[i] = math.floor(p); p = p * (1 - (l.step or 5) / 100) end
    return out
  end
  function SN.UpdateLadder()
    if ns.postConfirm then lb:SetText("Confirm ladder post"); lb:Enable() return end
    local h = SN.Focus()
    if not SN.lad or SN.lad.id ~= h.id then local pr = LadderPrices(); SN.lad = pr and { id = h.id, prices = pr, i = 1 } or nil end
    if not SN.lad then lb:SetText("Ladder: search first"); lb:Disable() return end
    if SN.lad.i > #SN.lad.prices then lb:SetText(("Ladder done (%d) - new one"):format(#SN.lad.prices)); lb:Enable() return end
    if ItemCount(h.id) < 1 then lb:SetText("Ladder: none in bags"); lb:Disable() return end
    lb:SetText(("Post %d/%d: 1 @ %s"):format(SN.lad.i, #SN.lad.prices, money(SN.lad.prices[SN.lad.i]))); lb:Enable()
  end
  lb:SetScript("OnClick", function()
    if ns.postConfirm then
      local pc = ns.postConfirm
      ns.postConfirm = nil
      if pc.c then call(C_AuctionHouse.ConfirmPostCommodity, pc.loc, pc.dur, pc.qty, pc.price)
      else call(C_AuctionHouse.ConfirmPostItem, pc.loc, pc.dur, pc.qty, nil, pc.price) end
      ns.Refresh() return
    end
    local h = SN.Focus()
    if not SN.lad or SN.lad.i > #SN.lad.prices then SN.lad = nil; SN.UpdateLadder() return end
    local p = SN.lad.prices[SN.lad.i]
    local bag, slot, info = FindInBags(h.id)
    if not bag then P("ladder: none in bags") return end
    PostNow({ duration = 1 }, h.id, bag, slot, info, 1, p)
    Log(("snipe: ladder post %d x1 @%d (%d/%d)"):format(h.id, p, SN.lad.i, #SN.lad.prices))
    if not ns.postConfirm then SN.AfterPost(h.id, p, false) end
    local c = SN.Cfg(); c.baits = c.baits or {}
    table.insert(c.baits, { t = time(), id = h.id, p = p, base = SN.Baseline(h.id) or SN.Cap(h), dep = (ns.DepUnit and ns.DepUnit(h.id)) or 0, ladder = true })
    SN.lad.i = SN.lad.i + 1
    local sc = ns.searchCache and ns.searchCache[h.id]; if sc then sc.time = 0 end
    ns.Refresh()
  end)
  -- 0.46.7: wheel mode. While the AH and the Snipe window are open, every mouse-wheel tick is a real key press that
  -- the addon spends on whatever is next: Confirm a quote at or under your max, else Buy a deal (price check), else
  -- nothing (searching runs on its own). Scroll over the game world, not over a scrolling list.
  SN.UIG = "wheel"
  Check(330, yB, "Wheel", function() return SN.Cfg().wheel == true end, function(v) SN.Cfg().wheel = v; SN.WheelSync() end)
  SN.UIG = "main"
  local wb = CreateFrame("Button", "ForeverPlanSnipeWheel", UIParent)
  wb:RegisterForClicks("AnyUp", "AnyDown")
  SN.wst = { ticks = 0, buy = 0, confirm = 0, idle = 0 }
  -- 0.50.0 probe mode: each wheel tick asks the AH for a quote on the cheapest N units instead of searching.
  -- The regular market is a deep flat floor, so a dump at the bait price lowers the N-unit total by about
  -- (floor - bait) per dumped unit: the drop gives the dump size, the next tick quotes exactly that many, the
  -- tick after confirms. Quotes above the limit are cancelled (free). Every confirm is still checked against its quote.
  SN.ps = { n = 0, ans = 0, busy = 0, hit = 0, det = 0, reqMiss = 0, ms = {}, bms = {}, fms = {}, t0 = GetTime() }
  local function med(t) if #t == 0 then return 0 end local u = {}; for i, v in ipairs(t) do u[i] = v end; table.sort(u); return u[math.floor((#u + 1) / 2)] end
  function SN.ProbeSum(force)
    local ps = SN.ps
    if not force and GetTime() - ps.t0 < 20 then return end
    if ps.n > 0 then
      Log(("probe stats %.0fs: sent %d (%d while AH busy), answered %d, median %d ms (busy %d ms x%d, free %d ms x%d), hits %d, dumps seen %d, re-quote misses %d, ticks held for a full AH queue %d")
        :format(GetTime() - ps.t0, ps.n, ps.busy, ps.ans, med(ps.ms), med(ps.bms), #ps.bms, med(ps.fms), #ps.fms, ps.hit, ps.det, ps.reqMiss, ps.waitBusy or 0))
    end
    SN.ps = { n = 0, ans = 0, busy = 0, hit = 0, det = 0, reqMiss = 0, ms = {}, bms = {}, fms = {}, t0 = GetTime() }
  end
  function SN.Probe(now)
    local c = SN.Cfg()
    if not c.probe or not ns.ahOpen then return false end
    if c.modeAB and not (SN.cyc and SN.cyc.mode == "probe") and not (SN.pr and (SN.pr.req or SN.pr.big)) then return false end
    if ns.quotePending or ns.quote or ns.pendingBuy or ns.pc then return false end
    if SN.holdUntil and now < SN.holdUntil then return false end
    local h = SN.Focus(); if not h then return false end
    local lim = SN.Limit(h); if not lim then return false end
    local pr = SN.pr
    if not pr or pr.id ~= h.id then pr = { id = h.id, qtest = pr and pr.qtest }; SN.pr = pr end
    -- 0.52.4: dumps come after OUR bait sells (19 of 22 within 6 s, 98% of the units): probe only from the sale
    -- until c.probeWin s after the sale or the last deal. Before that, and between windows, leave the AH queue free.
    -- 0.56.4: the window starts when our bait is POSTED, not when it sells: 54 of 154 dumps (879 units) came
    -- while our bait was still up. Our own units are not in a quote (16:52: 12 bought at our exact bait price
    -- while it was listed), so probing then is safe.
    if c.cycle and not (pr.req or pr.big or pr.qtest) and not SN.WinOpen() then return false end
    local kind, n = "probe", c.probeN or 50
    if pr.qtest then kind, n = "qtest", 5; pr.qtest = nil
    elseif pr.big then kind, n = "big", pr.big; pr.big = nil
    elseif pr.req then kind, n = "req", pr.req; pr.req = nil end
    if kind == "big" or kind == "req" then
      n = math.min(n, SN.Need(h), SN.Afford(lim))
      if n < 1 then return false end
    end
    local busy
    if ns.search and ns.search.pending then busy = "search in flight" end
    -- 0.52.2: a probe sent while the AH queue is full is dropped on the spot (evening AH): wait for it to be ready.
    -- The next tick after it frees up sends it. kind/n were already taken off pr, so put a req back.
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady()
       and not c.probeForce and kind ~= "req" and kind ~= "big" then   -- a dump is up: those go at once (a drop retries)
      if kind == "req" then pr.req = n elseif kind == "big" then pr.big = n elseif kind == "qtest" then pr.qtest = true end
      SN.ps.waitBusy = (SN.ps.waitBusy or 0) + 1
      return false
    end
    if SN.dropT and GetTime() - SN.dropT < 0.25 then
      if kind == "req" then pr.req = n elseif kind == "big" then pr.big = n end
      return false
    end
    ns.snipeSt = ns.snipeSt or {}
    local retry = kind == "req" and pr.reqRetry or nil
    if kind == "req" then pr.reqRetry = nil end
    ns.quotePending = { itemID = h.id, qty = n, maxUnit = lim, strict = true, t = now, st = ns.snipeSt, busy = busy, probe = kind, retry = retry }
    if not call(C_AuctionHouse.StartCommoditiesPurchase, h.id, n) then ns.quotePending = nil return false end
    local ps = SN.ps; ps.n = ps.n + 1; if busy then ps.busy = ps.busy + 1 end
    SN.probeSentT = now
    if kind ~= "probe" or c.probeDebug then Log(("probe %s sent: %d units%s"):format(kind, n, busy and (" (" .. busy .. ")") or "")) end
    return true
  end
  function SN.ProbeAnswer(q, unit, total)
    local ps, c = SN.ps, SN.Cfg()
    local pr = SN.pr or {}
    local ms = math.floor((GetTime() - q.t) * 1000 + 0.5)
    ps.ans = ps.ans + 1; ps.ms[#ps.ms + 1] = ms
    if q.busy then ps.bms[#ps.bms + 1] = ms else ps.fms[#ps.fms + 1] = ms end
    SN.probeAnsT = GetTime()
    if c.probeDebug then Log(("probe %s answer: %d units, total %s, unit %s, %d ms"):format(q.probe, q.qty, tostring(total), tostring(unit), ms)) end
    if not unit or not total then pcall(C_AuctionHouse.CancelCommoditiesPurchase) return end
    if q.probe == "qtest" then
      pr.qq = { itemID = q.itemID, qty = q.qty, unit = unit, total = total }
      Log(("qtest: quote %d units for %d (%d each) in %d ms; next tick confirms 1"):format(q.qty, total, unit, ms))
      return
    end
    local usual = SN.Baseline(q.itemID) or ((pr.base and pr.n and pr.n > 0) and pr.base / pr.n) or nil
    -- 0.56.8: hit = at least hitFrac of the quote is cheap: average <= bait + (1 - hitFrac) x (usual - bait)
    local bpO = (c.bait and c.bait[q.itemID]) or q.maxUnit
    local okMax = q.maxUnit
    if usual and usual > bpO then okMax = math.max(q.maxUnit, math.floor(bpO + (1 - SN.HitFrac(usual, bpO)) * (usual - bpO))) end
    if unit <= okMax then
      local h0 = SN.Focus()
      local fit = math.min(SN.Need(h0), SN.Afford(okMax))
      if fit < q.qty then
        -- can't take the whole quote (gold or target): ask again for what fits
        if fit >= 1 then pr.req = fit end
        Log(("probe %s HIT %d but only %d fit (gold/target): re-asking"):format(q.probe, q.qty, fit))
        return
      end
      ns.quote = { itemID = q.itemID, qty = q.qty, unit = unit, total = total, qT = GetTime(), okMax = okMax }
      ps.hit = ps.hit + 1; SN.lastDealT = GetTime()
      if unit > q.maxUnit then Log(("probe %s MIXED HIT: %d at %d average (limit %d, mixed ok up to %d = %d%%+ cheap, usual %d)"):format(q.probe, q.qty, unit, q.maxUnit, okMax, math.floor(SN.HitFrac(usual or bpO, bpO) * 100 + 0.5), math.floor(usual or 0))) end
      -- 0.56.0: hunt record for the A/B: "seen" = when the dump was first noticed (this quote, or the probe that sized it)
      pcall(SN.HuntStart, q.itemID, q.qty, q.maxUnit, nil)
      if SN.hunt then
        local qa = SN.HTP()
        SN.hunt.mode = "probe-" .. tostring(q.probe); SN.hunt.seen = (q.probe == "req" and pr.detTP) or (qa - ms / 1000)
        SN.hunt.run = SN.hunt.seen; SN.hunt.pS = qa - ms / 1000; SN.hunt.pR = qa; SN.hunt.q = unit; SN.hunt.qT = qa
      end
      -- 0.51.0: every unit in the quote was a dumped one: the dump is bigger than we asked for. Ask 4x next time.
      local bpH = (c.bait and c.bait[q.itemID]) or q.maxUnit
      if unit <= bpH and q.qty >= 10 then pr.big = q.qty * 4 end
      Log(("probe %s HIT: %d for %d (%d each, limit %d) in %d ms%s"):format(q.probe, q.qty, total, unit, q.maxUnit, ms, q.busy and " busy" or ""))
      pcall(SN.ProbeSum)
      return
    end
    -- 0.50.2: no cancel after a miss: the cancel costs an AH message (answered with error 10) and got the next probe
    -- dropped; the next Start simply replaces the open quote
    if c.probeCancel then pcall(C_AuctionHouse.CancelCommoditiesPurchase) end
    if q.probe == "req" then
      ps.reqMiss = ps.reqMiss + 1
      Log(("probe req MISS: %d at %d each (limit %d) in %d ms%s"):format(q.qty, unit, q.maxUnit, ms, q.busy and " busy" or ""))
      -- 0.56.1: the size was an estimate. If this quote is still well under the usual price, size the cheap part again
      -- from it and ask once more (16 Dec: ~12 estimated, quote 12 came back 6223 > 6156; 11 were cheap)
      local bpR = (c.bait and c.bait[q.itemID]) or q.maxUnit
      if not q.retry and pr.base and pr.n and pr.n > 0 then
        local f = pr.base / pr.n
        local k2 = (f > bpR) and math.floor((q.qty * f - total) / (f - bpR)) or 0
        if k2 >= 1 and k2 < q.qty then
          pr.req = k2; pr.reqRetry = true; SN.lastDealT = GetTime()
          Log(("probe req resized: ~%d of %d cheap (usual %d each, bait %d), asking %d"):format(k2, q.qty, math.floor(f), bpR, k2))
          return
        end
      end
      pr.base = pr.last
      pcall(SN.ProbeSum)
      return
    end
    if q.probe == "big" then
      -- a big ask that wasn't all cheap: the drop against the usual floor still sizes the cheap part
      local bpB = (c.bait and c.bait[q.itemID]) or q.maxUnit
      if pr.base and pr.n then
        local f = pr.base / pr.n
        local k = math.floor((q.qty * f - total) / (f - bpB) + 0.5)
        if k >= 1 then pr.req = math.min(k, q.qty - 1) end
        Log(("probe big MISS: %d at %d each, ~%d cheap left"):format(q.qty, unit, math.max(0, k)))
      end
      return
    end
    pr.last = total
    local bp = (c.bait and c.bait[q.itemID]) or q.maxUnit
    if pr.base and pr.n == q.qty then
      local sig = pr.base / q.qty - bp
      local drop = pr.base - total
      if sig >= 300 and drop >= sig * 0.6 then
        local k = math.max(1, math.min(q.qty - 1, math.floor(drop / sig + 0.5)))
        pr.req = k; ps.det = ps.det + 1; SN.lastDealT = GetTime(); pr.detTP = SN.HTP() - ms / 1000
        Log(("probe: dump of ~%d units seen (total %d vs normal %d, %d per unit) in %d ms%s"):format(k, total, pr.base, math.floor(sig), ms, q.busy and " busy" or ""))
        pcall(SN.ProbeSum)
        return
      end
    end
    pr.base, pr.n = total, q.qty
    -- 0.57.0: a clean price check (no dump in it) is a usual-price point, so the usual price stays fresh without searches
    if q.probe == "probe" and q.qty >= 10 then pcall(SN.NotePrice, q.itemID, math.floor(total / q.qty)) end
    pcall(SN.ProbeSum)
  end
  -- 0.57.0: one usual-price point every 20 s at most, into the same list searches fill (DB.floors)
  function SN.NotePrice(id, p)
    if not (DB and p and p > 0) or ns.ahNeutral then return end
    DB.floors = DB.floors or {}
    local L = DB.floors[id]; if not L then L = {}; DB.floors[id] = L end
    local now, last = time(), L[#L]
    if last and now - last[1] < 20 then return end
    L[#L + 1] = { now, p }
  end
  function SN.Wheel()
    local ws = SN.wst
    ws.ticks = ws.ticks + 1
    local now = GetTime()
    pcall(SN.TK)
    -- 0.49.1: longest pause between ticks in this cycle (cycles with gaps are left out of the comparison)
    -- 0.49.3: only a gap that ends while a deal or quote is live can cost a race; idle gaps don't count
    local live = (SN.lastDealT and now - SN.lastDealT < 1) or ns.quote or ns.quotePending
    if SN.cyc and ws.lastTick and live then local g = now - ws.lastTick; if g > (SN.cyc.gap or 0) then SN.cyc.gap = g end end
    if SN.cyc and not SN.cyc.gap then SN.cyc.gap = 0 end
    ws.lastTick = now
    if ws.ticks == 1 then P("|cff33ff33wheel: scroll ticks are reaching the addon|r"); Log("wheel: first tick") end
    if now - (ws.last or 0) < 0.05 then return end   -- one action per 50 ms at most
    local prq = SN.pr
    if prq and prq.qq and not ns.pendingBuy then
      local qq = prq.qq; prq.qq = nil; ws.last = now
      local m0, t0 = GetMoney(), GetTime()
      ns.snipeSt = ns.snipeSt or {}
      ns.pendingBuy = { st = ns.snipeSt, itemID = qq.itemID, qty = 1, unit = qq.unit, t = t0 }
      local okC = call(C_AuctionHouse.ConfirmCommoditiesPurchase, qq.itemID, 1)
      Log(("qtest: quoted %d for %d, Confirm for 1 sent: %s"):format(qq.qty, qq.total, tostring(okC)))
      if not okC then ns.pendingBuy = nil end
      C_Timer.After(4, function() Log(("qtest: money change %d copper after 4 s (quoted %d each)"):format(GetMoney() - m0, qq.unit)) end)
      return
    end
    local okD, d = pcall(SN.Decide)
    local function idle(why)
      ws.idle = ws.idle + 1
      if now - (ws.idleMsg or 0) > 3 then
        ws.idleMsg = now
        local t = tostring(why):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
        P("wheel: nothing to do (" .. t .. ")"); Log("wheel idle: " .. t)
      end
    end
    -- 0.55.1 wheel tape DB.wheelTape: what the button offered on each tick, one line each time it changes
    do
      local lab = okD and d and d.label and tostring(d.label):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or ("error " .. tostring(d))
      if lab ~= SN.wtLab then
        SN.wtLab = lab
        local T = DB.wheelTape; if not T then T = {}; DB.wheelTape = T end
        T[#T + 1] = ("%.3f %d %s run=%s"):format((GetTimePreciseSec and GetTimePreciseSec()) or now, time(), lab, tostring(okD and d and d.run ~= nil))
        if #T > 12000 then local K = {}; for i = #T - 9999, #T do K[#K + 1] = T[i] end; DB.wheelTape = K end
      end
    end
    if SN.dumpFlag and SN.dumpFlag > 0 then
      SN.dumpFlag = SN.dumpFlag - 1
      Log(("wheel after dump: %s, run=%s"):format(okD and d and tostring(d.label):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or tostring(d), tostring(okD and d and d.run ~= nil)))
    end
    if not okD then idle("error: " .. tostring(d)) return end
    if not (d and d.label) then idle("no state") return end
    if not d.run then idle(d.label) return end
    local L = d.label
    local kind = (L:find("^Confirm") and "confirm") or (L:find("Buy %d") and "buy") or nil
    if not kind and SN.Cfg().cycle then
      -- 0.47.0 bait cycle: place a bait at most every c.baitEvery s, cancel it c.cancelMs after the AH created it,
      -- then search fast and buy whatever the sellers dump (buy/confirm above take priority on every tick)
      local c = SN.Cfg()
      local okS, st = pcall(SN.BaitState)
      st = okS and st or nil
      local cb = SN.cb
      local act
      if st == "confirm" then act = "confirm post"
      elseif st == "cancel" and cb and cb.aidT and (GetTime() - cb.aidT) * 1000 >= (c.cancelMs or 300) and SN.CanCxl(cb) then act = "cancel"
      elseif st == "post" and not ns.quotePending and not ns.pendingBuy and not SN.HuntOn() and SN.CycReady() and SN.FlowOK() then act = "post" end
      if act then
        ws.last = now
        ws.bait = (ws.bait or 0) + 1
        local okB, r = pcall(SN.BaitPress)
        Log(("wheel: bait %s -> %s"):format(act, tostring(okB and r or r)))
        if act == "post" and okB and r == "post" then local cb2 = SN.Cfg(); SN.CycStart(SN.Focus().id, (cb2.bait and cb2.bait[SN.Focus().id]) or 0) end
        ns.Refresh()
        return
      end
      if st == "cancel" or st == "cancelling" or st == "posting" or st == "finding" then ws.idle = ws.idle + 1 return end
      if not kind and SN.Probe(now) then ws.last = now; ws.probe = (ws.probe or 0) + 1 return end
      local left = SN.CycLeft()
      if left and left > 0 then idle(("next bait in %.0fs"):format(left)) return end
      local okF, whyF = SN.FlowOK()
      if st == "post" and not okF then idle(whyF) return end
    end
    if not kind and SN.Probe(now) then ws.last = now; ws.probe = (ws.probe or 0) + 1 return end
    if not kind then idle(L) return end
    ws.last = now
    ws[kind] = ws[kind] + 1
    Log(("wheel: %s (%s)"):format(kind, L:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")))
    local okR, eR = pcall(d.run)
    if not okR then Log("wheel run error: " .. tostring(eR)) end
    ns.Refresh()
  end
  -- 0.53.3 throttle tape: every AH throttled-message event plus what we sent/received, with precise times, so the
  -- real AH budget and queue waits can be read off afterwards. Codes: Q queued, S sent, R response, D dropped,
  -- Y system ready | s search sent, r results, p price check sent, q quote, c confirm sent, o bought, f failed, b bait
  ;(function()   -- a function, not a do-block: the main chunk is at Lua's 200-locals limit
    local tf = CreateFrame("Frame")
    local codes = { AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED = "Q", AUCTION_HOUSE_THROTTLED_MESSAGE_SENT = "S",
      AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED = "R", AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED = "D",
      AUCTION_HOUSE_THROTTLED_SYSTEM_READY = "Y" }
    for e in pairs(codes) do pcall(tf.RegisterEvent, tf, e) end
    local function TP() return GetTimePreciseSec and GetTimePreciseSec() or GetTime() end
    local lastRef = 0
    function SN.TR(code)
      if not DB then return end
      local L = DB.thr; if not L then L = {}; DB.thr = L end
      local tp = TP()
      -- a wall-clock anchor once a minute so the tape lines up with the log
      if tp - lastRef > 60 then lastRef = tp; L[#L + 1] = ("%.3f @%d"):format(tp, time()) end
      L[#L + 1] = ("%.3f %s"):format(tp, code)
      if #L > 12000 then local K = {}; for i = #L - 9999, #L do K[#K + 1] = L[i] end; DB.thr = K end
    end
    -- wheel ticks: precise times (a ring of 30000, ~25 min of steady spinning) for the tick-gap distribution
    function SN.TK()
      if not DB then return end
      local L = DB.ticks; if not L then L = {}; DB.ticks = L end
      local tp = TP()
      if #L == 0 or tp - (SN.tkRef or 0) > 60 then SN.tkRef = tp; L[#L + 1] = -time() end   -- negative = wall-clock anchor
      L[#L + 1] = math.floor(tp * 1000 + 0.5) / 1000
      if #L > 33000 then local K = {}; for i = #L - 29999, #L do K[#K + 1] = L[i] end; DB.ticks = K end
    end
    -- 0.55.5 AH queue model. The client queue holds ONE message: queuing a new one drops the waiting one (14 Dec:
    -- our own searches knocked out our queued price checks). SN.aq = kinds waiting, SN.af = sent, not answered.
    function SN.AQ(e)
      local aq, af = SN.aq, SN.af
      if not aq or not ns.ahOpen then aq = {}; af = {}; SN.aq, SN.af = aq, af end
      local now = GetTime()
      if e == "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED" then aq[#aq + 1] = ns.sendKind or "?"; SN.aqT = now; pcall(SN.HuntAQ, "Q", ns.sendKind or "?")
      elseif e == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" then
        local k = (#aq > 0 and table.remove(aq, 1)) or ns.sendKind or "?"
        SN.lastDrop = { k = k, t = now }
        pcall(SN.HuntAQ, "D", k)
        local okD, eD = pcall(SN.OnDropped, k); if not okD then Log("snipe drop handler: " .. tostring(eD)) end
      elseif e == "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT" then
        local k
        if ns.sendKind and #aq == 0 then k = ns.sendKind else k = (#aq > 0 and table.remove(aq, 1)) or "?" end
        af[#af + 1] = k
        pcall(SN.HuntAQ, "S", k)
      elseif e == "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED" then
        SN.lastAns = { k = (#af > 0 and table.remove(af, 1)) or "?", t = now }
        pcall(SN.HuntAQ, "R", SN.lastAns.k)
      elseif e == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
        for i = #af, 1, -1 do af[i] = nil end
      end
      while #aq > 4 do table.remove(aq, 1) end
      while #af > 4 do table.remove(af, 1) end
    end
    -- (a queue entry older than 2 s is a missed event, not a waiting message: never block searching on it)
    function SN.QueueBusy() return (SN.aq ~= nil and #SN.aq > 0 and GetTime() - (SN.aqT or 0) < 2) or (SN.HuntOn and SN.HuntOn()) end
    tf:SetScript("OnEvent", function(_, e)
      pcall(SN.TR, codes[e] or e)
      pcall(SN.AQ, e)
      if e == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" and SN.Step then C_Timer.After(0, function() pcall(SN.Step) end) end
    end)
  end)()
  -- 0.53.3 search-gap test: rotate c.every through the arms (shuffled each round), c.test.per s each; count deals,
  -- "fair" deals (a wheel tick within 150 ms before the deal showed up) and what came of them, per arm
  function SN.TestStats(arm)
    DB.snipeTest = DB.snipeTest or {}
    local k = ("%.2f"):format(arm)
    local s = DB.snipeTest[k]; if not s then s = { deals = 0, fair = 0, won = 0, units = 0, gone = 0, fail = 0, fwon = 0, funits = 0, fgone = 0, ffail = 0, sec = 0 }; DB.snipeTest[k] = s end
    return s
  end
  function SN.TestCount(kind, qty)
    local c = SN.Cfg(); local T = c.test
    if not (T and T.on and T.cur) then return end
    local s = SN.TestStats(T.cur)
    local d = SN.dealRec
    local fair = d and d.fair and GetTime() - d.t < 6
    if kind == "deal" then s.deals = s.deals + 1; if d and d.fair then s.fair = s.fair + 1 end
    elseif kind == "won" then s.won = s.won + 1; s.units = s.units + (qty or 0); if fair then s.fwon = s.fwon + 1; s.funits = s.funits + (qty or 0) end
    elseif kind == "gone" then s.gone = s.gone + 1; if fair then s.fgone = s.fgone + 1 end
    elseif kind == "fail" then s.fail = s.fail + 1; if fair then s.ffail = s.ffail + 1 end end
  end
  function SN.TestLine(c)
    local T = c.test
    local parts = {}
    for _, a in ipairs(T.arms) do
      local s = SN.TestStats(a)
      parts[#parts + 1] = ("%s%.1fs: %d/%d fair, won %d (%d u)%s"):format(a == T.cur and "|cff33ff33>" or "", a, s.fair, T.need or 30, s.fwon, s.funits, a == T.cur and "|r" or "")
    end
    return "test " .. table.concat(parts, " | ")
  end
  function SN.TestTick(c)
    local T = c.test
    local now = GetTime()
    if T.cur and T.t0 and now >= T.t0 and now - T.t0 < (T.per or 180) then return end
    if T.cur and T.t0 and now >= T.t0 then local s = SN.TestStats(T.cur); s.sec = s.sec + math.floor(now - T.t0) end
    if not T.order or (T.k or 0) >= #T.order then
      T.order = {}; for i, v in ipairs(T.arms) do T.order[i] = v end
      for i = #T.order, 2, -1 do local j = math.random(i); T.order[i], T.order[j] = T.order[j], T.order[i] end
      T.k = 0
    end
    T.k = T.k + 1
    T.cur = T.order[T.k]; T.t0 = now
    c.every = T.cur; c.fast = T.cur
    Log(("test: arm %.2f s for %d s"):format(T.cur, T.per or 180))
    P(SN.TestLine(c))
    local done = true
    for _, a in ipairs(T.arms) do if SN.TestStats(a).fair < (T.need or 30) then done = false end end
    if done and not T.doneMsg then T.doneMsg = true; P("|cff33ff33test: every setting has " .. (T.need or 30) .. "+ fair deals: /fp snipe test report|r") end
  end
  function SN.TestReport()
    local c = SN.Cfg(); local T = c.test or { arms = { 0.5, 0.8, 1.2 } }
    P("search-gap test (fair = a wheel tick within 150 ms before the deal showed up):")
    for _, a in ipairs(T.arms) do
      local s = SN.TestStats(a)
      local line = ("%.1fs: %d min, deals %d, fair %d | fair: won %d (%d units), gone %d, failed %d, win rate %s | all: won %d (%d units), gone %d, failed %d")
        :format(a, math.floor(s.sec / 60), s.deals, s.fair, s.fwon, s.funits, s.fgone, s.ffail,
          (s.fwon + s.fgone + s.ffail) > 0 and (math.floor(100 * s.fwon / (s.fwon + s.fgone + s.ffail) + 0.5) .. "%") or "-", s.won, s.units, s.gone, s.fail)
      P(line); Log("test report " .. line)
    end
  end
  -- 0.53.4 raw AH log: what the game really sends, not what the docs say. While the AH is open, every event whose
  -- name has AUCTION or COMMODITY in it is written with ALL its arguments; every search result row with an auction ID
  -- not seen before is written with ALL its fields (the first search of an item writes 3 rows in full, then only new
  -- ones). Lines: "<precise s> <server s> <what> <data>" in DB.raw (last ~8000).
  ;(function()
    local function Ser(v, d)
      d = d or 0
      local t = type(v)
      if t == "string" then return '"' .. v:gsub("|", "!"):sub(1, 120) .. '"' end
      if t ~= "table" then return tostring(v) end
      if d >= 2 then return "{..}" end
      local parts, n = {}, 0
      for k, x in pairs(v) do
        n = n + 1; if n > 30 then parts[#parts + 1] = "..."; break end
        parts[#parts + 1] = tostring(k) .. "=" .. Ser(x, d + 1)
      end
      table.sort(parts)
      return "{" .. table.concat(parts, ",") .. "}"
    end
    local function Raw(what, data)
      if not DB then return end
      local L = DB.raw; if not L then L = {}; DB.raw = L end
      local tp = GetTimePreciseSec and GetTimePreciseSec() or GetTime()
      L[#L + 1] = ("%.3f %d %s %s"):format(tp, GetServerTime and GetServerTime() or time(), what, data or "")
      if #L > 9000 then local K = {}; for i = #L - 7999, #L do K[#K + 1] = L[i] end; DB.raw = K end
    end
    ns.Raw = Raw
    local seen, nSeen, searched = {}, 0, {}
    function ns.RawRow(id, i, r)
      local aid = r.auctionID
      local first = not searched[id]
      if first and i > 3 then if aid then seen[aid] = true end return end
      if aid and seen[aid] then return end
      if aid then seen[aid] = true; nSeen = nSeen + 1; if nSeen > 60000 then seen, nSeen = {}, 0 end end
      Raw(first and "row0" or "row", ("%d #%d %s"):format(id, i, Ser(r)))
    end
    function ns.RawSearch(id, n)
      local tq = C_AuctionHouse.GetCommoditySearchResultsQuantity and C_AuctionHouse.GetCommoditySearchResultsQuantity(id)
      local full = C_AuctionHouse.HasFullCommoditySearchResults and C_AuctionHouse.HasFullCommoditySearchResults(id)
      if not searched[id] or (DB.rawEvery or 0) > 0 then
        Raw("search", ("%d rows %s total %s full %s"):format(id, tostring(n), tostring(tq), tostring(full)))
      end
      searched[id] = true
    end
    -- all AH events while the AH is open (RegisterAllEvents catches ones the docs don't list)
    local af = CreateFrame("Frame")
    local skip = { COMMODITY_SEARCH_RESULTS_UPDATED = false }   -- kept: it is the search answer
    local open = false
    af:SetScript("OnEvent", function(_, e, ...)
      if not open then return end
      if not (e:find("AUCTION", 1, true) or e:find("COMMODITY", 1, true)) or skip[e] then return end
      local args = { ... }
      local parts = {}
      for i = 1, select("#", ...) do parts[i] = Ser(args[i]) end
      local extra = ""
      if e == "COMMODITY_PRICE_UPDATED" and C_AuctionHouse.GetQuoteDurationRemaining then extra = " quoteLeft=" .. tostring(C_AuctionHouse.GetQuoteDurationRemaining()) end
      Raw("ev", e .. "(" .. table.concat(parts, ", ") .. ")" .. extra)
    end)
    local gate = CreateFrame("Frame")
    pcall(gate.RegisterEvent, gate, "AUCTION_HOUSE_SHOW"); pcall(gate.RegisterEvent, gate, "AUCTION_HOUSE_CLOSED")
    gate:SetScript("OnEvent", function(_, e)
      if e == "AUCTION_HOUSE_SHOW" then
        open = true; searched = {}
        local ok = pcall(af.RegisterAllEvents, af)
        Raw("open", ok and "listening to all AH events" or "RegisterAllEvents not available")
      else
        Raw("close", ""); open = false; pcall(af.UnregisterAllEvents, af)
      end
    end)
  end)()
  wb:SetScript("OnClick", function() SN.Wheel() end)
  function SN.WheelSync()
    local want = SN.Cfg().wheel == true and ns.ahOpen and w.f:IsShown() and not ns.ahNeutral
    want = want and true or false
    if want == (SN.wheelOn or false) then return end
    if InCombatLockdown and InCombatLockdown() then return end
    if want then
      local ok1, e1 = pcall(SetOverrideBindingClick, wb, true, "MOUSEWHEELUP", "ForeverPlanSnipeWheel", "LeftButton")
      local ok2, e2 = pcall(SetOverrideBindingClick, wb, true, "MOUSEWHEELDOWN", "ForeverPlanSnipeWheel", "LeftButton")
      if SN.Cfg().tickKey then pcall(SetOverrideBindingClick, wb, true, SN.Cfg().tickKey, "ForeverPlanSnipeWheel", "LeftButton") end
      Log(("wheel bind: up %s, down %s, now bound to %s"):format(ok1 and "ok" or tostring(e1), ok2 and "ok" or tostring(e2), tostring(GetBindingAction and GetBindingAction("MOUSEWHEELUP", true))))
      P("|cff33ff33Snipe wheel ON|r: scroll over the game world to buy (camera zoom paused while the Snipe window is open)")
    else
      ClearOverrideBindings(wb)
      local ws = SN.wst
      if ws.ticks > 0 then
        P(("Snipe wheel off (%d ticks: %d buy, %d confirm)"):format(ws.ticks, ws.buy, ws.confirm))
        Log(("wheel session: %d ticks, %d buy, %d confirm, %d idle"):format(ws.ticks, ws.buy, ws.confirm, ws.idle))
      end
      SN.wst = { ticks = 0, buy = 0, confirm = 0, idle = 0 }
    end
    SN.wheelOn = want
  end
  -- 0.54.0: bait size and the market-speed gauge
  local yM = -366
  SN.UIG = "adv"
  Txt("Bait size", 10, yM)
  Box(64, yM + 2, 26, function() return tostring(SN.Cfg().baitQ or 1) end,
    function(t) local v = tonumber(t); local c = SN.Cfg(); if v and v >= 1 and v <= 50 then c.baitQ = math.floor(v); c.baitQs = nil end end)
  local mkt = Txt("", 100, yM, "GameFontHighlightSmall", 230)
  Check(336, yM, "Gate", function() return SN.Cfg().gate ~= false end, function(v) SN.Cfg().gate = v end)
  SN.UIG = "main"
  SN.mktTxt = mkt
  f:SetHeight(458)
  w.body:ClearAllPoints(); w.body:SetPoint("TOPLEFT", 10, -388); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(30)

  -- 0.58.0: live stats over the last 30 baits (where the price list sits in the full layout), and a More/Less toggle
  SN.UIG = "stats"
  SN.statT = {}
  ;(function() for i = 1, 8 do SN.statT[i] = Txt("", 14, -116 - (i - 1) * 15, i == 1 and "GameFontNormalSmall" or "GameFontHighlightSmall", 404) end end)()
  SN.UIG = "main"
  SN.tgl = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  SN.tgl:SetSize(86, 20); SN.tgl:SetPoint("TOPLEFT", 334, -25)
  SN.tgl:SetScript("OnClick", function() local c = SN.Cfg(); c.uiAdv = not c.uiAdv; SN.Layout(); ns.Refresh() end)
  function SN.Layout()
    local adv = SN.Cfg().uiAdv == true
    local function vis(g, on) for _, r in ipairs(SN.UIW[g] or {}) do if on then r.w:Show() else r.w:Hide() end end end
    local function move(g, dx, dy) for _, r in ipairs(SN.UIW[g] or {}) do local p = r.pt; r.w:ClearAllPoints(); r.w:SetPoint(p[1], p[2], p[3], (p[4] or 0) + dx, (p[5] or 0) + dy) end end
    vis("list", adv); vis("adv", adv); vis("stats", not adv)
    if adv then move("bait", 0, 0); move("wheel", 0, 0) else move("bait", 0, 48); move("wheel", -108, 48) end
    w.body:ClearAllPoints(); w.body:SetPoint("TOPLEFT", 10, adv and -388 or -294); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(30)
    f:SetHeight(adv and 458 or 364)
    SN.tgl:SetText(adv and "Less" or "More")
  end
  -- 0.58.1: the window is built before the saved settings load, so the layout is applied on the first fill
  -- (it used to run here, failed on the missing settings, and left every row showing on top of each other)
  -- last 30 baits: cycle i covers [at - dur, at] (at = when it ended, i.e. when the next bait went up)
  function SN.Stats()
    local now = GetTime()
    if SN.statC and now - SN.statC.t < 1 then return SN.statC.L end
    local C = DB.cycles or {}
    local list = {}
    for i = #C, 1, -1 do local r = C[i]; if r.p and r.dur then list[#list + 1] = r end; if #list >= 30 then break end end
    local L = {}
    local n = #list
    if n == 0 then L[1] = "Live stats: no baits yet (they show after the first bait cycle)"; SN.statC = { t = now, L = L } return L end
    local t0 = list[n].at - math.min(list[n].dur, 60)
    local H, S = DB.hunts or {}, DB.snipeLog or {}
    local dumpB, races, won, units, cost, gain, bcost, sold = 0, 0, 0, 0, 0, 0, 0, {}
    local last = {}
    for _, r in ipairs(list) do
      local a, b = r.at - math.min(r.dur, 60), r.at
      local any = (r.bought or 0) > 0
      for j = #H, 1, -1 do local h = H[j]; if h.t < t0 - 5 then break end
        if h.t >= a and h.t < b then any = true; races = races + 1; if h.out == "BOUGHT" then won = won + 1 end
          if #last < 4 then last[#last + 1] = ("%s x%s %s"):format(date("%H:%M", h.t), tostring(h.ask or "?"), h.out == "BOUGHT" and "|cff33ff33won|r" or "|cffff5555lost|r") end end
      end
      if any then dumpB = dumpB + 1 end
      local v = SN.Resale(r.base or 7700)
      if type(r.sold) == "number" then bcost = bcost + (v - 0.95 * r.p); sold[#sold + 1] = r.sold else bcost = bcost + 5 end
    end
    for j = #S, 1, -1 do local x = S[j]; if x.t < t0 - 5 then break end
      if x.t >= t0 then units = units + x.q; cost = cost + x.c; gain = gain + SN.Resale(x.base or 7700) * x.q end end
    table.sort(sold)
    local net = gain - cost - bcost
    local dr, wr = dumpB / n, races > 0 and won / races or nil
    local verdict
    if n < 10 then verdict = "|cffaaaaaawarming up (" .. n .. " baits)|r"
    elseif dumpB <= math.floor(n * 0.1 + 0.5) then verdict = "|cffff5555QUIET market: few dumps - stop baiting|r"
    elseif wr and races >= 5 and wr < 0.4 then verdict = "|cffff5555OUTPACED: another buyer wins - stop|r"
    elseif dr >= 0.15 and (not wr or wr >= 0.5) and net >= 0 then verdict = "|cff33ff33GOOD market: keep baiting|r"
    else verdict = "|cffffd100so-so: watch the next baits|r" end
    L[1] = ("Last %d baits:  %s"):format(n, verdict)
    L[2] = ("Dumps after %d of %d baits (%d%%)   races won %d of %d%s"):format(dumpB, n, math.floor(100 * dr + 0.5), won, races, wr and (" (%d%%)"):format(math.floor(100 * wr + 0.5)) or "")
    L[3] = ("Bought %d units%s   bait cost %s"):format(units, units > 0 and (" @ %s avg"):format(G(cost / units)) or "", G(bcost))
    L[4] = ("Real net %s%s (%s%s per bait)   baits sell in %s"):format(net >= 0 and "|cff33ff33+" or "|cffff5555-", G(math.abs(net)), net >= 0 and "+" or "-", G(math.abs(net) / n) .. "|r",
      #sold > 0 and ("%.1f s"):format(sold[math.ceil(#sold / 2)] / 1000) or "-")
    -- this round: cycles back to the first 15-min gap
    local rn, rt0, rnet = 0, nil, 0
    for i = #C, 1, -1 do local r = C[i]; if r.p and r.dur then if rt0 and rt0 - r.at > 900 then break end; rn = rn + 1; rt0 = r.at - math.min(r.dur, 60)
      local v = SN.Resale(r.base or 7700); rnet = rnet - ((type(r.sold) == "number") and (v - 0.95 * r.p) or 5) end end
    local ru = 0
    if rt0 then for j = #S, 1, -1 do local x = S[j]; if x.t < rt0 then break end; ru = ru + x.q; rnet = rnet + SN.Resale(x.base or 7700) * x.q - x.c end end
    L[5] = ("This round: %d baits since %s, %d units, real net %s%s|r"):format(rn, rt0 and date("%H:%M", rt0) or "-", ru, rnet >= 0 and "|cff33ff33+" or "|cffff5555-", G(math.abs(rnet)))
    L[6] = #last > 0 and ("Last races: " .. table.concat(last, ", ")) or "Last races: none yet"
    L[7] = "|cff888888Stop when 3 or fewer of 30 baits draw a dump, or under 40% of races are won.|r"
    L[8] = "|cff888888Real net = units at resale (97% of usual, minus 5% cut) - price paid - bait losses.|r"
    SN.statC = { t = now, L = L }
    return L
  end

  function SN.Fill()
    local c, h = SN.Cfg(), SN.Focus()
    if not SN.laidOut then local okL, eL = pcall(SN.Layout); SN.laidOut = true; if not okL then Log("snipe layout error: " .. tostring(eL)) end end
    if SN.statT and SN.Cfg().uiAdv ~= true then local okS, L = pcall(SN.Stats); for i = 1, 8 do SN.statT[i]:SetText(okS and L[i] or (i == 1 and ("stats error: " .. tostring(L)) or "")) end end
    if SN.mktTxt then local okT, t = pcall(SN.FlowText); SN.mktTxt:SetText(okT and t or "") end
    if SN.UpdateBait then pcall(SN.UpdateBait) end
    if SN.UpdateLadder then pcall(SN.UpdateLadder) end
    for i, x in ipairs(SN.HERBS) do
      local b = tabs[i]
      if x.id == h.id then b:LockHighlight() else b:UnlockHighlight() end
      local need = SN.Need(x)
      b:SetText((x.id == h.id and "|cffffffff" or "") .. ItemName(x.id) .. (need == 0 and " |cff33ff33done|r" or ""))
    end
    for _, show in ipairs(boxes) do show() end
    local base, npts, fell = SN.Baseline(h.id)
    local lim, cap = SN.Limit(h), SN.Cap(h)
    if lim then
      buyAt:SetText(("Buying at |cff33ff33%s|r or less"):format(G(lim)))
      local capped = base and math.floor(base * (1 - c.disc)) > cap
      why:SetText(("Usual price %s (median of the last %s). %s"):format(G(base), fell and "24 h, 60-min window still filling" or (math.floor(c.win / 60) .. " min"),
        capped and ("Your ceiling %s is lower, so it sets the price."):format(G(cap))
               or ("%d%% under that, ceiling %s."):format(math.floor(c.disc * 100 + 0.5), G(cap))))
    else
      buyAt:SetText("|cff888888Learning the usual price...|r")
      why:SetText(("%d of %d prices seen in the last %d min; it starts buying once it has them over 5 min."):format(npts or 0, MINPTS, math.floor(c.win / 60)))
    end
    local held, need = ns.WT.Held(h.id), SN.Need(h)
    local p = DB.snipePaid and DB.snipePaid[h.id]
    hold:SetText(("You have %d of %d%s.%s"):format(held, SN.Target(h), need > 0 and (" |cffffd100(need " .. need .. ")|r") or " |cff33ff33(done)|r",
      (p and p.q > 0) and ("  Bought so far: %d at %s average."):format(p.q, G(p.c / p.q)) or ""))
    -- price list
    local s = ns.searchCache and ns.searchCache[h.id]
    local rows = (s and s.rows and not s.pending) and s.rows or {}
    local a = s and s.time and (GetTime() - s.time)
    age:SetText(a and (("searched %.1f s ago"):format(a)) or "not searched yet")
    local cum, shown, baitLimit = 0, 0, nil
    -- a level of 1-2 units sitting under the real stock is likely bait
    local first, depthSeen = nil, 0
    for _, r in ipairs(rows) do depthSeen = depthSeen + Others(r); if depthSeen >= h.depth then first = r.unit break end end
    for _, r in ipairs(rows) do
      if shown >= NL then break end
      shown = shown + 1
      local L = lad[shown]
      local others, own = Others(r), (r.own or 0)
      cum = cum + others
      local cheap = lim and r.unit <= lim and others > 0
      local col = cheap and "|cff33ff33" or (others == 0 and "|cff888888" or "|cffffffff")
      L.p:SetText(col .. G(r.unit) .. "|r")
      L.q:SetText(col .. (others > 0 and others or "") .. "|r")
      L.c:SetText(col .. cum .. "|r")
      local note = ""
      if own > 0 then note = ("|cff66ccffyours: %d|r"):format(own)
      elseif cheap then note = "|cff33ff33buyable|r"
      elseif first and r.unit < first and others <= 2 then
        local who = ns.Who and ns.Who(r)
        note = "|cffff9900bait?|r" .. (who and (" |cffffcc66" .. who .. "|r") or "")
        if ns.LogBait then ns.LogBait(h.id, r.unit, others, who) end
      end
      L.n:SetText(note)
    end
    for i = shown + 1, NL do lad[i].p:SetText(""); lad[i].q:SetText(""); lad[i].c:SetText(""); lad[i].n:SetText("") end
    if shown == 0 then lad[1].p:SetText("|cff888888(no search yet)|r") end
  end
  f:HookScript("OnShow", function() pcall(SN.Fill) end)
end

---------------------------------------------------------------- Gear window: upgrades on the AH for your character
-- Candidates come from the last full scan (every armor/weapon listing with its random-stat suffix) and your live
-- searches. Stats are read from the item tooltips (yours from what you wear), scored with the weights in Gear.lua,
-- and compared slot by slot. Cost after resale = buyout minus what a vendor pays when you replace it later
-- (bought gear binds when you wear it, so the AH can't take it back). Each Buy press buys ONE listing.
do
  table.insert(ORDER, "gear")
  WIN_NAME.gear = "Gear"
  DEFAULT_POS.gear = { "CENTER", "CENTER", 0, 120 }
  local COLS = {
    { k = "name", x = 26, w = 196, h = "Item" },
    { k = "rl", x = 224, w = 26, j = "RIGHT", h = "Lvl" },
    { k = "buy", x = 254, w = 54, j = "RIGHT", h = "Buy" },
    { k = "net", x = 310, w = 54, j = "RIGHT", h = "After resale" },
    { k = "gain", x = 366, w = 64, j = "RIGHT", h = "Better by" },
    { k = "per", x = 432, w = 50, j = "RIGHT", h = "per 1s" },
    { k = "stats", x = 486, w = 168, h = "Stats" },
  }
  local SLOT_OF = {
    INVTYPE_HEAD = { 1 }, INVTYPE_NECK = { 2 }, INVTYPE_SHOULDER = { 3 }, INVTYPE_CHEST = { 5 }, INVTYPE_ROBE = { 5 },
    INVTYPE_WAIST = { 6 }, INVTYPE_LEGS = { 7 }, INVTYPE_FEET = { 8 }, INVTYPE_WRIST = { 9 }, INVTYPE_HAND = { 10 },
    INVTYPE_FINGER = { 11, 12 }, INVTYPE_TRINKET = { 13, 14 }, INVTYPE_CLOAK = { 15 },
    INVTYPE_WEAPON = { 16 }, INVTYPE_WEAPONMAINHAND = { 16 }, INVTYPE_2HWEAPON = { 16 },
    INVTYPE_WEAPONOFFHAND = { 17 }, INVTYPE_HOLDABLE = { 17 }, INVTYPE_SHIELD = { 17 },
    INVTYPE_RANGED = { 18 }, INVTYPE_RANGEDRIGHT = { 18 }, INVTYPE_THROWN = { 18 },
  }
  local SLOT_NAME = { [1] = "Head", [2] = "Neck", [3] = "Shoulders", [5] = "Chest", [6] = "Waist", [7] = "Legs", [8] = "Feet",
    [9] = "Wrist", [10] = "Hands", [11] = "Rings", [13] = "Trinkets", [15] = "Back", [16] = "Weapon", [17] = "Off-hand", [18] = "Ranged / wand" }
  local SLOT_ORDER = { 18, 16, 17, 1, 2, 3, 15, 5, 9, 10, 6, 7, 8, 11, 13 }
  local function GD() return ForeverPlan_Gear or {} end
  -- item type without waiting for the item cache; this client has no global GetItemInfoInstant
  local function Instant(id)
    local f = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
    if f then
      local ok, iid, typ, sub, loc, icon, classID, subID = pcall(f, id)
      if ok and iid then return iid, typ, sub, loc, icon, classID, subID end
    end
    local name, _, _, _, _, _, _, _, loc, icon, _, classID, subID = ItemInfo(id)
    if name then return id, nil, nil, loc, icon, classID, subID end
  end
  local function Class() local _, c = UnitClass("player"); return c or "PRIEST" end
  local function GR()
    local r = { ahead = 3, perSlot = 3, minQuality = 2, maxPrice = 100000, minGain = 0.5 }
    for k, v in pairs(GD().rules or {}) do r[k] = v end
    return r
  end
  local function Weights() return (GD().weights or {})[Class()] or (GD().weights or {}).PRIEST or {} end
  local function Usable(classID, sub)
    local u = (GD().usable or {})[Class()]
    if not u then return true end
    local list = classID == 4 and u.armor or (classID == 2 and u.weapon) or nil
    if not list then return false end
    for _, s in ipairs(list) do if s == sub then return true end end
    return false
  end

  -- stats from tooltip lines (works for random suffixes and "Equip:" bonuses)
  -- attribute lines and every wording of spell power / healing / school damage (Classic, TBC-style, Forever);
  -- one stat per line (first match wins) so nothing is counted twice
  local ATTR = { { "^%+(%d+) Intellect", "int" }, { "^%+(%d+) Spirit", "spi" }, { "^%+(%d+) Stamina", "sta" },
                 { "^%+(%d+) Agility", "agi" }, { "^%+(%d+) Strength", "str" }, { "^(%d+) Armor", "armor" },
                 { "%(([%d%.]+) damage per second%)", "dps" }, { "^Requires Level (%d+)", "rl" },
                 { "[Rr]estores (%d+) mana per 5 sec", "mp5" }, { "(%d+) [Mm]ana [Pp]er 5", "mp5" },
                 { "critical strike with spells by (%d+)%%", "spellcrit" } }
  local SCHOOLS = { shadow = "shadow", holy = "holy", fire = "fire", frost = "frost", arcane = "arcane", nature = "nature" }
  local function Add(s, k, v) v = tonumber(v); if v and v > 0 then s[k] = (s[k] or 0) + v end end
  local function MagicLine(t, s)
    local l = t:lower()
    -- "healing done by up to 48 and damage done by up to 16 for all magical spells": the shared part is spell power,
    -- the rest is healing only
    local h, d = l:match("healing done by up to (%d+) and damage done by up to (%d+)")
    if h then
      h, d = tonumber(h), tonumber(d)
      local both = math.min(h, d)
      Add(s, "sp", both); Add(s, "heal", h - both); Add(s, "spelldmg", d - both); return true
    end
    local school, v = l:match("damage done by (%a+) spells and effects by up to (%d+)")
    if not school then v, school = l:match("%+(%d+) (%a+) spell damage") end
    if not school then v, school = l:match("%+(%d+) (%a+) damage") end
    if school and SCHOOLS[school] then Add(s, SCHOOLS[school], v); return true end
    v = l:match("damage and healing done by magical spells and effects by up to (%d+)") or l:match("spell power by (%d+)")
        or l:match("%+(%d+) spell power") or l:match("^equip: (%d+) spell power")
    if v then Add(s, "sp", v); return true end
    v = l:match("healing done by spells and effects by up to (%d+)") or l:match("healing done by up to (%d+)")
        or l:match("healing by up to (%d+)") or l:match("%+(%d+) spell healing") or l:match("%+(%d+) healing")
    if v then Add(s, "heal", v); return true end
    v = l:match("damage done by magical spells and effects by up to (%d+)") or l:match("damage done by up to (%d+)")
        or l:match("%+(%d+) spell ?damage") or l:match("spell damage by (%d+)")
    if v then Add(s, "spelldmg", v); return true end
  end
  local SELL_LINE = Enum and Enum.TooltipDataLineType and Enum.TooltipDataLineType.SellPrice
  local function ParseLines(lines)
    local s = { raw = {} }
    for _, line in ipairs(lines or {}) do
      if line.price and (line.type == SELL_LINE or (line.leftText and line.leftText:find("Sell Price"))) then s.sellp = line.price end
      local t = line.leftText
      if t then
        s.raw[#s.raw + 1] = t
        local done = false
        for _, p in ipairs(ATTR) do
          local v = t:match(p[1])
          if v then Add(s, p[2], v); done = true; break end
        end
        if not done then MagicLine(t, s) end
        if t:find("Random enchantment") or t:find("<Random") then s.random = true end
        local rp, rn = t:match("^Requires ([%a' ]+) %((%d+)%)$")
        if rp and rp ~= "Level" then s.reqProf, s.reqSkill = rp, tonumber(rn) end
        local cl = t:match("^Classes: (.+)$")
        if cl then s.classes = cl end
        if t:match("^Requires .+ %- %a+$") then s.reqRep = t:match("^Requires (.+)$") end
      end
    end
    return s
  end
  local statCache = {}
  local function StatsOfLink(link)
    if statCache[link] then return statCache[link] end
    if not (C_TooltipInfo and C_TooltipInfo.GetHyperlink) then return nil end
    local ok, data = pcall(C_TooltipInfo.GetHyperlink, link)
    if not ok or not data or not data.lines then return nil end
    local s = ParseLines(data.lines)
    statCache[link] = s
    return s
  end
  local function StatsEquipped(slot)
    if not (C_TooltipInfo and C_TooltipInfo.GetInventoryItem) then return nil end
    local ok, data = pcall(C_TooltipInfo.GetInventoryItem, "player", slot)
    if not ok or not data or not data.lines then return nil end
    return ParseLines(data.lines)
  end
  do
  -- 0.62.3 /fp sets: the stats of every saved equipment set (Heal, SP, ...), item by item, with the set bonuses
  -- that set actually turns on. Saved to ForeverPlanDB.gearSets for analysis; a short total per set in chat.
  local function LinkAt(loc)
    if not loc or loc < 0 or loc == 0 then return nil end
    local player, bank, bags, slot, bag
    if EquipmentManager_GetLocationData then
      local okL, d = pcall(EquipmentManager_GetLocationData, loc)
      if okL and type(d) == "table" then player, bank, bags, slot, bag = d.isPlayer, d.isBank, d.isBags, d.slot, d.bag end
    end
    if slot == nil and EquipmentManager_UnpackLocation then
      local okU, a, b, c, d2, e, f = pcall(EquipmentManager_UnpackLocation, loc)
      if okU then
        if type(d2) == "boolean" then player, bank, bags, slot, bag = a, b, c, e, f   -- (player, bank, bags, void, slot, bag)
        else player, bank, bags, slot, bag = a, b, c, d2, e end
      end
    end
    if bags and bag and slot then return C_Container.GetContainerItemLink(bag, slot), "bags" end
    if bank and bag and slot then return C_Container.GetContainerItemLink(bag, slot), "bank" end
    if bank and slot then return GetInventoryItemLink("player", slot), "bank" end
    if player and slot then return GetInventoryItemLink("player", slot), "worn" end
  end
  local function BonusStats(text)
    local s = {}
    local t = text:gsub("^%(%d+%) ", ""):gsub("^Set: ", "")
    local done = false
    for _, p in ipairs(ATTR) do local v = t:match(p[1]); if v then Add(s, p[2], v); done = true; break end end
    if not done then MagicLine(t, s) end
    s.raw = nil
    return s
  end
  function ns.DumpSets()
    if not (C_EquipmentSet and C_EquipmentSet.GetEquipmentSetIDs) then P("equipment sets aren't available") return end
    DB.gearSets = {}
    local SKIP = { rl = true, dps = false }
    for _, sid in ipairs(C_EquipmentSet.GetEquipmentSetIDs() or {}) do
      local name = C_EquipmentSet.GetEquipmentSetInfo(sid)
      local locs = C_EquipmentSet.GetItemLocations(sid) or {}
      local out = { items = {}, total = {}, bonuses = {}, missing = {} }
      local setCount, setLines = {}, {}
      for slot = 1, 19 do
        local loc = locs[slot]
        if loc and loc ~= -1 and loc ~= 0 then
          local link, where = LinkAt(loc)
          if link then
            local okT, data = pcall(C_TooltipInfo.GetHyperlink, link)
            local lines = (okT and data and data.lines) or {}
            local keep, setName = {}, nil
            for _, ln in ipairs(lines) do
              local t = ln.leftText or ""
              local sn = t:match("^(.-) %(%d+/%d+%)$")
              if sn and not setName then setName = sn end
              local num, btxt = t:match("^%((%d+)%) Set: (.+)$")
              if num then setLines[setName or "?"] = setLines[setName or "?"] or {}; setLines[setName or "?"][btxt] = tonumber(num)
              elseif t:match("^Set: ") then
                setLines[setName or "?"] = setLines[setName or "?"] or {}
                local b = t:gsub("^Set: ", "")
                if setLines[setName or "?"][b] == nil then setLines[setName or "?"][b] = 0 end
              else keep[#keep + 1] = ln end
            end
            if setName then setCount[setName] = (setCount[setName] or 0) + 1 end
            local st = ParseLines(keep)
            local item = { slot = slot, link = link, where = where, name = link:match("%[(.-)%]"), set = setName }
            for k, v in pairs(st) do if type(v) == "number" and not SKIP[k] then item[k] = v; out.total[k] = (out.total[k] or 0) + v end end
            out.items[#out.items + 1] = item
          else out.missing[#out.missing + 1] = slot end
        end
      end
      -- set bonuses this set turns on (thresholds read from the tooltips; an unnumbered line = on now)
      for sn, list in pairs(setLines) do
        local have = setCount[sn] or 0
        for txt, need in pairs(list) do
          if need <= have then
            local bs = BonusStats(txt)
            out.bonuses[#out.bonuses + 1] = ("%s (%d): %s"):format(sn, have, txt)
            for k, v in pairs(bs) do if type(v) == "number" then out.total[k] = (out.total[k] or 0) + v end end
          end
        end
      end
      DB.gearSets[name] = out
      local t = out.total
      P(("set %s: heal %d (incl. %d both), spell damage %d (+%d shadow), Int %d, Spi %d, Sta %d, mp5 %d, crit %s%%%s"):format(name,
        (t.heal or 0) + (t.sp or 0), t.sp or 0, (t.spelldmg or 0) + (t.sp or 0), t.shadow or 0, t.int or 0, t.spi or 0, t.sta or 0, t.mp5 or 0,
        tostring(t.spellcrit or 0), #out.missing > 0 and (" |cffff8800(%d items not found: in the bank?)|r"):format(#out.missing) or ""))
    end
    P("saved for analysis (written to disk on /reload)")
  end
  end
  -- vendor price of an item: what a vendor actually paid you for it (recorded on every vendor sale) wins,
  -- then the tooltip's "Sell Price", then the item info, then the addon's saved item data; nil = not known yet
  local function VendorPrice(id, s, link)
    local m = DB.items[id]
    if m and m.sv and m.sv > 0 then return m.sv, "paid" end
    if s and s.sellp then return s.sellp, "tooltip" end
    local sell = select(11, ItemInfo(link or id))
    if sell and sell > 0 then return sell, "item" end
    if m and m.s and m.s > 0 then return m.s, "saved" end
    if sell == 0 or (m and m.s == 0) then return 0, "none" end   -- really can't be sold
    if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    return nil
  end
  -- tooltip requirements you can't meet: a profession skill you lack, another class, a reputation
  local function CantWear(s)
    if s.reqProf then
      local sk = CharDB().skills and CharDB().skills[s.reqProf]
      if not sk or (sk[1] or 0) < (s.reqSkill or 0) then return "needs " .. s.reqProf .. " " .. (s.reqSkill or "") end
    end
    if s.classes then
      local cname = UnitClass("player")
      if cname and not s.classes:find(cname, 1, true) then return "class: " .. s.classes end
    end
    if s.reqRep then return "needs " .. s.reqRep end
  end
  -- record what a vendor really pays for anything you sell by right-click (not only the addon's own sales)
  pcall(function()
    hooksecurefunc(C_Container, "UseContainerItem", function(bag, slot)
      if not ns.merchantOpen or ns.pendingSale then return end
      local info = C_Container.GetContainerItemInfo(bag, slot)
      if info and info.itemID then ns.pendingSale = { id = info.itemID, n = info.stackCount or 1, money = GetMoney(), t = GetTime() } end
    end)
  end)
  local function Score(s, slot)
    if not s then return 0 end
    local w = Weights()
    local v = 0
    for k, x in pairs(s) do
      if k == "dps" then v = v + x * ((slot == 18) and (w.wanddps or 0) or (w.meleedps or 0))
      elseif type(x) == "number" and k ~= "rl" and k ~= "sellp" and k ~= "reqSkill" and w[k] then v = v + x * w[k] end
    end
    return v
  end
  local function StatText(s)
    local order = { "dps", "sp", "spelldmg", "shadow", "holy", "heal", "int", "spi", "sta", "mp5", "spellcrit", "agi", "str" }
    local short = { dps = "dps", sp = "SP", spelldmg = "dmg", shadow = "shadow", holy = "holy", heal = "heal", int = "Int", spi = "Spi", sta = "Sta", mp5 = "mp5", spellcrit = "crit%", agi = "Agi", str = "Str" }
    local t = {}
    for _, k in ipairs(order) do if s and s[k] then t[#t + 1] = (k == "dps" and ("%.1f"):format(s[k]) or ("+" .. s[k])) .. " " .. short[k] end end
    return table.concat(t, " ")
  end
  -- link without the per-auction unique id and level fields, so equal items compare equal
  local function LinkKey(link)
    local s = link and link:match("item:([%-%d:]+)")
    if not s then return link end
    local f = {}
    for v in (s .. ":"):gmatch("([^:]*):") do f[#f + 1] = v end
    f[8], f[9], f[10] = "", "", ""   -- uniqueID, linkLevel, specID
    return table.concat(f, ":")
  end
  ns.GearLinkKey = LinkKey

  -- called from the full-scan reader: cheapest listing per item+suffix for armor and weapons
  function ns.GearNote(i, itemID, quality, count, buyout, cache)
    if not itemID or not buyout or buyout <= 0 or (quality or 0) < 2 then return end
    local ci = cache[itemID]
    if ci == nil then
      local iid, _, _, loc, _, classID = Instant(itemID)
      if not iid then ci = true   -- item not in the client cache yet: keep it, the list filters it later
      else ci = (classID == 2 or classID == 4) and SLOT_OF[loc or ""] and true or false end
      cache[itemID] = ci
    end
    if not ci then return end
    local link = C_AuctionHouse.GetReplicateItemLink and C_AuctionHouse.GetReplicateItemLink(i)
    if not link then return end
    local key = LinkKey(link)
    local g = cache.__out
    local e = g[key]
    local unit = buyout / math.max(1, count or 1)
    if not e then g[key] = { id = itemID, link = link, p = unit, n = 1 }
    else e.n = e.n + 1; if unit < e.p then e.p, e.link = unit, link end end
  end

  local current, curT = nil, 0
  local function Current()
    if current and GetTime() - curT < 5 then return current end
    local c = {}
    for slot = 1, 18 do
      local link = GetInventoryItemLink("player", slot)
      local s = link and (StatsOfLink(link) or StatsEquipped(slot)) or nil
      local eid = link and tonumber(link:match("item:(%d+)"))
      c[slot] = { link = link, s = s, score = Score(s, slot), name = link and (link:match("%[(.-)%]")) or nil,
                  vend = eid and VendorPrice(eid, s, link) or 0 }
    end
    current, curT = c, GetTime()
    return c
  end
  -- /fp gearcheck: what the addon reads from your main hand (and every other worn item's score)
  function ns.GearCheck()
    current = nil
    local c = Current()
    local mh = c[16]
    if mh.link then
      P(("main hand %s: score %.1f"):format(mh.link, mh.score))
      for _, t in ipairs(mh.s and mh.s.raw or {}) do P("  | " .. t) end
      P("  read: " .. (StatText(mh.s) ~= "" and StatText(mh.s) or "nothing"))
    end
    for slot = 1, 18 do
      local x = c[slot]
      if x.link and slot ~= 16 then P(("  %s: %s %.1f  %s"):format(SLOT_NAME[slot] or slot, x.name or "?", x.score, StatText(x.s))) end
    end
  end
  -- what an item in `slot` would gain over what you wear (rings/trinkets: vs the weaker one; 2H: vs main+off hand)
  local function Gain(slot, loc, sc)
    local c = Current()
    if slot == 11 or slot == 13 then
      local a, b = c[slot], c[slot + 1]
      local weak = (a.score <= b.score) and a or b
      return sc - weak.score, weak
    end
    if loc == "INVTYPE_2HWEAPON" then return sc - c[16].score - c[17].score, c[16] end
    if slot == 17 then
      local mh = c[16].link and select(9, ItemInfo(c[16].link))
      if mh == "INVTYPE_2HWEAPON" then return nil, c[17], "needs a one-hand weapon" end
    end
    return sc - c[slot].score, c[slot]
  end

  -- all candidates (from the scan and fresh searches), scored; worked through in small batches
  local cand, building = {}, nil
  -- the newest full scan: its gear capture (every random-stat variant) when it has one, else its items by ID
  -- (fixed-stat items only: a random "of the ..." item shows its stats only per listing)
  local function Source()
    local g = DB.gearScan
    local sc = DB.scans and DB.scans[AHKey()]
    if g and g.items and (not sc or (g.time or 0) >= (sc.time or 0) - 60) then return g, "gear" end
    if not sc or not sc.items then return g, g and "gear" or nil end
    local items, n = {}, 0
    local stride = sc.stride or 4
    for id, e in pairs(sc.items) do
      if (e.q or 2) >= 2 then
        local _, _, _, loc, _, classID = Instant(id)
        if (classID == 2 or classID == 4) and SLOT_OF[loc or ""] then
          local lo, cnt = nil, 0
          for j = 1, #e.a, stride do
            local c, b = e.a[j], e.a[j + 1]
            if b and b > 0 then cnt = cnt + 1; local u = b / math.max(1, c); if not lo or u < lo then lo = u end end
          end
          if lo then items["id:" .. id] = { id = id, link = "item:" .. id, p = lo, n = cnt, base = true }; n = n + cnt end
        end
      end
    end
    return { time = sc.time, n = n, items = items, byId = true }, "scan"
  end
  local function Build()
    local g, src = Source()
    ns.gearSrc = src and { kind = src, time = g.time, n = g.n } or nil
    if not g or not g.items then return end
    local lvl = UnitLevel("player") or 1
    local R = GR()
    local keys = {}
    for k in pairs(g.items) do keys[#keys + 1] = k end
    -- live search rows with links override scan prices
    local live, searched, liveId = {}, {}, {}
    DB.gearGone = DB.gearGone or {}
    for k, t in pairs(DB.gearGone) do if t < (g.time or 0) then DB.gearGone[k] = nil end end   -- a newer full scan decides again
    for id, s in pairs(ns.searchCache or {}) do
      if s.kind == "item" and s.rows and not s.pending and GetTime() - (s.time or 0) < 600 then
        searched[id] = true
        for _, r in ipairs(s.rows) do
          if not r.mine and r.unit and (not liveId[id] or r.unit < liveId[id]) then liveId[id] = r.unit end
          if r.link and not r.mine then
            local k = LinkKey(r.link)
            if not live[k] or r.unit < live[k].p then live[k] = { id = id, link = r.link, p = r.unit, aid = r.auctionID, buyout = r.buyout } end
          end
        end
      end
    end
    building = { keys = keys, i = 0, out = {}, live = live, searched = searched, liveId = liveId, lvl = lvl, R = R, gone = 0 }
    local step
    local function inner()
      local b = building
      if not b then return end
      local n = 0
      while b.i < #b.keys and n < 150 do
        b.i = b.i + 1; n = n + 1
        local k = b.keys[b.i]
        local e = g.items[k]
        -- a fresh search that no longer shows this item (or this exact variant) means it sold: drop it, the next one moves up
        if b.searched[e.id] and not (e.base and b.liveId[e.id] or b.live[k]) then DB.gearGone[k] = time() end
        if DB.gearGone[k] then b.gone = b.gone + 1; e = nil end
        local _, _, _, loc, _, classID, sub
        if e then _, _, _, loc, _, classID, sub = Instant(e.id) end
        local slots = SLOT_OF[loc or ""]
        local quality, reqLevel
        if e then _, _, quality, _, reqLevel = ItemInfo(e.id) end
        if e and slots and Usable(classID, sub) and (quality or 2) >= b.R.minQuality and (not reqLevel or reqLevel <= b.lvl + b.R.ahead) then
          local lv = b.live[k]
          local link = (lv and lv.link) or e.link
          local s = StatsOfLink(link)
          if s and s.random then b.random = (b.random or 0) + 1 end
          local cant = s and CantWear(s)
          if cant then b.cant = (b.cant or 0) + 1 end
          if s and not s.random and not cant then
            local rl = s.rl or reqLevel or 1
            if rl <= b.lvl + b.R.ahead then
              local price = (lv and lv.p) or (e.base and b.liveId[e.id]) or e.p
              if price <= b.R.maxPrice then
                local slot = slots[1]
                local sc = Score(s, slot)
                local gain, vs, why = Gain(slot, loc, sc)
                if gain and gain >= b.R.minGain then
                  local sell, vsrc = VendorPrice(e.id, s, link)
                  if not sell then b.unknownSell = (b.unknownSell or 0) + 1 end
                  local net = math.max(1, price - (sell or 0))
                  b.out[#b.out + 1] = { key = k, id = e.id, link = link, base = e.base, slot = slot, loc = loc, s = s, score = sc, gain = gain, vs = vs,
                    pct = (vs and vs.score > 0) and (gain / vs.score) or nil, price = price, sell = sell or 0, sellKnown = sell ~= nil, vsrc = vsrc, net = net,
                    perS = gain / (net / 100), rl = rl, live = lv, n = e.n }
                end
              end
            end
          end
        end
      end
      if b.i < #b.keys then C_Timer.After(0.05, step)
      else
        cand = b.out; ns.gearRandom = b.random or 0; ns.gearCant = b.cant or 0; ns.gearGoneN = b.gone; building = nil; ns.gearBuilt = time(); ns.Refresh()
        if ns.gearAfterBuild then local f = ns.gearAfterBuild; ns.gearAfterBuild = nil; f() end
        if (b.unknownSell or 0) > 0 and not ns.gearRetried then ns.gearRetried = true; C_Timer.After(3, function() current = nil; Build() end)
        else ns.gearRetried = nil end
      end
    end
    step = function()
      local ok, err = pcall(inner)
      if not ok then building = nil; Log("gear build error: " .. tostring(err)); P("|cffff5555gear list error:|r " .. tostring(err)); ns.Refresh() end
    end
    step()
  end
  ns.GearBuild = Build

  -- ranked by how much better the item is (not by price): the strongest first; a near-copy of an item already shown
  -- (same item, within 5% of its gain) is skipped so the slot shows real alternatives. Price only breaks ties.
  local function Grouped()
    local by = {}
    for _, c in ipairs(cand) do
      if not c.gone then
        local sl = c.slot
        by[sl] = by[sl] or {}
        table.insert(by[sl], c)
      end
    end
    local out = {}
    for _, sl in ipairs(SLOT_ORDER) do
      local l = by[sl]
      if l then
        table.sort(l, function(a, b)
          if math.abs(a.gain - b.gain) > 0.05 * math.max(a.gain, b.gain, 1) then return a.gain > b.gain end
          return a.price < b.price
        end)
        local keep = {}
        for _, c in ipairs(l) do
          local dup = false
          for _, k in ipairs(keep) do
            local same = (k.id == c.id) or (k.link and c.link and k.link:match("%[(.-)%]") == c.link:match("%[(.-)%]"))
                         or StatText(k.s) == StatText(c.s)
            if same and math.abs(k.gain - c.gain) <= 0.05 * math.max(k.gain, 1) then dup = true; break end
          end
          if not dup then keep[#keep + 1] = c end
          if #keep >= GR().perSlot then break end
        end
        out[#out + 1] = { slot = sl, list = keep, total = #l }
      end
    end
    return out
  end

  -- buy: needs a live search of that item; then one press = PlaceBid on the matching listing
  local function BuyDecision(c)
    local s = ns.searchCache and ns.searchCache[c.id]
    if not (s and s.rows and not s.pending and GetTime() - (s.time or 0) < 120) then
      return { label = "Search", run = function() DoSearch(c.id) end }
    end
    local best
    for _, r in ipairs(s.rows) do
      if not r.mine and (c.base or (r.link and LinkKey(r.link) == c.key)) and (not best or r.buyout < best.buyout) then best = r end
    end
    if not best then
      if not c.gone then
        c.gone = true; DB.gearGone = DB.gearGone or {}; DB.gearGone[c.key] = time()
        Log(("gear: %d gone, next candidate moves up"):format(c.id))
        C_Timer.After(0.1, function() if not building then Build() end end)
      end
      return { label = "gone" }
    end
    if best.buyout > c.price * 1.15 then return { label = "dearer", tip = ("Now %s: press Search shown items to re-rank"):format(money(best.buyout)) } end
    return { label = "Buy " .. money(best.buyout), run = function()
      s.stale = true
      ns.lastBid = { st = {}, id = c.id, qty = 1, t = GetTime() }
      if call(C_AuctionHouse.PlaceBid, best.auctionID, best.buyout) then
        Log(("gear buy %d %s"):format(c.id, money(best.buyout))); P("bought " .. (c.link or ItemName(c.id)) .. ": equip it from your mailbox/bags")
        c.gone = true; DB.gearGone = DB.gearGone or {}; DB.gearGone[c.key] = time()
        C_Timer.After(0.5, function() if not building then Build() end end)
      end
    end }
  end

  local function Row(w, i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, w.content)
    r:SetSize(720, 22); r:SetPoint("TOPLEFT", 0, -(i - 1) * 23); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(20, 20); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r.head = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); r.head:SetPoint("LEFT", 6, 0); r.head:SetWidth(700); r.head:SetJustifyH("LEFT"); NoWrap(r.head)
    r.btn = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.btn:SetSize(60, 20); r.btn:SetPoint("LEFT", 656, 0)
    r.btn:SetScript("OnClick", function()
      if not r.dec or not r.dec.run then return end
      ns.actWin = "gear"; r.dec.run(); ns.Refresh(); C_Timer.After(0.3, ns.Refresh)
    end)
    local function tip()
      local c = r.c
      GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
      if not c then return end
      if c.link then GameTooltip:SetHyperlink(c.link) end
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine(("Score %.1f vs %.1f now (%s): +%.1f%s"):format(c.score, c.vs and c.vs.score or 0, c.vs and c.vs.name or "empty", c.gain,
        c.pct and (" (+%d%%)"):format(math.floor(c.pct * 100 + 0.5)) or ""), 0.6, 1, 0.6, true)
      local SRC = { paid = "what a vendor paid you", tooltip = "the item's tooltip", item = "the item info", saved = "saved item data", none = "can't be sold to a vendor" }
      if c.sellKnown then
        GameTooltip:AddLine(("Buy %s; a vendor pays %s when you replace it (%s), so it really costs %s."):format(
          money(c.price), money(c.sell), SRC[c.vsrc] or "?", money(c.net)), 0.9, 0.9, 0.9, true)
      else
        GameTooltip:AddLine(("Buy %s. Vendor price not loaded yet: press Rebuild in a moment."):format(money(c.price)), 1, 0.6, 0.3, true)
      end
      GameTooltip:AddLine(("Listed %d time%s on the last scan%s. Once you wear it, it's bound to you: the AH can't take it back, only a vendor."):format(
        c.n or 1, (c.n or 1) == 1 and "" or "s", c.live and ", price from a live search" or ""), 0.7, 0.7, 0.7, true)
      if c.vs and c.vs.vend and c.vs.vend > 0 then GameTooltip:AddLine(("Your current one sells to a vendor for %s."):format(money(c.vs.vend)), 0.8, 0.8, 0.8) end
      if c.rl > (UnitLevel("player") or 1) then GameTooltip:AddLine(("Wearable at level %d."):format(c.rl), 1, 0.8, 0.3) end
      GameTooltip:AddLine("Weights: Gear.lua (per class). Score = sum of stat x weight.", 0.6, 0.6, 0.6)
      GameTooltip:Show()
    end
    r:SetScript("OnEnter", tip); r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    r.btn:SetScript("OnEnter", tip); r.btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end

  function ns.FillGearList(w)
    local k = 0
    local lvl = UnitLevel("player") or 1
    for _, g in ipairs(Grouped()) do
      k = k + 1
      local r = Row(w, k)
      local cur = Current()[g.slot]
      local cur2 = (g.slot == 11 or g.slot == 13) and Current()[g.slot + 1] or nil
      r.c, r.dec = nil, nil
      for _, c in ipairs(COLS) do r[c.k]:SetText("") end
      r.icon:Hide(); r.btn:Hide(); r.head:Show()
      local function NowText(c) return c.name and ("%s (%.0f: %s)"):format(c.name, c.score, StatText(c.s) ~= "" and StatText(c.s) or "no stats read") or "empty" end
      local now = NowText(cur)
      if cur2 then now = now .. " + " .. NowText(cur2) end
      r.head:SetText(("|cffffd100%s|r  now: %s  |cff888888- %d upgrade%s listed|r"):format(SLOT_NAME[g.slot] or g.slot, now, g.total, g.total == 1 and "" or "s"))
      r.bg:SetColorTexture(0.25, 0.2, 0.05, 0.35)
      r:Show()
      for _, c in ipairs(g.list) do
        k = k + 1
        local rr = Row(w, k)
        rr.c = c
        rr.head:Hide(); rr.icon:Show(); rr.icon:SetTexture(Icon(c.id))
        local nm = (c.link and c.link:match("%[(.-)%]")) or ItemName(c.id)
        rr.name:SetText(nm)
        rr.rl:SetText(c.rl > lvl and ("|cffffaa00" .. c.rl .. "|r") or tostring(c.rl))
        rr.buy:SetText(money(math.floor(c.price)))
        rr.net:SetText(c.sellKnown and money(math.floor(c.net)) or "|cff888888?|r")
        rr.gain:SetText(("+%.1f%s"):format(c.gain, c.pct and (" |cff888888%d%%|r"):format(math.floor(c.pct * 100 + 0.5)) or ""))
        rr.per:SetText(("%.1f"):format(c.perS))
        rr.stats:SetText(StatText(c.s))
        local d = BuyDecision(c)
        rr.dec = d
        rr.btn:Show(); rr.btn:SetText(d.label or "-")
        if d.run and ns.ahOpen then rr.btn:Enable() else rr.btn:Disable() end
        rr.bg:SetColorTexture(0.1, 0.4, 0.1, c.rl <= lvl and 0.12 or 0)
        rr:Show()
      end
    end
    for j = k + 1, #w.rows do w.rows[j]:Hide() end
    w.content:SetHeight(math.max(10, k * 23))
  end

  local function GearDecide(st)
    if building then return { label = ("(scoring %d/%d)"):format(building.i, #building.keys), text = "Reading item stats..." } end
    local sc = DB.scans and DB.scans[AHKey()]
    if not DB.gearScan and not sc then
      return { label = "(needs a full scan)", text = "Run a full AH scan (Deals window or /fp scan): the Gear list is built from it. Then press Rebuild." }
    end
    local gs = ns.gearSrc
    local srcText = gs and (gs.kind == "gear" and ("full scan of %s, every random-stat variant"):format(date("%d %b %H:%M", gs.time or 0))
      or ("full scan of %s, fixed-stat items only (%d random-stat items skipped: the next full scan captures them)"):format(date("%d %b %H:%M", gs.time or 0), ns.gearRandom or 0)) or "press Build list"
    local text = ("%d upgrades for a level %d %s (%d items skipped: profession, class or reputation you don't have). Source: %s. Sorted by how much better each item is; price only breaks ties (per 1s = gain per silver after resale, for reference)."):format(
      #cand, UnitLevel("player") or 0, Class():lower(), ns.gearCant or 0, srcText)
    return { label = ns.gearBuilt and "Rebuild" or "Build list", text = text, run = function() current = nil; Build() end }
  end

  local w = MakeWin("gear", function(st) return GearDecide(st) end, "ForeverPlanGearButton")
  local f = w.f
  f:SetSize(760, 400)
  if f.SetBackdropColor then f:SetBackdropColor(0.03, 0.05, 0.08, 0.9) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(44)
  for _, c in ipairs(COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanGearScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 82)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(720, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  w.skipBtn:Hide()
  local sb = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); sb:SetSize(140, 22); sb:SetPoint("LEFT", w.doBtn, "RIGHT", 4, 0); sb:SetText("Search shown items")
  sb:SetScript("OnClick", function()
    if not ns.ahOpen then P("open the AH first") return end
    if ns.pc then P("a price check is already running") return end
    local round = 0
    local function Unchecked()
      local ids, seen = {}, {}
      for _, g in ipairs(Grouped()) do for _, c in ipairs(g.list) do
        local sc = ns.searchCache and ns.searchCache[c.id]
        local fresh = sc and sc.rows and not sc.pending and GetTime() - (sc.time or 0) < 600
        if not seen[c.id] and (round == 0 or not fresh) then seen[c.id] = true; ids[#ids + 1] = c.id end
      end end
      return ids
    end
    local function Go()
      local ids = Unchecked()
      round = round + 1
      if #ids == 0 or round > 4 then if (ns.gearGoneN or 0) > 0 then P(("gear: %d sold listings dropped, list refilled"):format(ns.gearGoneN)) end return end
      ns.PriceCheck(function() current = nil; ns.gearAfterBuild = Go; Build() end, ids, "gear", 60)
    end
    Go()
  end)
end

---------------------------------------------------------------- Merchant's Favor window (was "Favor & Reputation"; writs live in the Writs window)
-- Every crate type with its cheapest fill, priced live (a fresh search, else the latest full scan): crates you
-- already hold first (they only need their fill), then crates to buy, cheapest Favor first. DEAL = at least 10%
-- cheaper per Favor than that crate's usual (Market.lua medians, else your price history) and under twice the cap,
-- or simply under the cap.
-- Prices refresh by themselves when the window is open at the AH (searches only read). Row buttons add lines to a
-- queue; the big button then buys them: one press = one AH action. Fills you own count at their sale value.
do
  local w = WIN.rep
  WIN_NAME.rep = "Merchant's Favor"
  local COLS = {
    { k = "name", x = 26, w = 148, h = "Crate" },
    { k = "fav", x = 176, w = 34, j = "RIGHT", h = "Favor" },
    { k = "crate", x = 212, w = 50, j = "RIGHT", h = "Crate" },
    { k = "fill", x = 268, w = 150, h = "Cheapest fill" },
    { k = "fillc", x = 420, w = 52, j = "RIGHT", h = "Fill" },
    { k = "per", x = 474, w = 52, j = "RIGHT", h = "per Favor" },
    { k = "usual", x = 528, w = 52, j = "RIGHT", h = "usual" },
    { k = "st", x = 584, w = 70, h = "" },
  }
  local function FP() return Policy().favor or {} end
  -- average unit price for `need` units: a search from the last 10 min, else the latest full scan
  local function Price(id, need)
    if not id then return end
    local sc = ns.searchCache and ns.searchCache[id]
    if sc and sc.rows and not sc.pending and GetTime() - (sc.time or 0) < 600 then
      local got, cost = 0, 0
      for _, r in ipairs(sc.rows) do
        if not r.mine and r.unit then
          local k = math.min(r.qty or 1, need - got)
          got, cost = got + k, cost + k * r.unit
          if got >= need then return cost / need, true end
        end
      end
      return nil, true   -- searched: not enough listed
    end
    return ScanLow(id, need), false
  end
  local function Usual(id)
    local mk = ForeverPlan_Market and ForeverPlan_Market.items and ForeverPlan_Market.items[id]
    if mk and mk.m then return mk.m end
    local h = DB.hist[AHKey()] and DB.hist[AHKey()][id]
    local v = {}
    for _, rec in ipairs(h or {}) do local _, mn = rec:match("^(%d+):(%d+):"); mn = tonumber(mn); if mn and mn > 0 then v[#v + 1] = mn end end
    if #v < 3 then return nil end
    table.sort(v)
    return v[math.ceil(#v / 2)]
  end
  local function CratesHeld()
    local t = {}
    for id, n in pairs(BagRange(0, BAG_LAST)) do
      local nm = ItemName(id)
      if nm and nm:find("^Waylaid Crate") then t[nm] = (t[nm] or 0) + n end
    end
    return t
  end
  local rowsCache, rowsT = nil, 0
  local function FavorRows()
    if rowsCache and GetTime() - rowsT < 2 then return rowsCache end
    nameIndex = nil
    local fp, held, out = FP(), CratesHeld(), {}
    local cap = fp.capPerFavor or 100
    -- crates the receipt run keeps EMPTY (and crates whose Favor is unconfirmed) are never queued from here
    local keep = {}
    local rp = ForeverPlan_Policy and ForeverPlan_Policy.receipts
    if rp and rp.on then for _, n in ipairs(rp.empties or {}) do keep[n] = true end end
    for _, def in ipairs(fp.crates or {}) do
      local cid = IdByName(def.crate)
      local best, bestUsual
      for _, b in ipairs(def.bundles or {}) do
        local iid = IdByName(b[1])
        local unit, live = Price(iid, b[2])
        if unit then
          local have = math.min(ItemCount(iid), b[2])
          local cost = have * unit * 0.95 + (b[2] - have) * unit
          if not best or cost < best.cost then best = { id = iid, qty = b[2], name = b[1], cost = cost, unit = unit, have = have, live = live } end
        end
        local u = iid and Usual(iid)
        if u and (not bestUsual or u * b[2] < bestUsual) then bestUsual = u * b[2] end
      end
      local cp, clive = Price(cid, 1)
      local cu = cid and Usual(cid)
      local short = def.crate:gsub("^Waylaid Crate: ", "")
      local fav = def.favor or 0
      local held_n = held[def.crate] or 0
      local hold = (keep[def.crate] and "kept empty for receipts") or (def.guess and "Favor unconfirmed") or nil
      local base = { def = def, cid = cid, short = short, fav = fav, silver = def.silver or 0, b = best, guess = def.guess, hold = hold }
      if held_n > 0 and best and not hold then
        local r = setmetatable({ owned = held_n, crateP = 0 }, { __index = base })
        r.per = (best.cost - r.silver) / fav
        r.usualPer = bestUsual and (bestUsual - r.silver) / fav
        r.status = "you have " .. held_n
        out[#out + 1] = r
      end
      local r = setmetatable({ owned = 0, crateP = cp, live = clive and best and best.live }, { __index = base })
      if cp and best then
        r.per = (cp + best.cost - r.silver) / fav
        r.usualPer = (cu and bestUsual) and (cu + bestUsual - r.silver) / fav
        r.deal = not hold and (r.per <= cap or (r.usualPer and r.per <= r.usualPer * 0.9 and r.per <= cap * 2)) or false
        r.status = hold or r.deal and "DEAL" or (r.usualPer and r.per > r.usualPer * 1.15) and "dear" or "ok"
      else
        r.status = cp and "no fill listed" or "no crate listed"
      end
      out[#out + 1] = r
    end
    table.sort(out, function(a, b)
      if (a.owned > 0) ~= (b.owned > 0) then return a.owned > 0 end
      if (a.per ~= nil) ~= (b.per ~= nil) then return a.per ~= nil end
      if a.per and b.per and a.per ~= b.per then return a.per < b.per end
      return a.short < b.short
    end)
    rowsCache, rowsT = out, GetTime()
    return out
  end
  ns.FavorRows = FavorRows

  -- queue lines for one row: n crates to buy (0 = only fill the ones you hold) + their fill
  local function Enqueue(st, r, n)
    if r.hold then P(("favor: %s not queued (%s)"):format(r.short, r.hold)); return end
    st.queue = st.queue or {}; st.sub = st.sub or {}; st.i = st.i or 1
    local crateIdx
    if n > 0 and r.cid then
      st.queue[#st.queue + 1] = { id = r.cid, qty = n, max = math.ceil((r.crateP or 0) * 1.15),
        why = ("Favor: %d crate(s) %s (%s per Favor)"):format(n, r.short, money(math.floor(r.per or 0))) }
      crateIdx = #st.queue
    end
    if r.b then
      st.queue[#st.queue + 1] = { id = r.b.id, qty = 0, max = math.ceil(r.b.unit * 1.15),
        why = ("Favor: fill %s with %d %s each"):format(r.short, r.b.qty, r.b.name),
        fill = { crateIdx = crateIdx, bundle = r.b.qty, owned = (n > 0) and 0 or r.owned } }
    end
    rowsCache = nil
    Log(("favor queue +%d %s"):format(n, r.short))
    ns.Refresh()
  end
  ns.FavorEnqueue = Enqueue

  local function SearchAll()
    if not ns.ahOpen or ns.pc then return end
    local ids, seen = {}, {}
    local function add(id) if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
    for _, def in ipairs(FP().crates or {}) do
      add(IdByName(def.crate))
      -- the two cheapest fills on the last scan (searching all 40+ would take minutes)
      local c = {}
      for _, b in ipairs(def.bundles or {}) do
        local iid = IdByName(b[1]); local p = iid and ScanLow(iid, b[2])
        if p then c[#c + 1] = { iid, p * b[2] } end
      end
      table.sort(c, function(x, y) return x[2] < y[2] end)
      for k = 1, math.min(2, #c) do add(c[k][1]) end
    end
    w.st.lastSearch = GetTime()
    ns.PriceCheck(function() rowsCache = nil; ns.Refresh() end, ids, "favor", 600)
  end

  local function FavorDecide(st)
    -- 0.43.2: receipts only while the reputation target is still open; at the target the AH side buys Favor
    -- crates (this window) and away from the AH the Rep key still fills and hands in at the camp
    if Policy().receipts and Policy().receipts.on then
      local rs = RepState()
      if not (ns.ahOpen and rs.repLeft == 0) then return RepRunDecide(st) end
    end
    local fp = FP()
    local have = CurrencyByName("Merchant's Favor") or 0
    local held, hn = CratesHeld(), 0
    for _, n in pairs(held) do hn = hn + n end
    local rows = FavorRows()
    local best
    for _, r in ipairs(rows) do if r.owned == 0 and r.per and (not best or r.per < best.per) then best = r end end
    local head = ("Favor %d of %d target. %d crate(s) in bags.%s"):format(have, fp.target or 0, hn,
      best and (" Cheapest now: %s, %s per Favor."):format(best.short, money(math.floor(best.per))) or "")
    if st.queue and st.queue[st.i or 1] then
      local d = RunQueue(st, head .. "\n")
      if not d.done then return d end
    end
    if st.queue and #st.queue > 0 then st.queue, st.i, st.sub = nil, 1, {} end
    local tail = "\nRows: +1 adds a crate and its fill to the queue; Fill queues the fill for crates you hold. Then press the button to buy."
    if not ns.ahOpen then return { label = "(open the AH)", text = head .. tail } end
    if ns.pc then return { label = "Searching...", text = head .. "\nRefreshing prices." } end
    return { label = "Search prices", text = head .. tail, run = SearchAll }
  end
  w.decide = FavorDecide

  local f = w.f
  f:SetSize(700, 330)
  if f.SetBackdropColor then f:SetBackdropColor(0.07, 0.03, 0.10, 0.9) end
  w.body:ClearAllPoints(); w.body:SetPoint("BOTTOMLEFT", 8, 34); w.body:SetPoint("RIGHT", -8, 0); w.body:SetHeight(62)
  for _, c in ipairs(COLS) do
    local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    h:SetPoint("TOPLEFT", 6 + c.x, -24); h:SetWidth(c.w); h:SetJustifyH(c.j or "LEFT"); h:SetText(c.h)
  end
  local sf = CreateFrame("ScrollFrame", "ForeverPlanFavorScroll", f, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", 6, -36); sf:SetPoint("BOTTOMRIGHT", -28, 100)
  local content = CreateFrame("Frame", nil, sf); content:SetSize(660, 10); sf:SetScrollChild(content)
  w.sf, w.content, w.rows = sf, content, {}
  local deals = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); deals:SetSize(110, 22); deals:SetPoint("LEFT", w.skipBtn, "RIGHT", 4, 0); deals:SetText("Queue deals")
  deals:SetScript("OnClick", function()
    local n = 0
    for _, r in ipairs(FavorRows()) do
      if r.owned > 0 and r.b then Enqueue(w.st, r, 0); n = n + 1
      elseif r.deal then Enqueue(w.st, r, 1); n = n + 1 end
    end
    if n == 0 then P("favor: no deals right now (and no crates to fill)") end
  end)
  local clr = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); clr:SetSize(60, 22); clr:SetPoint("LEFT", deals, "RIGHT", 4, 0); clr:SetText("Clear")
  clr:SetScript("OnClick", function() w.st.queue, w.st.i, w.st.sub = nil, 1, {}; ns.Refresh() end)
  -- 0.43.5: the Favor planner has its own window
  local mk = CreateFrame("Button", nil, f, "UIPanelButtonTemplate"); mk:SetSize(110, 18); mk:SetPoint("TOPRIGHT", -30, -3); mk:SetText("Favor planner")
  mk:SetScript("OnClick", function() ns.ShowWin("favplan", true) end)

  local function Row(i)
    local r = w.rows[i]
    if r then return r end
    r = CreateFrame("Frame", nil, content)
    r:SetSize(660, 20); r:SetPoint("TOPLEFT", 0, -(i - 1) * 21); r:EnableMouse(true)
    r.bg = r:CreateTexture(nil, "BACKGROUND"); r.bg:SetAllPoints()
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(18, 18); r.icon:SetPoint("LEFT", 2, 0)
    for _, c in ipairs(COLS) do
      local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      fs:SetPoint("LEFT", c.x, 0); fs:SetWidth(c.w); fs:SetJustifyH(c.j or "LEFT"); NoWrap(fs); r[c.k] = fs
    end
    r.btn = CreateFrame("Button", nil, r, "UIPanelButtonTemplate"); r.btn:SetSize(48, 18); r.btn:SetPoint("RIGHT", -2, 0)
    r.btn:SetScript("OnClick", function() if r.data then Enqueue(w.st, r.data, r.data.owned > 0 and 0 or 1) end end)
    r:SetScript("OnEnter", function(self)
      local d = self.data; if not d then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:AddLine(d.def.crate)
      GameTooltip:AddLine(("%d Favor%s + %s back on hand-in"):format(d.fav, d.guess and " (not confirmed)" or "", money(d.silver)), 1, 1, 1)
      if d.b then GameTooltip:AddLine(("Fill: %d %s at %s each%s"):format(d.b.qty, d.b.name, money(math.floor(d.b.unit)), d.b.have > 0 and (" (%d from your bags, valued at sale price)"):format(d.b.have) or ""), 1, 1, 1) end
      for _, b in ipairs(d.def.bundles or {}) do GameTooltip:AddLine(("  or %d %s"):format(b[2], b[1]), 0.7, 0.7, 0.7) end
      GameTooltip:AddLine(d.live and "Prices: live search" or "Prices: last full scan (press Search prices)", 0.6, 0.6, 0.6)
      GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    w.rows[i] = r
    return r
  end

  function ns.FillFavorList()
    if not f:IsShown() then return end
    -- refresh prices by themselves at the AH (reads only), at most every 10 minutes
    if ns.ahOpen and not ns.pc and not (w.st.queue and w.st.queue[w.st.i or 1]) and GetTime() - (w.st.lastSearch or -1e9) > 600 then
      w.st.lastSearch = GetTime()
      C_Timer.After(0.5, SearchAll)
    end
    local list = FavorRows()
    for i, d in ipairs(list) do
      local r = Row(i)
      r.data = d
      r.icon:SetTexture(Icon(d.cid or 0))
      r.name:SetText(d.short)
      r.fav:SetText(d.fav .. (d.guess and "?" or ""))
      r.crate:SetText(d.owned > 0 and "|cff888888owned|r" or (d.crateP and money(math.floor(d.crateP)) or "-"))
      r.fill:SetText(d.b and (("%d %s"):format(d.b.qty, d.b.name) .. (d.b.have > 0 and (" |cff88ff88(%d own)|r"):format(d.b.have) or "")) or "-")
      r.fillc:SetText(d.b and money(math.floor(d.b.cost)) or "-")
      r.per:SetText(d.per and money(math.max(0, math.floor(d.per))) or "-")
      r.usual:SetText(d.usualPer and ("|cff888888%s|r"):format(money(math.max(0, math.floor(d.usualPer)))) or "-")
      local col = d.owned > 0 and "|cff66ccff" or d.status == "DEAL" and "|cff33ff33" or d.status == "dear" and "|cffff6666" or "|cffcccccc"
      r.st:SetText(col .. d.status .. "|r")
      r.btn:SetText(d.owned > 0 and "Fill" or "+1")
      if (d.owned > 0 and d.b) or (d.per and d.cid) then r.btn:Show() else r.btn:Hide() end
      r.bg:SetColorTexture(d.owned > 0 and 0.1 or 0, d.status == "DEAL" and 0.3 or 0.1, d.owned > 0 and 0.35 or 0.1, (d.owned > 0 or d.status == "DEAL") and 0.18 or 0.05)
      r:Show()
    end
    for j = #list + 1, #w.rows do w.rows[j]:Hide() end
    content:SetHeight(math.max(10, #list * 21))
  end
end

-- Deals window: full AH scans are on demand now (button here, or /fp scan); /fp autoscan on brings back the auto-scan
do
  local sw = WIN.sweep
  if sw then
    local b = CreateFrame("Button", nil, sw.f, "UIPanelButtonTemplate"); b:SetSize(90, 22); b:SetPoint("LEFT", sw.skipBtn, "RIGHT", 4, 0); b:SetText("Full scan")
    b:SetScript("OnClick", function()
      if not ns.ahOpen then P("open the AH first") return end
      if ns.scanning then P("scan already running") return end
      if time() - (DB.lastFullScan or 0) < 900 then P(("last full scan %d min ago; the server allows one every 15 min"):format(math.floor((time() - (DB.lastFullScan or 0)) / 60))) return end
      Log("full scan on demand"); ns.StartScan()
    end)
  end
end
---------------------------------------------------------------- Market meter (0.52.0): what really trades, every few seconds
-- Each watched item is searched about every c.every seconds (round robin). Every new price ladder is compared with
-- the previous one (your own units left out):
--   SOLD      units gone from the cheap end: a buyer always takes the cheapest units first, so levels emptied from
--             the bottom up, plus the partly emptied level where the buyer stopped, are sales
--   CANCELLED units gone anywhere above that (a seller cancelling, or an auction running out)
--   LISTED    new units at any price
--   RELIST    a cancel and a new listing of the same quantity in the same step (an undercutter moving his stack)
-- Levels above the deepest price both ladders reached are skipped, so a partly loaded list isn't read as sales.
-- DB.meter.ev[id] keeps every step with something in it: "t|S p:q,..|L p:q,..|C p:q,..|R pa>pb:q,.." (7 days).
do
  local MT = { last = {}, lastT = {}, ev = {}, feed = {}, rot = 0, lastSearch = 0 }
  ns.MT = MT
  local gtB, epB
  local function Now() if not gtB then gtB, epB = GetTime(), time() end return epB + (GetTime() - gtB) end
  function MT.Cfg()
    DB.meter = DB.meter or {}
    local c = DB.meter
    c.ids = c.ids or { 279990, 279959 }   -- Alchemy Laboratory, Loom
    c.every = c.every or 3
    c.ev = c.ev or {}
    return c
  end
  local function Watched(id)
    for _, x in ipairs(MT.Cfg().ids) do if x == id then return true end end
    -- 0.54.8: the herb open in the Snipe window is always metered (its gauge needs the lots)
    local okF, h = pcall(function() return ns.SN and ns.SN.w and ns.SN.w.f:IsShown() and ns.SN.Focus() end)
    return okF and h and h.id == id or false
  end
  local function G(c) return ("%.2fg"):format((c or 0) / 10000) end
  function MT.Record(id, rows)
    if not DB or ns.ahNeutral or not Watched(id) or #rows == 0 then return end
    local now = Now()
    local cur, curMax = {}, 0
    for _, x in ipairs(rows) do
      local p = math.floor(x.unit or 0)
      local q = math.max(0, (x.qty or 0) - (x.own or 0))
      local c = cur[p] or { q = 0, who = nil }
      c.q = c.q + q
      if type(x.owners) == "table" and #x.owners == 1 and (x.own or 0) == 0 then c.who = tostring(x.owners[1]) end
      cur[p] = c
      if p > curMax then curMax = p end
    end
    local prev = MT.last[id]
    local gap = now - (MT.lastT[id] or 0)
    MT.last[id], MT.lastT[id] = cur, now
    MT.snap = MT.snap or {}; MT.snap[id] = { t = now, cur = cur }
    if not prev or gap > 20 then return end    -- first look, or too long since the last one to tell what happened
    local prevMax = 0
    for p in pairs(prev) do if p > prevMax then prevMax = p end end
    local lim = math.min(prevMax, curMax)
    local ps, seen = {}, {}
    for p in pairs(prev) do if p <= lim then ps[#ps + 1] = p; seen[p] = true end end
    for p in pairs(cur) do if p <= lim and not seen[p] then ps[#ps + 1] = p end end
    table.sort(ps)
    local S, L, C = {}, {}, {}
    local zone = true
    for _, p in ipairs(ps) do
      local a = prev[p] and prev[p].q or 0
      local b = cur[p] and cur[p].q or 0
      local d = a - b
      if a == 0 then
        if b > 0 then L[#L + 1] = { p = p, q = b, who = cur[p].who } end   -- a new price level: a listing; the zone goes on
      elseif zone then
        if d > 0 then S[#S + 1] = { p = p, q = d, full = (b == 0), who = prev[p].who } end
        if b > 0 then
          zone = false
          if d < 0 then L[#L + 1] = { p = p, q = -d, who = cur[p].who } end
        end
      else
        if d > 0 then C[#C + 1] = { p = p, q = d, who = prev[p].who }
        elseif d < 0 then L[#L + 1] = { p = p, q = -d, who = cur[p].who } end
      end
    end
    -- relists: a removal (cancel, or a whole level gone from the bottom) matched by a new listing of the same size
    local R = {}
    local function match(list, allowFull)
      for i = #list, 1, -1 do
        local x = list[i]
        if (not allowFull) or x.full then
          local best
          for j, l in ipairs(L) do
            if l.q == x.q and not l.used and (best == nil or (x.who and l.who == x.who)) then best = j end
          end
          if best then L[best].used = true; R[#R + 1] = { a = x.p, b = L[best].p, q = x.q }; table.remove(list, i) end
        end
      end
    end
    match(C, false); match(S, true)
    local L2 = {}; for _, l in ipairs(L) do if not l.used then L2[#L2 + 1] = l end end
    L = L2
    -- 0.54.8: the snipe market gauge uses these exact new lots (relists already taken out)
    if ns.SN and ns.SN.FlowLots then pcall(ns.SN.FlowLots, id, L, gap, cur) end
    if #S + #L + #C + #R == 0 then return end
    local function enc(t, f) local o = {} for _, x in ipairs(t) do o[#o + 1] = f(x) end return table.concat(o, ",") end
    local pq = function(x) return x.p .. ":" .. x.q end
    local line = ("%.1f|S%s|L%s|C%s|R%s"):format(now, enc(S, pq), enc(L, pq), enc(C, pq), enc(R, function(x) return x.a .. ">" .. x.b .. ":" .. x.q end))
    local c = MT.Cfg()
    local list = c.ev[id]; if not list then list = {}; c.ev[id] = list end
    list[#list + 1] = line
    if #list > 52000 then local keep = {}; for i = #list - 49999, #list do keep[#keep + 1] = list[i] end; c.ev[id] = keep end
    -- live feed
    local nm = ItemName(id)
    local function feed(s) table.insert(MT.feed, 1, date("%H:%M:%S", math.floor(now)) .. "  " .. nm .. "  " .. s); while #MT.feed > 60 do table.remove(MT.feed) end end
    for _, x in ipairs(S) do feed(("|cff33ff33SOLD %d @ %s|r"):format(x.q, G(x.p))) end
    for _, x in ipairs(R) do feed(("|cffaaaaaaRELIST %d %s > %s|r"):format(x.q, G(x.a), G(x.b))) end
    for _, x in ipairs(L) do feed(("|cff66ccffLISTED %d @ %s|r"):format(x.q, G(x.p))) end
    for _, x in ipairs(C) do feed(("|cffff9933CANCEL %d @ %s|r"):format(x.q, G(x.p))) end
  end
  -- totals since t0 from the saved steps
  function MT.Stats(id, t0)
    local r = { sold = 0, buys = 0, gold = 0, listed = 0, cancel = 0, relist = 0, first = nil, last = nil }
    local list = MT.Cfg().ev[id] or {}
    for i = #list, 1, -1 do
      local l = list[i]
      local t = tonumber(l:match("^([%d%.]+)")) or 0
      if t < t0 then break end
      r.first = t; r.last = r.last or t
      local s, li, ca, re = l:match("|S([^|]*)|L([^|]*)|C([^|]*)|R(.*)$")
      if (s or "") ~= "" then r.buys = r.buys + 1 end
      for p, q in (s or ""):gmatch("(%d+):(%d+)") do r.sold = r.sold + q; r.gold = r.gold + p * q end
      for _, q in (li or ""):gmatch("(%d+):(%d+)") do r.listed = r.listed + q end
      for _, q in (ca or ""):gmatch("(%d+):(%d+)") do r.cancel = r.cancel + q end
      for q in (re or ""):gmatch(">%d+:(%d+)") do r.relist = r.relist + q end
    end
    return r
  end
  -- seconds of actual watching since t0 (steps no more than 20 s apart), so per-hour rates aren't diluted by pauses
  MT.watch = {}
  function MT.Decide()
    local c = MT.Cfg()
    local now = Now()
    local lines = {}
    lines[#lines + 1] = ("%s, %d items, one search every %.1fs (each item every %gs). Your own units are left out."):format(
      c.on and "|cff33ff33Metering|r" or "|cffaaaaaaPaused|r", #c.ids, c.every / math.max(1, #c.ids), c.every)
    lines[#lines + 1] = "|cffaaaaaa                                   last 10 min                     |  watched this session|r"
    for _, id in ipairs(c.ids) do
      local sn = MT.snap and MT.snap[id]
      local cheap, depth = nil, 0
      if sn then
        local ps = {}
        for p, x in pairs(sn.cur) do if x.q > 0 then ps[#ps + 1] = p end end
        table.sort(ps)
        cheap = ps[1]
        for _, p in ipairs(ps) do if p <= (cheap or 0) * 1.05 then depth = depth + sn.cur[p].q end end
      end
      local a = MT.Stats(id, now - 600)
      local w = MT.watch[id] or 0
      local b = MT.Stats(id, MT.t0 or now)
      local perH = w > 60 and (b.sold * 3600 / w) or nil
      lines[#lines + 1] = ("|cffffd100%s|r  now %s (%d within 5%%)"):format(ItemName(id), cheap and G(cheap) or "?", depth)
      lines[#lines + 1] = ("   sold |cff33ff33%d|r in %d buys%s, listed %d, cancelled %d, relisted %d   |  sold %d in %.0f min%s"):format(
        a.sold, a.buys, a.sold > 0 and (" avg " .. G(a.gold / a.sold)) or "", a.listed, a.cancel, a.relist,
        b.sold, w / 60, perH and (" = |cff33ff33%.0f/h|r"):format(perH) or "")
    end
    lines[#lines + 1] = " "
    for i = 1, math.min(14, #MT.feed) do lines[#lines + 1] = MT.feed[i] end
    if #MT.feed == 0 then lines[#lines + 1] = "|cffaaaaaa(changes appear here: SOLD, LISTED, CANCEL, RELIST)|r" end
    return { label = c.on and "Pause meter" or "Start meter", text = table.concat(lines, "\n"),
             run = function() c.on = not c.on; if c.on then MT.t0 = MT.t0 or Now() end; ns.Refresh() end }
  end
  -- driver: one search at a time, only while the window is open at the AH and nothing else is buying
  C_Timer.NewTicker(0.25, function()
    if not DB then return end
    local c = MT.Cfg()
    local w = WIN and WIN.meter
    if not (c.on and ns.ahOpen and not ns.ahNeutral and w and w.f and w.f:IsShown()) then return end
    local now = GetTime()
    -- watching time: count the gap since the last tick for every item that was searched recently
    MT.lastTick = MT.lastTick or now
    local dt = now - MT.lastTick; MT.lastTick = now
    if dt < 2 then for _, id in ipairs(c.ids) do if MT.lastT[id] and Now() - MT.lastT[id] < c.every * 2 + 2 then MT.watch[id] = (MT.watch[id] or 0) + dt end end end
    if ns.quotePending or ns.quote or ns.pendingBuy or ns.pc then return end
    if ns.search and ns.search.pending and now - (ns.search.time or 0) < 3 then return end
    if now - MT.lastSearch < c.every / math.max(1, #c.ids) then return end
    if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then return end
    MT.rot = MT.rot % #c.ids + 1
    MT.lastSearch = now
    DoSearch(c.ids[MT.rot])
  end)
  C_Timer.NewTicker(1, function() local w = WIN and WIN.meter; if w and w.f and w.f:IsShown() and DB and MT.Cfg().on then RefreshWin(w) end end)
  function MT.Command(arg)
    local c = MT.Cfg()
    local verb, rest = (arg or ""):lower():match("^(%S*)%s*(.-)%s*$")
    local n = tonumber(rest)
    if verb == "" then ns.ShowWin("meter", true) return
    elseif verb == "on" or verb == "off" then c.on = verb == "on"; if c.on then MT.t0 = MT.t0 or Now() end
    elseif verb == "add" and n then local have = false; for _, x in ipairs(c.ids) do if x == n then have = true end end; if not have then table.insert(c.ids, n) end
    elseif (verb == "del" or verb == "remove") and n then for i = #c.ids, 1, -1 do if c.ids[i] == n then table.remove(c.ids, i) end end
    elseif verb == "every" and n and n >= 1 then c.every = n
    elseif verb == "clear" then c.ev = {}; MT.feed = {}; MT.watch = {}; MT.t0 = Now()
    end
    local names = {}
    for _, id in ipairs(c.ids) do names[#names + 1] = ItemName(id) .. " (" .. id .. ")" end
    P(("meter %s, every %gs per item: %s. /fp meter on|off|add <id>|del <id>|every <s>|clear"):format(c.on and "ON" or "off", c.every, table.concat(names, ", ")))
    Log(("meter %s every %g ids %s"):format(c.on and "on" or "off", c.every, table.concat(c.ids, ",")))
    ns.Refresh()
  end
  table.insert(ORDER, "meter")
  WIN_NAME.meter = "Market meter"
  DEFAULT_POS.meter = { "CENTER", "CENTER", -360, 60 }
  local w = MakeWin("meter", function() return MT.Decide() end, "ForeverPlanMeterButton")
  w.f:SetSize(620, 360)
  if w.f.SetBackdropColor then w.f:SetBackdropColor(0.02, 0.03, 0.08, 0.92) end
  w.skipBtn:Hide()
  w.doBtn:SetSize(160, 22)
  w.body:ClearAllPoints(); w.body:SetPoint("TOPLEFT", 8, -22); w.body:SetPoint("BOTTOMRIGHT", -8, 34)
  MT.w = w
end

---------------------------------------------------------------- Launcher: one small bar that opens and closes every window
-- Left-click: show/hide that window. Right-click: show only that window. Drag the "FP" handle to move the bar.
-- Bright = open, grey = closed. /fp bar shows or hides the bar itself.
do
  local SHORT = { plan = "Work", proj = "Project", sweep = "Deals", rep = "Rep", herbs = "Herbs", prod = "Products",
                  writs = "Writs", flips = "Flips", gear = "Gear", repost = "Repost", trade = "Trade", favplan = "Favor", pats = "Patterns", build = "Builder", mix = "Mix", watch = "Watch", meter = "Meter" }
  -- 0.59.0: windows taken off the bar (still reachable with /fp commands)
  local OFF = { plan = true, sweep = true, rep = true, herbs = true, writs = true, flips = true, pats = true }
  local bar = CreateFrame("Frame", "ForeverPlanLauncher", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  bar:SetFrameStrata("MEDIUM")
  if bar.SetBackdrop then
    bar:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                      edgeSize = 10, insets = { left = 2, right = 2, top = 2, bottom = 2 } })
    bar:SetBackdropColor(0, 0, 0, 0.8)
  end
  bar:SetMovable(true); bar:EnableMouse(true); bar:RegisterForDrag("LeftButton")
  bar:SetScript("OnDragStart", bar.StartMoving)
  bar:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local p, _, rp, x, y = self:GetPoint()
    DB.ui.pos = DB.ui.pos or {}; DB.ui.pos.launcher = { p, rp, x, y }
  end)
  bar:SetPoint("TOP", UIParent, "TOP", 0, -8)
  local handle = bar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  handle:SetPoint("LEFT", 8, 0); handle:SetText("|cff66ccffFP|r")
  local btns, closeAll, grp = {}, nil, nil
  local function GatherOpen() local G = ForeverPlanGather; return G and G.f and G.f:IsShown() end
  local function Update()
    if not DB then return end
    if grp then
      local open = GatherOpen()
      grp.fs:SetText((open and "|cffffd100" or "|cff777777") .. "Group|r")
      grp.hl:SetShown(open and true or false)
    end
    for _, b in ipairs(btns) do
      local w = WIN[b.key]
      local open = w and w.f:IsShown()
      b.fs:SetText((open and "|cffffd100" or "|cff777777") .. (SHORT[b.key] or b.key) .. "|r")
      b.hl:SetShown(open and true or false)
    end
  end
  ns.LauncherUpdate = Update
  local function Layout()
    for _, b in ipairs(btns) do b:Hide() end
    local x = 28
    local i = 0
    for _, key in ipairs(ORDER) do
      if WIN[key] and not OFF[key] then
        i = i + 1
        local b = btns[i]
        if not b then
          b = CreateFrame("Button", nil, bar)
          b:SetHeight(18)
          b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
          b.hl = b:CreateTexture(nil, "BACKGROUND"); b.hl:SetAllPoints(); b.hl:SetColorTexture(1, 0.82, 0, 0.15)
          b.fs = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); b.fs:SetPoint("CENTER")
          b:SetScript("OnClick", function(self, button)
            if button == "RightButton" then
              for _, k in ipairs(ORDER) do if k ~= self.key and WIN[k] and WIN[k].f:IsShown() then ns.ShowWin(k, false) end end
              ns.ShowWin(self.key, true)
            else
              ns.ShowWin(self.key, not WIN[self.key].f:IsShown())
            end
            Update()
          end)
          b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine(WIN_NAME[self.key] or self.key, 1, 0.82, 0)
            GameTooltip:AddLine("Click: open/close. Right-click: show only this one.", 0.9, 0.9, 0.9)
            GameTooltip:Show()
          end)
          b:SetScript("OnLeave", function() GameTooltip:Hide() end)
          btns[i] = b
        end
        b.key = key
        b.fs:SetText(SHORT[key] or key)
        local wdt = math.max(34, (b.fs:GetStringWidth() or 30) + 12)
        b:SetWidth(wdt)
        b:ClearAllPoints(); b:SetPoint("LEFT", bar, "LEFT", x, 0)
        x = x + wdt + 2
        b:Show()
      end
    end
    -- "Group" opens the group finder (Gather.lua, /fpg)
    if not grp then
      grp = CreateFrame("Button", nil, bar)
      grp:SetHeight(18)
      grp.hl = grp:CreateTexture(nil, "BACKGROUND"); grp.hl:SetAllPoints(); grp.hl:SetColorTexture(1, 0.82, 0, 0.15)
      grp.fs = grp:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"); grp.fs:SetPoint("CENTER"); grp.fs:SetText("Group")
      grp:SetScript("OnClick", function() local G = ForeverPlanGather; if G and G.Toggle then G.Toggle() end; Update() end)
      grp:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Group finder", 1, 0.82, 0)
        GameTooltip:AddLine("Build a group from LFG chat and whispers (/fpg).", 0.9, 0.9, 0.9)
        GameTooltip:Show()
      end)
      grp:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    grp:SetWidth(44); grp:ClearAllPoints(); grp:SetPoint("LEFT", bar, "LEFT", x, 0); grp:Show()
    x = x + 46
    -- "x" closes every window
    if not closeAll then
      local c = CreateFrame("Button", nil, bar)
      c:SetSize(18, 18)
      c.fs = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); c.fs:SetPoint("CENTER"); c.fs:SetText("|cffff6666x|r")
      c:SetScript("OnClick", function() for _, k in ipairs(ORDER) do if WIN[k] then ns.ShowWin(k, false) end end; Update() end)
      c:SetScript("OnEnter", function(self) GameTooltip:SetOwner(self, "ANCHOR_BOTTOM"); GameTooltip:AddLine("Close all windows", 1, 0.82, 0); GameTooltip:Show() end)
      c:SetScript("OnLeave", function() GameTooltip:Hide() end)
      closeAll = c
    end
    closeAll:ClearAllPoints(); closeAll:SetPoint("LEFT", bar, "LEFT", x + 2, 0)
    bar:SetSize(x + 26, 24)
  end
  -- called once the saved settings are loaded
  function ns.LauncherInit()
    Layout()
    local p = DB.ui.pos and DB.ui.pos.launcher
    if p then bar:ClearAllPoints(); bar:SetPoint(p[1], UIParent, p[2], p[3], p[4]) end
    -- first time with the bar: tidy up, keep only the Workhorse open
    if not DB.ui.launcherInit then
      DB.ui.launcherInit = true
      for _, k in ipairs(ORDER) do if WIN[k] and k ~= "plan" then WIN[k].f:Hide(); DB.ui.hide[k] = true end end
      if WIN.plan then WIN.plan.f:Show(); DB.ui.hide.plan = false end
      P("windows tidied: use the bar at the top of the screen to open them (right-click = only that one)")
    end
    if not DB.ui.v0590 then   -- close the windows that left the bar, once
      DB.ui.v0590 = true
      for k in pairs(OFF) do if WIN[k] then WIN[k].f:Hide(); DB.ui.hide[k] = true end end
    end
    if DB.ui.hideBar then bar:Hide() end
    Update()
  end
  function ns.ToggleBar()
    if bar:IsShown() then bar:Hide(); DB.ui.hideBar = true else bar:Show(); DB.ui.hideBar = nil end
  end
  C_Timer.NewTicker(0.5, Update)
end

-- /fp macros: Shadow priest kit (Shadowform from 42). Every press of a macro casts one spell (no automation).
-- Spells are cast by name, so they always use the highest rank you know.
-- "/stopmacro [channeling]" makes a press during Mind Flay do nothing, so mashing never clips the channel.
-- Shadowform blocks healing spells: the heal macros drop the form first (re-cast it with FP Form).
-- Mind Blast has a 6s cooldown (counted from the end of its 1.5s cast): Mind Blast + 2 Mind Flays (3s each) = 7.5s, so Mind
-- Blast comes back exactly every third press. A press that reaches Mind Blast a moment early just waits; press again.
local FLAY_SEQ = "Mind Flay, Mind Flay, Mind Blast, Mind Flay, Mind Flay, Mind Blast, Mind Flay, Mind Flay"
local FP_MACROS = {
  { "FP Pull",   "#showtooltip\n/stopmacro [channeling]\n/castsequence reset=target Mind Blast, Shadow Word: Pain, " .. FLAY_SEQ .. "\n/run UIErrorsFrame:Clear()",
    { "Mind Blast", "Shadow Word: Pain", "Mind Flay" } },
  { "FP DPS",    "#showtooltip\n/stopmacro [channeling]\n/cast Devouring Plague\n/castsequence reset=target Shadow Word: Pain, Mind Blast, " .. FLAY_SEQ .. "\n/run UIErrorsFrame:Clear()",
    { "Devouring Plague", "Shadow Word: Pain", "Mind Blast", "Mind Flay" } },
  { "FP Flay",   "#showtooltip Mind Flay\n/stopmacro [channeling]\n/cast [@mouseover,harm,nodead][] Mind Flay", { "Mind Flay" } },
  { "FP Form",   "#showtooltip Shadowform\n/cast !Shadowform", { "Shadowform" } },
  { "FP VE",     "#showtooltip Vampiric Embrace\n/cast Vampiric Embrace", { "Vampiric Embrace" } },
  { "FP Shield", "#showtooltip Power Word: Shield\n/cast [@mouseover,help,nodead][help,nodead][@player] Power Word: Shield",
    { "Power Word: Shield" } },
  { "FP Wand",   "#showtooltip Shoot\n/cast !Shoot", { "Shoot" } },
  { "FP DoT",    "#showtooltip Shadow Word: Pain\n/cast [@mouseover,harm,nodead][] Shadow Word: Pain", { "Shadow Word: Pain" } },
  { "FP Burst",  "#showtooltip Mind Blast\n/cast Mind Blast", { "Mind Blast" } },
  { "FP Plague", "#showtooltip Devouring Plague\n/cast [@mouseover,harm,nodead][] Devouring Plague", { "Devouring Plague" } },
  { "FP Heal",   "#showtooltip Renew\n/cancelaura Shadowform\n/cast [@mouseover,help,nodead][help,nodead][@player] Renew", { "Renew" } },
  { "FP Flash",  "#showtooltip Flash Heal\n/cancelaura Shadowform\n/cast [@mouseover,help,nodead][help,nodead][@player] Flash Heal", { "Flash Heal" } },
  { "FP BigHeal", "#showtooltip Heal\n/cancelaura Shadowform\n/cast [@mouseover,help,nodead][help,nodead][@player] Heal", { "Heal" } },
  { "FP Dispel", "#showtooltip Dispel Magic\n/cast [@mouseover,help,nodead][help,nodead][@player] Dispel Magic", { "Dispel Magic" } },
  -- execute (target under 20% health; if it survives you take damage), disease cure, one-key buffs
  { "FP Death",  "#showtooltip Shadow Word: Death\n/cast [@mouseover,harm,nodead][] Shadow Word: Death", { "Shadow Word: Death" } },
  { "FP Cure",   "#showtooltip Abolish Disease\n/cast [@mouseover,help,nodead][help,nodead][@player] Abolish Disease", { "Abolish Disease" } },
  { "FP Buff",   "#showtooltip\n/castsequence [@mouseover,help,nodead][help,nodead][@player] reset=120 Power Word: Fortitude, Divine Spirit, Inner Fire",
    { "Power Word: Fortitude", "Divine Spirit", "Inner Fire" } },
  -- Holy healing kit (0.33): mouseover a party/raid frame > your friendly target > yourself. No /stopcasting: mashing a
  -- key never cancels your own heal. Saved as ACCOUNT macros ("acct") so the character macro tab doesn't overflow.
  { "FPH Renew",   "#showtooltip Renew\n/cast [@mouseover,help,nodead][help,nodead][@player] Renew", { "Renew" }, "acct" },
  { "FPH Heal",    "#showtooltip Heal\n/cast [@mouseover,help,nodead][help,nodead][@player] Heal", { "Heal" }, "acct" },
  { "FPH Greater", "#showtooltip Greater Heal\n/cast [@mouseover,help,nodead][help,nodead][@player] Greater Heal", { "Greater Heal" }, "acct" },
  { "FPH Flash",   "#showtooltip Flash Heal\n/cast [@mouseover,help,nodead][help,nodead][@player] Flash Heal", { "Flash Heal" }, "acct" },
  { "FPH Mend",    "#showtooltip Prayer of Mending\n/cast [@mouseover,help,nodead][help,nodead][@player] Prayer of Mending", { "Prayer of Mending" }, "acct" },
  -- Inner Focus (from level 55) is spent on the group heal, which makes that Prayer of Healing free; until then the line does nothing
  { "FPH PoH",     "#showtooltip Prayer of Healing\n/cast Inner Focus\n/cast Prayer of Healing\n/run UIErrorsFrame:Clear()", { "Prayer of Healing" }, "acct" },
  { "FPH Buff",    "#showtooltip\n/castsequence [@mouseover,help,nodead][help,nodead][@player] reset=120 Power Word: Fortitude, Inner Fire",
    { "Power Word: Fortitude", "Inner Fire" }, "acct" },
  -- PvP (0.39): one Dispel key both ways - a friend under the mouse gets cleansed, an enemy under the mouse gets a buff
  -- stripped; with no mouseover it works on your target (friend or enemy), else on you.
  { "FPH Dispel",  "#showtooltip Dispel Magic\n/cast [@mouseover,help,nodead][@mouseover,harm,nodead][help,nodead][harm,nodead][@player] Dispel Magic", { "Dispel Magic" }, "acct" },
  { "FPH Burn",    "#showtooltip Mana Burn\n/cast [@mouseover,harm,nodead][harm,nodead] Mana Burn", { "Mana Burn" }, "acct" },
  { "FPH Ward",    "#showtooltip Fear Ward\n/cast [@mouseover,help,nodead][help,nodead][@player] Fear Ward", { "Fear Ward" }, "acct" },
  { "FPH Pain",    "#showtooltip Shadow Word: Pain\n/cast [@mouseover,harm,nodead][harm,nodead] Shadow Word: Pain", { "Shadow Word: Pain" }, "acct" },
}
-- old macros reused under a new name (keeps the character macro count under the limit)
local FP_RENAME = { ["FP PullP"] = "FP DPS", ["FP Lesser"] = "FP Flay" }
ns.FP_MACROS = FP_MACROS

-- active talent spec (1 or 2): each spec keeps its own action bars
function ns.SpecGroup()
  local ok, g = pcall(function()
    if GetActiveTalentGroup then return GetActiveTalentGroup() end
    if C_SpecializationInfo and C_SpecializationInfo.GetActiveSpecGroup then return C_SpecializationInfo.GetActiveSpecGroup() end
  end)
  return (ok and tonumber(g)) or 1
end
local function SpellKnown(name)
  if name == "Shoot" then return true end
  local ok, info = pcall(function()
    if C_Spell and C_Spell.GetSpellInfo then return C_Spell.GetSpellInfo(name) end
    if GetSpellInfo then return GetSpellInfo(name) end
    return true
  end)
  return ok and info ~= nil
end

function ns.MakeMacros()
  if InCombatLockdown and InCombatLockdown() then P("macros: can't create macros in combat, try again after the fight") return end
  if not (CreateMacro and EditMacro and GetMacroIndexByName) then P("macros: this client has no macro API") return end
  local made, updated, failed, missing = 0, 0, {}, {}
  for from, to in pairs(FP_RENAME) do
    local i = GetMacroIndexByName(from)
    if i and i > 0 and not (GetMacroIndexByName(to) and GetMacroIndexByName(to) > 0) then pcall(EditMacro, i, to, nil, nil) end
  end
  for _, m in ipairs(FP_MACROS) do
    local name, body, spells = m[1], m[2], m[3]
    for _, sp in ipairs(spells) do if not SpellKnown(sp) then missing[sp] = true end end
    local idx = GetMacroIndexByName(name)
    if idx and idx > 0 then
      local ok = pcall(EditMacro, idx, name, nil, body)
      if ok then updated = updated + 1 else failed[#failed + 1] = name end
    else
      local perChar = m[4] ~= "acct"
      local ok, newIdx = pcall(CreateMacro, name, 134400, body, perChar)
      if not ok or not newIdx or newIdx == 0 then ok, newIdx = pcall(CreateMacro, name, "INV_MISC_QUESTIONMARK", body, perChar) end
      if ok and newIdx and newIdx > 0 then made = made + 1 else failed[#failed + 1] = name end
    end
  end
  if ns.SyncMacros then ns.SyncMacros(false) end
  P(("macros: %d created, %d updated (names start with FP; the FPH healing ones are on the General/account tab)"):format(made, updated))
  if #failed > 0 then P("macros: could not save " .. table.concat(failed, ", ") .. " (character macro slots full?)") end
  local miss = {}
  for sp in pairs(missing) do miss[#miss + 1] = sp end
  table.sort(miss)
  if #miss > 0 then P("macros: not in your spellbook yet: " .. table.concat(miss, ", ") .. " (train them, the macro starts working on its own)") end
  P("Rotation: FP Pull (solo) = Mind Blast > Shadow Word: Pain > Mind Flay x2 > Mind Blast > Mind Flay x2 (Mind Blast every 3rd press, matching its 6s cooldown). FP DPS (dungeon) starts with Shadow Word: Pain so the tank keeps threat, and casts Devouring Plague first whenever its cooldown is ready. Pressing during a Mind Flay does nothing, so you can mash. Devouring Plague for solo is on its own key (E). Shadow Word: Death stays on its own key. Heal macros drop Shadowform: press FP Form after.")
  if ShowMacroFrame then pcall(ShowMacroFrame) end
end

-- Keep FP macros in step with this version: on login (out of combat) rewrite any FP/FPH macro whose text differs.
-- Checks every macro slot, so a duplicate with the same name on the other tab gets fixed too.
do
  function ns.SyncMacros(loud)
    if InCombatLockdown and InCombatLockdown() then return 0 end
    if not (GetMacroInfo and EditMacro and GetMacroBody) then return 0 end
    local want = {}
    for _, m in ipairs(ns.FP_MACROS) do want[m[1]] = m[2] end
    local fixed, names = 0, {}
    for i = 1, 138 do
      local name = GetMacroInfo(i)
      if name and want[name] then
        local body = GetMacroBody(i)
        if body ~= want[name] and pcall(EditMacro, i, name, nil, want[name]) then
          fixed = fixed + 1; names[#names + 1] = name
        end
      end
    end
    if fixed > 0 or loud then P(("macros: %d updated to this version%s"):format(fixed, fixed > 0 and (" (" .. table.concat(names, ", ") .. ")") or "")) end
    return fixed
  end
  local f = CreateFrame("Frame")
  f:RegisterEvent("PLAYER_ENTERING_WORLD")
  f:SetScript("OnEvent", function(self)
    self:UnregisterEvent("PLAYER_ENTERING_WORLD")
    -- 0.61.6: no automatic rewrite at login. Forever blocks EditMacro without a key press, so it never stuck and
    -- raised "ForeverPlan has been blocked from an action" on every reload. /fp macros still updates them.
  end)
end

-- /fp quests: read-only snapshot of completed quest ids and the quest log (for checking guide chains)
function ns.SnapshotQuests()
  local done, n = {}, 0
  local ok = pcall(function()
    local ids = (C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs and C_QuestLog.GetAllCompletedQuestIDs())
    if ids then for _, id in ipairs(ids) do done[#done + 1] = id end
    elseif GetQuestsCompleted then for id in pairs(GetQuestsCompleted()) do done[#done + 1] = id end end
  end)
  table.sort(done)
  local log = {}
  pcall(function()
    local num = C_QuestLog and C_QuestLog.GetNumQuestLogEntries and C_QuestLog.GetNumQuestLogEntries() or 0
    for i = 1, num do
      local info = C_QuestLog.GetInfo(i)
      if info and info.questID and info.questID > 0 and not info.isHeader then
        local comp = C_QuestLog.IsComplete and C_QuestLog.IsComplete(info.questID)
        log[#log + 1] = { id = info.questID, name = info.title, lvl = info.level, done = comp and true or false }
      end
    end
  end)
  CharDB().quests = { time = time(), level = UnitLevel("player"), done = done, log = log }
  P(("quests: saved %d completed quests and %d in your log. Type /reload so the file is written, then tell Claude."):format(#done, #log))
end

-- /fp bars: read-only snapshot of action bars, key bindings and trained spells (for layout planning)
local BAR_CMDS = { "ACTIONBUTTON", "MULTIACTIONBAR1BUTTON", "MULTIACTIONBAR2BUTTON", "MULTIACTIONBAR3BUTTON",
  "MULTIACTIONBAR4BUTTON", "MULTIACTIONBAR5BUTTON", "MULTIACTIONBAR6BUTTON", "MULTIACTIONBAR7BUTTON" }

local function SpellNameByID(id)
  local ok, n = pcall(function()
    if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
    if GetSpellInfo then return (GetSpellInfo(id)) end
  end)
  return ok and n or nil
end

local function KnownSpells()
  local out, seen = {}, {}
  local function add(n, sub) if n and not seen[n] then seen[n] = true; out[#out + 1] = sub and sub ~= "" and (n .. " (" .. sub .. ")") or n end end
  pcall(function()
    if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and Enum and Enum.SpellBookSpellBank then
      for t = 1, C_SpellBook.GetNumSpellBookSkillLines() do
        local line = C_SpellBook.GetSpellBookSkillLineInfo(t)
        if line and not line.shouldHide then
          for i = line.itemIndexOffset + 1, line.itemIndexOffset + line.numSpellBookItems do
            local info = C_SpellBook.GetSpellBookItemInfo(i, Enum.SpellBookSpellBank.Player)
            if info and info.name and not info.isPassive and not info.isOffSpec then add(info.name, info.subName) end
          end
        end
      end
    elseif GetNumSpellTabs and GetSpellTabInfo and GetSpellBookItemName then
      for t = 1, GetNumSpellTabs() do
        local _, _, off, num = GetSpellTabInfo(t)
        for i = off + 1, off + num do
          local n, sub = GetSpellBookItemName(i, BOOKTYPE_SPELL or "spell")
          if not (IsPassiveSpell and IsPassiveSpell(i, BOOKTYPE_SPELL or "spell")) then add(n, sub) end
        end
      end
    end
  end)
  return out
end

function ns.SnapshotBars()
  local snap = { time = time(), slots = {}, binds = {}, spells = KnownSpells(), page = GetActionBarPage and GetActionBarPage() or nil }
  local n = 0
  for slot = 1, 180 do
    if HasAction and HasAction(slot) then
      local t, id, sub = GetActionInfo(slot)
      local name
      if t == "spell" then name = SpellNameByID(id)
      elseif t == "macro" then name = (GetActionText and GetActionText(slot)) or (GetMacroInfo and GetMacroInfo(id)) or nil
      elseif t == "item" then name = ItemName(id)
      end
      snap.slots[slot] = { t = t, id = id, sub = sub, name = name }
      n = n + 1
    end
  end
  for _, cmd in ipairs(BAR_CMDS) do
    for b = 1, 12 do
      local k1, k2
      if GetBindingKey then k1, k2 = GetBindingKey(cmd .. b) end
      if k1 or k2 then snap.binds[cmd .. b] = { k1, k2 } end
    end
  end
  if GetActionBarToggles then snap.bars = { GetActionBarToggles() } end
  CharDB().bars = snap
  P(("bars: saved %d actions, %d key bindings, %d spells. Type /reload so the file is written, then tell Claude."):format(n, (function() local c = 0 for _ in pairs(snap.binds) do c = c + 1 end return c end)(), #snap.spells))
end

-- /fp layout [solo|dungeon]: Shadow priest bars. Keys 1-4, Q E R F, 5 6, Mouse 5, G drive slots 1-12
-- (copied to page 2 so Shift+number can't lose it); the bottom-left bar (slots 61-72) holds things you click.
-- Same keys in both layouts so muscle memory carries over. Saves a backup the first time; /fp layout undo restores it.
local LAYOUTS = {
  solo = {
    main = { "m:FP Flay", "m:FP Pull", "m:FP DoT", "m:FP Flash", "m:FP Shield", "m:FP Plague",
      "m:FP VE", "m:FP Burst", "m:FP Wand", "s:Psychic Scream", "m:FP Death", "m:FP Form" },
    util = { "m:FP Buff", "s:Shadow Protection", "m:FP Heal", "m:FP Cure", "m:FP Dispel", "s:Resurrection",
      "i:3385", "i:12210", "i:1645", "s:Will to Survive", "s:Divine Grace", "s:Fade" },
    spec = "Mind Flay",
    msg = "solo. 1 Mind Flay, 2 Pull (Mind Blast > Shadow Word: Pain > Flay x2 > Mind Blast > Flay x2, mash it), 3 Shadow Word: Pain (mouseover a 2nd mob), 4 Flash Heal (drops form) | Q Shield, E Devouring Plague, R Vampiric Embrace, F Mind Blast | 5 Wand, 6 Psychic Scream | Mouse 5 Shadow Word: Death (under 20%), G Shadowform.",
  },
  dungeon = {
    main = { "m:FP Flay", "m:FP DPS", "m:FP DoT", "m:FP Flash", "m:FP Shield", "m:FP Plague",
      "m:FP VE", "m:FP Burst", "m:FP Dispel", "s:Fade", "m:FP Death", "m:FP Cure" },
    util = { "m:FP Buff", "s:Shadow Protection", "s:Fear Ward", "s:Shackle Undead", "s:Psychic Scream", "s:Resurrection",
      "i:3385", "i:12210", "i:1645", "s:Will to Survive", "m:FP Heal", "m:FP Form" },
    spec = "Mind Flay",
    msg = "dungeon. 1 Mind Flay, 2 DPS (Plague when ready > Shadow Word: Pain > Mind Blast > Flay x2 > Mind Blast, give the tank a couple of seconds first), 3 Shadow Word: Pain (mouseover), 4 Flash Heal (drops form) | Q Shield (mouseover a friend), E Devouring Plague, R Vampiric Embrace (heals the group), F Mind Blast | 5 Dispel Magic (mouseover a friend), 6 Fade (threat drop) | Mouse 5 Shadow Word: Death, G Abolish Disease. Shadowform, Shackle, Fear Ward and Psychic Scream are on the bottom-left bar.",
  },
  -- Holy healer (second spec): same keys. Heals go to the frame under your mouse, else your friendly target, else you.
  heal = {
    spec = "Prayer of Mending",
    main = { "m:FPH Renew", "m:FPH Heal", "m:FPH Greater", "m:FPH Flash", "m:FP Shield", "m:FPH Mend",
      "m:FPH PoH", "s:Holy Nova", "m:FP Dispel", "s:Fade", "m:FP Wand", "m:FP Cure" },
    util = { "m:FPH Buff", "s:Prayer of Fortitude", "s:Shadow Protection", "s:Fear Ward", "s:Shackle Undead", "s:Psychic Scream",
      "s:Resurrection", "s:Inner Focus", "i:6149", "i:1645", "s:Will to Survive", "s:Smite" },
    msg = "heal (Holy). Hover a party/raid frame and press; no frame = your friendly target, else you. 1 Renew, 2 Heal, 3 Greater Heal, 4 Flash Heal (emergency) | Q Shield, E Prayer of Mending (tank, on cooldown), R Prayer of Healing (3+ hurt; uses Inner Focus from 55), F Holy Nova (stacked + moving) | 5 Dispel Magic, 6 Fade | Mouse 5 Wand (safe: no mana, regen keeps ticking), G Abolish Disease. Alternate heals (e.g. 3 > 1 > 2 > 3) for Litany of Light refunds. Buffs, Fear Ward, Shackle, potion and drink on the bottom-left bar.",
  },
  -- Holy in battlegrounds (0.39): the heal layout's keys where they mean the same thing (1 2 4 Q E F 5 G), the PvE-only
  -- buttons swapped for PvP ones: Greater Heal (too slow when you're hit) -> Desperate Prayer, Prayer of Healing (party
  -- only) -> Psychic Scream, Fade (does nothing to players) -> Mana Burn, Wand -> Will to Survive (human racial: breaks a
  -- stun). Greater Heal stays on 3 (same key as the heal layout); Forever's humans have Feedback, not Desperate Prayer.
  pvp = {
    spec = "Prayer of Mending",
    main = { "m:FPH Renew", "m:FPH Heal", "m:FPH Greater", "m:FPH Flash", "m:FP Shield", "m:FPH Mend",
      "s:Psychic Scream", "s:Holy Nova", "m:FPH Dispel", "m:FPH Burn", "s:Will to Survive", "m:FP Cure" },
    util = { "m:FPH Buff", "s:Prayer of Fortitude", "s:Shadow Protection", "m:FPH Ward", "m:FPH Pain", "s:Feedback",
      "s:Inner Focus", "s:Resurrection", "i:3928", "i:6149", "i:1645", "s:Perception" },
    msg = "PvP heal (Holy, battlegrounds). Heals: mouseover a frame > friendly target > you. 1 Renew, 2 Heal, 3 Greater Heal (only when nobody is hitting you), 4 Flash Heal | Q Shield (yourself first when hit), E Prayer of Mending (flag carrier), R Psychic Scream (2+ melee on you), F Holy Nova (instant, also hits stealthed rogues near you) | 5 Dispel Magic BOTH ways (mouseover a friend = cleanse roots/slows/fears, mouseover an enemy = strip a buff), 6 Mana Burn (enemy healers, paladins) | Mouse 5 Will to Survive (breaks a stun), G Abolish Disease. Bottom-left bar: buffs, Fear Ward (mouseover), Shadow Word: Pain (mouseover: stops flag caps), Feedback (vs casters), Inner Focus, potions, drink, Perception (spot stealth).",
  },
}
-- key -> main-bar button. 1-4 stay as they are; Q E R F next to WASD; the last two on the mouse side button and G.
local LAYOUT_KEYS = { { "Q", "ACTIONBUTTON5" }, { "E", "ACTIONBUTTON6" }, { "R", "ACTIONBUTTON7" }, { "F", "ACTIONBUTTON8" },
  { "5", "ACTIONBUTTON9" }, { "6", "ACTIONBUTTON10" }, { "BUTTON5", "ACTIONBUTTON11" }, { "G", "ACTIONBUTTON12" } }

local function PickupEntry(e)
  ClearCursor()
  local kind, v = e:match("^(%a):(.+)$")
  if kind == "m" then if PickupMacro then PickupMacro(v) end
  elseif kind == "s" then
    if C_Spell and C_Spell.PickupSpell then pcall(C_Spell.PickupSpell, v) elseif PickupSpell then pcall(PickupSpell, v) end
  elseif kind == "i" then
    local id = tonumber(v)
    if C_Item and C_Item.PickupItem then pcall(C_Item.PickupItem, id) elseif PickupItem then pcall(PickupItem, id) end
  end
  return GetCursorInfo and GetCursorInfo() ~= nil
end

local function PutSlot(slot, e)
  if e and PickupEntry(e) then PlaceAction(slot); ClearCursor(); return true end
  ClearCursor()
  if HasAction(slot) then PickupAction(slot); ClearCursor() end
  return false
end

local function BackupEntry(slot)
  if not HasAction(slot) then return false end
  local t, id = GetActionInfo(slot)
  if t == "macro" then local n = GetActionText and GetActionText(slot); return n and ("m:" .. n) or false
  elseif t == "spell" then return "s:" .. (SpellNameByID(id) or tostring(id))
  elseif t == "item" then return "i:" .. id end
  return false
end

local function ActionKey(slot)
  if not HasAction(slot) then return nil end
  local e = BackupEntry(slot)
  if e then return e end
  local t, id = GetActionInfo(slot)
  return tostring(t) .. ":" .. tostring(id)   -- mounts, pets, equipment sets etc: kept by moving, never by name
end

local function ActionLabel(slot)
  local t, id = GetActionInfo(slot)
  local n = (GetActionText and GetActionText(slot))
  if not n and t == "spell" then n = SpellNameByID(id) end
  if not n and t == "item" then n = ItemName(id) end
  if not n and t == "summonmount" and C_MountJournal and C_MountJournal.GetMountInfoByID then n = C_MountJournal.GetMountInfoByID(id) end
  return n or (tostring(t) .. " " .. tostring(id))
end

function ns.ApplyLayout(undo, which)
  if InCombatLockdown and InCombatLockdown() then P("layout: not in combat, try again after the fight") return end
  local L = LAYOUTS[which or "solo"]
  if not undo and not L then P("layout: use /fp layout solo, /fp layout dungeon, /fp layout heal, /fp layout pvp or /fp layout undo") return end
  local C = CharDB()
  -- each talent spec has its own action bars: keep one undo backup per spec
  local g = ns.SpecGroup()
  C.layoutPrevG, C.layoutKeysPrevG = C.layoutPrevG or {}, C.layoutKeysPrevG or {}
  if C.layoutPrev and not C.layoutPrevG[1] then C.layoutPrevG[1], C.layoutKeysPrevG[1] = C.layoutPrev, C.layoutKeysPrev end
  C.layoutPrev, C.layoutKeysPrev = nil, nil
  if not undo and L.spec and not SpellKnown(L.spec) then
    P(("layout: %s needs your %s spec active (no %s known in this spec). Switch spec first, then run it again."):format(which,
      (which == "heal" or which == "pvp") and "Holy" or "Shadow", L.spec))
    return
  end
  if undo then
    local b = C.layoutPrevG[g]
    if not b then P("layout: nothing to undo") return end
    local ours = {}
    for _, lay in pairs(LAYOUTS) do
      for _, e in ipairs(lay.main) do ours[e] = true end
      for _, e in ipairs(lay.util) do ours[e] = true end
    end
    for slot, e in pairs(b) do
      if e and e:match("^[msi]:") then PutSlot(slot, e)
      elseif e == false then
        -- only empty a slot if the layout put one of its own buttons there; things moved there for safekeeping stay
        local now = ActionKey(slot)
        if now and (ours[now] or now:match("^m:FP ")) then PutSlot(slot, nil) end
      end
      -- mounts and other unnamed buttons were moved, not deleted: they stay where the layout moved them
    end
    local kb = C.layoutKeysPrevG[g]
    if kb and SetBinding then
      for key, a in pairs(kb) do SetBinding(key, a or nil) end
      if SaveBindings and GetCurrentBindingSet then SaveBindings(GetCurrentBindingSet()) end
    end
    C.layoutPrevG[g], C.layoutKeysPrevG[g] = nil, nil
    P("layout: bars and keys are back to how they were before your last /fp layout")
    return
  end
  ns.MakeMacros()
  -- 1. backup of the bars and keys exactly as they are now (for /fp layout undo)
  local prev = {}
  for slot = 1, 72 do prev[slot] = ActionKey(slot) or false end
  C.layoutPrevG[g] = prev
  local kprev = {}
  for _, k in ipairs(LAYOUT_KEYS) do local a = GetBindingAction and GetBindingAction(k[1]); kprev[k[1]] = (a and a ~= "") and a or false end
  C.layoutKeysPrevG[g] = kprev
  -- 2. anything of yours on the slots the layout writes (mount, hearthstone, trinkets, other spells) is moved to a free
  --    slot on the bottom-right or side bars first, never deleted. ForeverPlan's own FP macros are simply replaced.
  local wanted = {}
  for _, e in ipairs(L.main) do wanted[e] = true end
  for _, e in ipairs(L.util) do wanted[e] = true end
  local free = {}
  for slot = 49, 60 do if not HasAction(slot) then free[#free + 1] = slot end end
  for slot = 25, 48 do if not HasAction(slot) then free[#free + 1] = slot end end
  local saved, moved, stuck, protect = {}, {}, {}, {}
  local targets = {}
  for slot = 1, 24 do targets[#targets + 1] = slot end
  for slot = 61, 72 do targets[#targets + 1] = slot end
  for _, slot in ipairs(targets) do
    local key = ActionKey(slot)
    if key and not wanted[key] and not key:match("^m:FP ") then
      if saved[key] then
        -- a second copy of something already kept (page 2 duplicates): nothing is lost by replacing it
      elseif #free > 0 then
        local dest = table.remove(free, 1)
        local label = ActionLabel(slot)
        ClearCursor(); PickupAction(slot); PlaceAction(dest); ClearCursor()
        saved[key] = true; moved[#moved + 1] = label
      else
        protect[slot] = true; stuck[#stuck + 1] = ActionLabel(slot)
      end
    end
  end
  -- 3. place the layout
  local miss = {}
  for i = 1, 12 do
    local e = L.main[i] or nil
    if not protect[i] and not PutSlot(i, e) and e then miss[#miss + 1] = e:sub(3) end
    if not protect[12 + i] then PutSlot(12 + i, e) end
  end
  for i = 1, 12 do
    local e = L.util[i]
    if not protect[60 + i] and not PutSlot(60 + i, e) and e then miss[#miss + 1] = e:sub(3) end
  end
  -- 4. keys: only the eight layout keys change; anything else they did is reported (and restored by undo)
  local rebound = {}
  if SetBinding then
    for _, k in ipairs(LAYOUT_KEYS) do
      local was = kprev[k[1]]
      if was and was ~= k[2] and not was:match("^ACTIONBUTTON") then rebound[#rebound + 1] = k[1] .. " (was " .. was .. ")" end
      SetBinding(k[1], k[2])
    end
    if SaveBindings and GetCurrentBindingSet then SaveBindings(GetCurrentBindingSet()) end
  end
  C.layoutName = which or "solo"
  P("layout: " .. L.msg .. " Switch with /fp layout solo | dungeon | heal | pvp; /fp layout undo puts back the bars and keys you had just before (per spec).")
  if #moved > 0 then P("layout: kept your other buttons, moved to the bottom-right / side bars: " .. table.concat(moved, ", ")) end
  if #stuck > 0 then P("layout: no free slot, so these stayed where they were (layout skipped that button): " .. table.concat(stuck, ", ")) end
  if #rebound > 0 then P("layout: these keys did something else before: " .. table.concat(rebound, ", ") .. " (/fp layout undo restores them)") end
  if #miss > 0 then P("layout: left empty (not trained / not in bags): " .. table.concat(miss, ", ")) end
end

---------------------------------------------------------------- Favor planner window (0.43.5)
-- Type how much Favor you need; Plan checks live prices and shows the cheapest crate + fill mix for exactly that
-- amount (each order book walked unit by unit, whole batch priced); Start makes the Work-plan project. (0.43.6)
do
  table.insert(ORDER, "favplan")
  WIN_NAME.favplan = "Favor planner"
  DEFAULT_POS.favplan = { "CENTER", "CENTER", 0, 60 }
  local FV = { busy = false }
  ns.FV = FV
  local w = MakeWin("favplan", function() return FV.Decide() end, "ForeverPlanFavorPlanButton")
  FV.w = w
  local f = w.f
  f:SetSize(640, 360)
  if f.SetBackdropColor then f:SetBackdropColor(0.06, 0.03, 0.09, 0.93) end
  w.doBtn:SetSize(400, 26)
  w.skipBtn:Hide()
  local function Txt(t, x, y, font, width, just)
    local l = f:CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall")
    l:SetPoint("TOPLEFT", x, y); l:SetText(t or "")
    if width then l:SetWidth(width); l:SetJustifyH(just or "LEFT") end
    if l.SetWordWrap then l:SetWordWrap(false) end
    return l
  end
  local function Line(y)
    local t = f:CreateTexture(nil, "ARTWORK"); t:SetColorTexture(1, 0.82, 0, 0.18); t:SetHeight(1)
    t:SetPoint("TOPLEFT", 10, y); t:SetPoint("RIGHT", -10, 0)
  end
  local function Box(x, y, wd, letters)
    local e = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    e:SetSize(wd, 20); e:SetPoint("TOPLEFT", x, y); e:SetAutoFocus(false)
    if e.SetNumeric then e:SetNumeric(true) end
    if e.SetMaxLetters then e:SetMaxLetters(letters) end
    e:SetScript("OnEnterPressed", function(self) self:ClearFocus(); FV.Plan() end)
    e:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return e
  end
  local function Short(id) return (ItemName(id):gsub("^Waylaid Crate: ", "")) end

  -- inputs
  local y1 = -28
  Txt("Favor to buy", 12, y1 - 3, "GameFontNormal")
  local needBox = Box(112, y1, 46, 4); needBox:SetText("240")
  needBox:SetScript("OnTextChanged", function(self, user) if user and FV.plan then FV.plan = nil; ns.Refresh() end end)
  Txt("(on top of what you have)", 168, y1 - 3, "GameFontDisableSmall")
  local planBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  planBtn:SetSize(90, 22); planBtn:SetPoint("TOPRIGHT", -14, y1 + 1); planBtn:SetText("Plan")
  planBtn:SetScript("OnClick", function() FV.Plan() end)
  local finBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  finBtn:SetSize(130, 22); finBtn:SetPoint("RIGHT", planBtn, "LEFT", -6, 0); finBtn:SetText("Finish my crates")
  finBtn:SetScript("OnClick", function() ns.FavorFinishProject() end)
  finBtn:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP"); GameTooltip:AddLine("Finish my crates")
    GameTooltip:AddLine("Replaces the Work plan: fill every Waylaid Crate in your bags (your own fills first, the cheapest fill bought for the rest), then hand in every filled crate at Marcy Baker.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  finBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local status = Txt("", 12, -54, "GameFontHighlightSmall", 610)
  Line(-70)

  -- the plan table
  local COLS = {
    { k = "crate", x = 14, w = 150, h = "Crate" },
    { k = "fill", x = 166, w = 150, h = "Fill with" },
    { k = "n", x = 318, w = 44, j = "RIGHT", h = "Crates" },
    { k = "fav", x = 366, w = 44, j = "RIGHT", h = "Favor" },
    { k = "cmax", x = 414, w = 66, j = "RIGHT", h = "Crate avg" },
    { k = "fmax", x = 484, w = 66, j = "RIGHT", h = "Fill unit avg" },
    { k = "net", x = 554, w = 70, j = "RIGHT", h = "Net" },
  }
  for _, c in ipairs(COLS) do Txt(c.h, c.x, -76, "GameFontDisableSmall", c.w, c.j) end
  local NR = 10
  local rows = {}
  for i = 1, NR do
    local r = {}
    for _, c in ipairs(COLS) do r[c.k] = Txt("", c.x, -92 - (i - 1) * 15, "GameFontHighlightSmall", c.w, c.j) end
    rows[i] = r
  end
  Line(-246)
  local total = Txt("", 12, -254, "GameFontNormal", 610)
  local note1 = Txt("", 12, -274, "GameFontHighlightSmall", 610)
  local note2 = Txt("", 12, -290, "GameFontHighlightSmall", 610)
  w.body:ClearAllPoints(); w.body:SetPoint("TOPLEFT", 12, -306); w.body:SetPoint("RIGHT", -10, 0); w.body:SetHeight(16)

  local function Inputs() return tonumber(needBox:GetText()) end
  local function Compute()
    local t = Inputs()
    local pl, why = ns.FavorPlan(t)
    FV.plan, FV.err, FV.live = pl, why, ns.ahOpen and true or false
    ns.Refresh()
  end
  function FV.Plan()
    needBox:ClearFocus()
    local t = Inputs()
    if not t or t <= 0 then FV.plan, FV.err = nil, "Type how much Favor you need."; ns.Refresh(); return end
    if DB then DB.favorTarget = t end
    if FV.busy then return end
    if ns.ahOpen and ns.RepCheckPrices and not ns.pc then
      FV.busy = true
      ns.RepCheckPrices(function() FV.busy = false; Compute() end)
      ns.Refresh()
    else
      Compute()
    end
  end

  function FV.Fill()
    local have, pend = CurrencyByName("Merchant's Favor") or 0, PendingFavor()
    local t = tonumber(needBox:GetText()) or 0
    status:SetText(("You have |cffffffff%d|r Favor, about |cffffffff%d|r more in crates in bags/mail (hand them in at Marcy Baker). Buying: |cffffd100%d|r."):format(have, pend, t))
    local pl = FV.plan
    local gl = pl and pl.groups or {}
    for i = 1, NR do
      local r, g = rows[i], gl[i]
      if g then
        r.crate:SetText(Short(g.cid))
        r.fill:SetText(("%d %s%s"):format(g.bq, g.bname, g.own > 0 and (" |cff66ff66(%d yours)|r"):format(g.own) or ""))
        r.n:SetText(g.n); r.fav:SetText(g.favor)
        r.cmax:SetText(money(math.floor(g.cavg))); r.fmax:SetText(g.favg and money(math.floor(g.favg)) or "yours")
        r.net:SetText(money(g.net))
      else
        for _, c in ipairs(COLS) do r[c.k]:SetText("") end
      end
    end
    if #gl > NR then rows[NR].crate:SetText(("|cff888888+%d more crate types|r"):format(#gl - NR + 1)) end
    if FV.busy then
      total:SetText("|cff888888Checking live prices...|r"); note1:SetText(""); note2:SetText("")
    elseif pl then
      total:SetText(("+%d Favor for |cffffffff%s|r net  (|cffffffff%s|r per Favor),  %s up front"):format(pl.favor, money(pl.net), money(math.floor(pl.per)), money(pl.up)))
      local age = math.floor((time() - (pl.made or time())) / 60)
      note1:SetText(("Whole batch priced listing by listing (the cheapest mix for exactly this amount). Prices: %s, %d min ago. Net = after the silver each crate pays back."):format(
        FV.live and "live search" or "last full scan", age))
      if pl.favor < pl.need then
        note2:SetText(("|cffff5555Short by %d Favor: %s.|r"):format(pl.need - pl.favor, tostring(pl.why)))
      elseif pl.up > (pl.gold or 0) then
        note2:SetText(("|cffff5555Up front %s is more than your gold (%s).|r"):format(money(pl.up), money(pl.gold or 0)))
      else
        note2:SetText("Each buy step pays up to the dearest listing this plan takes +2%." .. (pl.favor > pl.need and (" %d Favor over: crates come in 5-30."):format(pl.favor - pl.need) or ""))
      end
    else
      for i = 1, NR do for _, c in ipairs(COLS) do rows[i][c.k]:SetText("") end end
      total:SetText(FV.err and ("|cffffaa00" .. FV.err .. "|r") or "|cff888888Type the Favor you need and press Plan (at the AH for live prices).|r")
      note1:SetText(""); note2:SetText("")
    end
  end

  function FV.Decide()
    pcall(FV.Fill)
    if FV.busy then
      local pc = ns.pc
      return { label = pc and ("Searching %d/%d..."):format(pc.i or 0, #(pc.ids or {})) or "Searching...", text = "" }
    end
    local pl = FV.plan
    local running = ns.FavorProjectRunning and ns.FavorProjectRunning()
    local cur = running and DB.genPlan and DB.genPlan.title or nil
    if not pl then
      return { label = "Plan", text = (running and ("Work plan now: '%s' (still running). "):format(cur) or "") .. (ns.ahOpen and "" or "At the AH the plan uses live prices."), run = FV.Plan }
    end
    if time() - (pl.made or 0) > 600 then return { label = "Re-plan (prices over 10 min old)", text = "", run = FV.Plan } end
    if running then
      return { label = ("Start: +%d Favor (replaces '%s')"):format(pl.favor, cur), text = ("The Work plan '%s' is not finished: starting replaces it. Hand in any filled crates you hold anyway (Marcy Baker)."):format(cur),
               run = function() if ns.FavorStart(pl, true) then FV.plan = nil end end }
    end
    return { label = ("Start project: +%d Favor"):format(pl.favor), text = "Makes the Work-plan project: buy, mailbox, fill, hand in at Marcy Baker.",
             run = function() if ns.FavorStart(pl) then FV.plan = nil end end }
  end
  f:HookScript("OnShow", function()
    if DB and DB.favorTarget and not needBox:HasFocus() then needBox:SetText(tostring(DB.favorTarget)) end
    pcall(FV.Fill)
  end)
end

SLASH_FOREVERPLAN1 = "/fp"
SlashCmdList.FOREVERPLAN = function(msg)
  msg = (msg or ""):lower():match("^%s*(.-)%s*$")
  local verb, arg = msg:match("^(%S+)%s*(.*)$")
  local WK = { plan = "plan", sweep = "sweep", rep = "rep", favor = "favplan", favour = "favplan", favplan = "favplan", planner = "favplan", writs = "writs", flips = "flips", gear = "gear", repost = "repost" }
  if (verb == "show" or verb == "hide") and arg ~= "" and arg ~= "all" then
    if WK[arg] then ns.ShowWin(WK[arg], verb == "show") else P("windows: plan, sweep, rep, writs") end
    return
  end
  if msg == "scan" then ns.StartScan()
  elseif msg == "sweep" then ns.Press("sweep")
  elseif msg == "rep" then ns.Press("rep")
  elseif msg == "favor" or msg == "favour" then ns.ShowWin("favplan", true)
  elseif msg == "crates" or msg == "finish" then ns.FavorFinishProject()
  elseif (verb == "favor" or verb == "favour") and tonumber((arg or ""):match("^(%S+)")) then
    local a1, a2 = arg:match("^(%S+)%s*(%S*)")
    ns.MakeFavorProject(tonumber(a1), tonumber(a2))
  elseif msg == "next" or msg == "do" then ForeverPlan_Next()
  elseif msg == "skip" then ns.Advance("skipped step")
  elseif msg == "reset" then CharDB().progress = nil; ns.Refresh(); P("plan progress reset")
  elseif msg == "graph" then ns.ScanRecipes()
  elseif msg == "autograph off" then DB.ui.autograph = false; P("daily recipe graph off")
  elseif msg == "autoscan off" then DB.ui.autoscan = false; P("auto-scan off")
  elseif msg == "autoscan on" then DB.ui.autoscan = true; P("auto-scan on")
  elseif msg == "hide" or msg == "hide all" then for _, k in ipairs(ORDER) do ns.ShowWin(k, false) end
  elseif msg == "show" or msg == "show all" or msg == "" then for _, k in ipairs(ORDER) do ns.ShowWin(k, true) end
  elseif msg == "sample" then
    local s = ns.search
    if not s then P("no search yet") return end
    P(("%s (%s), %d rows"):format(ItemName(s.itemID), tostring(s.kind), #(s.rows or {})))
    for i = 1, math.min(5, #(s.rows or {})) do
      local r = s.rows[i]
      P(("  qty %d  unit %s  buyout %s %s"):format(r.qty, money(r.unit), r.buyout and money(r.buyout) or "-", r.mine and "(mine)" or ""))
    end
  elseif msg == "propose" or msg == "plan" then
    local p, err = ns.BuildProposal()
    if not p then P("no proposal: " .. tostring(err)) else ns.ShowProposal() end
  elseif msg == "sold" or msg == "today" then
    P(ns.TodayLine())
    local R = PLRules()
    for _, id in ipairs(R.work or {}) do
      local c, ci = Capture(id, R)
      local td = ns.SoldSince(ns.TodayStart())[ItemName(id)]
      P(("  %s: today %d sold (%s) | c %.1f%% (%d of %d market sales, %d of %d since Market.lua)"):format(ItemName(id),
        td and td.n or 0, money(td and td.net or 0), c * 100, ci.sold, ci.mkt, ci.newSold, ci.newMkt))
    end
  elseif msg == "products" or msg == "prod" then ns.ShowWin("prod", true)
  elseif msg == "herbs" then ns.ShowWin("herbs", true)
  elseif msg == "writs" or msg == "writ" then ns.ShowWin("writs", true)
  elseif msg == "gear" then ns.ShowWin("gear", true)
  elseif msg == "gearcheck" then if ns.GearCheck then ns.GearCheck() end
  elseif msg == "macros" or msg == "macro" then ns.MakeMacros()
  elseif msg == "bars" then ns.SnapshotBars()
  elseif msg == "layout" or msg == "layout solo" then ns.ApplyLayout(false, "solo")
  elseif msg == "layout dungeon" or msg == "layout dung" then ns.ApplyLayout(false, "dungeon")
  elseif msg == "layout heal" or msg == "layout holy" then ns.ApplyLayout(false, "heal")
  elseif msg == "layout pvp" or msg == "layout bg" then ns.ApplyLayout(false, "pvp")
  elseif msg == "layout undo" then ns.ApplyLayout(true)
  elseif msg == "quests" then ns.SnapshotQuests()
  elseif msg == "ah" or msg == "ah neutral" or msg == "ah faction" then
    if msg == "ah neutral" then ns.ahForce = true elseif msg == "ah faction" then ns.ahForce = false end
    if ns.ahOpen and ns.ahForce ~= nil then ns.ahNeutral = ns.ahForce end
    P(("auction house: %s (zone %s / %s)%s"):format(ns.ahNeutral and "NEUTRAL, kept separate" or "faction", GetZoneText() or "?",
      GetSubZoneText() or "?", ns.ahOpen and "" or "; open the AH to apply"))
  elseif verb == "repost" then ns.RP.Command(arg)
  elseif verb == "trade" or verb == "trader" then ns.TR.Command(arg)
  elseif verb == "vuhdo" or verb == "vd" then ns.VD.Command(arg)
  elseif verb == "clog" or verb == "combatlog" then ns.CL.Command(arg)
  elseif verb == "tape" then ns.TapeCommand(arg)
  elseif verb == "meter" then ns.MT.Command(arg)
  elseif verb == "snipe" then ns.SN.Command(arg)
  elseif verb == "watch" then ns.WT.Command(arg)
  elseif verb == "baits" or verb == "bait" then ns.BaitReport()
  elseif msg == "replog" then ns.RepLogPrint()
  elseif msg:match("^rep %d+$") then
    local n = tonumber(msg:match("%d+"))
    if ns.ahOpen and not ns.RepLiveFresh() then P("checking live prices first..."); ns.RepCheckPrices(function() ns.MakeRepProject(n) end)
    else ns.MakeRepProject(n) end
  elseif msg == "receipts on" then DB.receiptStop = nil; P("receipts resumed")
  elseif msg == "autocrate off" then DB.ui.autoCrate = false; P("crate auto hand-in off")
  elseif msg == "autocrate on" then DB.ui.autoCrate = nil; P("crate auto hand-in on")
  elseif msg == "bar" then ns.ToggleBar()
  elseif msg == "sets" then if ns.DumpSets then ns.DumpSets() end
  elseif msg == "mix" or msg == "flasks" then
    ns.ShowWin("mix", true); ns.Refresh()
  elseif msg:match("^mix ") then
    local g, st = msg:match("^mix (%d+)%s*([%d%.]*)")
    if not g then P("usage: /fp mix <gold> [step %]   e.g. /fp mix 800   or /fp mix 800 1 (sell price -1% per flask of a kind)") return end
    DB.bb = DB.bb or { phase = "price" }
    if tonumber(st) then DB.bb.mixStep = tonumber(st) / 100 end
    DB.bb.mixG = tonumber(g)
    ns.BB.PlanMix(tonumber(g) * 10000, DB.bb.mixStep)
  elseif msg == "builder" or msg == "bag" or msg == "bags" or msg:match("^bags %d+$") then
    local n = tonumber(msg:match("^bags (%d+)$"))
    if n and DB.bb and DB.bb.phase ~= "buy" and DB.bb.phase ~= "craft" then DB.bb.n = n end
    if n and not DB.bb then DB.bb = { phase = "price", n = n } end
    ns.ShowWin("build", true)
  elseif msg == "patterns" or msg == "pats" or msg:match("^patterns ") or msg:match("^pats ") then
    local pr = msg:match("^%a+ (.+)$")
    if pr and pr ~= "" then DB.ui.patProf = pr:gsub("^%l", string.upper); if ns.PT then ns.PT.cache = nil end end
    ns.ShowWin("pats", true)
  elseif msg == "flips" or msg == "flip" then DB.ui.flipOthers = false; ns.ShowWin("flips", true)
  elseif msg == "flips all" then DB.ui.flipOthers = true; ns.ShowWin("flips", true); P("Flips: showing recipes from all professions (/fp flips for yours only)")
  elseif msg == "flipresearch" then local t = ns.FlipResearch(true) or {}; P(("flip research: %d profitable recipes"):format(#t)); for k = 1, math.min(10, #t) do local x = t[k]; P(("  %s (%s%s): %d crafts, %s"):format(x.name, x.prof, x.learned and "" or ", not learned", x.crafts, money(x.profit))) end
  elseif msg == "flipauto off" then DB.ui.flipAuto = false; P("flip price auto-refresh off")
  elseif msg == "flipauto on" then DB.ui.flipAuto = true; P("flip price auto-refresh on")
  elseif msg == "itemcache" then local n = ns.CacheRecipeItems(true); if n == 0 then P("all recipe items already known") end
  elseif msg == "writauto off" then DB.ui.writAuto = false; P("writ price auto-refresh off")
  elseif msg == "writauto on" then DB.ui.writAuto = true; P("writ price auto-refresh on")
  elseif msg == "sellers" or msg:match("^sellers ") then
    local q = (msg:match("^sellers%s+(.+)$") or ""):lower()
    local list = {}
    for nm, sv in pairs(DB.sellers or {}) do
      local items, cnt = {}, 0
      for id, it in pairs(sv.items or {}) do
        local iname = ItemName(id)
        if q == "" or nm:lower():find(q, 1, true) or iname:lower():find(q, 1, true) then
          cnt = cnt + (it.n or 0); items[#items + 1] = ("%s @%s"):format(iname, money(it.p or 0))
        end
      end
      if cnt > 0 then list[#list + 1] = { nm = nm, cnt = cnt, items = items, last = sv.last or 0 } end
    end
    table.sort(list, function(a, b) return a.cnt > b.cnt end)
    P(("%d sellers seen%s (single-seller price levels only):"):format(#list, q ~= "" and (" for '" .. q .. "'") or ""))
    for i = 1, math.min(15, #list) do
      local x = list[i]
      P(("  %s - seen %dx, last %d min ago: %s"):format(x.nm, x.cnt, math.floor((time() - x.last) / 60), table.concat(x.items, "; ", 1, math.min(4, #x.items))))
    end
  elseif msg == "herbauto off" then DB.ui.herbAuto = false; P("herb auto-refresh off")
  elseif msg == "herbauto on" then DB.ui.herbAuto = true; P("herb auto-refresh on")
  elseif msg == "prodauto off" then DB.ui.prodAuto = false; P("product auto-refresh off")
  elseif msg == "prodauto on" then DB.ui.prodAuto = true; P("product auto-refresh on")
  elseif msg == "preview" then ns.ShowProposal()
  elseif msg == "proj" or msg == "project" then ns.ShowWin("proj", true)
  elseif msg == "file" then
    if DB.genPlan then DB.genPlan.active = false end
    P("back to the Plan.lua plan"); ns.Refresh()
  elseif msg == "auto off" then ForeverPlan_Policy.planner = ForeverPlan_Policy.planner or {}; ForeverPlan_Policy.planner.autoPropose = false; P("auto-propose off (until /reload)")
  elseif msg == "auto on" then ForeverPlan_Policy.planner = ForeverPlan_Policy.planner or {}; ForeverPlan_Policy.planner.autoPropose = true; P("auto-propose on")
  elseif msg == "client" or msg:match("^client ") then
    local cl = ns.Client()
    local a2 = msg:match("^client%s+(.+)$")
    if a2 == "record" then cl.record = true
    elseif a2 == "read" then cl.record = false
    elseif a2 and a2:match("^name %S+$") then cl.id = a2:match("^name (%S+)$")
    elseif a2 then P("/fp client [record|read|name <id>]") end
    P(("client %s: %s"):format(cl.id, cl.record and "|cff55ff55records AH data|r (scans, price and search history, sellers)"
      or "|cffffcc00reader|r - live AH searches only, no market data saved (scans off)"))
  elseif msg == "sync" then P(ns.SY and ns.SY.Status() or "sync: Sync.lua is not loaded (restart WoW)")
  elseif msg == "sync mine" then P(ns.SY and ns.SY.Mine() or "sync: Sync.lua is not loaded (restart WoW)")
  elseif msg == "status" then
    local c = CharDB()
    local n = 0
    for _ in pairs(c.recipes) do n = n + 1 end
    P(("v%s | char %s | client %s (%s) | %d professions exported | last scan %s"):format(VERSION, CharKey(), ns.Client().id,
      ns.Client().record and "records AH" or "reader", n,
      DB.lastFullScan and (math.floor((time() - DB.lastFullScan) / 60) .. " min ago") or "never"))
  else
    P("/fp [show|hide] [plan|sweep|rep] | scan | next | sweep | rep | skip | reset | graph | status | autoscan on|off")
  end
end


-- 0.55.8 quote test (/fpq): two buttons, each a real click (the game wants a key press or click for both calls).
-- 1 = price check for 100 Dreamfoil, 2 = confirm only 1 unit. Answers whether a confirm may buy fewer units
-- than the price check asked for. Gold spent between the confirm and the result tells how many units were bought.
;(function()
  local ID, ASK, BUY = 13463, 100, 1
  local f, st, T = nil, nil, {}
  local function TP() return GetTimePreciseSec and GetTimePreciseSec() or GetTime() end
  local function Say(s)
    local ms = T.t0 and math.floor((TP() - T.t0) * 1000 + 0.5) or 0
    local line = ("+%d ms  %s"):format(ms, s)
    Log("qtest: " .. line); P("qtest: " .. line)
    T.lines = T.lines or {}; table.insert(T.lines, line); while #T.lines > 7 do table.remove(T.lines, 1) end
    if st then st:SetText(table.concat(T.lines, "\n")) end
  end
  local function G(c) return c and ("%.4fg"):format(c / 10000) or "?" end
  local ev = CreateFrame("Frame")
  for _, e in ipairs({ "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED",
    "COMMODITY_PURCHASE_FAILED", "AUCTION_HOUSE_SHOW_ERROR", "UI_ERROR_MESSAGE", "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT", "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED", "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" }) do
    pcall(ev.RegisterEvent, ev, e)
  end
  ev:SetScript("OnEvent", function(_, e, a1, a2)
    if not T.on or TP() - (T.last or 0) > 15 then return end
    if e == "COMMODITY_PRICE_UPDATED" then
      T.unit, T.total = a1, a2
      local left = C_AuctionHouse.GetQuoteDurationRemaining and C_AuctionHouse.GetQuoteDurationRemaining()
      Say(("QUOTE x%d: unit %s, total %s, quote valid %s s"):format(ASK, G(a1), G(a2), tostring(left)))
    elseif e == "COMMODITY_PURCHASE_SUCCEEDED" then
      local spent = (T.money or 0) - GetMoney()
      Say(("PURCHASE SUCCEEDED, gold spent so far %s"):format(G(spent)))
      C_Timer.After(1.5, function()
        local sp = (T.money or 0) - GetMoney()
        local n = (T.unit and T.unit > 0) and sp / T.unit or 0
        Say(("after 1.5 s: spent %s = about %.1f units at the quoted %s"):format(G(sp), n, G(T.unit)))
      end)
    elseif e == "COMMODITY_PURCHASE_FAILED" or e == "COMMODITY_PRICE_UNAVAILABLE" then Say(e)
    elseif e == "AUCTION_HOUSE_SHOW_ERROR" or e == "UI_ERROR_MESSAGE" then Say(("%s %s %s"):format(e, tostring(a1), tostring(a2)))
    else Say(e:gsub("AUCTION_HOUSE_THROTTLED_", "")) end
  end)
  local function Btn(parent, text, x, y, w, fn)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 26); b:SetPoint("TOPLEFT", x, y); b:SetText(text); b:SetScript("OnClick", fn)
    return b
  end
  local function Make()
    local ok, fr = pcall(CreateFrame, "Frame", "ForeverPlanQTest", UIParent, "BasicFrameTemplateWithInset")
    if not ok then fr = CreateFrame("Frame", "ForeverPlanQTest", UIParent) end
    f = fr
    f:SetSize(420, 220); f:SetPoint("CENTER", 0, 120); f:SetFrameStrata("DIALOG")
    f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving); f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if not ok then local bg = f:CreateTexture(nil, "BACKGROUND"); bg:SetAllPoints(); bg:SetColorTexture(0, 0, 0, 0.85) end
    local t = f:CreateFontString(nil, "OVERLAY", "GameFontNormal"); t:SetPoint("TOP", 0, -6)
    t:SetText(("Quote test: price check x%d, then confirm x%d"):format(ASK, BUY))
    Btn(f, ("1. Price check x%d"):format(ASK), 14, -32, 190, function()
      if not ns.ahOpen then Say("open the auction house first") return end
      T = { on = true, t0 = TP(), last = TP(), money = GetMoney() }
      ns.qtestUntil = GetTime() + 20   -- 0.55.9: no addon searches meanwhile (one queued search drops our price check)
      local okS, err = pcall(C_AuctionHouse.StartCommoditiesPurchase, ID, ASK)
      Say(okS and ("price check sent: Dreamfoil x%d (addon searches paused 20 s)"):format(ASK) or ("price check error: " .. tostring(err)))
    end)
    Btn(f, ("2. Confirm x%d"):format(BUY), 214, -32, 190, function()
      if not T.on then Say("press 1 first") return end
      T.last = TP(); T.money = GetMoney(); ns.qtestUntil = GetTime() + 10
      local okC, err = pcall(C_AuctionHouse.ConfirmCommoditiesPurchase, ID, BUY)
      Say(okC and ("confirm sent: x%d (quote was for x%d)"):format(BUY, ASK) or ("confirm error: " .. tostring(err)))
    end)
    Btn(f, "Cancel quote", 14, -186, 120, function()
      pcall(C_AuctionHouse.CancelCommoditiesPurchase); ns.qtestUntil = nil; Say("quote cancelled, searches resume")
    end)
    Btn(f, "Close", 284, -186, 120, function() ns.qtestUntil = nil; f:Hide() end)
    st = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    st:SetPoint("TOPLEFT", 16, -66); st:SetWidth(390); st:SetJustifyH("LEFT")
    st:SetText("Open the AH, stop Snipe, then press 1 and, once the quote shows, press 2.")
  end
  if ns.SN and ns.SN.QueueBusy then
    local old = ns.SN.QueueBusy
    ns.SN.QueueBusy = function(...) if ns.qtestUntil and GetTime() < ns.qtestUntil then return true end return old(...) end
  end
  SLASH_FOREVERPLANQTEST1 = "/fpq"
  SlashCmdList.FOREVERPLANQTEST = function()
    if not f then Make() end
    f:Show()
  end
end)()

-- 0.57.2 cancel test (/fpc): post 1 Dreamfoil far above market (nobody buys it), then try to cancel it in different
-- ways and log exactly what the client and the AH do. 16 Dec 15:42: 16 of 18 bait cancels lost to the sale, the first
-- cancel never answered. Every line goes to chat and DB.cxTest (kept for analysis).
;(function()
  local ID, PRICE = 13463, 15000
  local f, st, T = nil, nil, {}
  local function TP() return GetTimePreciseSec and GetTimePreciseSec() or GetTime() end
  local function Say(s)
    local ms = T.t0 and math.floor((TP() - T.t0) * 1000 + 0.5) or 0
    local line = ("+%d ms  %s"):format(ms, s)
    Log("ctest: " .. line); P("ctest: " .. line)
    DB.cxTest = DB.cxTest or {}; table.insert(DB.cxTest, date("%H:%M:%S") .. " run " .. tostring(T.run or 0) .. " " .. line)
    while #DB.cxTest > 600 do table.remove(DB.cxTest, 1) end
    T.lines = T.lines or {}; table.insert(T.lines, line); while #T.lines > 9 do table.remove(T.lines, 1) end
    if st then st:SetText(table.concat(T.lines, "\n")) end
  end
  local function Owned(aid)
    local n = C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetNumOwnedAuctions() or 0
    for i = 1, n do
      local o = C_AuctionHouse.GetOwnedAuctionInfo(i)
      if o and o.auctionID == aid then return "listed(status " .. tostring(o.status) .. ")", n end
    end
    return "not in owned list", n
  end
  local function State()
    local aid = T.aid
    local can = aid and C_AuctionHouse.CanCancelAuction and select(2, pcall(C_AuctionHouse.CanCancelAuction, aid))
    local rdy = C_AuctionHouse.IsThrottledMessageSystemReady and C_AuctionHouse.IsThrottledMessageSystemReady()
    local own, n = "?", 0
    if aid then own, n = Owned(aid) end
    return ("canCancel=%s ready=%s owned=%s (%d owned)"):format(tostring(can), tostring(rdy), own, n)
  end
  local ev = CreateFrame("Frame")
  for _, e in ipairs({ "AUCTION_HOUSE_AUCTION_CREATED", "OWNED_AUCTIONS_UPDATED", "AUCTION_CANCELED", "AUCTION_HOUSE_SHOW_ERROR",
    "AUCTION_HOUSE_SHOW_NOTIFICATION", "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION", "UI_ERROR_MESSAGE", "PLAYER_MONEY",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED", "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT", "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", "AUCTION_HOUSE_THROTTLED_SYSTEM_READY", "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN" }) do
    pcall(ev.RegisterEvent, ev, e)
  end
  ev:SetScript("OnEvent", function(_, e, a1, a2, a3)
    if not T.on or TP() - (T.last or 0) > 30 then return end
    if e == "AUCTION_HOUSE_AUCTION_CREATED" and type(a1) == "number" then T.aid = a1; T.createdT = TP() end
    if e == "PLAYER_MONEY" then Say(("money %+d copper"):format(GetMoney() - (T.money or GetMoney()))); T.money = GetMoney() return end
    Say(("%s %s %s %s"):format(e:gsub("AUCTION_HOUSE_THROTTLED_", "T_"):gsub("AUCTION_HOUSE_", "AH_"), tostring(a1 or ""), tostring(a2 or ""), tostring(a3 or "")))
  end)
  -- watch canCancel / owned / ready every 100 ms for 30 s after the post and log each change
  local sam = CreateFrame("Frame")
  local acc, lastS = 0, nil
  sam:SetScript("OnUpdate", function(_, el)
    if not T.on or not T.aid or TP() - (T.t0 or 0) > 30 then return end
    acc = acc + el; if acc < 0.1 then return end; acc = 0
    local s = State()
    if s ~= lastS then lastS = s; Say("state: " .. s) end
  end)
  local function Cancel(how)
    if not T.aid then Say("no test auction yet (press 1 and wait for AUCTION_CREATED)") return end
    T.last = TP(); T.tries = (T.tries or 0) + 1
    Say(("cancel #%d (%s) pressed, %s since created; before: %s"):format(T.tries, how,
      T.createdT and ("%.2fs"):format(TP() - T.createdT) or "?", State()))
    local okC, r1, r2 = pcall(C_AuctionHouse.CancelAuction, T.aid)
    Say(("CancelAuction returned ok=%s %s %s"):format(tostring(okC), tostring(r1), tostring(r2)))
  end
  local function Btn(parent, text, x, y, w, fn)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 26); b:SetPoint("TOPLEFT", x, y); b:SetText(text); b:SetScript("OnClick", fn)
    return b
  end
  local function Make()
    local ok, fr = pcall(CreateFrame, "Frame", "ForeverPlanCTest", UIParent, "BasicFrameTemplateWithInset")
    if not ok then fr = CreateFrame("Frame", "ForeverPlanCTest", UIParent) end
    f = fr
    f:SetSize(460, 290); f:SetPoint("CENTER", 0, 140); f:SetFrameStrata("DIALOG")
    f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving); f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if not ok then local bg = f:CreateTexture(nil, "BACKGROUND"); bg:SetAllPoints(); bg:SetColorTexture(0, 0, 0, 0.85) end
    local t = f:CreateFontString(nil, "OVERLAY", "GameFontNormal"); t:SetPoint("TOP", 0, -6)
    t:SetText(("Cancel test: 1 Dreamfoil @ %.2fg (above market, won't sell)"):format(PRICE / 10000))
    Btn(f, "1. Post test auction", 14, -32, 140, function()
      if not ns.ahOpen then Say("open the auction house first") return end
      local bag, slot = FindInBags(ID)
      if not bag then Say("no Dreamfoil in bags") return end
      T = { on = true, t0 = TP(), last = TP(), money = GetMoney(), run = ((DB.cxRun or 0) + 1) }
      DB.cxRun = T.run; lastS = nil
      ns.qtestUntil = GetTime() + 40   -- no addon searches meanwhile
      local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
      local okP, needs = pcall(C_AuctionHouse.PostCommodity, loc, 1, 1, PRICE)
      Say(("post sent ok=%s needsConfirm=%s (searches paused 40 s)"):format(tostring(okP), tostring(needs)))
      if okP and needs then T.pc = { loc = loc } ; Say("the AH wants a confirm: press 1b") end
    end)
    Btn(f, "1b. Confirm post", 160, -32, 120, function()
      if not (T.pc) then Say("nothing to confirm") return end
      T.last = TP()
      local okC = pcall(C_AuctionHouse.ConfirmPostCommodity, T.pc.loc, 1, 1, PRICE); T.pc = nil
      Say("confirm post sent ok=" .. tostring(okC))
    end)
    Btn(f, "2. Cancel (click)", 14, -62, 140, function() Cancel("click") end)
    Btn(f, "3. Query owned", 160, -62, 120, function()
      T.last = TP()
      local po = (Enum and Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Price) or 0
      local okQ = pcall(C_AuctionHouse.QueryOwnedAuctions, { { sortOrder = po, reverseSort = false } })
      Say("QueryOwnedAuctions sent ok=" .. tostring(okQ) .. "; " .. State())
    end)
    Btn(f, "4. Cancel via timer", 286, -62, 160, function()
      Say("timer cancel armed: fires 0.2 s after this click, outside the click")
      C_Timer.After(0.2, function() Cancel("timer, no click") end)
    end)
    Btn(f, "Close", 326, -256, 120, function() ns.qtestUntil = nil; T.on = false; f:Hide() end)
    st = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    st:SetPoint("TOPLEFT", 16, -96); st:SetWidth(430); st:SetJustifyH("LEFT")
    st:SetText("Don't scroll Snipe during the test. Press 1, wait for AUCTION_CREATED, then follow the plan.")
  end
  SLASH_FOREVERPLANCTEST1 = "/fpc"
  SlashCmdList.FOREVERPLANCTEST = function()
    if not f then Make() end
    f:Show()
  end
end)()
