-- Keys.lua: the Holy keybind layout from "Evan's priest keybind layout", as three stacked rows you can read at once:
-- plain row on the main bar, Shift row on the bottom-left bar, Ctrl row on the bottom-right bar, one column per key
-- (Q E R F G T Z X C V 1 2). 3 4 5 and Mouse 5 sit on the right bar. Each button is a small "FPK" macro: friendly
-- spells go to the frame under your mouse, else your target, else you; harmful ones to the enemy under your mouse,
-- else your target. Alt stays free for VuhDo.
-- /fpkeys apply   macros, buttons and key bindings (old buttons are moved to hidden bar 6, nothing deleted)
-- /fpkeys vuhdo   write the click table into VuhDo (takes effect after /reload)
-- /fpkeys undo    put back the bars, keys and VuhDo clicks from before the first apply
-- /fpkeys show    print every button's macro
local K = {}
ForeverPlan_Keys = K
local function P(...) print("|cff66ccffFP keys:|r", ...) end

local GH1, GH2, GH4 = "Greater Heal(Rank 1)", "Greater Heal(Rank 2)", "Greater Heal(Rank 4)"
-- Three stacked rows, one column per key: plain row = main bar (slots 1-12), Shift row = bottom-left bar
-- (61-72), Ctrl row = bottom-right bar (49-60). Shift+Q is bound to the button above Q, Ctrl+Q to the one above that.
-- A layer is { kind, what }: h friendly (mouseover > target > you), d dead friend, x harmful, p plain, u /use an item.
local COLS = {
  { key = "Q", n = { "h", "Prayer of Mending" }, s = { "h", "Power Word: Shield" }, c = { "h", "Fear Ward" } },
  { key = "E", n = { "h", GH2 }, s = { "h", GH4 }, c = { "h", GH1 } },
  { key = "R", n = { "h", "Renew" }, s = { "h", "Flash Heal" }, c = { "h", "Dispel Magic" } },
  { key = "F", n = { "p", "Prayer of Healing" }, s = { "p", "Prayer of Healing", focus = true }, c = { "h", "Abolish Disease" } },
  { key = "G", n = { "h", GH4, focus = true }, s = { "p", "Holy Nova" }, c = { "p", "Inner Focus" } },
  { key = "T", n = { "x", "Shadow Word: Pain" }, s = { "x", "Shoot" }, c = { "x", "Smite" } },
  { key = "Z", n = { "p", "Fade" }, s = { "p", "Psychic Scream" }, c = { "x", "Shackle Undead" } },
  { key = "X", n = { "u", "Major Mana Potion" }, s = { "u", "Major Healthstone" }, c = { "u", "Demonic Rune" } },
  { key = "C", n = { "u", "13" }, s = { "u", "14" } },
  { key = "V", n = { "h", "Power Word: Fortitude" }, s = { "h", "Divine Spirit" }, c = { "h", "Shadow Protection" } },
  { key = "1", n = { "d", "Resurrection" }, s = { "h", "Prayer of Fortitude" }, c = { "h", "Prayer of Spirit" } },
  { key = "2", n = { "h", "Levitate" }, s = { "p", "Inner Fire" }, c = { "h", "Prayer of Shadow Protection" } },
}
-- single buttons on the right bar (slots 25-31): keys with no real Shift/Ctrl family
local SIDE = {
  { key = "3", name = "3", slot = 25, body = "#showtooltip\n/dismount [mounted]\n/run if not IsMounted() then C_MountJournal.SummonByID(0) end" },
  { key = "SHIFT-3", name = "s3", slot = 26, l = { "x", "Holy Fire" } },
  { key = "4", name = "4", slot = 27, l = { "u", "Enriched Manna Biscuit" } },
  { key = "SHIFT-4", name = "s4", slot = 28, l = { "u", "Conjured Crystal Water" } },
  { key = "5", name = "5", slot = 29, l = { "u", "Hearthstone" } },
  { key = "BUTTON5", name = "M5", slot = 30, l = { "h", "Prayer of Mending" } },
  { key = "SHIFT-BUTTON5", name = "sM5", slot = 31, l = { "h", "Power Word: Shield" } },
}
local ROWS = { { layer = "n", base = 0, cmd = "ACTIONBUTTON", mod = "", tag = "" },
  { layer = "s", base = 60, cmd = "MULTIACTIONBAR1BUTTON", mod = "SHIFT-", tag = "s" },
  { layer = "c", base = 48, cmd = "MULTIACTIONBAR2BUTTON", mod = "CTRL-", tag = "c" } }
