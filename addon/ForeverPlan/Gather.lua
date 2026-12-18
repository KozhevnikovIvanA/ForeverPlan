-- ForeverPlan Gather: build a group from LFG chat and whispers.
-- /fpg opens the panel. Ranked candidates from LFG chat and whispers; you whisper them
-- (one or a selected batch), replies are read and sorted, and you approve and invite.
-- Must-haves the addon can't verify (a UBRS key) are only ever claims: they wait for your approval.

local _, ns = ...
local G = { cands = {}, order = {}, sendQ = {}, keyOk = {}, roleOf = {}, rows = {}, decRows = {} }
ForeverPlanGather = G

G.TEMPLATES = {
  { key = "ubrs",   name = "UBRS",            size = 10, tank = 1, heal = 2, dps = 7, keyReq = true,
    words = { "ubrs", "upper", "rend", "drakk", "drakkisath", "beast", "seal" } },
  { key = "lbrs",   name = "LBRS",            size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "lbrs", "lower" } },
  { key = "strat",  name = "Stratholme",      size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "strat", "stratholme", "strath", "baron", "live", "ud strat" } },
  { key = "scholo", name = "Scholomance",     size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "scholo", "scholomance", "sholo" } },
  { key = "dm",     name = "Dire Maul",       size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "dm ", "dme", "dmw", "dmn", "dire maul", "tribute" } },
  { key = "ony",    name = "Onyxia",          size = 40, tank = 3, heal = 9, dps = 28,
    words = { "ony", "onyxia" } },
  { key = "hyjal",  name = "Hyjal Summit",    size = 20, tank = 2, heal = 5, dps = 13,
    words = { "hyjal", "hs " } },
  { key = "barrow", name = "Barrow Deeps",    size = 10, tank = 2, heal = 3, dps = 5,
    words = { "barrow", "bd " } },
}

local CLASS_ROLE = { WARRIOR = "dps", ROGUE = "dps", MAGE = "dps", WARLOCK = "dps", HUNTER = "dps",
                     PRIEST = "heal", PALADIN = "heal", DRUID = "heal", SHAMAN = "heal" }
local ROLES = { "tank", "heal", "dps" }
local ROLE_LABEL = { tank = "Tank", heal = "Healer", dps = "DPS" }
local WAIT_S, INVITE_S, MAX_WAIT = 120, 90, 6

-- ---------- state ----------
function G.DB()
  ForeverPlanDB = ForeverPlanDB or {}
  local g = ForeverPlanDB.gather or {}
  ForeverPlanDB.gather = g
  g.tmpl = g.tmpl or "ubrs"
  g.selfRole = g.selfRole or "heal"
  g.slots = g.slots or {}
  g.extra = g.extra or ""
  g.hist = g.hist or {}
  g.black = g.black or {}
  g.log = g.log or {}
  return g
end

