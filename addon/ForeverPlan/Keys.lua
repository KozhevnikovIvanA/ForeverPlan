-- Keys.lua: the Holy keybind layout from "Evan's priest keybind layout", as three stacked rows you can read at once:
-- plain row on the main bar, Shift row on the bottom-left bar, Ctrl row on the bottom-right bar, one column per key
-- (1 2 3 4 Q E R F T G Z X). C V 5 and Mouse 5 sit on the right bar. Each button is a small "FPK" macro: friendly
-- spells go to the frame under your mouse, else your target, else you; harmful ones to the enemy under your mouse,
-- else your target. Alt stays free for VuhDo.
-- /fpkeys apply   macros, buttons and key bindings (old buttons are moved to hidden bar 6, nothing deleted)
-- /fpkeys apply shadow   the Shadow layout (BG / dps) on the same keys; after that, switching spec swaps the layout
--                         by itself (/fpkeys auto off to stop). /fpkeys apply heal for the Holy one.
-- /fpkeys vuhdo   write the click table into VuhDo (takes effect after /reload)
-- /fpkeys undo    put back the bars, keys and VuhDo clicks from before the first apply
-- /fpkeys show    print every button's macro
local K = {}
ForeverPlan_Keys = K
local skippedSpell
local function P(...) print("|cff66ccffFP keys:|r", ...) end

