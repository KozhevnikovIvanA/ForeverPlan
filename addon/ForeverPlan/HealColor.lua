-- HealColor.lua: colours each VuhDo frame by the heal that fits the health that player is missing.
-- Forever hides health from addons, so this never reads it: Blizzard turns the hidden value into a colour
-- (UnitHealthPercent with a colour curve, the same call VuhDo uses) and we paint VuhDo's frame with it.
-- The colour layer takes no mouse input: hovering, clicks and mouseover macros go to VuhDo as before.
-- 20 Dec: drawn as a 3 px border from three StatusBars fed the hidden missing health (UnitHealthMissing, incoming
-- heals counted). The old colour-curve paths stay as fallbacks. /fpheal info shows "Mode: bars" when it works.
--   green  = Greater Heal rank 1 fits     yellow = rank 2 fits     orange = rank 4 fits
--   (no colour = nothing worth a Greater Heal: Prayer of Mending / Renew or leave it)
-- Thresholds come from your own tooltips (they already include your +healing), times FIT, so a heal
-- lights up only when about 90% of it would land. Incoming heals from others count (no double-healing).
-- /fpheal            on/off          /fpheal demo   paint every frame in the four colours for 4 s
-- /fpheal info       thresholds now  /fpheal red 30 set the emergency line in %
-- /fpheal pom on|always|off   sound when Prayer of Mending is ready again (on = only in combat)
local HC = {}
ForeverPlan_HealColor = HC

local FIT = 0.9
local GH = { [1] = 2060, [2] = 10963, [4] = 10965 }
local DEFAULT = { [1] = 1540, [2] = 1940, [4] = 2720 }
local COL = {
  red    = { 1.00, 0.10, 0.10 },
  orange = { 1.00, 0.55, 0.00 },
  yellow = { 1.00, 0.95, 0.10 },
  green  = { 0.20, 1.00, 0.20 },
}
local FILL, EDGE = 0.30, 0.95
local BORDER = 3   -- px, the hidden-health colour border

local function P(...) print("|cff66ccffFP heal colours:|r", ...) end
local function Sec(v) return issecretvalue and issecretvalue(v) or false end
local function Cfg()
  ForeverPlanDB = ForeverPlanDB or {}
  local c = ForeverPlanDB.healColor or { on = true, red = 35 }
  ForeverPlanDB.healColor = c
  return c
end

---------------------------------------------------------------- thresholds from tooltips
HC.heal = {}
local function TooltipMid(id)
  local ok, d = pcall(function()
    return (C_Spell and C_Spell.GetSpellDescription and C_Spell.GetSpellDescription(id)) or (GetSpellDescription and GetSpellDescription(id))
  end)
  if not ok or not d or Sec(d) then return nil end
  local a, b = d:match("for ([%d,]+) to ([%d,]+)")
  if not a then return nil end
  a, b = tonumber((a:gsub(",", ""))), tonumber((b:gsub(",", "")))
  if a and b then return (a + b) / 2 end
end
function HC.Thresholds()
  for r, id in pairs(GH) do HC.heal[r] = TooltipMid(id) or HC.heal[r] or DEFAULT[r] end
  HC.need = { [1] = HC.heal[1] * FIT, [2] = HC.heal[2] * FIT, [4] = HC.heal[4] * FIT }
  HC.curves = {} -- rebuild per max health
  HC.abs, HC.redCv = nil, nil
  HC.ver = (HC.ver or 0) + 1
end

