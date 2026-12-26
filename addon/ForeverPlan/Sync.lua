-- ForeverPlan Sync.lua: merges what your other machine recorded (SyncData.lua, written by the sync helper) into this
-- machine's saved data at login or /reload, so sales, posts, crafts, recipes, bank and settings match on both.
-- It never touches the game itself. /fp sync shows what came in; /fp sync mine sends this machine's settings.
-- Imported records carry src = "<machine>", so they are never sent back as if they happened here.
local ADDON, ns = ...
local SY = {}
ns.SY = SY
local MAIL_TOL = 45   -- two reads of the same mail give arrival times a few seconds apart

local function CharKey() return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?") end
local function Copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = Copy(x) end
  return t
end
-- replace a table's content but keep the table itself: other code may hold a reference to it
local function Fill(t, v)
  for k in pairs(t) do t[k] = nil end
  for k, x in pairs(v) do t[k] = Copy(x) end
end
local function Sig(v)
  if type(v) ~= "table" then return type(v):sub(1, 1) .. tostring(v) end
  local ks = {}
  for k in pairs(v) do ks[#ks + 1] = k end
  table.sort(ks, function(a, b) return type(a) .. tostring(a) < type(b) .. tostring(b) end)
  for i, k in ipairs(ks) do ks[i] = tostring(k) .. "=" .. Sig(v[k]) end
  return "{" .. table.concat(ks, ",") .. "}"
end

---------------------------------------------------------------- settings: the machine that changed one last wins
-- get returns only the choices you make, not live state (counts, current step, window positions)
local SET = {
  trade = { get = function(DB) local c = DB.trade; if not c then return end; local v = Copy(c); v.st = nil; return v end,
            put = function(DB, v) DB.trade = DB.trade or {}; local st = DB.trade.st; Fill(DB.trade, v); DB.trade.st = st end },
  mixw = { get = function(DB) local c = DB.mixw; if not c then return end
             return Copy({ v = c.v, sel = c.sel, max = c.max, extra = c.extra, budget = c.budget, minP = c.minP, gap = c.gap, step = c.step }) end,
           put = function(DB, v) DB.mixw = DB.mixw or {}; for k, x in pairs(v) do DB.mixw[k] = Copy(x) end end },
  prod = { get = function(DB) if not (DB.prodOff or DB.prodAddList) then return end
             return { off = Copy(DB.prodOff or {}), add = Copy(DB.prodAddList or {}) } end,
           put = function(DB, v) DB.prodOff, DB.prodAddList = Copy(v.off or {}), Copy(v.add or {}) end },
  builder = { get = function(DB) if not (DB.bbOff or DB.bbAdd) then return end
                return { off = Copy(DB.bbOff or {}), add = Copy(DB.bbAdd or {}) } end,
              put = function(DB, v) DB.bbOff, DB.bbAdd = Copy(v.off or {}), Copy(v.add or {}) end },
  watch = { get = function(DB) if not DB.watch then return end; return { list = Copy(DB.watch), ver = DB.watchVer } end,
            put = function(DB, v) DB.watch, DB.watchVer = Copy(v.list), v.ver end },
}

local function State(DB)
  DB.sync = DB.sync or {}
  local s = DB.sync
  s.sig, s.t = s.sig or {}, s.t or {}
  return s
end

-- at logout and /reload: note which settings changed since the last login, and leave a copy for the other machine
function SY.Stamp(DB)
  local s = State(DB)
  s.out = {}
  for k, d in pairs(SET) do
    local v = d.get(DB)
    if v then
      local g = Sig(v)
      if s.mine or (s.sig[k] and s.sig[k] ~= g) then s.t[k] = time() end
      s.sig[k] = g
      if s.t[k] then s.out[k] = v end
    end
  end
  s.mine = nil
end

---------------------------------------------------------------- records
local function SortByTime(t) table.sort(t, function(a, b) return (a.t or 0) < (b.t or 0) end) end

local function ImportMails(DB, list)
  DB.sales, DB.seenMail, DB.seenMailN = DB.sales or {}, DB.seenMail or {}, DB.seenMailN or {}
  local by, added, me = {}, 0, UnitName("player")
  local function K(r) return tostring(r.subj) .. "|" .. tostring(r.bid) end
  for _, r in ipairs(DB.sales) do local k = K(r); by[k] = by[k] or {}; table.insert(by[k], r) end
  for _, m in ipairs(list or {}) do
    local k, per, have = K(m), {}, 0
    by[k] = by[k] or {}
    for _, r in ipairs(by[k]) do
      if math.abs((r.t or 0) - m.t) <= MAIL_TOL then
        -- the same mail is logged again with 0 gold once the gold is taken, so count per gold value
        local g = r.money or 0
        per[g] = (per[g] or 0) + 1
        if per[g] > have then have = per[g] end
      end
    end
    for _ = have + 1, m.c or 1 do
      local r = { t = m.t, subj = m.subj, money = m.money, type = m.type, item = m.item, bid = m.bid, buyout = m.buyout,
                  dep = m.dep, cut = m.cut, src = m.src or "?", char = (m.char == me) and CharKey() or m.char }
      DB.sales[#DB.sales + 1] = r
      table.insert(by[k], r)
      added = added + 1
    end
    -- the mail may still be in the mailbox here: mark it as seen so that it isn't recorded a second time
    if m.char == me then
      for _, g in ipairs((m.money or 0) ~= 0 and { m.money, 0 } or { 0 }) do
        for _, dt in ipairs({ -MAIL_TOL, 0, MAIL_TOL }) do
          local key = m.subj .. "|" .. tostring(g) .. "|" .. math.floor((m.t + dt) / 1800)
          if (DB.seenMailN[key] or 0) < (m.c or 1) then DB.seenMailN[key] = m.c or 1 end
          DB.seenMail[key] = DB.seenMail[key] or m.t
        end
      end
    end
  end
  if added > 0 then SortByTime(DB.sales) end
  return added
end

-- posts and crafts happen on one machine only. A record that grew since the last import (a longer craft batch,
-- a deposit filled in later) replaces the earlier copy; your own records are never changed.
local function ImportList(DB, name, list, key)
  DB[name] = DB[name] or {}
  local L, by, added = DB[name], {}, 0
  for i, r in ipairs(L) do by[key(r)] = i end
  for _, r in ipairs(list or {}) do
    local i = by[key(r)]
    if not i then
      L[#L + 1] = Copy(r); by[key(r)] = #L; added = added + 1
    elseif L[i].src then
      L[i] = Copy(r)
    end
  end
  if added > 0 then SortByTime(L) end
  return added
end

function SY.Import(DB, S)
  if type(S) ~= "table" or S.v ~= 1 then return end
  local s, n = State(DB), { sets = {}, profs = {} }
  n.mails = ImportMails(DB, S.sales)
  n.posts = ImportList(DB, "posts", S.posts, function(r) return ("%s|%s|%s|%s"):format(tostring(r.t), tostring(r.id), tostring(r.q), tostring(r.p)) end)
  n.crafts = ImportList(DB, "crafts", S.crafts, function(r) return tostring(r.t) .. "|" .. tostring(r.sid) end)
  for _, k in ipairs({ "dep", "postTie" }) do
    DB[k] = DB[k] or {}
    for id, v in pairs(S[k] or {}) do
      if (v.t or 0) > ((DB[k][id] or {}).t or 0) then DB[k][id] = Copy(v) end
    end
  end
  DB.chars = DB.chars or {}
  for nm, c in pairs(S.chars or {}) do
    local key = (nm == UnitName("player")) and CharKey() or nil
    if not key then for k in pairs(DB.chars) do if k:match("^([^-]+)") == nm then key = k end end end
    if key then
      DB.chars[key] = DB.chars[key] or {}
      local me = DB.chars[key]
      me.recipes = me.recipes or {}
      for prof, p in pairs(c.recipes or {}) do
        if (p.time or 0) > ((me.recipes[prof] or {}).time or 0) then me.recipes[prof] = Copy(p); n.profs[#n.profs + 1] = prof end
      end
      if c.bank and (c.bankTime or 0) > (me.bankTime or 0) then me.bank, me.bankTime = Copy(c.bank), c.bankTime; n.bank = true end
    end
  end
  for k, r in pairs(S.set or {}) do
    local d = SET[k]
    if d and type(r) == "table" and r.v and (r.t or 0) > (s.t[k] or 0) then
      d.put(DB, r.v)
      s.t[k], s.sig[k] = r.t, Sig(d.get(DB))
      n.sets[#n.sets + 1] = k
    end
  end
  s.last = { t = time(), made = S.t, mails = n.mails, posts = n.posts, crafts = n.crafts, sets = #n.sets, profs = #n.profs }
  return n
end

function SY.Summary(n)
  local out = {}
  local function add(c, one, many) if c > 0 then out[#out + 1] = c .. " " .. (c == 1 and one or many) end end
  add(n.mails, "auction mail", "auction mails"); add(n.posts, "post", "posts"); add(n.crafts, "craft", "crafts")
  if #n.profs > 0 then out[#out + 1] = "recipes (" .. table.concat(n.profs, ", ") .. ")" end
  if n.bank then out[#out + 1] = "bank" end
  if #n.sets > 0 then out[#out + 1] = "settings (" .. table.concat(n.sets, ", ") .. ")" end
  return #out > 0 and table.concat(out, ", ") or nil
end

function SY.Status()
  local s = ForeverPlanDB and ForeverPlanDB.sync
  local l = s and s.last
  if not ForeverPlan_Sync then return "sync: no data from another machine yet (is the sync helper running?)" end
  if not ForeverPlan_Sync.t then return "sync: connected, but your other machine has not sent anything yet" end
  return ("sync: data of %s, last import added %d mails, %d posts, %d crafts, %d settings"):format(
    date("%d %b %H:%M", ForeverPlan_Sync.t), l and l.mails or 0, l and l.posts or 0, l and l.crafts or 0, l and l.sets or 0)
end

-- /fp sync mine: this machine's settings win everywhere (used once, to pick a starting point)
function SY.Mine()
  State(ForeverPlanDB).mine = true
  return "sync: this machine's Trader, flask mix, product, Builder and watchlist settings will be used on both. Type /reload to send them."
end

local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED"); f:RegisterEvent("PLAYER_LOGOUT")
f:SetScript("OnEvent", function(_, e, a1)
  if e == "ADDON_LOADED" then
    if a1 ~= ADDON or not ForeverPlanDB then return end
    -- a settings copy to compare with at logout (first run: nothing counts as changed yet)
    local s = State(ForeverPlanDB)
    for k, d in pairs(SET) do if not s.sig[k] then local v = d.get(ForeverPlanDB); if v then s.sig[k] = Sig(v) end end end
    local ok, n = pcall(SY.Import, ForeverPlanDB, ForeverPlan_Sync)
    if not ok then SY.err = n end
    local msg = ok and n and SY.Summary(n)
    if msg or not ok then
      C_Timer.After(6, function() print("|cff66ccffForeverPlan:|r " .. (ok and ("from your other machine: " .. msg) or ("|cffff5555sync error:|r " .. tostring(n)))) end)
    end
  elseif e == "PLAYER_LOGOUT" and ForeverPlanDB then
    pcall(SY.Stamp, ForeverPlanDB)
  end
end)
