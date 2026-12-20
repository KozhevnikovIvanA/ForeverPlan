-- Keys.lua: the Holy keybind layout from "Evan's priest keybind layout", as three stacked rows you can read at once:
-- plain row on the main bar, Shift row on the bottom-left bar, Ctrl row on the bottom-right bar, one column per key
-- (1 2 3 4 Q E R F T G Z X). C V 5 and Mouse 5 sit on the right bar. Each button is a small "FPK" macro: friendly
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
local MOUNT = "#showtooltip\n/dismount [mounted]\n/run if not IsMounted() then C_MountJournal.SummonByID(0) end"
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
    out[#out + 1] = { name = "FPK " .. e.name, body = e.body or K.Body(e.l), icon = e.icon, slot = e.slot, bind = e.key, cmd = "MULTIACTIONBAR3BUTTON" .. (e.slot - 24) }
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
      if i and i > 0 then pcall(EditMacro, i, b.name, b.icon, b.body)
      else
        local ok, idx = pcall(CreateMacro, b.name, b.icon or 134400, b.body, false)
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
  local mine = {}
  for _, b in ipairs(plan) do mine[b.bind] = true end
  for _, k in ipairs({ "6", "7", "8", "9", "0", "-", "=", "SHIFT-5", "CTRL-BUTTON5", "SHIFT-1", "SHIFT-2", "SHIFT-6" }) do
    local a = GetBindingAction(k)
    if not mine[k] and a and (a:match("^ACTIONBUTTON") or a:match("^MULTIACTIONBAR")) then Bind(k, nil) end
  end
  SaveBindings(GetCurrentBindingSet())
  P(string.format("three-row layout on (%d new macros). Columns 1 2 3 4 Q E R F T G Z X: plain row = main bar, Shift row above it, Ctrl row above that; C V 5 and Mouse 5 on the right bar. Your old buttons are on hidden bar 6 (Edit Mode to show it). /fpkeys undo puts everything back.", made))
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

SLASH_FOREVERPLANKEYS1 = "/fpkeys"
SlashCmdList.FOREVERPLANKEYS = function(msg)
  msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if msg == "apply" then K.Apply()
  elseif msg == "undo" then K.Undo()
  elseif msg == "vuhdo" then K.VuhDo()
  elseif msg == "food" then
    K.UpdateFood()
    local b = K.foodNow
    P(b and ("V eats/drinks: %s (bag %d slot %d)"):format(b.name, b.bag, b.slot) or ("V: nothing to eat or drink found (%d items checked)"):format(K.foodSeen or 0))
  elseif msg == "show" then for _, b in ipairs(Plan()) do print(b.name .. " [" .. b.bind .. "]: " .. (b.body or "(empty)"):gsub("\n", " | ")) end
  else P("/fpkeys apply | vuhdo | undo | show | food") end
end