---------------------------------------------------------------- colour curve per max health
-- Step curve over health fraction (with incoming heals): below red line = red; then orange until
-- rank 4's threshold, yellow until rank 2's, green until rank 1's, then clear.
HC.curves = {}
local function C(name, a) local c = COL[name]; return CreateColor(c[1], c[2], c[3], a) end
local function Curve(maxHP)
  local key = math.floor(maxHP / 50)
  local cv = HC.curves[key]
  if cv then return cv end
  if not (C_CurveUtil and C_CurveUtil.CreateColorCurve and Enum and Enum.LuaCurveType) then return nil end
  cv = C_CurveUtil.CreateColorCurve()
  cv:SetType(Enum.LuaCurveType.Step)
  local red = (Cfg().red or 35) / 100
  local f4 = 1 - HC.need[4] / maxHP
  local f2 = 1 - HC.need[2] / maxHP
  local f1 = 1 - HC.need[1] / maxHP
  -- bands in order; a band squeezed to zero width is dropped (the next one starts there)
  local bands = { { 0, "orange" }, { f4, "yellow" }, { f2, "green" }, { f1, false } }
  local pts, x = {}, -1
  for _, b in ipairs(bands) do
    local at = math.min(1, math.max(x, b[1]))
    if #pts > 0 and at <= pts[#pts][1] then pts[#pts] = { pts[#pts][1], b[2] } else pts[#pts + 1] = { at, b[2] } end
    x = at
  end
  for _, pt in ipairs(pts) do cv:AddPoint(pt[1], pt[2] and C(pt[2], 1) or CreateColor(0, 0, 0, 0)) end
  if pts[#pts][1] < 1 then cv:AddPoint(1, CreateColor(0, 0, 0, 0)) end
  HC.curves[key] = cv
  return cv
end

---------------------------------------------------------------- curves that need no max health
-- Other players' max health is hidden too, so the main colour comes from their missing health (absolute, with
-- incoming heals) through a step curve; the red emergency border comes from health percent. Neither needs a max.
HC.abs, HC.redCv = nil, nil
local function AbsCurve()
  if HC.abs then return HC.abs end
  if not (C_CurveUtil and C_CurveUtil.CreateColorCurve and Enum and Enum.LuaCurveType) then return nil end
  local cv = C_CurveUtil.CreateColorCurve()
  cv:SetType(Enum.LuaCurveType.Step)
  cv:AddPoint(0, CreateColor(0, 0, 0, 0))
  cv:AddPoint(HC.need[1], C("green", 1))
  cv:AddPoint(HC.need[2], C("yellow", 1))
  cv:AddPoint(HC.need[4], C("orange", 1))
  cv:AddPoint(1000000, C("orange", 1))
  HC.abs = cv
  return cv
end
local function RedCurve()
  if HC.redCv then return HC.redCv end
  if not (C_CurveUtil and C_CurveUtil.CreateColorCurve and Enum and Enum.LuaCurveType) then return nil end
  local cv = C_CurveUtil.CreateColorCurve()
  cv:SetType(Enum.LuaCurveType.Step)
  cv:AddPoint(0, C("red", 1))
  cv:AddPoint((Cfg().red or 35) / 100, CreateColor(0, 0, 0, 0))
  cv:AddPoint(1, CreateColor(0, 0, 0, 0))
  HC.redCv = cv
  return cv
end
-- missing health -> colour; returns nil if this client can't evaluate a hidden number
local function MissingColor(unit)
  if not UnitHealthMissing then return nil end
  local cv = AbsCurve(); if not cv then return nil end
  local ok, c = pcall(function()
    local m = UnitHealthMissing(unit, true)
    if cv.Evaluate then return cv:Evaluate(m) end
  end)
  if ok and type(c) == "table" then return c end
  if not HC.absWarned then HC.absWarned = true; ForeverPlanDB = ForeverPlanDB or {}; ForeverPlanDB.healColorMode = "abs failed: " .. tostring(c) end
  return nil
end

