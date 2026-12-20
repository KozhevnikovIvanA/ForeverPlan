-- Lab.lua: Holy priest healing lab. Records every cast, heal and mana gain with your sheet stats, and walks you
-- through the test scripts with ONE key: the Lab button always casts the next test spell on yourself.
-- It never moves you and never casts by itself: one press = one cast, like any action button. Records only while a script runs.
-- /lab            show or hide the panel
-- /lab set G2     label the gear you are wearing (G0 no healing gear, G1 half, G2 full raid set)
-- /lab start s1   load a script (s1 = all ranks + Litany sequences, s2 = all ranks only)
-- /lab skip       skip the current task or step      /lab stop   end the script, free the key
-- /lab key 6      key the Lab button listens to while a script runs (default 6)
-- /lab spells     list the ranks the Lab found       /lab status   counts so far
local ADDON = ...
local LAB = {}
ForeverPlan_Lab = LAB

local function P(...) print("|cff66ccffFP Lab:|r", ...) end
-- Forever hides some values from addons ("secret" values: your mana, maybe heal amounts). They can be shown but not
-- compared or saved, so the Lab keeps only readable values and takes mana from the combat log file instead.
local function Sec(v) return issecretvalue and issecretvalue(v) or false end
local function Num(v) if v == nil or Sec(v) then return nil end return v end