local VUHDO_CLICKS = {
  ["1"] = { "", "1", GH2 }, ["shift1"] = { "shift-", "1", "Power Word: Shield" }, ["ctrl1"] = { "ctrl-", "1", "Prayer of Healing" }, ["alt1"] = { "alt-", "1", "target" },
  ["2"] = { "", "2", "Renew" }, ["shift2"] = { "shift-", "2", "Abolish Disease" }, ["ctrl2"] = { "ctrl-", "2", "Dispel Magic" }, ["alt2"] = { "alt-", "2", "focus" },
  ["3"] = { "", "3", GH4 }, ["shift3"] = { "shift-", "3", "Flash Heal" }, ["ctrl3"] = { "ctrl-", "3", GH1 }, ["alt3"] = { "alt-", "3", "menu" },
  ["5"] = { "", "5", "Prayer of Mending" },
}

function K.Body(l)
  local kind, what = l[1], l[2]
  local b = "#showtooltip\n"
  if kind == "u" then return b .. "/use " .. what end
  if l.focus then b = b .. "/cast Inner Focus\n" end
  local c = ({ h = "[@mouseover,help,nodead][] ", d = "[@mouseover,help,dead][] ", x = "[@mouseover,harm,nodead][] " })[kind] or ""
  return b .. "/cast " .. c .. what
end

local function DBK()
  ForeverPlanDB = ForeverPlanDB or {}
  ForeverPlanDB.keys = ForeverPlanDB.keys or {}
  return ForeverPlanDB.keys
end
local function SlotInfo(slot)
  if not HasAction(slot) then return false end
  local t, id = GetActionInfo(slot)
  return { t = t, id = id, text = GetActionText and GetActionText(slot) or nil }
end