function G.Log(s)
  local g = G.DB()
  g.log[#g.log + 1] = date("%Y-%m-%d %H:%M:%S") .. " " .. s
  if #g.log > 800 then table.remove(g.log, 1) end
end

function G.T()
  local key = G.DB().tmpl
  for _, t in ipairs(G.TEMPLATES) do if t.key == key then return t end end
  return G.TEMPLATES[1]
end

function G.Slots()
  local t, g = G.T(), G.DB()
  local s = g.slots[t.key] or {}
  return { tank = s.tank or t.tank, heal = s.heal or t.heal, dps = s.dps or t.dps }
end

function G.Short(name) return name and (Ambiguate and Ambiguate(name, "none") or name:match("^[^-]+")) or name end

-- ---------- group ----------
function G.Members()
  local out = {}
  out[UnitName("player")] = "player"
  local n = GetNumGroupMembers and GetNumGroupMembers() or 0
  if n > 0 then
    local pre = IsInRaid and IsInRaid() and "raid" or "party"
    for i = 1, n do
      local nm = UnitName(pre .. i)
      if nm then out[nm] = pre .. i end
    end
  end
  return out
end

function G.MemberRole(name)
  if name == UnitName("player") then return G.DB().selfRole end
  if G.roleOf[name] then return G.roleOf[name] end
  local c = G.cands[name]
  if c and c.role then return c.role end
  return nil
end

function G.Filled()
  local f, unknown = { tank = 0, heal = 0, dps = 0 }, 0
  for name, unit in pairs(G.Members()) do
    local r = G.MemberRole(name)
    if not r then r = CLASS_ROLE[select(2, UnitClass(unit)) or ""]; unknown = unknown + 1 end
    if r then f[r] = f[r] + 1 end
  end
  local keys = 0
  for name in pairs(G.Members()) do if G.keyOk[name] then keys = keys + 1 end end
  if G.DB().selfKey then keys = keys + 1 end
  return f, unknown, keys
end

-- people whispered or invited but not settled, per role
function G.Pending()
  local p, total = { tank = 0, heal = 0, dps = 0 }, 0
  for _, c in pairs(G.cands) do
    if c.state == "whispered" or c.state == "decision" or c.state == "invited" then
      total = total + 1
      if c.role then p[c.role] = p[c.role] + 1 end
    end
  end
  return p, total
end

-- ---------- parsing ----------
local function has(s, w) return s:find(w, 1, true) ~= nil end

function G.ParseRole(low, class)
  if has(low, "tank") or low:find("%f[%a]prot%f[%A]") or low:find("%f[%a]mt%f[%A]") then return "tank", true end
  if has(low, "heal") or low:find("%f[%a]resto%f[%A]") or low:find("%f[%a]holy%f[%A]") or low:find("%f[%a]disc%f[%A]") then return "heal", true end
  if has(low, "dps") or low:find("%f[%a]dd%f[%A]") or has(low, "shadow") or has(low, "fury") or has(low, "feral") or has(low, "enh") then return "dps", true end
  return CLASS_ROLE[class or ""], false
end

function G.ParseKey(low)
  if not (has(low, "key") or has(low, "ключ")) then return nil end
  if has(low, "need key") or has(low, "no key") or has(low, "without key") or has(low, "lf key") or has(low, "need a key") or has(low, "nokey") then return false end
  return true
end

function G.MatchesTemplate(low)
  low = " " .. low .. " "
  for _, w in ipairs(G.T().words) do if has(low, w) then return true end end
  return false
end

function G.IsLFG(low)
  if low:find("lf%d*m") or has(low, "lfm") then return false end       -- a group recruiting, not a player
  if has(low, "lfg") or low:find("^lf ") or has(low, " lf ") or has(low, "looking for") then return true end
  return false
end

function G.ClassOf(guid)
  if not guid or guid == "" or not GetPlayerInfoByGUID then return nil end
  local ok, _, class = pcall(GetPlayerInfoByGUID, guid)
  if ok then return class end
end

function G.Touch(name, guid, full)
  local c = G.cands[name]
  if not c then
    c = { name = name, state = "new", first = time() }
    G.cands[name] = c
  end
  c.class = c.class or G.ClassOf(guid)
  c.full = full or c.full or name
  c.last = time()
  return c
end

-- someone posted in a public channel
function G.OnChannel(text, sender, guid)
  local name = G.Short(sender)
  if not name or name == UnitName("player") then return end
  local low = text:lower()
  if not G.IsLFG(low) then return end
  local exact = G.MatchesTemplate(low)
  if not exact and not (has(low, "any") or has(low, "dungeon")) then return end
  if G.Members()[name] then return end
  local c = G.Touch(name, guid, sender)
  if c.state == "joined" then return end
  c.msg = text
  c.src = math.max(c.src or 0, exact and 2 or 1)        -- 3 whispered you, 2 LFG for this dungeon, 1 generic LFG
  local r, said = G.ParseRole(low, c.class)
  if said or not c.role then c.role = r end
  local k = G.ParseKey(low)
  if k ~= nil then c.key = k end
  G.Dirty()
end

function G.Classify(low)
  if low:find("^%s*%+") or has(low, "inv") or low:find("%f[%a]yes%f[%A]") or low:find("%f[%a]sure%f[%A]") or low:find("%f[%a]ok%f[%A]")
     or low:find("%f[%a]yep%f[%A]") or has(low, "да") or has(low, "го") or has(low, "invite") then return "yes" end
  if low:find("%f[%a]no%f[%A]") or low:find("%f[%a]nah%f[%A]") or has(low, "no thanks") or has(low, "нет") or has(low, "pass") then return "no" end
  if has(low, "?") then return "question" end
  return "unclear"
end

-- a whisper to you
function G.OnWhisper(text, sender, guid)
  local name = G.Short(sender)
  if not name then return end
  local low = text:lower()
  local c = G.cands[name]
  local contacted = c and (c.state == "whispered" or c.state == "noreply" or c.state == "decision" or c.state == "invited")
  if not contacted then
    -- unsolicited: only take it if it looks like a reply to our LFM
    if not (has(low, "inv") or G.MatchesTemplate(low) or select(2, G.ParseRole(low))) then return end
    if G.Members()[name] then return end
    c = G.Touch(name, guid, sender)
    c.src = 3
  end
  c.reply, c.replyT = text, time()
  local r, said = G.ParseRole(low, c.class)
  if said or not c.role then c.role = r end
  local k = G.ParseKey(low)
  if k ~= nil then c.key = k end
  local kind = G.Classify(low)
  c.kind = kind
  if kind == "no" then
    c.state = "declined"
    G.DB().hist[name] = { t = time(), o = "declined" }
  elseif c.state ~= "invited" then
    c.state = "decision"
  end
  G.Log(("reply %s [%s] %s: %s"):format(name, c.role or "?", kind, text))
  G.Dirty()
end

local function pat(fmt)
  if not fmt then return nil end
  return "^" .. fmt:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%%%s", "(.+)") .. "$"
end

function G.OnSystem(text)
  G.sysPat = G.sysPat or {
    declined = pat(ERR_DECLINE_GROUP_S), joinedP = pat(ERR_JOINED_GROUP_S), joinedR = pat(ERR_RAID_MEMBER_ADDED_S),
    busy = pat(ERR_ALREADY_IN_GROUP_S), offline = pat(ERR_CHAT_PLAYER_NOT_FOUND_S),
  }
  for kind, p in pairs(G.sysPat) do
    local who = p and text:match(p)
    if who then
      who = G.Short(who)
      local c = G.cands[who]
      if c then
        if kind == "declined" then c.state = "declined"
        elseif kind == "busy" then c.state = "busy"
        elseif kind == "offline" then c.state = "gone"
        else c.state = "joined"; if c.role then G.roleOf[who] = c.role end end
        G.DB().hist[who] = { t = time(), o = c.state }
        G.Log(("system %s %s"):format(who, c.state))
        G.Dirty()
      end
      return
    end
  end
end

-- ---------- ranking ----------
function G.Score(c, need, keyUnmet)
  local why = {}
  if c.state ~= "new" and c.state ~= "noreply" then return nil end
  local h = G.DB().hist[c.name]
  if G.DB().black[c.name] then return nil end
  if h and h.o == "declined" and time() - h.t < 20 * 3600 then return nil end
  if G.Members()[c.name] then return nil end
  local s = 0
  if keyUnmet and c.key then s = s + 1000; why[#why + 1] = "key" end
  local r = c.role
  local slots = G.Slots()
  if r and need[r] and need[r] > 0 then
    -- open share of the role, plus a fixed bonus because tanks and healers are the hard slots to fill
    s = s + 100 * need[r] / math.max(1, slots[r]) + ({ tank = 40, heal = 30, dps = 0 })[r]; why[#why + 1] = "need " .. ROLE_LABEL[r]
  elseif r then
    s = s - 500; why[#why + 1] = ROLE_LABEL[r] .. " full"
  end
  s = s + ({ 15, 40, 60 })[c.src or 1]
  if c.src == 3 then why[#why + 1] = "whispered you" elseif c.src == 2 then why[#why + 1] = "LFG this" end
  local age = (time() - (c.last or time())) / 60
  s = s - math.min(30, age)
  if age > 15 then why[#why + 1] = math.floor(age) .. "m old" end
  if c.state == "noreply" then s = s - 40; why[#why + 1] = "no reply" end
  if h and h.o == "joined" then s = s + 10; why[#why + 1] = "ran before" end
  return s, table.concat(why, ", ")
end

function G.Need()
  local slots, f = G.Slots(), G.Filled()
  local p = G.Pending()
  local need = {}
  for _, r in ipairs(ROLES) do need[r] = slots[r] - f[r] - p[r] end
  return need
end

function G.Rank()
  local need = G.Need()
  local _, _, keys = G.Filled()
  local keyUnmet = G.T().keyReq and G.DB().keyReq ~= false and keys == 0
  local list = {}
  for _, c in pairs(G.cands) do
    local s, why = G.Score(c, need, keyUnmet)
    if s then c.score, c.why = s, why; list[#list + 1] = c end
  end
  table.sort(list, function(a, b) return a.score > b.score end)
  G.order = list
  return list
end

-- ---------- actions ----------
function G.WhisperText()
  local t, g = G.T(), G.DB()
  local extra = g.extra ~= "" and (" " .. g.extra) or ""
  local s = ("Hi! LFM %s%s. Reply \"inv\" for an invite"):format(t.name, extra)
  if t.keyReq and g.keyReq ~= false then s = s .. ". Have the key? Add \"key\"" end
  return s
end

function G.LFMText()
  local t, g = G.T(), G.DB()
  local need = G.Need()
  local parts = {}
  for _, r in ipairs(ROLES) do if need[r] > 0 then parts[#parts + 1] = need[r] .. " " .. (r == "heal" and "heal" or r) end end
  local s = "LFM " .. t.name .. (g.extra ~= "" and (" " .. g.extra) or "")
  if #parts > 0 then s = s .. " - need " .. table.concat(parts, ", ") end
  if t.keyReq and g.keyReq ~= false and select(3, G.Filled()) == 0 then s = s .. ", key holder priority" end
  return s .. " - /w inv"
end

function G.PumpSend()
  if G.sending then return end
  local item = table.remove(G.sendQ, 1)
  if not item then return end
  G.sending = true
  SendChatMessage(item.msg, "WHISPER", nil, item.to)
  C_Timer.After(1.2, function() G.sending = false; G.PumpSend() end)
end

function G.WhisperSelected()
  local _, waiting = G.Pending()
  local room = MAX_WAIT - waiting
  local sent = 0
  for _, c in ipairs(G.order) do
    if c.sel and room > 0 then
      G.sendQ[#G.sendQ + 1] = { to = c.full or c.name, msg = G.WhisperText() }
      c.state, c.sentT, c.sel = "whispered", time(), nil
      room, sent = room - 1, sent + 1
      G.Log(("whisper %s [%s] score %d"):format(c.name, c.role or "?", c.score or 0))
    end
  end
  if sent == 0 then G.Note(room <= 0 and ("Already waiting on %d replies (max %d)"):format(waiting, MAX_WAIT) or "Tick someone first")
  else G.Note(("Whispering %d"):format(sent)) end
  G.PumpSend()
  G.Dirty()
end

function G.PostLFM()
  local idx = GetChannelName("LookingForGroup")
  if not idx or idx == 0 then G.Note("Join the LookingForGroup channel first (/join LookingForGroup)"); return end
  SendChatMessage(G.LFMText(), "CHANNEL", nil, idx)
  G.lastPost = time()
  G.Log("post " .. G.LFMText())
end

function G.Approve(c)
  local t = G.T()
  local n = GetNumGroupMembers and GetNumGroupMembers() or 0
  if t.size > 5 and n >= 5 and not (IsInRaid and IsInRaid()) then
    if C_PartyInfo and C_PartyInfo.ConvertToRaid then C_PartyInfo.ConvertToRaid() elseif ConvertToRaid then ConvertToRaid() end
  end
  if c.key then G.keyOk[c.name] = true end
  local who = c.full or c.name
  if C_PartyInfo and C_PartyInfo.InviteUnit then C_PartyInfo.InviteUnit(who) else InviteUnit(who) end
  c.state, c.invT = "invited", time()
  G.Log(("invite %s [%s]%s"):format(c.name, c.role or "?", c.key and " key" or ""))
  G.Dirty()
end

function G.Reject(c)
  c.state = "rejected"
  G.DB().hist[c.name] = { t = time(), o = "rejected" }
  G.Log("reject " .. c.name)
  G.Dirty()
end

function G.Tick()
  local now = time()
  for _, c in pairs(G.cands) do
    if c.state == "whispered" and now - (c.sentT or now) > WAIT_S then c.state = "noreply"; G.Log("noreply " .. c.name) end
    if c.state == "invited" and now - (c.invT or now) > INVITE_S and not G.Members()[c.name] then c.state = "expired"; G.Log("expired " .. c.name) end
    if c.state == "new" and now - (c.last or now) > 45 * 60 then G.cands[c.name] = nil end
  end
  G.Dirty()
end

-- ---------- UI ----------
function G.Note(s) G.note, G.noteT = s, time(); G.Dirty() end
function G.Dirty() if G.f and G.f:IsShown() then G.Fill() end end

local function Btn(parent, w, h, text, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(w, h); b:SetText(text)
  b:SetScript("OnClick", onClick)
  return b
end

local function Txt(parent, size, r, g, b)
  local fs = parent:CreateFontString(nil, "OVERLAY", size == "s" and "GameFontHighlightSmall" or "GameFontHighlight")
  fs:SetJustifyH("LEFT")
  if r then fs:SetTextColor(r, g, b) end
  return fs
end

function G.Build()
  local f = CreateFrame("Frame", "ForeverPlanGatherFrame", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  G.f = f
  f:SetSize(600, 470)
  f:SetPoint("CENTER")
  f:SetFrameStrata("MEDIUM")
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    f:SetBackdropColor(0.02, 0.04, 0.08, 0.92)
  end
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(s) s:StopMovingOrSizing(); local p, _, rp, x, y = s:GetPoint(); G.DB().pos = { p, rp, x, y } end)
  local pos = G.DB().pos
  if pos then f:ClearAllPoints(); f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) end

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", 2, 2)

  -- header: template, extra text, key requirement
  G.tmplBtn = Btn(f, 130, 22, "", function(_, mb)
    local g, i = G.DB(), 1
    for k, t in ipairs(G.TEMPLATES) do if t.key == g.tmpl then i = k end end
    i = (mb == "RightButton") and (i - 2) % #G.TEMPLATES + 1 or i % #G.TEMPLATES + 1
    g.tmpl = G.TEMPLATES[i].key
    G.Dirty()
  end)
  G.tmplBtn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  G.tmplBtn:SetPoint("TOPLEFT", 12, -12)

  local eb = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  eb:SetSize(220, 20); eb:SetAutoFocus(false); eb:SetPoint("LEFT", G.tmplBtn, "RIGHT", 14, 0)
  eb:SetScript("OnEnterPressed", function(s) G.DB().extra = s:GetText(); s:ClearFocus(); G.Dirty() end)
  eb:SetScript("OnEscapePressed", function(s) s:SetText(G.DB().extra); s:ClearFocus() end)
  eb:SetScript("OnEditFocusLost", function(s) G.DB().extra = s:GetText(); G.Dirty() end)
  G.extraBox = eb
  local ebl = Txt(f, "s", 0.6, 0.6, 0.6); ebl:SetPoint("BOTTOMLEFT", eb, "TOPLEFT", -4, 1); ebl:SetText("Extra (start time, quests)")

  G.keyChk = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  G.keyChk:SetSize(22, 22); G.keyChk:SetPoint("LEFT", eb, "RIGHT", 10, 0)
  G.keyChk:SetScript("OnClick", function(s) G.DB().keyReq = s:GetChecked() and true or false; G.Dirty() end)
  G.keyLbl = Txt(f, "s"); G.keyLbl:SetPoint("LEFT", G.keyChk, "RIGHT", 0, 0); G.keyLbl:SetText("Key must-have")
  G.selfKeyChk = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  G.selfKeyChk:SetSize(22, 22); G.selfKeyChk:SetPoint("LEFT", G.keyLbl, "RIGHT", 8, 0)
  G.selfKeyChk:SetScript("OnClick", function(s) G.DB().selfKey = s:GetChecked() and true or nil; G.Dirty() end)
  G.selfKeyLbl = Txt(f, "s"); G.selfKeyLbl:SetPoint("LEFT", G.selfKeyChk, "RIGHT", 0, 0); G.selfKeyLbl:SetText("I have it")

  -- role slot buttons: left +1 slot, right -1 slot; "Me" cycles your own role
  G.roleBtns = {}
  local prev
  for i, r in ipairs(ROLES) do
    local b = Btn(f, 100, 20, "", function(_, mb)
      local g, t = G.DB(), G.T()
      g.slots[t.key] = g.slots[t.key] or {}
      local cur = G.Slots()[r]
      g.slots[t.key][r] = math.max(0, cur + (mb == "RightButton" and -1 or 1))
      G.Dirty()
    end)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    if prev then b:SetPoint("LEFT", prev, "RIGHT", 6, 0) else b:SetPoint("TOPLEFT", 12, -44) end
    G.roleBtns[r], prev = b, b
  end
  G.meBtn = Btn(f, 90, 20, "", function()
    local g, i = G.DB(), 1
    for k, r in ipairs(ROLES) do if r == g.selfRole then i = k end end
    g.selfRole = ROLES[i % 3 + 1]; G.Dirty()
  end)
  G.meBtn:SetPoint("LEFT", prev, "RIGHT", 12, 0)
  G.status = Txt(f, "s", 0.8, 0.8, 0.8); G.status:SetPoint("LEFT", G.meBtn, "RIGHT", 10, 0); G.status:SetWidth(170)

  -- decisions
  local dh = Txt(f, "s", 1, 0.82, 0); dh:SetPoint("TOPLEFT", 12, -74); dh:SetText("Needs your decision")
  for i = 1, 4 do
    local row = CreateFrame("Frame", nil, f); row:SetSize(576, 22); row:SetPoint("TOPLEFT", 12, -70 - i * 22)
    row.t = Txt(row, "s"); row.t:SetPoint("LEFT", 0, 0); row.t:SetWidth(390); row.t:SetWordWrap(false)
    row.ok = Btn(row, 120, 20, "Approve and invite", function() if row.c then G.Approve(row.c) end end)
    row.ok:SetPoint("LEFT", 394, 0)
    row.no = Btn(row, 60, 20, "Reject", function() if row.c then G.Reject(row.c) end end)
    row.no:SetPoint("LEFT", row.ok, "RIGHT", 2, 0)
    G.decRows[i] = row
  end

  -- ranked list
  local lh = Txt(f, "s", 1, 0.82, 0); lh:SetPoint("TOPLEFT", 12, -186); lh:SetText("Ranked candidates   (click a role to change it)")
  for i = 1, 11 do
    local row = CreateFrame("Frame", nil, f); row:SetSize(576, 20); row:SetPoint("TOPLEFT", 12, -186 - i * 20)
    row.chk = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate"); row.chk:SetSize(20, 20); row.chk:SetPoint("LEFT", 0, 0)
    row.chk:SetScript("OnClick", function(s) if row.c then row.c.sel = s:GetChecked() or nil; G.Dirty() end end)
    row.name = Txt(row, "s"); row.name:SetPoint("LEFT", 22, 0); row.name:SetWidth(100); row.name:SetWordWrap(false)
    row.role = CreateFrame("Button", nil, row); row.role:SetSize(70, 18); row.role:SetPoint("LEFT", 124, 0)
    row.roleT = Txt(row.role, "s"); row.roleT:SetAllPoints()
    row.role:SetScript("OnClick", function()
      local c = row.c; if not c then return end
      local i2 = 1; for k, r in ipairs(ROLES) do if r == c.role then i2 = k end end
      c.role = ROLES[i2 % 3 + 1]; G.Dirty()
    end)
    row.msg = Txt(row, "s", 0.75, 0.75, 0.75); row.msg:SetPoint("LEFT", 198, 0); row.msg:SetWidth(230); row.msg:SetWordWrap(false)
    row.why = Txt(row, "s", 0.55, 0.85, 0.55); row.why:SetPoint("LEFT", 432, 0); row.why:SetWidth(144); row.why:SetWordWrap(false)
    row:EnableMouse(true)
    row:SetScript("OnEnter", function(s)
      if not s.c then return end
      GameTooltip:SetOwner(s, "ANCHOR_RIGHT")
      GameTooltip:AddLine(s.c.name .. (s.c.class and (" (" .. s.c.class:lower() .. ")") or ""))
      if s.c.msg then GameTooltip:AddLine(s.c.msg, 0.8, 0.8, 0.8, true) end
      if s.c.reply then GameTooltip:AddLine("Replied: " .. s.c.reply, 0.6, 1, 0.6, true) end
      GameTooltip:AddLine("Score " .. math.floor(s.c.score or 0) .. ": " .. (s.c.why or ""), 0.6, 0.6, 0.6, true)
      GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    G.rows[i] = row
  end

  -- footer
  G.preview = Txt(f, "s", 0.7, 0.7, 0.7); G.preview:SetPoint("BOTTOMLEFT", 12, 40); G.preview:SetWidth(576); G.preview:SetWordWrap(false)
  G.wsBtn = Btn(f, 170, 22, "", G.WhisperSelected); G.wsBtn:SetPoint("BOTTOMLEFT", 12, 12)
  G.topBtn = Btn(f, 110, 22, "Select top 3", function()
    local n = 0
    for _, c in ipairs(G.order) do if n < 3 and (c.score or 0) > 0 then c.sel = true; n = n + 1 end end
    G.Dirty()
  end)
  G.topBtn:SetPoint("LEFT", G.wsBtn, "RIGHT", 6, 0)
  G.postBtn = Btn(f, 100, 22, "Post LFM", G.PostLFM); G.postBtn:SetPoint("LEFT", G.topBtn, "RIGHT", 6, 0)
  G.clrBtn = Btn(f, 90, 22, "Clear list", function()
    for k, c in pairs(G.cands) do if c.state == "new" or c.state == "noreply" then G.cands[k] = nil end end
    G.Dirty()
  end)
  G.clrBtn:SetPoint("LEFT", G.postBtn, "RIGHT", 6, 0)
  G.noteFs = Txt(f, "s", 1, 0.5, 0.3); G.noteFs:SetPoint("LEFT", G.clrBtn, "RIGHT", 8, 0); G.noteFs:SetWidth(100)

  f:SetScript("OnShow", function() G.extraBox:SetText(G.DB().extra or ""); G.Fill(); if ns and ns.LauncherUpdate then ns.LauncherUpdate() end end)
  f:SetScript("OnHide", function() if ns and ns.LauncherUpdate then ns.LauncherUpdate() end end)
  f:Hide()
end

function G.Fill()
  if not G.f then return end
  local g, t = G.DB(), G.T()
  local slots = G.Slots()
  local f, unknown, keys = G.Filled()
  local p, waiting = G.Pending()
  G.tmplBtn:SetText(t.name .. " (" .. t.size .. ")")
  local keyOn = t.keyReq and g.keyReq ~= false
  G.keyChk:SetChecked(keyOn); G.selfKeyChk:SetChecked(g.selfKey and true or false)
  for _, w in ipairs({ G.keyChk, G.keyLbl, G.selfKeyChk, G.selfKeyLbl }) do w:SetShown(t.keyReq and true or false) end
  for _, r in ipairs(ROLES) do
    local done = f[r] >= slots[r]
    G.roleBtns[r]:SetText(("%s %d/%d%s"):format(ROLE_LABEL[r], f[r], slots[r], p[r] > 0 and (" +" .. p[r]) or ""))
    local fs = G.roleBtns[r]:GetFontString(); if fs then fs:SetTextColor(done and 0.4 or 1, done and 1 or 0.82, done and 0.4 or 0) end
  end
  G.meBtn:SetText("Me: " .. ROLE_LABEL[g.selfRole])
  local st = {}
  if keyOn then st[#st + 1] = keys > 0 and "|cff66ff66key ok|r" or "|cffffcc00no key yet|r" end
  st[#st + 1] = ("waiting %d/%d"):format(waiting, MAX_WAIT)
  if unknown > 0 then st[#st + 1] = unknown .. " member role?" end
  G.status:SetText(table.concat(st, " · "))

  -- decisions: replies first, oldest first
  local dec = {}
  for _, c in pairs(G.cands) do if c.state == "decision" then dec[#dec + 1] = c end end
  table.sort(dec, function(a, b) return (a.replyT or 0) < (b.replyT or 0) end)
  for i, row in ipairs(G.decRows) do
    local c = dec[i]
    row.c = c
    if c then
      local tag = c.kind == "yes" and "|cff66ff66yes|r" or c.kind == "question" and "|cffffcc00question|r" or "|cffaaaaaaunclear|r"
      local keyTag = c.key and "  |cffffcc00claims key|r" or ""
      row.t:SetText(("%s  %s %s  %s: \"%s\"%s"):format(c.name, (c.class or "?"):lower(), ROLE_LABEL[c.role or "dps"] or "?", tag, c.reply or "", keyTag))
      row:Show()
    else row:Hide() end
  end
  if #dec > 4 then G.decRows[4].t:SetText(G.decRows[4].t:GetText() .. ("  (+%d more)"):format(#dec - 4)) end

  local list = G.Rank()
  local nsel = 0
  for _, c in ipairs(list) do if c.sel then nsel = nsel + 1 end end
  for i, row in ipairs(G.rows) do
    local c = list[i]
    row.c = c
    if c then
      row.chk:SetChecked(c.sel and true or false)
      row.name:SetText(c.name)
      local col = (c.score or 0) < 0 and "|cff888888" or "|cffffffff"
      row.roleT:SetText(col .. (c.class and c.class:sub(1, 1) .. c.class:sub(2):lower() or "?") .. " " .. (ROLE_LABEL[c.role or ""] or "?") .. "|r")
      row.msg:SetText(c.msg or c.reply or "")
      row.why:SetText(c.why or "")
      row:Show()
    else row:Hide() end
  end
  G.wsBtn:SetText(("Whisper selected (%d)"):format(nsel))
  G.preview:SetText("Whisper: " .. G.WhisperText() .. "    |    LFM: " .. G.LFMText())
  G.noteFs:SetText((G.note and time() - (G.noteT or 0) < 8) and G.note or "")
end

function G.Toggle()
  if not G.f then G.Build() end
  if G.f:IsShown() then G.f:Hide() else G.f:Show() end
end

-- ---------- events ----------
local ev = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGOUT", "CHAT_MSG_CHANNEL", "CHAT_MSG_WHISPER", "CHAT_MSG_SYSTEM", "GROUP_ROSTER_UPDATE" }) do ev:RegisterEvent(e) end
ev:SetScript("OnEvent", function(_, e, ...)
  if e == "ADDON_LOADED" then
    if ... == "ForeverPlan" then G.DB(); C_Timer.NewTicker(5, function() pcall(G.Tick) end) end
    return
  end
  if e == "PLAYER_LOGOUT" then
    -- names seen this session, for the gear lookup on the PC (phase 2)
    local seen, g = {}, G.DB()
    for _, c in pairs(G.cands) do seen[#seen + 1] = { n = c.full or c.name, c = c.class, r = c.role, s = c.state, t = c.last } end
    g.seen = seen
    return
  end
  local ok, err = pcall(function(...)
    if e == "CHAT_MSG_CHANNEL" then local text, sender = ...; G.OnChannel(text, sender, select(12, ...))
    elseif e == "CHAT_MSG_WHISPER" then local text, sender = ...; G.OnWhisper(text, sender, select(12, ...))
    elseif e == "CHAT_MSG_SYSTEM" then G.OnSystem((...))
    elseif e == "GROUP_ROSTER_UPDATE" then
      for name in pairs(G.Members()) do local c = G.cands[name]; if c and c.state ~= "joined" then c.state = "joined"; if c.role then G.roleOf[name] = c.role end end end
      G.Dirty()
    end
  end, ...)
  if not ok then G.Log("error " .. tostring(err)) end
end)

SLASH_FOREVERPLANGATHER1 = "/fpg"
SlashCmdList.FOREVERPLANGATHER = function(msg)
  msg = (msg or ""):lower()
  if msg == "reset" then G.cands, G.roleOf, G.keyOk = {}, {}, {}; G.Dirty(); print("ForeverPlan Gather: list cleared"); return end
  G.Toggle()
end