---------------------------------------------------------------- storage
local function Me() return (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?") end
local function DBL()
  ForeverPlanDB = ForeverPlanDB or {}
  local root = ForeverPlanDB.lab or {}
  ForeverPlanDB.lab = root
  local me = root[Me()] or { set = "G2", key = "6", casts = {}, heals = {}, gains = {}, regen = {} }
  root[Me()] = me
  me.casts = me.casts or {}; me.heals = me.heals or {}; me.gains = me.gains or {}; me.regen = me.regen or {}
  return me
end

---------------------------------------------------------------- spells
-- Classic spell IDs per rank; anything else with the same name in the spellbook is picked up too.
local CAND = {
  ["Lesser Heal"] = { 2050, 2052, 2053 },
  ["Heal"] = { 2054, 2055, 6063, 6064 },
  ["Greater Heal"] = { 2060, 10963, 10964, 10965, 25314 },
  ["Flash Heal"] = { 2061, 9472, 9473, 9474, 10915, 10916, 10917 },
  ["Renew"] = { 139, 6074, 6075, 6076, 6077, 6078, 10927, 10928, 10929, 25315 },
  ["Power Word: Shield"] = { 17, 592, 600, 3747, 6065, 6066, 10898, 10899, 10900, 10901 },
  ["Inner Focus"] = { 14751 },
  ["Prayer of Mending"] = {},
}

local function SName(id)
  local ok, n = pcall(function()
    if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
    return (GetSpellInfo(id))
  end)
  return ok and n or nil
end
local function SSub(id)
  local ok, s = pcall(function()
    if C_Spell and C_Spell.GetSpellSubtext then return C_Spell.GetSpellSubtext(id) end
    if GetSpellSubtext then return GetSpellSubtext(id) end
  end)
  return ok and s or nil
end
local function Known(id)
  local ok, k = pcall(function()
    if IsPlayerSpell and IsPlayerSpell(id) then return true end
    if IsSpellKnown and IsSpellKnown(id) then return true end
    return false
  end)
  return ok and k
end
local function Cost(id)
  local ok, c = pcall(function()
    local t = (C_Spell and C_Spell.GetSpellPowerCost and C_Spell.GetSpellPowerCost(id)) or (GetSpellPowerCost and GetSpellPowerCost(id))
    if t then for _, e in ipairs(t) do if e.type == 0 or e.name == "MANA" then return e.cost end end end
  end)
  return ok and c or nil
end
local function Cooldown(id)
  local ok, rem = pcall(function()
    local s, d
    if C_Spell and C_Spell.GetSpellCooldown then
      local i = C_Spell.GetSpellCooldown(id); if i then s, d = i.startTime, i.duration end
    else s, d = GetSpellCooldown(id) end
    if Sec(s) or Sec(d) then return 0 end
    if not s or s == 0 or not d or d <= 1.6 then return 0 end -- ignore the global cooldown
    return s + d - GetTime()
  end)
  return ok and rem or 0
end

LAB.ranks = {}   -- name -> { {id=, rank=}, ... } sorted by rank
LAB.byId = {}
function LAB.ScanSpells()
  local found = {}
  local function add(name, id)
    if not (name and id and CAND[name]) then return end
    found[name] = found[name] or {}
    for _, e in ipairs(found[name]) do if e.id == id then return end end
    local sub = SSub(id) or ""
    local r = tonumber(sub:match("(%d+)"))
    if not r then for i, cid in ipairs(CAND[name]) do if cid == id then r = i end end end
    table.insert(found[name], { id = id, rank = r or 0, sub = sub })
  end
  for name, ids in pairs(CAND) do for _, id in ipairs(ids) do if Known(id) then add(SName(id) or name, id) end end end
  pcall(function()
    if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and Enum and Enum.SpellBookSpellBank then
      for t = 1, C_SpellBook.GetNumSpellBookSkillLines() do
        local line = C_SpellBook.GetSpellBookSkillLineInfo(t)
        if line then
          for i = line.itemIndexOffset + 1, line.itemIndexOffset + line.numSpellBookItems do
            local info = C_SpellBook.GetSpellBookItemInfo(i, Enum.SpellBookSpellBank.Player)
            if info and info.name and CAND[info.name] then add(info.name, info.spellID or info.actionID) end
          end
        end
      end
    elseif GetNumSpellTabs then
      for t = 1, GetNumSpellTabs() do
        local _, _, off, num = GetSpellTabInfo(t)
        for i = off + 1, off + num do
          local n = GetSpellBookItemName(i, BOOKTYPE_SPELL or "spell")
          local _, id = GetSpellBookItemInfo(i, BOOKTYPE_SPELL or "spell")
          if n and CAND[n] then add(n, id) end
        end
      end
    end
  end)
  LAB.ranks, LAB.byId = {}, {}
  for name, list in pairs(found) do
    table.sort(list, function(a, b) return a.rank < b.rank end)
    LAB.ranks[name] = list
    for _, e in ipairs(list) do LAB.byId[e.id] = { name = name, rank = e.rank } end
  end
end
local function Label(id)
  local b = LAB.byId[id]
  if not b then return SName(id) or tostring(id) end
  if b.rank and b.rank > 0 and #LAB.ranks[b.name] > 1 then return b.name .. " r" .. b.rank end
  return b.name
end
local function Top(name, back)
  local l = LAB.ranks[name]; if not l or #l == 0 then return nil end
  local e = l[#l - (back or 0)]; return e and e.id
end

---------------------------------------------------------------- recording
local lastMana = 0
local castStart = {}      -- castGUID -> mana at cast start
local pending = nil       -- last cast record waiting for its heal
local count = {}          -- set -> spellId -> { n =, nc = }

local function Buffs()
  local out = {}
  for i = 1, 40 do
    local name, id
    if C_UnitAuras and C_UnitAuras.GetBuffDataByIndex then
      local a = C_UnitAuras.GetBuffDataByIndex("player", i); if not a then break end
      name, id = a.name, a.spellId
    else
      local n, _, _, _, _, _, _, _, _, sid = UnitBuff("player", i); if not n then break end
      name, id = n, sid
    end
    local v = Num(id) or Num(name)
    if v then out[#out + 1] = v end
  end
  return table.concat(out, ",")
end
local function HasAura(name, debuff)
  for i = 1, 40 do
    local n
    if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
      local a = C_UnitAuras.GetAuraDataByIndex("player", i, debuff and "HARMFUL" or "HELPFUL"); if not a then return false end
      n = a.name
    else
      n = (debuff and UnitDebuff or UnitBuff)("player", i); if not n then return false end
    end
    if not Sec(n) and n == name then return true end
  end
  return false
end
local function ServerHM() local h, m = GetGameTime(); return h * 100 + m end

local function Bump(set, id, crit)
  count[set] = count[set] or {}
  local c = count[set][id] or { n = 0, nc = 0 }
  count[set][id] = c
  c.n = c.n + 1
  if not crit then c.nc = c.nc + 1 end
end
-- Progress counts casts (crits can't be told apart reliably in game); targets allow ~13% crits.
local function Count(id) local c = count[DBL().set] and count[DBL().set][id]; return c and c.n or 0, c and c.n or 0 end

function LAB.Rebuild()
  count = {}
  local me = DBL()
  for _, c in ipairs(me.casts) do if c.sid and c.set then Bump(c.set, c.sid, false) end end
end

local function OnCastSucceeded(castGUID, sid)
  if not LAB.run then return end -- record only while a script runs, so raids don't bloat the saved file
  local me = DBL()
  local _, spi = UnitStat("player", 5)
  local _, int = UnitStat("player", 4)
  local rec = {
    t = GetTime(), at = time(), srv = ServerHM(), sid = sid, name = SName(sid), lab = Label(sid),
    set = me.set, step = LAB.stepTag, H = Num(GetSpellBonusHealing and GetSpellBonusHealing() or nil),
    D = Num(GetSpellBonusDamage and GetSpellBonusDamage(2) or nil), crit = Num(GetSpellCritChance and GetSpellCritChance(2) or nil),
    spi = Num(spi), int = Num(int), cost = Num(Cost(sid)), m0 = Num(castStart[castGUID] or lastMana), mS = Num(UnitPower("player", 0)),
    mMax = Num(UnitPowerMax("player", 0)), buffs = Buffs(), prev = LAB.prevHealName,
  }
  if castGUID then castStart[castGUID] = nil end
  table.insert(me.casts, rec)
  Bump(me.set, sid, false)
  local idx = #me.casts
  C_Timer.After(0.25, function() rec.m1 = Num(UnitPower("player", 0)) end)
  C_Timer.After(1.0, function() rec.m2 = Num(UnitPower("player", 0)) end)
  pending = { idx = idx, rec = rec, t = GetTime() }
  if LAB.byId[sid] then
    local nm = LAB.byId[sid].name
    if nm == "Lesser Heal" or nm == "Heal" or nm == "Greater Heal" or nm == "Flash Heal" or nm == "Renew" or nm == "Prayer of Mending" then
      LAB.prevHealName = Label(sid)
    end
  end
  LAB.lastCastName = LAB.byId[sid] and LAB.byId[sid].name or SName(sid)
  LAB.OnCast(sid)
end

local function OnCLEU()
  local _, ev, _, src, _, _, _, dst, dstName, _, _, sid, sname, _, a1, a2, a3, a4 = CombatLogGetCurrentEventInfo()
  if not LAB.run or Sec(src) or src ~= UnitGUID("player") then return end
  local me = DBL()
  if ev == "SPELL_HEAL" or ev == "SPELL_PERIODIC_HEAL" then
    local per = ev == "SPELL_PERIODIC_HEAL"
    local h = { t = GetTime(), sid = Num(sid), name = Num(sname), amt = Num(a1), over = Num(a2), crit = (not Sec(a4) and a4) and true or nil,
      self = (not Sec(dst) and dst == UnitGUID("player")) or nil, p = per or nil, set = me.set }
    if h.sid == 0 then h.sid = nil end
    if not per and pending and h.name and pending.rec.name == h.name and GetTime() - pending.t < 1.0 then
      h.c = pending.idx; h.sid = h.sid or pending.rec.sid
    end
    table.insert(me.heals, h)
  elseif ev == "SPELL_ENERGIZE" then
    table.insert(me.gains, { t = GetTime(), sid = Num(sid), name = Num(sname), amt = Num(a1), c = pending and pending.idx })
  end
end

---------------------------------------------------------------- scripts
-- Phase "pairs": each task = one rank that needs N non-crit heals on yourself in the current gear set.
-- Two tasks of different spells alternate, so Litany of Light refunds stay on and the casts feed tests 1-4 and 6.
-- Phase "seq": fixed sequences for the Litany rules (test 5) and Inner Focus (test 7).
local function PairTasks()
  local t = {}
  local function addAll(name, need) for _, e in ipairs(LAB.ranks[name] or {}) do t[#t + 1] = { id = e.id, name = name, need = need } end end
  addAll("Greater Heal", 23)
  addAll("Heal", 23)
  local fl = LAB.ranks["Flash Heal"] or {}
  for i = math.max(1, #fl - 2), #fl do t[#t + 1] = { id = fl[i].id, name = "Flash Heal", need = 23 } end
  local lh = Top("Lesser Heal"); if lh then t[#t + 1] = { id = lh, name = "Lesser Heal", need = 34 } end
  for _, x in ipairs(t) do if x.name == "Heal" and LAB.byId[x.id].rank == 1 then x.need = 34 end end
  return t
end
local function Seq()
  local s = {}
  local function add(id, tag, rep) if id then for _ = 1, rep or 1 do s[#s + 1] = { id = id, tag = tag } end end end
  local h4, g2, g4, pom, renew, pws, inf = Top("Heal"), nil, Top("Greater Heal"), Top("Prayer of Mending"), Top("Renew"), Top("Power Word: Shield"), Top("Inner Focus")
  for _, e in ipairs(LAB.ranks["Greater Heal"] or {}) do if e.rank == 2 then g2 = e.id end end
  -- A A: the same heal 16 times in a row (the first one has a different heal before it)
  add(h4, "AA", 16)
  -- two ranks of one spell, alternating
  for _ = 1, 12 do add(g2, "GH2-GH4"); add(g4, "GH2-GH4") end
  -- A, Renew, A
  for _ = 1, 10 do add(h4, "A-Renew-A"); add(renew, "A-Renew-A") end
  add(h4, "A-Renew-A")
  -- A, Prayer of Mending, A (10 s cooldown, so this one is slow)
  for _ = 1, 10 do add(h4, "A-PoM-A"); add(pom, "A-PoM-A") end
  add(h4, "A-PoM-A")
  -- A, Shield, A (Weakened Soul makes it wait 15 s)
  for _ = 1, 8 do add(h4, "A-PWS-A"); add(pws, "A-PWS-A") end
  add(h4, "A-PWS-A")
  -- Inner Focus: a free Greater Heal, then a different heal to see if Litany pays on the free cast
  add(h4, "IF"); add(inf, "IF"); add(g4, "IF"); add(h4, "IF")
  return s
end

-- Quick: only what the raid logs can't answer. ~30 casts.
local function Quick()
  local s = {}
  local function add(id, tag) if id then s[#s + 1] = { id = id, tag = tag } end end
  local g = {}
  for _, e in ipairs(LAB.ranks["Greater Heal"] or {}) do g[e.rank] = e.id end
  local h4, g4, inf = Top("Heal"), Top("Greater Heal"), Top("Inner Focus")
  -- 1) Does Litany refund when the previous heal is another rank of the same spell?
  add(h4, "GH2-GH4")
  for _ = 1, 8 do add(g[2], "GH2-GH4"); add(g4, "GH2-GH4") end
  -- 2) How much +healing does Greater Heal rank 1 keep (downranking)? Alternate with Heal r4 so Litany stays on.
  for _ = 1, 6 do add(g[1], "GH1"); add(h4, "GH1") end
  -- 3) Inner Focus: free cast, and does the next different heal still refund?
  add(inf, "IF"); add(g4, "IF"); add(h4, "IF")
  return s
end

local function SaveTooltips()
  local me = DBL()
  me.tips = me.tips or {}
  for id in pairs(LAB.byId) do
    pcall(function()
      local d = (C_Spell and C_Spell.GetSpellDescription and C_Spell.GetSpellDescription(id)) or (GetSpellDescription and GetSpellDescription(id))
      if d and not Sec(d) and d ~= "" then me.tips[id] = Label(id) .. " | " .. d end
    end)
  end
end

local SCRIPTS = {
  q = { quick = true, desc = "quick: Greater Heal r2/r4 Litany check, Greater Heal r1, Inner Focus (~30 casts)" },
  s1 = { pairs = true, seq = true, desc = "all ranks in pairs, then the Litany and Inner Focus sequences" },
  s2 = { pairs = true, seq = false, desc = "all ranks in pairs" },
  seq = { pairs = false, seq = true, desc = "Litany and Inner Focus sequences only" },
}

LAB.run = nil  -- { name=, phase="pairs"|"seq"|"done", tasks=, seq=, pos= }

local function Undone(tasks)
  local out = {}
  for _, t in ipairs(tasks) do if Count(t.id) < t.need then out[#out + 1] = t end end
  return out
end

-- returns spellId, text, tag
function LAB.Next()
  local r = LAB.run
  if not r then return nil end
  if r.phase == "pairs" then
    local left = Undone(r.tasks)
    if #left == 0 then
      if r.seqList then r.phase, r.pos = "seq", 1 else r.phase = "done" end
      return LAB.Next()
    end
    local a = left[1]
    local b
    for i = 2, #left do if left[i].name ~= a.name then b = left[i]; break end end
    if not b then -- filler of another spell; its casts still count as data
      local fillName = a.name == "Flash Heal" and "Greater Heal" or "Flash Heal"
      b = { id = Top(fillName), name = fillName, need = 0 }
    end
    local pick = (LAB.lastCastName == a.name) and b or a
    if not pick.id then pick = a end
    local nc, n = Count(pick.id)
    local why = pick.need > 0 and string.format("%s: %d/%d casts", Label(pick.id), nc, pick.need) or (Label(pick.id) .. " (filler)")
    local partner = (pick == a) and b or a
    local pnc = Count(partner.id or 0)
    return pick.id, why .. string.format("   ·   pair: %s %d/%d", partner.id and Label(partner.id) or "-", pnc, partner.need or 0), "pairs"
  elseif r.phase == "seq" then
    local st = r.seqList[r.pos]
    if not st then r.phase = "done"; return LAB.Next() end
    return st.id, string.format("Sequence %s: step %d of %d", st.tag, r.pos, #r.seqList), st.tag
  end
  return nil, "Script finished. /reload, then tell Claude \"lab done\".", "done"
end

function LAB.OnCast(sid)
  local r = LAB.run
  if r and r.phase == "seq" then
    local st = r.seqList[r.pos]
    if st and (st.id == sid or (LAB.byId[sid] and LAB.byId[st.id] and LAB.byId[sid].name == LAB.byId[st.id].name and LAB.byId[sid].rank == LAB.byId[st.id].rank)) then
      r.pos = r.pos + 1
    end
  end
  LAB.Refresh()
end

---------------------------------------------------------------- panel and the one-key button
local f, btn, txtSet, txtStep, txtGate, txtCount
local function Build()
  if f then return end
  f = CreateFrame("Frame", "ForeverPlanLabFrame", UIParent, "BackdropTemplate")
  f:SetSize(420, 132)
  f:SetPoint("TOP", UIParent, "TOP", 0, -120)
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving); f:SetScript("OnDragStop", f.StopMovingOrSizing)
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 14,
      insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    f:SetBackdropColor(0, 0, 0, 0.85)
  end
  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", 10, -8); title:SetText("ForeverPlan Healing Lab")
  txtSet = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  txtSet:SetPoint("TOPRIGHT", -10, -10)
  txtStep = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  txtStep:SetPoint("TOPLEFT", 10, -28); txtStep:SetWidth(400); txtStep:SetJustifyH("LEFT")
  btn = CreateFrame("Button", "ForeverPlanLabCast", f, "SecureActionButtonTemplate,UIPanelButtonTemplate")
  btn:RegisterForClicks("AnyUp", "AnyDown")
  btn:SetSize(400, 30); btn:SetPoint("TOPLEFT", 10, -46)
  btn:SetText("-")
  txtGate = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  txtGate:SetPoint("TOPLEFT", 10, -82); txtGate:SetWidth(400); txtGate:SetJustifyH("LEFT")
  txtCount = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  txtCount:SetPoint("TOPLEFT", 10, -100); txtCount:SetWidth(400); txtCount:SetJustifyH("LEFT")
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 2, 2); close:SetScale(0.7)
  close:SetScript("OnClick", function() f:Hide() end)
  local acc = 0
  f:SetScript("OnUpdate", function(_, el) acc = acc + el; if acc > 0.2 then acc = 0; LAB.Refresh() end end)
  f:Hide()
end

local bound = nil
local function Bind(on)
  if InCombatLockdown() or not btn then return end
  ClearOverrideBindings(btn); bound = nil
  if on then
    local k = DBL().key or "6"
    SetOverrideBindingClick(btn, true, k, btn:GetName(), "LeftButton")
    bound = k
  end
end

local shown = {}
local function SetBtn(id, label)
  if InCombatLockdown() then return end
  if shown.id ~= id then
    if id then btn:SetAttribute("type", "spell"); btn:SetAttribute("spell", id); btn:SetAttribute("unit", "player")
    else btn:SetAttribute("type", nil); btn:SetAttribute("spell", nil) end
    shown.id = id
  end
  btn:SetText(label)
end

function LAB.Refresh()
  if not f or not f:IsShown() then return end
  local me = DBL()
  txtSet:SetText(string.format("set |cffffff00%s|r  ·  +healing %d  ·  key %s", me.set or "?", GetSpellBonusHealing and GetSpellBonusHealing() or 0, bound or "off"))
  if not LAB.run then
    SetBtn(nil, "No script running: /lab start s1")
    txtStep:SetText("Recording is off until a script starts.")
    txtGate:SetText(""); txtCount:SetText(string.format("%d casts, %d heals recorded", #me.casts, #me.heals))
    return
  end
  local id, why, tag = LAB.Next()
  LAB.stepTag = tag
  txtStep:SetText(why or "")
  local r = LAB.run
  local done, total = 0, 0
  for _, t in ipairs(r.tasks or {}) do total = total + 1; if Count(t.id) >= t.need then done = done + 1 end end
  local seqTxt = r.seqList and string.format("   ·   sequences %d/%d", math.min((r.pos or 1) - 1, #r.seqList), #r.seqList) or ""
  txtCount:SetText(string.format("ranks done %d/%d%s   ·   %d casts recorded", done, total, seqTxt, #me.casts))
  if not id then SetBtn(nil, "Done"); txtGate:SetText(why or ""); return end
  if InCombatLockdown() then txtGate:SetText("|cffff5555In combat: the button keeps its last spell. Leave combat.|r"); return end
  local usable, noMana = true, false
  pcall(function()
    local u, n
    if C_Spell and C_Spell.IsSpellUsable then u, n = C_Spell.IsSpellUsable(id) else u, n = IsUsableSpell(id) end
    if not Sec(u) then usable = u and true or false end
    if not Sec(n) then noMana = n and true or false end
  end)
  local drinking = HasAura("Drink") or HasAura("Food") or HasAura("Refreshment")
  local gate
  if drinking then gate = "Drinking. When your mana bar is full, jump to stand up, then press."
  elseif noMana then gate = string.format("Out of mana for %s. Drink to full.", Label(id))
  elseif LAB.byId[id] and LAB.byId[id].name == "Power Word: Shield" and HasAura("Weakened Soul", true) then gate = "Waiting for Weakened Soul to fade…"
  else
    local cd = Cooldown(id)
    if cd > 0.1 then gate = string.format("%s on cooldown: %.0f s", Label(id), cd) end
  end
  if gate then SetBtn(nil, "wait"); txtGate:SetText("|cffffaa00" .. gate .. "|r")
  else SetBtn(id, "Cast " .. Label(id) .. " on yourself"); txtGate:SetText(string.format("|cff55ff55Press %s|r", bound or "the button")) end
end

---------------------------------------------------------------- commands
function LAB.Start(name)
  local sc = SCRIPTS[name or "q"]
  if not sc then P("unknown script; use q, s1, s2 or seq") return end
  if InCombatLockdown() then P("leave combat first") return end
  LAB.ScanSpells(); LAB.Rebuild()
  local seqList = sc.quick and Quick() or (sc.seq and Seq() or nil)
  LAB.run = { name = name or "q", phase = sc.pairs and "pairs" or "seq", tasks = sc.pairs and PairTasks() or {}, seqList = seqList, pos = 1 }
  SaveTooltips()
  if LoggingCombat and not LoggingCombat() then LoggingCombat(true); P("combat logging on") end
  Build(); f:Show(); Bind(true)
  local me = DBL()
  me.sessions = me.sessions or {}
  table.insert(me.sessions, { at = time(), srv = ServerHM(), script = LAB.run.name, set = me.set, H = Num(GetSpellBonusHealing and GetSpellBonusHealing() or nil) })
  P(string.format("script %s started (%s). Gear set %s. Press %s for every cast.", LAB.run.name, sc.desc, me.set, bound or "the button"))
  LAB.Refresh()
end

local function Status()
  local me = DBL()
  LAB.ScanSpells(); LAB.Rebuild()
  P(string.format("set %s: %d casts, %d heals, %d mana gains recorded", me.set, #me.casts, #me.heals, #me.gains))
  local names = { "Greater Heal", "Heal", "Flash Heal", "Lesser Heal" }
  for _, nm in ipairs(names) do
    local parts = {}
    for _, e in ipairs(LAB.ranks[nm] or {}) do local nc, n = Count(e.id); parts[#parts + 1] = string.format("r%d %d/%d", e.rank, nc, n) end
    if #parts > 0 then P(nm .. ": " .. table.concat(parts, ", ") .. "  (non-crit/all)") end
  end
end

SLASH_FOREVERPLANLAB1 = "/lab"
SLASH_FOREVERPLANLAB2 = "/fplab"
SlashCmdList.FOREVERPLANLAB = function(msg)
  msg = (msg or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local cmd, arg = msg:match("^(%S*)%s*(.-)$")
  cmd = (cmd or ""):lower()
  local me = DBL()
  if cmd == "" then Build(); if f:IsShown() then f:Hide() else f:Show(); LAB.Refresh() end
  elseif cmd == "set" then
    arg = (arg or ""):upper()
    if arg == "" then P("set is " .. (me.set or "?")) return end
    me.set = arg; LAB.Rebuild(); P("gear set label: " .. arg .. string.format(" (+healing now %d)", GetSpellBonusHealing and GetSpellBonusHealing() or 0)); LAB.Refresh()
  elseif cmd == "start" then LAB.Start(arg ~= "" and arg:lower() or "q")
  elseif cmd == "stop" then LAB.run = nil; Bind(false); P("script stopped; key freed; recording off."); LAB.Refresh()
  elseif cmd == "skip" then
    local r = LAB.run
    if not r then return end
    if r.phase == "pairs" then
      local left = Undone(r.tasks)
      local id = LAB.Next()
      for _, t in ipairs(left) do if t.id == id then t.need = 0; P("skipped " .. Label(id)) end end
    elseif r.phase == "seq" then r.pos = r.pos + 1; P("skipped one sequence step") end
    LAB.Refresh()
  elseif cmd == "key" then
    if arg == "" then P("key is " .. (me.key or "6")) return end
    me.key = arg:upper(); if LAB.run then Bind(true) end; P("Lab key: " .. me.key); LAB.Refresh()
  elseif cmd == "spells" then
    LAB.ScanSpells()
    for _, nm in ipairs({ "Lesser Heal", "Heal", "Greater Heal", "Flash Heal", "Renew", "Prayer of Mending", "Power Word: Shield", "Inner Focus" }) do
      local parts = {}
      for _, e in ipairs(LAB.ranks[nm] or {}) do parts[#parts + 1] = string.format("r%d=%d(%s)", e.rank, e.id, tostring(Cost(e.id) or "?")) end
      P(nm .. ": " .. (#parts > 0 and table.concat(parts, " ") or "|cffff5555none found|r"))
    end
  elseif cmd == "status" then Status()
  else P("commands: /lab, set G0|G1|G2, start s1|s2|seq, skip, stop, key <KEY>, spells, status") end
end

---------------------------------------------------------------- events
local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("UNIT_SPELLCAST_START")
ev:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
ev:RegisterEvent("UNIT_POWER_FREQUENT")
-- no COMBAT_LOG_EVENT_UNFILTERED: Forever forbids addons from registering it (that raised the "blocked" popup);
-- heals and Litany refunds come from the combat log file instead.
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:SetScript("OnEvent", function(_, e, unit, a2, a3)
  if e == "COMBAT_LOG_EVENT_UNFILTERED" then OnCLEU()
  elseif e == "UNIT_POWER_FREQUENT" then if unit == "player" then lastMana = Num(UnitPower("player", 0)) or 0 end
  elseif e == "UNIT_SPELLCAST_START" then if unit == "player" and a2 and not Sec(a2) then castStart[a2] = Num(UnitPower("player", 0)) end
  elseif e == "UNIT_SPELLCAST_SUCCEEDED" then if unit == "player" and not Sec(a3) then OnCastSucceeded(not Sec(a2) and a2 or nil, a3) end
  elseif e == "PLAYER_REGEN_ENABLED" then LAB.Refresh()
  elseif e == "PLAYER_LOGIN" then
    lastMana = Num(UnitPower("player", 0)) or 0
    LAB.ScanSpells(); LAB.Rebuild()
  end
end)