local GH1, GH2, GH4 = "Greater Heal(Rank 1)", "Greater Heal(Rank 2)", "Greater Heal(Rank 4)"
-- Three stacked rows, one column per key: plain row = main bar (slots 1-12), Shift row = bottom-left bar
-- (61-72), Ctrl row = bottom-right bar (49-60). Shift+Q is bound to the button above Q, Ctrl+Q to the one above that.
-- A layer is { kind, what }: h friendly (mouseover > target > you), d dead friend, x harmful, p plain, u /use an item.
local COLS = {
  { key = "1", n = { "h", GH1 }, s = { "h", "Dispel Magic" }, c = { "h", "Power Word: Fortitude" } },
  { key = "2", n = { "h", GH2 }, s = { "h", "Abolish Disease" }, c = { "h", "Divine Spirit" } },
  { key = "3", n = { "h", GH4 }, s = { "h", GH4, focus = true }, c = { "h", "Shadow Protection" } },
  { key = "4", n = { "h", "Flash Heal" }, s = { "u", "Major Mana Potion" }, c = { "u", "Major Healthstone" } },
  { key = "Q", n = { "h", "Prayer of Mending" }, s = { "h", "Power Word: Shield" }, c = { "h", "Fear Ward" } },
  { key = "E", n = { "h", "Renew" }, s = { "p", "Holy Nova" }, c = { "p", "Inner Fire" } },
  { key = "R", n = { "p", "Prayer of Healing" }, s = { "p", "Prayer of Healing", focus = true }, c = { "h", "Prayer of Fortitude" } },
  { key = "F", n = { "p", "Fade" }, s = { "p", "Psychic Scream" }, c = { "h", "Prayer of Spirit" } },
  { key = "T", n = { "x", "Shadow Word: Pain" }, s = { "x", "Shoot" }, c = { "x", "Devouring Plague" } },
  { key = "G", n = { "d", "Resurrection" }, s = { "h", "Levitate" }, c = { "x", "Smite" } },
  { key = "Z", n = { "u", "13" }, s = { "u", "14" }, c = { "p", "Will to Survive" } },
  { key = "X", n = { "u", "Demonic Rune" }, s = { "x", "Shackle Undead" }, c = { "x", "Mind Control" } },
}
-- out-of-combat buttons on the right bar (slots 25-34)
-- C: dismount, or call your chosen mount. The C key presses a hidden button (like V for food), so it works the
-- same in both specs whatever is on the bars; the bar button clicks the same hidden button.
local MOUNT = "/click ForeverPlanMount"
K.MOUNT_NAME = "Cerulean Prideclaw"
local function MountName() return (ForeverPlanDB and ForeverPlanDB.keys and ForeverPlanDB.keys.mount) or K.MOUNT_NAME end
-- your mount by name from the mount journal: id, icon (nil if you don't have it)
function K.MountId(name)
  if not (C_MountJournal and C_MountJournal.GetMountIDs) then return end
  name = (name or MountName()):lower()
  for _, id in ipairs(C_MountJournal.GetMountIDs()) do
    local n, _, icon, _, _, _, _, _, _, _, coll = C_MountJournal.GetMountInfoByID(id)
    if n and n:lower() == name and coll ~= false then return id, icon, n end
  end
end
function FPK_Mount()
  local now = GetTime()
  if K.mountAt and now - K.mountAt < 0.4 then return end   -- key down and key up both click: act once
  K.mountAt = now
  if IsMounted() then Dismount() return end
  local id = K.MountId()   -- one value only: SummonByID fails silently with extra arguments
  C_MountJournal.SummonByID(id or 0)   -- not found: a random favourite, as before
end
do
  local mb = CreateFrame("Button", "ForeverPlanMount", UIParent, "SecureActionButtonTemplate")
  mb:RegisterForClicks("AnyUp", "AnyDown")
  mb:Hide()
  mb:SetAttribute("type", "macro")
  mb:SetAttribute("macrotext", "/run FPK_Mount()")
  K.mountBtn = mb
  local ev = CreateFrame("Frame")
  ev:RegisterEvent("PLAYER_ENTERING_WORLD")
  ev:RegisterEvent("PLAYER_REGEN_ENABLED")
  ev:SetScript("OnEvent", function()
    if K.mountBound or InCombatLockdown() then return end
    SetOverrideBindingClick(mb, true, "C", "ForeverPlanMount", "LeftButton"); K.mountBound = true
  end)
end
local SIDE = {
  { key = "C", name = "C", slot = 25, body = MOUNT },
  { key = "SHIFT-C", name = "sC", slot = 26, l = { "x", "Holy Fire" } },
  { key = "CTRL-C", name = "cC", slot = 27, l = { "h", "Prayer of Shadow Protection" } },
  { key = "V", name = "V", slot = 28, body = "#showtooltip\n/click ForeverPlanFood", icon = 132805 },   -- best food in your bags, see Food below
  { key = "SHIFT-V", name = "sV", slot = 29, l = { "u", "Conjured Crystal Water" } },
  { key = "CTRL-V", name = "cV", slot = 30, l = { "p", "Perception" } },
  { key = "5", name = "5", slot = 31, l = { "u", "Hearthstone" } },
  { key = "CTRL-5", name = "c5", slot = 32, l = { "p", "Feedback" } },
  { key = "BUTTON5", name = "M5", slot = 33, l = { "h", "Prayer of Mending" } },
  { key = "SHIFT-BUTTON5", name = "sM5", slot = 34, l = { "h", "Power Word: Shield" } },
}
-- Shadow layout (BG and dps), same keys and rows, no rotation macros: one spell per key.
-- k = friendly heal that drops Shadowform first, kp = the same for a plain spell (Holy Nova).
-- Extra kinds: a = any unit (mouseover > target), k = friendly heal that drops Shadowform first, f = /cast !spell
-- (never toggles off: Shadowform, Shoot). Plain spells (p) are placed straight on the bar, no macro needed.
-- Plain row = the spec's main buttons (damage here, heals in Holy). Shift and Ctrl rows = the shared tools, on the
-- same keys as Holy (Dispel, Abolish, potions, Shield, Psychic Scream, wand, Levitate, trinkets, Shackle, buffs,
-- Healthstone, Fear Ward). Differences from Holy there: Shift+3 Flash Heal and Shift+E Renew (the heals move up a
-- row), Shift+R Inner Focus, Ctrl+2 Shadowform, Ctrl+F Shadow Power, Ctrl+T Holy Nova, Ctrl+G Resurrection,
-- Ctrl+X Major Healing Potion (Mind Control moves to G).
local SH_COLS = {
  { key = "1", n = { "x", "Mind Blast" }, s = { "a", "Dispel Magic" }, c = { "h", "Power Word: Fortitude" } },
  { key = "2", n = { "x", "Mind Flay" }, s = { "h", "Abolish Disease" }, c = { "f", "Shadowform" } },
  { key = "3", n = { "x", "Shadow Word: Pain" }, s = { "k", "Flash Heal" }, c = { "h", "Shadow Protection" } },
  { key = "4", n = { "x", "Devouring Plague" }, s = { "u", "Major Mana Potion" }, c = { "u", "Major Healthstone" } },
  { key = "Q", n = { "x", "Shadow Word: Death" }, s = { "h", "Power Word: Shield" }, c = { "h", "Fear Ward" } },
  { key = "E", n = { "x", "Vampiric Embrace" }, s = { "k", "Renew" }, c = { "p", "Inner Fire" } },
  { key = "R", n = { "x", "Silence" }, s = { "p", "Inner Focus" }, c = { "h", "Prayer of Fortitude" } },
  { key = "F", n = { "p", "Fade" }, s = { "p", "Psychic Scream" }, c = { "p", "Shadow Power" } },
  { key = "T", n = { "x", "Mana Burn" }, s = { "f", "Shoot" }, c = { "kp", "Holy Nova" } },
  { key = "G", n = { "x", "Mind Control" }, s = { "h", "Levitate" }, c = { "d", "Resurrection" } },
  { key = "Z", n = { "u", "13" }, s = { "u", "14" }, c = { "p", "Will to Survive" } },
  { key = "X", n = { "u", "Demonic Rune" }, s = { "x", "Shackle Undead" }, c = { "u", "Major Healing Potion" } },
}
-- side buttons: same as Holy; Mouse 5 Prayer of Mending drops Shadowform first
local SH_SIDE = {
  BUTTON5 = { key = "BUTTON5", name = "M5", slot = 33, l = { "k", "Prayer of Mending" } },
}
local LAYOUTS = {
  heal = { cols = COLS, prefix = "FPK ", label = "Holy" },
  shadow = { cols = SH_COLS, prefix = "FPS ", label = "Shadow", side = SH_SIDE },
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
  if kind == "f" then return b .. "/cast !" .. what end
  if kind == "kp" then return b .. "/cancelaura Shadowform\n/cast " .. what end
  if kind == "k" then b = b .. "/cancelaura Shadowform\n"; kind = "h" end
  local c = ({ h = "[@mouseover,help,nodead][] ", d = "[@mouseover,help,dead][] ", x = "[@mouseover,harm,nodead][] ",
               a = "[@mouseover,exists,nodead][] " })[kind] or ""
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
local function Plan(lay)
  lay = LAYOUTS[lay or "heal"]
  local out = {}
  for i, col in ipairs(lay.cols) do
    for _, r in ipairs(ROWS) do
      local l = col[r.layer]
      local e = { name = lay.prefix .. r.tag .. col.key, slot = r.base + i, bind = r.mod .. col.key, cmd = r.cmd .. i }
      if l and l[1] == "p" and lay ~= LAYOUTS.heal then e.spell = l[2]   -- plain spell: straight on the bar
      elseif l then e.body = K.Body(l) end
      out[#out + 1] = e
    end
  end
  for i, e in ipairs(SIDE) do
    local o = lay.side and lay.side[e.key]
    if o then out[#out + 1] = { name = lay.prefix .. o.name, body = K.Body(o.l), slot = o.slot, bind = o.key, cmd = "MULTIACTIONBAR3BUTTON" .. (o.slot - 24) }
    else out[#out + 1] = { name = "FPK " .. e.name, body = e.body or K.Body(e.l), icon = (e.body == MOUNT and select(2, K.MountId())) or e.icon, slot = e.slot, bind = e.key, cmd = "MULTIACTIONBAR3BUTTON" .. (e.slot - 24) } end
  end
  return out
end
-- which layout fits the talents you have on now: Shadowform known = Shadow
function K.CurrentLayout()
  local known = (C_SpellBook and C_SpellBook.IsSpellKnown) or IsSpellKnown or IsPlayerSpell
  local ok, sf = pcall(known, 15473)
  return (ok and sf) and "shadow" or "heal"
end

function K.Apply(lay, quiet)
  if InCombatLockdown() then P("not in combat") return end
  lay = lay or K.CurrentLayout()
  local plan = Plan(lay)
  local made, failed = 0, {}
  for _, b in ipairs(plan) do
    if b.body then
      local i = GetMacroIndexByName(b.name)
      if i and i > 0 then pcall(EditMacro, i, b.name, b.icon, b.body)
      else
        local ok, idx = pcall(CreateMacro, b.name, b.icon or 134400, b.body, false)
        if ok and idx and idx > 0 then made = made + 1 else failed[#failed + 1] = b.name end
      end
    end
  end
  if #failed > 0 then P("could not save macros: " .. table.concat(failed, ", ") .. " (General macro tab full?) - nothing else changed") return end
  local d = DBK()
  -- one backup per layout (with dual spec each spec has its own bars); key bindings are shared
  local bkey = lay == "heal" and "backup" or ("backup_" .. lay)
  local bk = d[bkey] or { at = time(), slots = {}, binds = {}, stash = {} }
  d[bkey] = bk; bk.applied = true
  d.placed = d.placed or {}
  local free = {}
  local used = {}
  -- each spec has its own bars, so only this layout's own stash counts (a slot in use in this spec has an action anyway)
  for _, dest in pairs(bk.stash) do used[dest] = true end
  for slot = 145, 180 do if not HasAction(slot) and not used[slot] then free[#free + 1] = slot end end
  -- overflow: stance pages 3-4 (slots 97-120), which a priest never shows (Shadowform uses 73-84)
  for slot = 97, 120 do if not HasAction(slot) and not used[slot] then free[#free + 1] = slot end end
  local skipped = {}
  skippedSpell = nil
  for _, b in ipairs(plan) do
    local slot = b.slot
    local cur = SlotInfo(slot)
    if bk.slots[slot] == nil then bk.slots[slot] = cur end
    local ours = cur and ((cur.t == "macro" and cur.text and (cur.text:match("^FPK ") or cur.text:match("^FPS ")))
      or (cur.t == "spell" and d.placed[slot]))
    local ok = true
    if cur and not ours then
      local dest = table.remove(free, 1)
      if dest then ClearCursor(); PickupAction(slot); PlaceAction(dest); ClearCursor(); bk.stash[slot] = dest
      else ok = false; skipped[#skipped + 1] = slot end
    end
    if ok then
      ClearCursor()
      if b.body then PickupMacro(b.name); PlaceAction(slot); d.placed[slot] = nil
      elseif b.spell then
        local pick = (C_Spell and C_Spell.PickupSpell) or PickupSpell
        local okP = pcall(pick, b.spell)
        if okP and GetCursorInfo() then PlaceAction(slot); d.placed[slot] = true
        else if HasAction(slot) then PickupAction(slot) end; skippedSpell = skippedSpell or {}; skippedSpell[#skippedSpell + 1] = b.spell end
      elseif HasAction(slot) then PickupAction(slot) end
      ClearCursor()
    end
  end
  local function Bind(k, cmd)
    if bk.binds[k] == nil then local a = GetBindingAction(k); bk.binds[k] = (a and a ~= "") and a or false end
    SetBinding(k, cmd)
  end
  for _, b in ipairs(plan) do Bind(b.bind, b.cmd) end
  -- leftovers from the one-macro-per-key version and old second keys: free them
  local mine = {}
  for _, b in ipairs(plan) do mine[b.bind] = true end
  for _, k in ipairs({ "6", "7", "8", "9", "0", "-", "=", "SHIFT-5", "CTRL-BUTTON5", "SHIFT-1", "SHIFT-2", "SHIFT-6" }) do
    local a = GetBindingAction(k)
    if not mine[k] and a and (a:match("^ACTIONBUTTON") or a:match("^MULTIACTIONBAR")) then Bind(k, nil) end
  end
  SaveBindings(GetCurrentBindingSet())
  d.last = lay
  if lay ~= "heal" then d.auto = true end
  if skippedSpell then P("not in your spellbook (left empty): " .. table.concat(skippedSpell, ", ")) end
  if quiet then P(LAYOUTS[lay].label .. " layout on") return end
  P(string.format(LAYOUTS[lay].label .. " three-row layout on (%d new macros). Columns 1 2 3 4 Q E R F T G Z X: plain row = main bar, Shift row above it, Ctrl row above that; C V 5 and Mouse 5 on the right bar. Your old buttons are on hidden bar 6 (Edit Mode to show it). /fpkeys undo puts everything back.", made))
  if #skipped > 0 then P("no free hidden slot, left as they were: slots " .. table.concat(skipped, ", ")) end
end

function K.Undo(lay)
  if InCombatLockdown() then P("not in combat") return end
  lay = lay or K.CurrentLayout()
  local bkey = lay == "heal" and "backup" or ("backup_" .. lay)
  local b = DBK()[bkey]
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
  DBK()[bkey] = nil
  if lay ~= "heal" then DBK().auto = nil end
  P("bars, keys back to before the " .. LAYOUTS[lay].label .. " layout")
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

-- Food (V): one hidden secure button that always points at the best thing to eat or drink in your bags, picked
-- out of combat whenever your bags change: mage food first (conjured water, then conjured bread), then Enriched
-- Manna Biscuit, then other drinks, then other food; within each, the highest item level. The V macro clicks it.
do
  local fb = CreateFrame("Button", "ForeverPlanFood", UIParent, "SecureActionButtonTemplate")
  fb:RegisterForClicks("AnyUp", "AnyDown")
  fb:Hide()
  K.food = fb
  local BISCUIT = 13724
  local DRINKWORD = { "Water", "Juice", "Milk", "Dew", "Nectar", "Tea", "Coffee", "Cider", "Ale", "Wine" }
  local function SpellName(id)
    local f = (C_Item and C_Item.GetItemSpell) or GetItemSpell
    if not f then return nil end
    local ok, sp = pcall(f, id)
    return ok and sp or nil
  end
  -- food and drink = consumable class 0, subclass 5 ("Food & Drink"); drink if its spell is Drink/Refreshment or the
  -- name says water, juice, milk... (Forever names the spells differently on some items)
  local function Group(id, name)
    local classID, subID
    if C_Item and C_Item.GetItemInfoInstant then local _, _, _, _, _, c, sc = C_Item.GetItemInfoInstant(id); classID, subID = c, sc end
    local spell = SpellName(id) or ""
    local isFood = (classID == 0 and subID == 5) or spell == "Food" or spell == "Drink" or spell == "Refreshment"
    if not isFood then return nil end
    local drink = spell:find("Drink") or spell:find("Refreshment")
    if not drink then for _, w in ipairs(DRINKWORD) do if name:find(w) then drink = true break end end end
    local conj = name:find("^Conjured") ~= nil
    if conj and drink then return 1 end
    if conj then return 2 end
    if id == BISCUIT then return 3 end
    if drink then return 4 end
    return 5
  end
  function K.PickFood()
    local best, seen = nil, 0
    local nb = (NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4)
    local lvl = UnitLevel("player") or 60
    for bag = 0, nb do
      for slot = 1, (C_Container.GetContainerNumSlots(bag) or 0) do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        local id = info and info.itemID
        if id then
          seen = seen + 1
          local name, _, _, ilvl, minLvl = C_Item.GetItemInfo(id)
          name = name or ""
          if (minLvl or 0) <= lvl then
            local g = Group(id, name)
            if g then
              local k = g * 1000 - (ilvl or 0)
              if not best or k < best.k then best = { k = k, bag = bag, slot = slot, id = id, name = name, g = g } end
            end
          end
        end
      end
    end
    K.foodSeen = seen
    return best
  end
  function K.UpdateFood()
    if InCombatLockdown() then K.foodDirty = true return end
    K.foodDirty = false
    local b = K.PickFood()
    if b then fb:SetAttribute("type", "item"); fb:SetAttribute("item", b.bag .. " " .. b.slot)
    else fb:SetAttribute("type", nil); fb:SetAttribute("item", nil) end
    K.foodNow = b
    -- the V key presses this button straight away (the bar button's /click is for mouse clicks); set out of combat
    if not K.foodBound then SetOverrideBindingClick(fb, true, "V", "ForeverPlanFood", "LeftButton"); K.foodBound = true end
  end
  local ev = CreateFrame("Frame")
  for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "BAG_UPDATE_DELAYED", "PLAYER_REGEN_ENABLED", "GET_ITEM_INFO_RECEIVED" }) do pcall(ev.RegisterEvent, ev, e) end
  ev:SetScript("OnEvent", function(_, e)
    if e == "GET_ITEM_INFO_RECEIVED" and K.foodNow then return end
    if e == "PLAYER_REGEN_ENABLED" and not K.foodDirty then return end
    K.UpdateFood()
  end)
end

-- dual spec: when you switch spec, put the matching layout on (only after you've used the Shadow layout once)
do
  local f = CreateFrame("Frame")
  for _, e in ipairs({ "ACTIVE_TALENT_GROUP_CHANGED", "PLAYER_REGEN_ENABLED" }) do pcall(f.RegisterEvent, f, e) end
  f:SetScript("OnEvent", function(_, e)
    local d = ForeverPlanDB and ForeverPlanDB.keys
    if not (d and d.auto) then return end
    if e == "PLAYER_REGEN_ENABLED" and not K.pendingSwap then return end
    if InCombatLockdown() then K.pendingSwap = true return end
    K.pendingSwap = nil
    C_Timer.After(1, function()
      if InCombatLockdown() then K.pendingSwap = true return end
      local lay = K.CurrentLayout()
      if lay ~= d.last then K.Apply(lay, true) end
    end)
  end)
end

SLASH_FOREVERPLANKEYS1 = "/fpkeys"
SlashCmdList.FOREVERPLANKEYS = function(msg)
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if msg == "apply" then K.Apply()
  elseif msg == "apply heal" or msg == "apply holy" then K.Apply("heal")
  elseif msg == "apply shadow" or msg == "apply sp" then K.Apply("shadow")
  elseif msg == "undo" then K.Undo()
  elseif msg == "undo shadow" then K.Undo("shadow")
  elseif msg == "undo heal" then K.Undo("heal")
  elseif msg == "auto off" then DBK().auto = nil; P("spec switch no longer changes the bars")
  elseif msg == "auto on" then DBK().auto = true; P("bars follow your spec: Holy layout or Shadow layout")
  elseif msg == "vuhdo" then K.VuhDo()
  elseif msg == "food" then
    K.UpdateFood()
    local b = K.foodNow
    P(b and ("V eats/drinks: %s (bag %d slot %d)"):format(b.name, b.bag, b.slot) or ("V: nothing to eat or drink found (%d items checked)"):format(K.foodSeen or 0))
  elseif msg == "mount" or msg:match("^mount ") then
    local want = msg:match("^mount%s+(.+)$")
    if want then
      local id, _, n = K.MountId(want)
      if not id then P("no mount called '" .. want .. "' in your mount journal"); return end
      DBK().mount = n; P("C now calls " .. n .. ". /fpkeys apply to refresh the button icon.")
    else
      local id, _, n = K.MountId()
      P(id and ("C calls " .. n) or ("C: " .. MountName() .. " not found, a random favourite is used"))
    end
  elseif msg == "check" then
    for _, k in ipairs({ "C", "V" }) do
      local a = GetBindingAction(k, true)
      P(k .. " runs: " .. ((a and a ~= "") and a or "nothing"))
    end
    local id, _, n = K.MountId()
    P("mount: " .. (id and n or (MountName() .. " not found, random favourite")))
    K.UpdateFood()
    local b = K.foodNow
    P("food: " .. (b and b.name or "nothing found") .. "; spec layout now: " .. K.CurrentLayout() .. ", last applied: " .. tostring(DBK().last))
  elseif msg == "show" then for _, b in ipairs(Plan()) do print(b.name .. " [" .. b.bind .. "]: " .. (b.body or "(empty)"):gsub("\n", " | ")) end
  else P("/fpkeys apply [heal|shadow] | undo [heal|shadow] | auto on|off | vuhdo | show | food | mount [name] | check") end
end