---------------------------------------------------------------- overlays on VuhDo buttons
local made = setmetatable({}, { __mode = "k" })
local function Overlay(btn)
  local o = made[btn]
  if o then return o end
  local anchor = btn
  pcall(function() if VUHDO_getHealthBar then anchor = VUHDO_getHealthBar(btn, 1) or btn end end)
  local f = CreateFrame("Frame", nil, btn)
  f:SetAllPoints(anchor)
  f:SetFrameLevel((anchor:GetFrameLevel() or btn:GetFrameLevel()) + 2)
  f:EnableMouse(false)
  local fill = f:CreateTexture(nil, "ARTWORK")
  fill:SetAllPoints(f); fill:SetColorTexture(1, 1, 1, 1); fill:SetAlpha(FILL)
  local edges = {}
  for i, pts in ipairs({ { "TOPLEFT", "TOPRIGHT", 0, 2 }, { "BOTTOMLEFT", "BOTTOMRIGHT", 0, 2 }, { "TOPLEFT", "BOTTOMLEFT", 2, 0 }, { "TOPRIGHT", "BOTTOMRIGHT", 2, 0 } }) do
    local t = f:CreateTexture(nil, "OVERLAY")
    t:SetColorTexture(1, 1, 1, 1); t:SetAlpha(EDGE)
    t:SetPoint(pts[1], f, pts[1]); t:SetPoint(pts[2], f, pts[2])
    if pts[3] > 0 then t:SetWidth(pts[3]) else t:SetHeight(pts[4]) end
    edges[i] = t
  end
  local reds = {}
  for i, pts in ipairs({ { "TOPLEFT", "TOPRIGHT", 0, 3 }, { "BOTTOMLEFT", "BOTTOMRIGHT", 0, 3 }, { "TOPLEFT", "BOTTOMLEFT", 3, 0 }, { "TOPRIGHT", "BOTTOMRIGHT", 3, 0 } }) do
    local t = f:CreateTexture(nil, "OVERLAY", nil, 7)
    t:SetColorTexture(1, 1, 1, 1)
    t:SetPoint(pts[1], f, pts[1]); t:SetPoint(pts[2], f, pts[2])
    if pts[3] > 0 then t:SetWidth(pts[3]) else t:SetHeight(pts[4]) end
    t:SetVertexColor(0, 0, 0, 0)
    reds[i] = t
  end
  -- 20 Dec: step bars for the hidden missing health. A StatusBar takes a hidden number (VuhDo feeds its health bars
  -- the same way); with a range one health point wide it is either empty or full, so it works as a switch:
  -- full once the player misses at least that heal. Opaque borders, green < yellow < orange, the higher one on top.
  local bars = {}
  for i, nm in ipairs({ "green", "yellow", "orange" }) do
    local c = COL[nm]
    local set = {}
    for k, pts in ipairs({ { "TOPLEFT", "TOPRIGHT", 0, BORDER }, { "BOTTOMLEFT", "BOTTOMRIGHT", 0, BORDER }, { "TOPLEFT", "BOTTOMLEFT", BORDER, 0 }, { "TOPRIGHT", "BOTTOMRIGHT", BORDER, 0 } }) do
      local sb = CreateFrame("StatusBar", nil, f)
      sb:SetPoint(pts[1], f, pts[1]); sb:SetPoint(pts[2], f, pts[2])
      if pts[3] > 0 then sb:SetWidth(pts[3]) else sb:SetHeight(pts[4]) end
      sb:SetFrameLevel(f:GetFrameLevel() + i)
      sb:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
      sb:SetStatusBarColor(c[1], c[2], c[3], 1)
      if pts[3] > 0 then sb:SetOrientation("VERTICAL") end
      sb:SetMinMaxValues(0, 1); sb:SetValue(0)
      set[k] = sb
    end
    bars[i] = set
  end
  o = { f = f, fill = fill, edges = edges, reds = reds, bars = bars }
  made[btn] = o
  return o
end
local function Paint(o, r, g, b, a)
  o.fill:SetVertexColor(r, g, b, a)
  for _, t in ipairs(o.edges) do t:SetVertexColor(r, g, b, a) end
end
local function PaintRed(o, c)
  for _, t in ipairs(o.reds) do if c then t:SetVertexColor(c.r, c.g, c.b, c.a) else t:SetVertexColor(0, 0, 0, 0) end end
end