-- every button: { name, body, slot, binds = { key -> command } }
local function Plan()
  local out = {}
  for i, col in ipairs(COLS) do
    for _, r in ipairs(ROWS) do
      local l = col[r.layer]
      out[#out + 1] = { name = "FPK " .. r.tag .. col.key, body = l and K.Body(l) or nil, slot = r.base + i,
        bind = r.mod .. col.key, cmd = r.cmd .. i }
    end
  end
  for i, e in ipairs(SIDE) do
    out[#out + 1] = { name = "FPK " .. e.name, body = e.body or K.Body(e.l), slot = e.slot, bind = e.key, cmd = "MULTIACTIONBAR3BUTTON" .. (e.slot - 24) }
  end
  return out
end

function K.Apply()
  if InCombatLockdown() then P("not in combat") return end
  local plan = Plan()
  local made, failed = 0, {}
  for _, b in ipairs(plan) do
    if b.body then
      local i = GetMacroIndexByName(b.name)
      if i and i > 0 then pcall(EditMacro, i, b.name, nil, b.body)
      else
        local ok, idx = pcall(CreateMacro, b.name, 134400, b.body, false)
        if ok and idx and idx > 0 then made = made + 1 else failed[#failed + 1] = b.name end
      end
    end
  end
  if #failed > 0 then P("could not save macros: " .. table.concat(failed, ", ") .. " (General macro tab full?) - nothing else changed") return end
  local d = DBK()
  local bk = d.backup or { at = time(), slots = {}, binds = {}, stash = {} }
  d.backup = bk; bk.applied = true
  local free = {}
  local used = {}
  for _, dest in pairs(bk.stash) do used[dest] = true end
  for slot = 145, 180 do if not HasAction(slot) and not used[slot] then free[#free + 1] = slot end end
  -- overflow: stance pages 3-4 (slots 97-120), which a priest never shows (Shadowform uses 73-84)
  for slot = 97, 120 do if not HasAction(slot) and not used[slot] then free[#free + 1] = slot end end
  local skipped = {}
  for _, b in ipairs(plan) do
    local slot = b.slot
    local cur = SlotInfo(slot)
    if bk.slots[slot] == nil then bk.slots[slot] = cur end
    local ours = cur and cur.t == "macro" and cur.text and cur.text:match("^FPK ")
    local ok = true
    if cur and not ours then
      local dest = table.remove(free, 1)
      if dest then ClearCursor(); PickupAction(slot); PlaceAction(dest); ClearCursor(); bk.stash[slot] = dest
      else ok = false; skipped[#skipped + 1] = slot end
    end
    if ok then
      ClearCursor()
      if b.body then PickupMacro(b.name); PlaceAction(slot) elseif HasAction(slot) then PickupAction(slot) end
      ClearCursor()
    end
  end
  local function Bind(k, cmd)
    if bk.binds[k] == nil then local a = GetBindingAction(k); bk.binds[k] = (a and a ~= "") and a or false end
    SetBinding(k, cmd)
  end
  for _, b in ipairs(plan) do Bind(b.bind, b.cmd) end
  -- leftovers from the one-macro-per-key version and old second keys: free them
  for _, k in ipairs({ "6", "7", "8", "9", "0", "-", "=", "CTRL-3", "CTRL-4", "CTRL-5", "SHIFT-5", "CTRL-BUTTON5" }) do
    local a = GetBindingAction(k)
    if a and (a:match("^ACTIONBUTTON") or a:match("^MULTIACTIONBAR")) then Bind(k, nil) end
  end
  SaveBindings(GetCurrentBindingSet())
  P(string.format("three-row layout on (%d new macros). Plain row = main bar, Shift row above it, Ctrl row above that; 3 4 5 and Mouse 5 on the right bar. Your old buttons are on hidden bar 6 (Edit Mode to show it). /fpkeys undo puts everything back.", made))
  if #skipped > 0 then P("no free hidden slot, left as they were: slots " .. table.concat(skipped, ", ")) end
end

function K.Undo()
  if InCombatLockdown() then P("not in combat") return end
  local b = DBK().backup
  if not b then P("nothing to undo") return end
  for slot, dest in pairs(b.stash) do
    ClearCursor(); PickupAction(dest); PlaceAction(slot); ClearCursor()
  end
  for slot, info in pairs(b.slots) do
    if not info then ClearCursor(); PickupAction(slot); ClearCursor() end
  end
  for k, a in pairs(b.binds) do SetBinding(k, a or nil) end
  SaveBindings(GetCurrentBindingSet())
  if b.vuhdo and _G.VUHDO_SPELL_ASSIGNMENTS then
    wipe(VUHDO_SPELL_ASSIGNMENTS)
    for k, v in pairs(b.vuhdo) do VUHDO_SPELL_ASSIGNMENTS[k] = { v[1], v[2], v[3] } end
    P("VuhDo clicks restored; /reload to use them")
  end
  DBK().backup = nil
  P("bars, keys back to before the layout")
end

function K.VuhDo()
  if InCombatLockdown() then P("not in combat") return end
  local va = _G.VUHDO_SPELL_ASSIGNMENTS
  if not va then P("VuhDo isn't loaded") return end
  local d = DBK()
  d.backup = d.backup or { at = time(), slots = {}, binds = {}, stash = {} }
  if not d.backup.vuhdo then
    d.backup.vuhdo = {}
    for k, v in pairs(va) do d.backup.vuhdo[k] = { v[1], v[2], v[3] } end
  end
  wipe(va)
  for k, v in pairs(VUHDO_CLICKS) do va[k] = { v[1], v[2], v[3] } end
  P("VuhDo clicks written: left GH r2, middle GH r4, Ctrl+middle GH r1, Shift+middle Flash Heal, right Renew, Mouse 5 Prayer of Mending. /reload to use them.")
end

SLASH_FOREVERPLANKEYS1 = "/fpkeys"
SlashCmdList.FOREVERPLANKEYS = function(msg)
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if msg == "apply" then K.Apply()
  elseif msg == "undo" then K.Undo()
  elseif msg == "vuhdo" then K.VuhDo()
  elseif msg == "show" then for _, b in ipairs(Plan()) do print(b.name .. " [" .. b.bind .. "]: " .. (b.body or "(empty)"):gsub("\n", " | ")) end
  else P("/fpkeys apply | vuhdo | undo | show") end
end