HC.demoUntil = 0
local DEMO = { "green", "yellow", "orange", "red" }
local function UpdateAll()
  local ub = _G.VUHDO_UNIT_BUTTONS
  if not ub then return end
  local on = Cfg().on
  local demo = GetTime() < HC.demoUntil
  local n = 0
  for unit, list in pairs(ub) do
    local maxHP = UnitHealthMax(unit)
    local dead = UnitIsDeadOrGhost(unit)
    if Sec(dead) then dead = false end
    local cv = (on and not demo and not dead and maxHP and not Sec(maxHP) and maxHP > 0) and Curve(maxHP) or nil
    -- (a hidden number can't be tested or compared, only passed on: keep a separate yes/no next to it)
    local miss, hasMiss = nil, false
    if on and not demo and not dead and UnitHealthMissing then
      local okM, got, m = pcall(function() local v = UnitHealthMissing(unit, true); return type(v) == "number", v end)
      if okM and got then miss, hasMiss = m, true; HC.mode = "bars" end
    end
    local col, red
    if on and not demo and not dead and not hasMiss then
      col = MissingColor(unit)
      if col then
        HC.mode = "missing"
        -- (no red emergency border: the colour only names the heal)
      elseif cv then
        HC.mode = "max"
        local ok, c = pcall(UnitHealthPercent, unit, true, cv)
        if ok then col = c end
      end
    end
    for _, btn in ipairs(list) do
      if btn and btn.IsShown and btn:IsShown() then
        local o = Overlay(btn)
        n = n + 1
        if o.ver ~= HC.ver then
          o.ver = HC.ver
          for i, r in ipairs({ 1, 2, 4 }) do
            local need = math.floor(HC.need[r])
            for _, sb in ipairs(o.bars[i]) do sb:SetMinMaxValues(need - 1, need) end
          end
        end
        local showBars = hasMiss
        for _, set in ipairs(o.bars) do
          for _, sb in ipairs(set) do
            if showBars then sb:SetValue(miss); sb:Show() else sb:Hide() end
          end
        end
        if showBars then
          Paint(o, 0, 0, 0, 0); PaintRed(o, nil); o.f:Show()
        elseif demo then
          local c = COL[DEMO[(n - 1) % 4 + 1]]
          Paint(o, c[1], c[2], c[3], 1); PaintRed(o, nil); o.f:Show()
        elseif col and on then
          Paint(o, col.r, col.g, col.b, col.a); PaintRed(o, red); o.f:Show()
        else
          o.f:Hide()
        end
      end
    end
  end
  for btn, o in pairs(made) do if not (btn.IsShown and btn:IsShown()) then o.f:Hide() end end
end

local acc = 0
local ticker = CreateFrame("Frame")
ticker:SetScript("OnUpdate", function(_, el)
  acc = acc + el
  if acc < 0.1 then return end
  acc = 0
  local ok, err = pcall(UpdateAll)
  if not ok and not HC.warned then HC.warned = true; P("error: " .. tostring(err)) end
end)

local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:SetScript("OnEvent", function() HC.Thresholds() end)

---------------------------------------------------------------- Prayer of Mending ready sound
-- Your own casts are readable, so this times the 10 s cooldown from the moment you cast it (the cooldown value
-- itself can be hidden in combat). Plays only in combat unless /fpheal pom always.
local POM_CD = 10
local pomTimer
local function PomReady()
  pomTimer = nil
  local c = Cfg()
  if c.pom == "off" then return end
  if c.pom ~= "always" and not InCombatLockdown() then return end
  PlaySound(SOUNDKIT and SOUNDKIT.ALARM_CLOCK_WARNING_3 or 12889, "Master")
end
local pe = CreateFrame("Frame")
pe:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
pe:SetScript("OnEvent", function(_, _, _, _, sid)
  if Sec(sid) then return end
  local n = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(sid) or (GetSpellInfo and GetSpellInfo(sid))
  if n ~= "Prayer of Mending" then return end
  if pomTimer then pomTimer:Cancel() end
  pomTimer = C_Timer.NewTimer(POM_CD, PomReady)
end)

---------------------------------------------------------------- blocked-action catcher (diagnostics)
-- Records which function the game blocked when it shows "ForeverPlan has been blocked from an action".
local bk = CreateFrame("Frame")
bk:RegisterEvent("ADDON_ACTION_BLOCKED")
bk:RegisterEvent("ADDON_ACTION_FORBIDDEN")
bk:SetScript("OnEvent", function(_, e, addon, func)
  if addon ~= "ForeverPlan" then return end
  ForeverPlanDB = ForeverPlanDB or {}
  ForeverPlanDB.blocked = ForeverPlanDB.blocked or {}
  local st = debugstack and debugstack(3, 12, 0) or ""
  table.insert(ForeverPlanDB.blocked, { at = time(), e = e, func = tostring(func), stack = st })
  while #ForeverPlanDB.blocked > 20 do table.remove(ForeverPlanDB.blocked, 1) end
  print("|cff66ccffFP:|r blocked " .. tostring(func) .. " (" .. e .. ")")
end)

SLASH_FOREVERPLANHEAL1 = "/fpheal"
SlashCmdList.FOREVERPLANHEAL = function(msg)
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  local c = Cfg()
  if msg == "" then c.on = not c.on; P(c.on and "on" or "off")
  elseif msg == "demo" then HC.demoUntil = GetTime() + 4; P("demo: every frame in the four colours for 4 s")
  elseif msg:match("^red%s+%d+") then c.red = tonumber(msg:match("(%d+)")); HC.curves = {}; HC.redCv = nil; P("emergency line " .. c.red .. "% health")
  elseif msg:match("^pom") then
    local v = msg:match("^pom%s+(%a+)")
    if v == "on" or v == "off" or v == "always" then c.pom = v end
    P("Prayer of Mending ready sound: " .. (c.pom or "on") .. " (on = in combat, always, off)")
  elseif msg == "info" then
    HC.Thresholds()
    P(string.format("green from %d missing (GH r1 %d), yellow from %d (r2 %d), orange from %d (r4 %d), red under %d%% health. %s Mode: %s",
      HC.need[1], HC.heal[1], HC.need[2], HC.heal[2], HC.need[4], HC.heal[4], c.red or 35, c.on and "On." or "Off.", tostring(HC.mode or "no frames yet") .. (ForeverPlanDB.healColorMode and (" (" .. ForeverPlanDB.healColorMode .. ")") or "")))
  elseif msg == "vd" then HC.VdCheck()
  elseif msg:match("^vdmove") then
    local x, y = msg:match("^vdmove%s+(%-?%d+)%s+(%-?%d+)")
    HC.VdMove(tonumber(x) or -350, tonumber(y) or -120)
  else P("/fpheal (on/off), /fpheal demo, /fpheal info, /fpheal red <percent>, /fpheal pom on|always|off, /fpheal vd (VuhDo panel check), /fpheal vdmove [x y]") end
end

-- VuhDo panel check (chat lines are cut at 255 characters, so the checks live here): every panel Vd1..Vd10, whether it
-- is shown and where, VuhDo's show/hide settings, and the frames under the mouse right now.
function HC.VdCheck()
  local C = _G.VUHDO_CONFIG
  if not C then P("VuhDo isn't loaded") return end
  local n = 0
  for i = 1, 10 do
    local pnl = _G["Vd" .. i]
    if pnl then
      n = n + 1
      local ok, l, t = pcall(function() return pnl:GetLeft(), pnl:GetTop() end)
      P(("VuhDo panel %d: %s, left %s top %s, size %dx%d, mouse %s, movable %s"):format(i, pnl:IsShown() and "shown" or "hidden",
        ok and l and math.floor(l) or "?", ok and t and math.floor(t) or "?", math.floor(pnl:GetWidth() or 0), math.floor(pnl:GetHeight() or 0),
        tostring(pnl:IsMouseEnabled()), tostring(pnl:IsMovable())))
    end
  end
  if n == 0 then P("no VuhDo panels exist (Vd1..Vd10)") end
  P(("show panels %s, lock %s, lock in fight %s, hide solo %s, hide in party %s, may move now %s; screen %dx%d"):format(tostring(C.SHOW_PANELS), tostring(C.LOCK_PANELS),
    tostring(C.LOCK_IN_FIGHT), tostring(C.HIDE_PANELS_SOLO), tostring(C.HIDE_PANELS_PARTY),
    tostring(_G.VUHDO_mayMoveHealPanels and VUHDO_mayMoveHealPanels()), math.floor(UIParent:GetWidth()), math.floor(UIParent:GetHeight())))
  local foci = (GetMouseFoci and GetMouseFoci()) or { GetMouseFocus and GetMouseFocus() }
  for _, f in ipairs(foci or {}) do
    local chain, x = {}, f
    while x and #chain < 5 do chain[#chain + 1] = tostring(x:GetName() or "(unnamed)"); x = x:GetParent() end
    P("under the mouse: " .. table.concat(chain, " < "))
  end
end
-- put every shown VuhDo panel near the screen centre (x, y = offset of the first; the next ones 220 to the right) and
-- save it through VuhDo's own functions so it stays there
function HC.VdMove(x, y)
  if InCombatLockdown() then P("not in combat") return end
  local k = 0
  for i = 1, 10 do
    local pnl = _G["Vd" .. i]
    if pnl and pnl:IsShown() then
      pnl:ClearAllPoints(); pnl:SetPoint("CENTER", UIParent, "CENTER", x + k * 220, y)
      pcall(VUHDO_savePanelCoords, pnl)
      pcall(VUHDO_saveCurrentProfilePanelPosition, i)
      k = k + 1
      P(("VuhDo panel %d moved to %d, %d"):format(i, x + (k - 1) * 220, y))
    end
  end
  if k == 0 then P("no shown VuhDo panel to move: /vd show first, then /fpheal vd") end
end

HC.Thresholds()
