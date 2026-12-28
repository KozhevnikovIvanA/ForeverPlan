-- ForeverPlan Gather: build a group from the Group Finder and whispers.
-- /fpg opens the panel. Ranked candidates from those sources; you whisper them
-- (one or a selected batch), replies are read and sorted, and you approve and invite.
-- Must-haves the addon can't verify (a UBRS key) are only ever claims: they wait for your approval.

local _, ns = ...
local G = { cands = {}, order = {}, sendQ = {}, keyOk = {}, roleOf = {}, rows = {}, decRows = {} }
ForeverPlanGather = G

G.TEMPLATES = {
  { key = "ubrs", ilvl = 58, zone = "Blackrock Mountain",   name = "UBRS",            size = 10, tank = 1, heal = 2, dps = 7, keyReq = true,
    words = { "ubrs", "upper", "rend", "drakk", "drakkisath", "beast", "seal" } },
  { key = "lbrs", ilvl = 57, zone = "Blackrock Mountain",   name = "LBRS",            size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "lbrs", "lower" } },
  { key = "strat", ilvl = 57, zone = "Eastern Plaguelands",  name = "Stratholme",      size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "strat", "stratholme", "strath", "baron", "live", "ud strat" } },
  { key = "scholo", ilvl = 57, zone = "Western Plaguelands", name = "Scholomance",     size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "scholo", "scholomance", "sholo" } },
  { key = "dm", ilvl = 57, zone = "Feralas",     name = "Dire Maul",       size = 5,  tank = 1, heal = 1, dps = 3,
    words = { "dm ", "dme", "dmw", "dmn", "dire maul", "tribute" } },
  { key = "ony", ilvl = 62, zone = "Dustwallow Marsh",    name = "Onyxia",          size = 40, tank = 3, heal = 9, dps = 28,
    words = { "ony", "onyxia" } },
  { key = "hyjal", ilvl = 63, zone = "Mount Hyjal",  name = "Hyjal Summit",    size = 20, tank = 2, heal = 5, dps = 13,
    words = { "hyjal", "hs " } },
  { key = "barrow", ilvl = 60, name = "Barrow Deeps",    size = 10, tank = 2, heal = 3, dps = 5,
    words = { "barrow", "bd " } },
}

local CLASS_ROLE = { WARRIOR = "dps", ROGUE = "dps", MAGE = "dps", WARLOCK = "dps", HUNTER = "dps",
                     PRIEST = "heal", PALADIN = "heal", DRUID = "heal", SHAMAN = "heal" }
local ROLES = { "tank", "heal", "dps" }
local ROLE_LABEL = { tank = "Tank", heal = "Healer", dps = "DPS" }
local ROLE_RGB = { tank = { 0.35, 0.65, 1 }, heal = { 0.3, 1, 0.45 }, dps = { 1, 0.42, 0.35 } }
local ROLE_HEX = { tank = "|cff59a6ff", heal = "|cff4dff73", dps = "|cffff6b59" }
local ROLE_BLIZ = { tank = "TANK", heal = "HEALER", dps = "DAMAGER" }
local function RoleText(r) return r and (ROLE_HEX[r] .. ROLE_LABEL[r] .. "|r") or "|cff888888?|r" end
local function ClassText(class)
  if not class then return "|cff888888?|r" end
  local col = RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
  local nm = class:sub(1, 1) .. class:sub(2):lower()
  return col and ("|cff%02x%02x%02x%s|r"):format(math.floor(col.r * 255), math.floor(col.g * 255), math.floor(col.b * 255), nm) or nm
end
local function SetRoleIcon(tex, r)
  if not r then tex:Hide(); return end
  tex:Show()
  local ok = GetTexCoordsForRoleSmallCircle and pcall(function()
    tex:SetTexture("Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES")
    tex:SetTexCoord(GetTexCoordsForRoleSmallCircle(ROLE_BLIZ[r]))
  end)
  if not ok then
    tex:SetColorTexture(ROLE_RGB[r][1], ROLE_RGB[r][2], ROLE_RGB[r][3], 0.9)
  end
end
local WAIT_S, INVITE_S, MAX_WAIT = 120, 90, 6

-- ---------- secret values ----------
-- Forever (12.x client) hides some API values from addons while in combat or an instance: they come back as
-- "secret" values that can be displayed but not tested, compared or used as table keys. Copy out only plain ones.
local function isSecret(v) return issecretvalue ~= nil and issecretvalue(v) end
G.isSecret = isSecret
function G.Clean(t, depth)
  if isSecret(t) then return nil end
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do
    if not isSecret(k) and not isSecret(v) then
      if type(v) == "table" then if (depth or 0) < 2 then out[k] = G.Clean(v, (depth or 0) + 1) end else out[k] = v end
    end
  end
  return out
end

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

-- Group Finder activities (e.g. "Stratholme - Main Gate", "Stratholme - Service Entrance"), read from the game
function G.Activities()
  if G.actCache then return G.actCache end
  local list = {}
  if C_LFGList and C_LFGList.GetAvailableCategories then
    local okC, cats = pcall(C_LFGList.GetAvailableCategories)
    for _, cat in ipairs(okC and G.Clean(cats) or {}) do
      local okA, acts = pcall(C_LFGList.GetAvailableActivities, cat)
      for _, id in ipairs(okA and G.Clean(acts) or {}) do
        local okI, a = pcall(C_LFGList.GetActivityInfoTable, id)
        a = okI and G.Clean(a) or nil
        local nm = a and (a.fullName or a.shortName)
        if nm and nm ~= "" then list[#list + 1] = { id = id, cat = cat, name = nm, size = a.maxNumPlayers, minLevel = a.minLevel } end
      end
    end
  end
  table.sort(list, function(x, y)
    if (x.size or 5) ~= (y.size or 5) then return (x.size or 5) < (y.size or 5) end
    return x.name < y.name
  end)
  if #list > 0 then G.actCache = list end
  return list
end

-- the built-in instance settings (roles, key, item level) that fit an activity name
local function tmplFor(name)
  local low = " " .. name:lower() .. " "
  for _, t in ipairs(G.TEMPLATES) do
    if low:find(t.name:lower(), 1, true) then return t end
    for _, w in ipairs(t.words) do if low:find(w, 1, true) then return t end end
  end
end

function G.T()
  local g = G.DB()
  if g.actId then
    G.tCache = G.tCache or {}
    if G.tCache[g.actId] then return G.tCache[g.actId] end
    for _, a in ipairs(G.Activities()) do
      if a.id == g.actId then
        local base = tmplFor(a.name)
        local size = a.size or (base and base.size) or 5
        local def = size >= 40 and { 3, 9, 28 } or size >= 20 and { 2, 5, 13 } or size >= 10 and { 2, 3, 5 } or { 1, 1, 3 }
        local same = base and base.size == size
        local t = { key = "a" .. a.id, actId = a.id, cat = a.cat, name = a.name, size = size,
          tank = same and base.tank or def[1], heal = same and base.heal or def[2], dps = same and base.dps or def[3],
          keyReq = base and base.keyReq, zone = base and base.zone,
          ilvl = base and base.ilvl or (size >= 20 and 62 or 57),
          words = base and base.words or { a.name:lower() } }
        G.tCache[g.actId] = t
        return t
      end
    end
  end
  local key = g.tmpl
  for _, t in ipairs(G.TEMPLATES) do if t.key == key then return t end end
  return G.TEMPLATES[1]
end

-- the name used in whispers: a short default, or what you typed for this instance (remembered per instance)
local SHORT_NAME = {
  { "service", "Strat Undead Side" }, { "stratholme.*main", "Strat Live Side" }, { "upper blackrock", "UBRS" }, { "lower blackrock", "LBRS" },
  { "blackrock depths", "BRD" }, { "scholomance", "Scholo" },
}
function G.DefName(t)
  local low = (t or G.T()).name:lower()
  for _, x in ipairs(SHORT_NAME) do if low:find(x[1]) then return x[2] end end
  return (t or G.T()).name
end
function G.DName()
  local t, m = G.T(), G.DB().dname
  return m and m[t.name] or G.DefName(t)
end
function G.SetDName(v)
  local t, g = G.T(), G.DB()
  v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
  g.dname = g.dname or {}
  g.dname[t.name] = v ~= "" and v ~= G.DefName(t) and v or nil
end

-- ---------- where people are ----------
-- the zone(s) at each instance's entrance, by a part of its name; the first match counts
local BRM = { "Blackrock Mountain", "Burning Steppes", "Searing Gorge", "Blackrock Spire", "Blackrock Depths" }
local PLACES = {
  { "stratholme", "Eastern Plaguelands" }, { "scholomance", "Western Plaguelands" }, { "dire maul", "Feralas" },
  { "blackrock", BRM }, { "ubrs", BRM }, { "lbrs", BRM }, { "molten core", BRM }, { "blackwing", BRM },
  { "ony", "Dustwallow Marsh" }, { "hyjal", "Mount Hyjal" }, { "blackmaw", "Azshara" }, { "shaper's terrace", "Un'Goro Crater" },
  { "alcaz", "Dustwallow Marsh" }, { "krol'dok", "Riverglades" }, { "drowned city", "Stranglethorn Vale" }, { "dalaran", "Alterac Mountains" },
  { "excavation site", "Wetlands" }, { "ruins of lordaeron", { "Tirisfal Glades", "Undercity" } }, { "hall of thanes", { "Ironforge", "Dun Morogh" } },
  { "ragefire", "Orgrimmar" }, { "wailing", "The Barrens" }, { "razorfen", "The Barrens" }, { "deadmines", "Westfall" }, { "shadowfang", "Silverpine Forest" },
  { "blackfathom", "Ashenvale" }, { "stockade", "Stormwind City" }, { "gnomeregan", "Dun Morogh" }, { "scarlet", "Tirisfal Glades" },
  { "uldaman", "Badlands" }, { "zul'farrak", "Tanaris" }, { "maraudon", "Desolace" }, { "sunken temple", "Swamp of Sorrows" }, { "atal'hakkar", "Swamp of Sorrows" },
}
-- the zones for the picked instance, or nil when they aren't known
function G.Places(t)
  t = t or G.T()
  local low = t.name:lower()
  for _, p in ipairs(PLACES) do if low:find(p[1], 1, true) then return type(p[2]) == "table" and p[2] or { p[2] } end end
  return t.zone and { t.zone } or nil
end
-- at the entrance's zone, or already inside; nil when the zones aren't known
function G.Near(c)
  local t = G.T()
  local places = G.Places(t)
  if not places then return nil end
  if not c.area then return false end
  local function plain(s) return (s:lower():gsub("^the ", "")) end
  local area = plain(c.area)
  for _, z in ipairs(places) do if plain(z) == area then return true end end
  return plain(t.name):find(area, 1, true) ~= nil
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

-- key filter: the listing has a note (or title) you can read on screen.
-- The game hands addons player-written notes/titles as protected strings ("|Kt1458|k"): drawn as text on screen,
-- unreadable to addons. So a protected note counts as "maybe": kept, since it might say "key".
local function Protected(x) return type(x) == "string" and x:find("|K", 1, true) ~= nil end
-- The game draws a note it can't show as the plain word "Unknown". That says nothing about a key, so it doesn't count.
-- Addons can't read the drawn text, only its size: compare it with the size of that word. Not cached, since the
-- game may fill the text in a moment later.
function G.Unreadable(x)
  if not Protected(x) then return false end
  local fs = G.measure
  if not fs then
    fs = UIParent:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall"); fs:Hide()
    G.measure = fs
  end
  local function width(t)
    fs:SetText(t)
    local ok, w = pcall(fs.GetStringWidth, fs)
    if not ok or isSecret(w) then return nil end
    return tonumber(w)
  end
  local w = width(x)
  if not w or w <= 0 then return false end
  for _, u in ipairs({ UNKNOWN or "Unknown", "Unknown" }) do
    local uw = width(u)
    if uw and math.abs(w - uw) < 0.05 then return true end
  end
  return false
end
-- the filter goes by the listing's note only, not by chat or whispers
function G.HasKey(c)
  if G.ParseKey(((c.title or "") .. " " .. (c.note or "")):lower()) == true then return true end
  return (Protected(c.note) and not G.Unreadable(c.note)) or (Protected(c.title) and not G.Unreadable(c.title))
end

function G.MatchesTemplate(low)
  low = " " .. low .. " "
  for _, w in ipairs(G.T().words) do if has(low, w) then return true end end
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
function G.Classify(low)
  if low:find("^%s*%+") or has(low, "inv") or low:find("%f[%a]yes%f[%A]") or low:find("%f[%a]sure%f[%A]") or low:find("%f[%a]ok%f[%A]")
     or low:find("%f[%a]yep%f[%A]") or has(low, "да") or has(low, "го") or has(low, "invite") then return "yes" end
  if low:find("%f[%a]no%f[%A]") or low:find("%f[%a]nah%f[%A]") or has(low, "no thanks") or has(low, "нет") or has(low, "pass") then return "no" end
  if has(low, "?") then return "question" end
  return "unclear"
end

-- a whisper to you
function G.OnWhisper(text, sender, guid)
  if isSecret(text) or isSecret(sender) then G.Log("whisper hidden by the game (combat/instance)"); return end
  if isSecret(guid) then guid = nil end
  local name = G.Short(sender)
  if not name then return end
  local low = text:lower()
  local c = G.cands[name]
  local contacted = c and (c.state == "whispered" or c.state == "noreply" or c.state == "decision" or c.state == "invited" or c.state == "expired")
  if not contacted then
    -- unsolicited: only take it if it looks like it is about the group
    if not (has(low, "inv") or G.MatchesTemplate(low) or select(2, G.ParseRole(low))) then return end
    if G.Members()[name] then return end
    c = G.Touch(name, guid, sender)
    c.src = 3
  end
  c.reply, c.replyT = text, time()
  local r, said = G.ParseRole(low, c.class)
  if said then c.role, c.roleFix = r, true elseif not c.role then c.role = r end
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
  if isSecret(text) then return end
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

-- ---------- gear ----------
-- Looked up in the Battle.net profile API on the Mac (sync/gear.py) or the PC (api\fp_gear.ps1), loaded from GatherGear.lua on /reload.
-- The API gives no item levels, so gear is judged by role stats summed over the equipped items.
local CASTER = { MAGE = true, WARLOCK = true }
local MELEE = { WARRIOR = true, ROGUE = true, HUNTER = true }
local HYBRID = { PRIEST = true, PALADIN = true, DRUID = true, SHAMAN = true, WARRIOR = true }
-- points at 0% and 100%: about the 10th and 95th percentile of 158 players looked up from the Stratholme
-- Group Finder on 2026-12-18 (healers p50 435, melee p50 592, casters p50 255, tanks p50 ~700)
G.GEAR_REF = { heal = { 330, 580 }, caster = { 120, 420 }, melee = { 370, 900 }, tank = { 400, 950 } }
G.GEAR_LABEL = { heal = "healer", caster = "caster", melee = "melee", tank = "tank" }

function G.GearOf(c)
  local d = ForeverPlanGatherGear and ForeverPlanGatherGear.chars
  if not d or not c then return nil end
  return d[c.full or ""] or d[c.name or ""]
end

local function gv(e, k) return tonumber(e[k]) or 0 end
function G.GearPoints(e)
  local sch = math.max(gv(e, "sch_shadow"), gv(e, "sch_fire"), gv(e, "sch_frost"), gv(e, "sch_arcane"), gv(e, "sch_nature"))
  return {
    heal = gv(e, "heal") + 2.5 * gv(e, "mp5") + 0.5 * gv(e, "int") + 0.25 * gv(e, "spi"),
    caster = gv(e, "sp") + 0.8 * sch + 0.4 * gv(e, "int") + gv(e, "scrit") + 1.2 * gv(e, "shit"),
    melee = gv(e, "ap") + 2 * gv(e, "str") + 2 * gv(e, "agi") + 2 * gv(e, "crit") + 2 * gv(e, "hit"),
    tank = 1.5 * gv(e, "sta") + 0.06 * gv(e, "arm") + 1.5 * gv(e, "def") + 1.5 * (gv(e, "dodge") + gv(e, "parry") + gv(e, "block")),
  }
end
local function gpct(x, k) local r = G.GEAR_REF[k]; return math.max(0, math.min(100, (x - r[1]) / (r[2] - r[1]) * 100)) end

-- percent 0-100 for the role, the stat family used, the raw entry
function G.GearScore(c, role)
  local e = G.GearOf(c)
  if not e or tonumber(e.st) ~= 200 then return nil, nil, e end
  local p = G.GearPoints(e)
  role = role or c.role
  local k
  if role == "heal" then k = "heal" elseif role == "tank" then k = "tank"
  elseif CASTER[c.class or ""] then k = "caster" elseif MELEE[c.class or ""] then k = "melee"
  else k = gpct(p.caster, "caster") >= gpct(p.melee, "melee") and "caster" or "melee" end
  return math.floor(gpct(p[k], k) + 0.5), k, e
end

-- a hybrid who didn't say their role: read the spec off the gear
function G.GearRole(c)
  if not HYBRID[c.class or ""] then return nil end
  local e = G.GearOf(c)
  if not e or tonumber(e.st) ~= 200 then return nil end
  local p, cls = G.GearPoints(e), c.class
  local best, bestV = "dps", math.max(gpct(p.caster, "caster"), gpct(p.melee, "melee"))
  if cls ~= "WARRIOR" then local h = gpct(p.heal, "heal"); if h > bestV then best, bestV = "heal", h end end
  if (cls == "WARRIOR" or cls == "PALADIN" or cls == "DRUID") and (gv(e, "def") >= 20 or gv(e, "shield") > 0) then
    local t = gpct(p.tank, "tank"); if t >= bestV * 0.8 then best = "tank" end
  end
  return best
end

-- average item level of the equipped items: the API has no item levels, so the item IDs from the
-- lookup are read through the game's own item cache (GetItemInfo); uncached items arrive a moment later
G.ilvlCache = {}
function G.ItemLevel(c)
  local e = G.GearOf(c)
  if not e or type(e.ids) ~= "string" or e.ids == "" then return nil end
  local hit = G.ilvlCache[e.ids]
  if hit then return hit end
  local sum, n, missing = 0, 0, false
  for id in e.ids:gmatch("%d+") do
    id = tonumber(id)
    local gii = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    local lvl = gii and select(4, gii(id))
    if isSecret(lvl) then lvl = nil end
    if lvl and lvl > 0 then sum, n = sum + lvl, n + 1
    else
      missing = true
      if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    end
  end
  if missing or n == 0 then return nil, true end
  local v = math.floor(sum / n * 10 + 0.5) / 10
  G.ilvlCache[e.ids] = v
  return v
end

-- GearScore (the GearScoreLite formula, as the GearScore Forever addon shows it): each item scores by item
-- level, quality and slot. Worked out from the looked-up items, so it is there before anyone is invited.
local GS_SLOT = {
  INVTYPE_HEAD = 1, INVTYPE_CHEST = 1, INVTYPE_ROBE = 1, INVTYPE_LEGS = 1,
  INVTYPE_SHOULDER = 0.75, INVTYPE_WAIST = 0.75, INVTYPE_FEET = 0.75, INVTYPE_HAND = 0.75,
  INVTYPE_NECK = 0.5625, INVTYPE_WRIST = 0.5625, INVTYPE_FINGER = 0.5625, INVTYPE_CLOAK = 0.5625, INVTYPE_TRINKET = 0.5625,
  INVTYPE_2HWEAPON = 2, INVTYPE_WEAPON = 1, INVTYPE_WEAPONMAINHAND = 1, INVTYPE_WEAPONOFFHAND = 1, INVTYPE_SHIELD = 1, INVTYPE_HOLDABLE = 1,
  INVTYPE_RANGED = 0.3164, INVTYPE_RANGEDRIGHT = 0.3164, INVTYPE_THROWN = 0.3164, INVTYPE_RELIC = 0.3164,
}
local GS_HUNTER = {   -- a hunter's ranged weapon counts most, the melee ones little
  INVTYPE_2HWEAPON = 0.3164, INVTYPE_WEAPON = 0.3164, INVTYPE_WEAPONMAINHAND = 0.3164, INVTYPE_WEAPONOFFHAND = 0.3164, INVTYPE_HOLDABLE = 0.3164,
  INVTYPE_RANGED = 5.3224, INVTYPE_RANGEDRIGHT = 5.3224,
}
function G.GSItem(lvl, q, loc, hunter)
  local mod = GS_SLOT[loc or ""]
  if not mod then return 0 end
  local a, b, scale = 8, 2, 1                                                              -- green
  if q >= 4 and q <= 6 then a, b = 0.25, 1.6275; if q > 4 then scale = 1.3 end              -- epic, legendary
  elseif q == 3 or q == 7 then a, b = 0.75, 1.8                                            -- rare
  elseif q <= 1 then scale = 0.005 end                                                     -- white, grey: next to nothing
  local v = math.max(0, math.floor((lvl - a) / b * 1.8618 * mod * scale))
  return hunter and GS_HUNTER[loc] and v * GS_HUNTER[loc] or v
end
G.gsCache = {}
function G.GS(c)
  local e = G.GearOf(c)
  if not e or type(e.ids) ~= "string" or e.ids == "" then return nil end
  local hunter = c.class == "HUNTER"
  local key = (hunter and "h" or "") .. e.ids
  if G.gsCache[key] then return G.gsCache[key] end
  local gii = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if not gii then return nil end
  local sum, missing, two = 0, false, {}
  for id in e.ids:gmatch("%d+") do
    id = tonumber(id)
    local _, _, q, lvl, _, _, _, _, loc = gii(id)
    if isSecret(q) or isSecret(lvl) or isSecret(loc) then q = nil end
    if q and lvl then
      -- the lookup lists a two-hander twice for the average item level; its slot weight here is already 2
      if not (loc == "INVTYPE_2HWEAPON" and two[id]) then sum = sum + G.GSItem(lvl, q, loc, hunter) end
      if loc == "INVTYPE_2HWEAPON" then two[id] = true end
    else
      missing = true
      if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
    end
  end
  if missing then return nil, true end
  G.gsCache[key] = math.floor(sum)
  return G.gsCache[key]
end
-- same color steps as GearScore Forever, which widens them when it sees a very high score
local GS_COL = { "|cff8c8c8c", "|cffffffff", "|cff1eff00", "|cff0091ff", "|cffb048f8", "|cffff8000" }
function G.GSText(c)
  local v, loading = G.GS(c)
  if not v then return loading and "|cff888888..|r" or "" end
  local best = type(GearscoreForeverDB) == "table" and tonumber(GearscoreForeverDB.maxScoreSeen) or 0
  local step = math.min(325, math.max(200, math.ceil(best / 5.5 / 25) * 25))
  return GS_COL[math.max(1, math.min(6, math.ceil(v / step)))] .. v .. "|r"
end

-- the main stat for the role, as a plain number
function G.MainStat(c, role)
  local e = G.GearOf(c)
  if not e or tonumber(e.st) ~= 200 then return nil end
  local _, k = G.GearScore(c, role)
  if k == "heal" then return gv(e, "heal"), "heal"
  elseif k == "tank" then return gv(e, "sta"), "stam"
  elseif k == "caster" then
    return gv(e, "sp") + math.max(gv(e, "sch_shadow"), gv(e, "sch_fire"), gv(e, "sch_frost"), gv(e, "sch_arcane"), gv(e, "sch_nature")), "sp"
  else return gv(e, "ap") + 2 * gv(e, "str") + 2 * gv(e, "agi"), "ap" end
end

-- names for the PC lookup, written to SavedVariables on /reload or logout
function G.GearRequest()
  local names, seen = {}, {}
  local function add(n) if n and n ~= "" and not seen[n] then seen[n] = true; names[#names + 1] = n end end
  for _, c in pairs(G.cands) do add(c.full or c.name) end
  for n in pairs(G.DB().gearExtra or {}) do add(n) end
  return table.concat(names, ";")
end

-- ---------- ranking ----------
-- anyone you whispered or invited stays on the list, in place, with a status
function G.Contacted(c) return (c.sentT or c.invT) and true or false end
local DONE = { declined = true, rejected = true, joined = true }
function G.StatusText(c)
  if not G.Contacted(c) then return nil end
  local st = c.state
  if st == "joined" then return G.Members()[c.name] and "|cff66ff66joined|r" or "|cff888888left|r" end
  if st == "declined" then return "|cffff6b59said no|r" end
  if st == "rejected" then return "|cff888888rejected|r" end
  if st == "decision" then return "|cffffcc00replied|r" end
  if st == "invited" then return "|cff59d9ffinvited|r" end
  if st == "whispered" then return "|cff59d9ffwhispered|r" end
  if st == "busy" then return "|cff888888in a group|r" end
  if st == "gone" then return "|cff888888offline|r" end
  if st == "expired" or st == "noreply" then return "|cffaaaaaano answer|r" end
end
-- remember why they were picked when first contacted
local function Freeze(c) c.fwhy = c.fwhy or c.why end

-- Order: key holders first while one is needed, then people listed for this instance, then GearScore, best first.
-- Roles that are already full go below everyone, and people who are settled (joined, said no) to the bottom.
-- No gear data yet = GearScore 0, so they come last in their part of the list.
function G.Score(c, need, keyUnmet)
  local gs = G.GS(c)
  local s = 1 + (gs or 0) + ((c.src or 0) >= 2 and 2000 or 0) + ((keyUnmet and c.key) and 10000 or 0)
  if G.Contacted(c) then return DONE[c.state] and s - 50000 or s, c.fwhy or "" end
  if c.state ~= "new" and c.state ~= "noreply" then return nil end
  local h = G.DB().hist[c.name]
  if G.DB().black[c.name] then return nil end
  if h and h.o == "declined" and time() - h.t < 20 * 3600 then return nil end
  if G.Members()[c.name] then return nil end
  local why, r = {}, c.role
  if keyUnmet and c.key then why[#why + 1] = "key" end
  if r and need[r] and need[r] > 0 then why[#why + 1] = "need " .. ROLE_LABEL[r]
  elseif r then s = s - 20000; why[#why + 1] = ROLE_LABEL[r] .. " full" end
  why[#why + 1] = gs and ("GS " .. gs) or "no gear data"
  if c.src == 3 then why[#why + 1] = "whispered you" elseif c.src == 2 then why[#why + 1] = "listed for this" elseif c.src == 1 then why[#why + 1] = "listed, other" end
  local age = (time() - (c.last or time())) / 60
  if age > 15 then why[#why + 1] = math.floor(age) .. "m old" end
  if h and h.o == "joined" then why[#why + 1] = "ran before" end
  return s, table.concat(why, ", ")
end

function G.Need()
  -- only people actually in the group fill a slot; whispered/invited don't count
  local slots, f = G.Slots(), G.Filled()
  local need = {}
  for _, r in ipairs(ROLES) do need[r] = slots[r] - f[r] end
  return need
end

function G.Rank()
  local need = G.Need()
  local _, _, keys = G.Filled()
  local keyUnmet = G.T().keyReq and G.DB().keyReq ~= false and keys == 0
  local list = {}
  local g = G.DB()
  -- filters: level 60 only; distinct class = no class already in the group
  local have = {}
  if g.fDistinct then
    for _, unit in pairs(G.Members()) do local _, cl = UnitClass(unit); if cl then have[cl] = true end end
  end
  G.hidden = 0
  for _, c in pairs(G.cands) do if not G.Unlisted(c) then
    local touched = G.Contacted(c)
    local fr = g.fRole
    -- settle the role first, so the role filter goes by the role the row shows
    if touched then     -- keep the role they were asked for
    elseif c.roles and not c.roleUser then
      if not c.role or (fr and fr[c.role] == false) then
        for _, r in ipairs(ROLES) do if c.roles[r] and not (fr and fr[r] == false) then c.role = r end end
      end
      for _, r in ipairs(ROLES) do if c.roles[r] and need[r] and need[r] > 0 and not (fr and fr[r] == false) then c.role = r; break end end
    elseif not c.roleFix then local gr = G.GearRole(c); if gr then c.role, c.roleGear = gr, true end end
    -- 60 only, distinct class and key are for picking new people; the role and location filters go for everyone
    local hide = not touched and ((g.f60 and c.level and c.level < 60) or (g.fDistinct and c.class and have[c.class]) or (g.fKey and not G.HasKey(c)))
    if not hide and fr and (fr.tank == false or fr.heal == false or fr.dps == false) then
      hide = not c.role or fr[c.role] == false
    end
    if not hide and g.fNear and G.Near(c) == false then hide = true end
    if hide then if touched or c.state == "new" or c.state == "noreply" then G.hidden = G.hidden + 1 end
    else
    local s, why = G.Score(c, need, keyUnmet)
    if s then c.score, c.why = s, why; list[#list + 1] = c end
    end
  end end
  table.sort(list, function(a, b) if a.score ~= b.score then return a.score > b.score end return a.name < b.name end)
  G.order = list
  return list
end

-- ---------- actions ----------
G.DEF_W = "Hi! {dungeon} run{extra}. Want to join as {role}?"
local ROLE_WORD = { tank = "tank", heal = "healer", dps = "dps" }

function G.Render(tpl, c)
  local t, g = G.T(), G.DB()
  local keyOn = t.keyReq and g.keyReq ~= false
  local need = G.Need()
  local parts = {}
  for _, r in ipairs(ROLES) do if need[r] > 0 then parts[#parts + 1] = need[r] .. " " .. r end end
  local v = {
    name = c and c.name or "there", dungeon = G.DName(), role = ROLE_WORD[c and c.role or ""] or "", extra = g.extra ~= "" and (" " .. g.extra) or "",
    key = keyOn and '. Have the key? Add "key"' or "",
    keyprio = (keyOn and select(3, G.Filled()) == 0) and ", key holder priority" or "",
    need = #parts > 0 and table.concat(parts, ", ") or "all set",
  }
  if v.role == "" then tpl = tpl:gsub(" as {role}", "") end
  return (tpl:gsub("{(%a+)}", function(k) return v[k] or ("{" .. k .. "}") end))
end
function G.WhisperText(c) return G.Render(G.DB().wtpl or G.DEF_W, c) end

function G.PumpSend()
  if G.sending then return end
  local item = table.remove(G.sendQ, 1)
  if not item then return end
  G.sending = true
  SendChatMessage(item.msg, "WHISPER", nil, item.to)
  C_Timer.After(1.2, function() G.sending = false; G.PumpSend() end)
end

function G.Commit()     -- a name or text still being typed counts
  for _, b in ipairs({ G.nameBox or false, G.extraBox or false, G.wBox or false }) do if b and b:HasFocus() then b:ClearFocus() end end
end
function G.QueueWhisper(c)
  Freeze(c)
  G.sendQ[#G.sendQ + 1] = { to = c.full or c.name, msg = G.WhisperText(c) }
  if c.state ~= "invited" and c.state ~= "decision" then c.state = "whispered" end
  c.sentT, c.sel = time(), nil
  G.Log(("whisper %s [%s] score %d"):format(c.name, c.role or "?", math.floor(c.score or 0)))
end
-- one click: the message, then the invite
function G.WhisperInvite(c)
  G.Commit()
  G.QueueWhisper(c)
  G.PumpSend()
  G.Approve(c)
end

function G.WhisperSelected(invite)
  invite = invite == true
  G.Commit()
  local _, waiting = G.Pending()
  local room = MAX_WAIT - waiting
  local sent = 0
  for _, c in ipairs(G.order) do
    if c.sel and room > 0 then
      G.QueueWhisper(c)
      if invite then G.Approve(c, true) end
      room, sent = room - 1, sent + 1
    end
  end
  if sent == 0 then G.Note(room <= 0 and ("Already waiting on %d replies (max %d)"):format(waiting, MAX_WAIT) or "Tick someone first")
  else G.Note((invite and "Whispering and inviting %d" or "Whispering %d"):format(sent)) end
  G.PumpSend()
  G.Dirty()
end

-- ---------- Group Finder ----------
local GF_ROLE = { TANK = "tank", HEALER = "heal", DAMAGER = "dps" }

-- category and activity ids matching the current instance
function G.GFActivities()
  if not (C_LFGList and C_LFGList.GetAvailableCategories) then return nil end
  local t = G.T()
  if t.actId then return { cat = t.cat, ids = { t.actId } } end
  local words = { t.name:lower() }
  for _, w in ipairs(t.words) do words[#words + 1] = w:gsub("%s+$", "") end
  local best
  local ok, cats = pcall(C_LFGList.GetAvailableCategories)
  for _, cat in ipairs(ok and cats or {}) do
    local okA, acts = pcall(C_LFGList.GetAvailableActivities, cat)
    local ids = {}
    for _, id in ipairs(okA and acts or {}) do
      local okI, a = pcall(C_LFGList.GetActivityInfoTable, id)
      local nm = okI and a and (a.fullName or a.shortName) or ""
      local low = " " .. nm:lower() .. " "
      for _, w in ipairs(words) do if w ~= "" and low:find(w, 1, true) then ids[#ids + 1] = id; break end end
    end
    if #ids > 0 and (not best or #ids > #best.ids) then best = { cat = cat, ids = ids } end
  end
  return best
end

function G.GFSearch()
  if not (C_LFGList and C_LFGList.Search) then G.Note("No Group Finder in this client"); G.Log("gf: no C_LFGList.Search"); return end
  local m = G.GFActivities()
  if not m then G.Note("No Group Finder activity for " .. G.T().name); G.Log("gf: no activity match"); return end
  G.gfIds = {}
  for _, id in ipairs(m.ids) do G.gfIds[id] = true end
  -- one call per click: Search needs the click (hardware event) and a second call in the same click is blocked.
  -- Forever: Search(categoryID, filter, preferredFilters, languageFilter, crossFaction, advancedFilter, activityIDsFilter)
  local lang = C_LFGList.GetLanguageSearchFilter and C_LFGList.GetLanguageSearchFilter() or nil
  local ok, err = pcall(C_LFGList.Search, m.cat, 0, 0, lang, false, nil, m.ids)
  G.gfT, G.gfCat = time(), m.cat
  G.Log(("gf search cat %s ids %s ok %s %s"):format(tostring(m.cat), table.concat(m.ids, ","), tostring(ok), tostring(err or "")))
  if not ok then G.Note("Group Finder search refused") end
end

local function dump(v, depth)
  if type(v) ~= "table" then return tostring(v) end
  if (depth or 0) > 1 then return "{...}" end
  local out = {}
  for k, x in pairs(v) do out[#out + 1] = tostring(k) .. "=" .. dump(x, (depth or 0) + 1) end
  return "{" .. table.concat(out, ",") .. "}"
end

-- role(s) and class of a solo listing; Forever's API shape isn't documented, so try the known variants
function G.GFMember(rid, log)
  local role, class, roles, extra
  if C_LFGList.GetSearchResultPlayerInfo then
    local ok, p = pcall(C_LFGList.GetSearchResultPlayerInfo, rid, 1)
    p = ok and G.Clean(p) or nil
    if log then G.Log("gf player " .. dump(ok and p)) end
    if ok and type(p) == "table" then
      role, class = p.assignedRole, p.classFilename
      extra = { level = p.level, area = p.areaName }
      local lr = p.lfgRoles
      if type(lr) == "table" then roles = { tank = lr.tank or nil, heal = lr.healer or nil, dps = lr.dps or lr.damage or nil } end
    end
  end
  if not class and C_LFGList.GetSearchResultMemberInfo then
    local ok, r1, r2, r3 = pcall(C_LFGList.GetSearchResultMemberInfo, rid, 1)
    r1, r2, r3 = G.Clean(r1), G.Clean(r2), G.Clean(r3)
    if log then G.Log("gf member " .. dump(r1) .. " " .. tostring(r2) .. " " .. tostring(r3)) end
    if ok then
      if type(r1) == "table" then role, class = r1.assignedRole or r1.role, r1.classFilename or r1.class
      else role, class = role or r1, r2 end
    end
  end
  if not class and C_LFGList.GetSearchResultLeaderInfo then
    local ok, li = pcall(C_LFGList.GetSearchResultLeaderInfo, rid)
    li = ok and G.Clean(li) or nil
    if log then G.Log("gf leader " .. dump(ok and li)) end
    if ok and type(li) == "table" then
      class = li.classFilename
      role = role or li.assignedRole
      if type(li.lfgRoles) == "table" and not roles then roles = { tank = li.lfgRoles.tank or nil, heal = li.lfgRoles.healer or nil, dps = li.lfgRoles.dps or nil } end
    end
  end
  if role == "NONE" then role = nil end
  return role, class, roles, extra
end

-- not looking for a group any more: someone new drops off the list, someone you already asked is only hidden,
-- so the history is there if they list again. People who whispered you never needed a listing.
function G.Unlist(name)
  local c = G.cands[name]
  if not c or c.off or (c.src ~= 1 and c.src ~= 2) then return false end
  if G.Contacted(c) then c.off = true
  elseif c.state == "new" or c.state == "noreply" then G.cands[name] = nil
  else return false end
  return true
end
-- still shown although unlisted: in your group, or an answer is pending
function G.Unlisted(c)
  return c.off and c.state ~= "whispered" and c.state ~= "invited" and c.state ~= "decision" and not G.Members()[c.name]
end
-- the game keeps the listings of the last search up to date: taken down, or no longer alone
function G.CheckListed()
  if not (C_LFGList and C_LFGList.GetSearchResultInfo) then return 0 end
  local gone = {}
  for name, c in pairs(G.cands) do
    if c.rid and not c.off then
      local ok, info = pcall(C_LFGList.GetSearchResultInfo, c.rid)
      info = ok and G.Clean(info) or nil
      if type(info) == "table" and (not info.leaderName or G.Short(info.leaderName) == name)
         and (info.isDelisted or (info.numMembers or 1) > 1) then gone[#gone + 1] = name
      elseif type(info) == "table" and info.leaderName and C_LFGList.GetSearchResultPlayerInfo then     -- they may have moved
        local okP, p = pcall(C_LFGList.GetSearchResultPlayerInfo, c.rid, 1)
        p = okP and G.Clean(p) or nil
        if type(p) == "table" and p.areaName and p.areaName ~= "" then c.area = p.areaName end
      end
    end
  end
  local n = 0
  for _, name in ipairs(gone) do if G.Unlist(name) then n = n + 1 end end
  if n > 0 then G.Log("gf no longer listed " .. table.concat(gone, ", ")) end
  return n
end

function G.OnGFResults()
  local ok, n, results = pcall(C_LFGList.GetSearchResults)
  if not ok then G.Log("gf results error " .. tostring(n)); return end
  local own = G.gfT and time() - G.gfT <= 15
  -- after a /reload the game sends the last results again: work out the instance's ids anew
  if not own or not G.gfIds then
    local m = G.GFActivities()
    G.gfIds = {}
    for _, id in ipairs(m and m.ids or {}) do G.gfIds[id] = true end
  end
  results = results or {}
  local solo, soloHere, groups, added = 0, 0, 0, 0
  local listed, hiddenN = {}, 0
  results = G.Clean(results) or {}
  local lastRid = 0
  for i, rid in ipairs(results) do
    lastRid = math.max(lastRid, tonumber(rid) or 0)
    local okI, info = pcall(C_LFGList.GetSearchResultInfo, rid)
    info = okI and G.Clean(info) or nil
    if info and not info.leaderName then hiddenN = hiddenN + 1; info = nil end
    if info and not info.isDelisted then
      if i <= 2 then G.Log("gf raw " .. dump(info)) end
      local here = false
      local acts = info.activityIDs or { info.activityID }
      for _, a in ipairs(acts) do if G.gfIds and G.gfIds[a] then here = true end end
      -- no matching id: fall back to the activity name, then to the listing text (not when an exact activity is picked)
      if not here and not G.T().actId then
        for _, a in ipairs(acts) do
          local okA, ai = pcall(C_LFGList.GetActivityInfoTable, a); ai = okA and G.Clean(ai) or nil
          if okA and ai and G.MatchesTemplate((ai.fullName or ai.shortName or ""):lower()) then here = true end
        end
      end
      if not here and not G.T().actId and G.MatchesTemplate(((info.name or "") .. " " .. (info.comment or "")):lower()) then here = true end
      local members = info.numMembers or 1
      if members > 1 then
        if here then groups = groups + 1 end
      else
        solo = solo + 1
        if here then soloHere = soloHere + 1 end
        local full = info.leaderName
        local name = full and G.Short(full)
        if name then listed[name] = true end
        if name and name ~= UnitName("player") and not G.Members()[name] then
          local role, class, roles, extra = G.GFMember(rid, i <= 2)
          local isNew = not G.cands[name]
          local c = G.Touch(name, nil, full)
          c.rid, c.off = rid, nil
          c.class = class or c.class
          if roles and next(roles) then c.roles = roles; c.roleFix = true
          elseif GF_ROLE[role or ""] then c.role, c.roleFix = GF_ROLE[role], true end
          c.role = c.role or (roles and (roles.tank and "tank" or roles.heal and "heal" or roles.dps and "dps")) or CLASS_ROLE[class or ""]
          c.src = math.max(c.src or 0, here and 2 or 1)     -- 2 listed for this instance, 1 listed for something else
          c.level = (extra and extra.level) or info.leaderLevel or c.level
          local cm = info.comment and info.comment ~= "" and info.comment or nil
          -- what they signed up for and what they wrote, for the tooltip
          local names = {}
          for _, a in ipairs(acts) do
            local okA, ai = pcall(C_LFGList.GetActivityInfoTable, a); ai = okA and G.Clean(ai) or nil
            names[#names + 1] = okA and ai and (ai.fullName or ai.shortName) or ("activity " .. tostring(a))
          end
          c.acts = table.concat(names, ", ")
          c.note = cm
          c.title = info.name and info.name ~= "" and info.name or nil
          if extra and extra.area and extra.area ~= "" then c.area = extra.area end
          c.msg = (c.level and c.level ~= 60 and ("lvl " .. c.level .. " ") or "") .. (cm or (here and "listed for this" or "listed"))
          local k = cm and G.ParseKey(cm:lower())
          if k ~= nil then c.key = k end
          if isNew then added = added + 1 end
        end
      end
    end
  end
  -- after our own search: people who weren't in it are no longer listed. Not when the game hid some names.
  local dropped = 0
  if own and hiddenN == 0 then
    local missing = {}
    for k in pairs(G.cands) do if not listed[k] then missing[#missing + 1] = k end end
    for _, k in ipairs(missing) do if G.Unlist(k) then dropped = dropped + 1 end end
  end
  dropped = dropped + G.CheckListed()
  -- the same results sent again are not a new search, so they keep its time
  local again = not own and G.gf and G.gf.rid == lastRid
  G.gf = { n = #results, solo = solo, soloHere = soloHere, groups = groups, t = again and G.gf.t or time(), rid = lastRid }
  G.Note(("Group Finder: %d new"):format(added))
  G.Log(("gf results %d of %s, solo %d (%d here), groups here %d, new %d, delisted %d, hidden %d"):format(#results, tostring(n), solo, soloHere, groups, added, dropped, hiddenN))
  if hiddenN > 0 and solo == 0 then G.Note("Game hides Group Finder data here (combat/instance)") end
end

-- open the chat box with a whisper to them; you type and send it yourself
function G.Tell(c)
  local who = c.full or c.name
  if ChatFrameUtil and ChatFrameUtil.SendTell then ChatFrameUtil.SendTell(who)
  elseif ChatFrame_SendTell then ChatFrame_SendTell(who)
  elseif ChatFrame_OpenChat then ChatFrame_OpenChat("/w " .. who .. " ") end
  Freeze(c)
  if c.state == "new" or c.state == "noreply" or c.state == "expired" then c.state = "whispered" end
  c.sentT = time()
  G.Log("tell " .. c.name)
  G.Dirty()
end

function G.Approve(c, batch)
  Freeze(c)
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
  if not batch then G.Dirty() end
end

function G.Reject(c)
  c.state = "rejected"
  G.DB().hist[c.name] = { t = time(), o = "rejected" }
  G.Log("reject " .. c.name)
  G.Dirty()
end

function G.Tick()
  local now = time()
  G.CheckListed()
  for _, c in pairs(G.cands) do
    if c.state == "whispered" and now - (c.sentT or now) > WAIT_S then c.state = "noreply"; G.Log("noreply " .. c.name) end
    if c.state == "invited" and now - (c.invT or now) > INVITE_S and not G.Members()[c.name] then c.state = "expired"; G.Log("expired " .. c.name) end
    if c.state == "new" and now - (c.last or now) > 45 * 60 then G.cands[c.name] = nil end
    -- settled ones leave after 3 hours, unless they are in your group
    if G.Contacted(c) and (DONE[c.state] or c.state == "noreply" or c.state == "expired") and now - math.max(c.sentT or 0, c.invT or 0, c.replyT or 0) > 3 * 3600
       and not G.Members()[c.name] then G.cands[c.name] = nil end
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

local function Box(parent, w, getter, setter)
  local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
  eb:SetSize(w, 20); eb:SetAutoFocus(false)
  eb:SetScript("OnEnterPressed", function(b) setter(b:GetText()); b:ClearFocus(); G.Dirty() end)
  eb:SetScript("OnEscapePressed", function(b) b:SetText(getter()); b:ClearFocus() end)
  eb:SetScript("OnEditFocusLost", function(b) setter(b:GetText()); G.Dirty() end)
  eb.Reload = function() eb:SetText(getter()) end
  return eb
end

local function ago(t)
  local m = math.floor((time() - (t or time())) / 60)
  return m < 60 and (m .. "m") or (math.floor(m / 60) .. "h")
end

-- returns item level text, main stat text, epics text
function G.GearCell(c)
  local e = G.GearOf(c)
  if not e then return "|cff888888...|r", "", "" end
  if tonumber(e.st) ~= 200 then return "|cff888888n/a|r", "", "" end
  local il, loading = G.ItemLevel(c)
  local ilT
  if il then
    local ref = G.T().ilvl or 58
    local col = il >= ref + 4 and "|cff66ff66" or il >= ref and "|cffffcc00" or "|cffff7744"
    ilT = col .. ("%.1f"):format(il) .. "|r"
  else ilT = loading and "|cff888888..|r" or "|cff888888?|r" end
  local v, lbl = G.MainStat(c)
  local ep = tonumber(e.ep) or 0
  return ilT, v and ("%d |cff999999%s|r"):format(math.floor(v + 0.5), lbl) or "", ep > 0 and tostring(ep) or "|cff555555-|r"
end

function G.GearStatus()
  local n, known, waiting = 0, 0, 0
  for _, c in pairs(G.cands) do
    n = n + 1
    if G.GearOf(c) then known = known + 1 else waiting = waiting + 1 end
  end
  if not ForeverPlanGatherGear then return "|cffffcc00Gear: no data yet|r (press Get gear)" end
  local s = ("Gear %d/%d, data %s old"):format(known, n, ago(ForeverPlanGatherGear.t))
  -- how many are still waiting is on the Get gear button above
  return s
end

local GEAR_KEYS = {
  heal = { { "heal", "healing" }, { "mp5", "mp5" }, { "int", "int" }, { "spi", "spirit" } },
  caster = { { "sp", "spell dmg" }, { "sch_shadow", "shadow" }, { "sch_fire", "fire" }, { "sch_frost", "frost" }, { "int", "int" }, { "scrit", "spell crit" }, { "shit", "spell hit" } },
  melee = { { "ap", "AP" }, { "str", "str" }, { "agi", "agi" }, { "crit", "crit" }, { "hit", "hit" } },
  tank = { { "sta", "stam" }, { "arm", "armor" }, { "def", "defense" }, { "dodge", "dodge" }, { "parry", "parry" }, { "block", "block" } },
}
function G.GearTip(c)
  local p, k, e = G.GearScore(c)
  if p then
    local il = G.ItemLevel(c)
    GameTooltip:AddLine(("GearScore %s, avg item level %s (%s needs ~%d); looked up %s ago: %d epic, %d rare, %d green"):format(tostring(G.GS(c) or "loading"), il and ("%.1f"):format(il) or "loading", G.T().name, G.T().ilvl or 58, ago(e.t),
      tonumber(e.ep) or 0, tonumber(e.ra) or 0, tonumber(e.un) or 0), 1, 0.82, 0, true)
    local parts = {}
    for _, kv in ipairs(GEAR_KEYS[k]) do local x = tonumber(e[kv[1]]); if x and x ~= 0 then parts[#parts + 1] = kv[2] .. " " .. math.floor(x + 0.5) end end
    if k ~= "tank" and e.sta then parts[#parts + 1] = "stam " .. math.floor(e.sta) end
    GameTooltip:AddLine(table.concat(parts, ", "), 0.85, 0.85, 0.85, true)
    if e.epics and e.epics ~= "" then GameTooltip:AddLine("Epics: " .. e.epics, 0.64, 0.21, 0.93, true) end
    if c.roleGear then GameTooltip:AddLine("Role guessed from gear (*); click the role to fix it.", 0.6, 0.6, 0.6, true) end
  elseif e then
    GameTooltip:AddLine("Gear: not found on the armory (" .. tostring(e.err or e.st) .. ")", 0.6, 0.6, 0.6, true)
  else
    GameTooltip:AddLine("Gear: not looked up yet. /reload, wait ~10 s, /reload again.", 0.6, 0.6, 0.6, true)
  end
end

function G.Build()
  local f = CreateFrame("Frame", "ForeverPlanGatherFrame", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  G.f = f
  f:SetSize(1084, 600)
  f:SetPoint("CENTER")
  f:SetFrameStrata("MEDIUM")
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    f:SetBackdropColor(0.02, 0.04, 0.08, 0.95)
  end
  f:SetMovable(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(s) s:StopMovingOrSizing(); local p, _, rp, x, y = s:GetPoint(); G.DB().pos = { p, rp, x, y } end)
  local pos = G.DB().pos
  if pos then f:ClearAllPoints(); f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4]) end
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", 2, 2)

  -- row 1: instance dropdown, extra text, key
  G.tmplBtn = Btn(f, 230, 22, "", function() if not G.menu:IsShown() then G.FillMenu() end; G.menu:SetShown(not G.menu:IsShown()) end)
  G.tmplBtn:SetPoint("TOPLEFT", 12, -26)
  local tl = Txt(f, "s", 0.6, 0.6, 0.6); tl:SetPoint("BOTTOMLEFT", G.tmplBtn, "TOPLEFT", 2, 2); tl:SetText("Instance")
  local m = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  m:SetFrameStrata("DIALOG")
  if m.SetBackdrop then
    m:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                    edgeSize = 10, insets = { left = 2, right = 2, top = 2, bottom = 2 } })
    m:SetBackdropColor(0, 0, 0, 0.95)
  end
  m:SetPoint("TOPLEFT", G.tmplBtn, "BOTTOMLEFT", 0, -2); m:Hide()
  m.btns = {}
  G.menu = m
  -- one entry per Group Finder activity (falls back to the built-in list without a Group Finder), 24 per column
  function G.FillMenu()
    local items = {}
    for _, a in ipairs(G.Activities()) do
      items[#items + 1] = { text = ("%s  |cff888888(%d)|r"):format(a.name, a.size or 5), pick = function() local g = G.DB(); g.actId = a.id end, on = G.DB().actId == a.id }
    end
    if #items == 0 then
      for _, t in ipairs(G.TEMPLATES) do
        items[#items + 1] = { text = ("%s  |cff888888(%d)|r"):format(t.name, t.size), pick = function() local g = G.DB(); g.actId = nil; g.tmpl = t.key end, on = not G.DB().actId and G.DB().tmpl == t.key }
      end
    end
    local per, w = 24, 220
    for i, it in ipairs(items) do
      local b = m.btns[i]
      if not b then
        b = CreateFrame("Button", nil, m); b:SetSize(w - 10, 18)
        b.hl = b:CreateTexture(nil, "HIGHLIGHT"); b.hl:SetAllPoints(); b.hl:SetColorTexture(1, 0.82, 0, 0.2)
        b.fs = Txt(b, "s"); b.fs:SetPoint("LEFT", 4, 0); b.fs:SetWidth(w - 14); b.fs:SetWordWrap(false)
        m.btns[i] = b
      end
      local col, row = math.floor((i - 1) / per), (i - 1) % per
      b:ClearAllPoints(); b:SetPoint("TOPLEFT", 5 + col * w, -5 - row * 18)
      b.fs:SetText((it.on and "|cff66ff66> |r" or "") .. it.text)
      b:SetScript("OnClick", function() G.Commit(); it.pick(); m:Hide(); G.off = 0; G.gf = nil; G.Dirty() end)
      b:Show()
    end
    for i = #items + 1, #m.btns do m.btns[i]:Hide() end
    m:SetSize(10 + math.max(1, math.ceil(#items / per)) * w, 10 + math.min(per, math.max(1, #items)) * 18)
  end


  G.nameBox = Box(f, 150, G.DName, function(v) G.SetDName(v) end)
  G.nameBox:SetPoint("LEFT", G.tmplBtn, "RIGHT", 14, 0)
  local nbl = Txt(f, "s", 0.6, 0.6, 0.6); nbl:SetPoint("BOTTOMLEFT", G.nameBox, "TOPLEFT", -4, 2); nbl:SetText("Name in the whisper")
  G.nameBox:SetScript("OnEnter", function(b)
    GameTooltip:SetOwner(b, "ANCHOR_BOTTOM"); GameTooltip:AddLine("Name in the whisper")
    GameTooltip:AddLine("Type your own name for this instance and press Enter. It is remembered for this instance. Empty it to go back to: " .. G.DefName(), 0.9, 0.9, 0.9, true); GameTooltip:Show()
  end)
  G.nameBox:SetScript("OnLeave", function() GameTooltip:Hide() end)
  G.extraBox = Box(f, 130, function() return G.DB().extra or "" end, function(v) G.DB().extra = v end)
  G.extraBox:SetPoint("LEFT", G.nameBox, "RIGHT", 14, 0)
  local ebl = Txt(f, "s", 0.6, 0.6, 0.6); ebl:SetPoint("BOTTOMLEFT", G.extraBox, "TOPLEFT", -4, 2); ebl:SetText("Extra: time, quests")
  G.keyChk = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  G.keyChk:SetSize(22, 22); G.keyChk:SetPoint("LEFT", G.extraBox, "RIGHT", 8, 0)
  G.keyChk:SetScript("OnClick", function(s) G.DB().keyReq = s:GetChecked() and true or false; G.Dirty() end)
  G.keyLbl = Txt(f, "s"); G.keyLbl:SetPoint("LEFT", G.keyChk, "RIGHT", 0, 0); G.keyLbl:SetText("Key needed")
  G.selfKeyChk = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  G.selfKeyChk:SetSize(22, 22); G.selfKeyChk:SetPoint("LEFT", G.keyLbl, "RIGHT", 6, 0)
  G.selfKeyChk:SetScript("OnClick", function(s) G.DB().selfKey = s:GetChecked() and true or nil; G.Dirty() end)
  G.selfKeyLbl = Txt(f, "s"); G.selfKeyLbl:SetPoint("LEFT", G.selfKeyChk, "RIGHT", 0, 0); G.selfKeyLbl:SetText("I have it")

  -- row 2: slots (left +1, right -1), my role, waiting
  G.roleBtns = {}
  local prev
  for _, r in ipairs(ROLES) do
    local b = Btn(f, 100, 20, "", function(_, mb)
      local g, t = G.DB(), G.T()
      g.slots[t.key] = g.slots[t.key] or {}
      g.slots[t.key][r] = math.max(0, G.Slots()[r] + (mb == "RightButton" and -1 or 1))
      G.Dirty()
    end)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    b:SetScript("OnEnter", function(s) GameTooltip:SetOwner(s, "ANCHOR_BOTTOM"); GameTooltip:AddLine("Filled / slots"); GameTooltip:AddLine("Click: one more slot. Right-click: one fewer.", 0.9, 0.9, 0.9); GameTooltip:Show() end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    if prev then b:SetPoint("LEFT", prev, "RIGHT", 6, 0) else b:SetPoint("TOPLEFT", 12, -56) end
    G.roleBtns[r], prev = b, b
  end
  G.meBtn = Btn(f, 100, 20, "", function()
    local g, i = G.DB(), 1
    for k, r in ipairs(ROLES) do if r == g.selfRole then i = k end end
    g.selfRole = ROLES[i % 3 + 1]; G.Dirty()
  end)
  G.meBtn:SetPoint("LEFT", prev, "RIGHT", 12, 0)
  G.status = Txt(f, "s", 0.8, 0.8, 0.8); G.status:SetPoint("LEFT", G.meBtn, "RIGHT", 10, 0); G.status:SetWidth(170)

  -- row 3: where people come from
  G.gfBtn = Btn(f, 150, 20, "Search Group Finder", G.GFSearch); G.gfBtn:SetPoint("TOPLEFT", 12, -82)
  G.srcT = Txt(f, "s", 0.8, 0.8, 0.8); G.srcT:SetPoint("LEFT", G.gfBtn, "RIGHT", 10, 0); G.srcT:SetWidth(430)
  -- gear round trip in one button: saves the names, reloads; the lookup answers in a few seconds; click again to load
  G.gearBtn = Btn(f, 170, 20, "", function()
    G.DB().gearAskT = time()
    local reload = (C_UI and C_UI.Reload) or ReloadUI
    reload()
  end)
  G.gearBtn:SetPoint("TOPRIGHT", -14, -82)
  G.gearBtn:SetScript("OnEnter", function(s)
    GameTooltip:SetOwner(s, "ANCHOR_BOTTOM"); GameTooltip:AddLine("Gear lookup")
    GameTooltip:AddLine("Reloads the UI so the names can be looked up (about 25 per second). Click again a few seconds later to load what it found.", 0.9, 0.9, 0.9, true)
    GameTooltip:Show()
  end)
  G.gearBtn:SetScript("OnLeave", function() GameTooltip:Hide() end); G.srcT:SetWordWrap(false)

  -- decisions
  local dh = Txt(f, "s", 1, 0.82, 0); dh:SetPoint("TOPLEFT", 12, -112); dh:SetText("Replied: needs your decision")
  G.decEmpty = Txt(f, "s", 0.55, 0.55, 0.55); G.decEmpty:SetPoint("TOPLEFT", 12, -130)
  G.decEmpty:SetText("Replies to your whispers appear here.")
  for i = 1, 4 do
    local row = CreateFrame("Frame", nil, f); row:SetSize(1060, 22); row:SetPoint("TOPLEFT", 12, -106 - i * 22)
    row.t = Txt(row, "s"); row.t:SetPoint("LEFT", 0, 0); row.t:SetWidth(570); row.t:SetWordWrap(false)
    row.ok = Btn(row, 120, 20, "Approve and invite", function() if row.c then G.Approve(row.c) end end)
    row.ok:SetPoint("LEFT", 576, 0)
    row.no = Btn(row, 60, 20, "Reject", function() if row.c then G.Reject(row.c) end end)
    row.no:SetPoint("LEFT", row.ok, "RIGHT", 2, 0)
    G.decRows[i] = row
  end

  -- ranked list: columns
  local COL = { chk = 0, role = 24, name = 108, class = 258, gear = 326, gs = 374, stat = 412, ep = 482, loc = 516, note = 624, why = 828, tell = 898, inv = 956, both = 1004 }
  local lh = Txt(f, "s", 1, 0.82, 0); lh:SetPoint("TOPLEFT", 12, -204); lh:SetText("Candidates")
  local function Filter(key, label, x, tip)
    local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate"); cb:SetSize(20, 20); cb:SetPoint("TOPLEFT", x, -199)
    cb:SetScript("OnClick", function(b) G.DB()[key] = b:GetChecked() and true or nil; G.Dirty() end)
    cb:SetScript("OnEnter", function(b) GameTooltip:SetOwner(b, "ANCHOR_TOP"); GameTooltip:AddLine(tip, 1, 1, 1, true); GameTooltip:Show() end)
    cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    local t = Txt(f, "s"); t:SetPoint("LEFT", cb, "RIGHT", 0, 0); t:SetText(label)
    return cb
  end
  G.f60Chk = Filter("f60", "60 only", 86, "Hide players below level 60.")
  G.fDistChk = Filter("fDistinct", "Distinct class", 152, "Hide classes already in your group.")
  G.fKeyChk = Filter("fKey", "Key", 256, "Show only players who wrote a note in their listing, so you can check it for a key in the Note column. The game doesn't let addons read the notes, so the filter can't look for the word itself.")
  G.fRoleChk = {}
  local rx = 322
  for _, r in ipairs(ROLES) do
    local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate"); cb:SetSize(20, 20); cb:SetPoint("TOPLEFT", rx, -199)
    cb:SetScript("OnClick", function(b)
      local g = G.DB(); g.fRole = g.fRole or {}
      if b:GetChecked() then g.fRole[r] = nil else g.fRole[r] = false end
      G.off = 0; G.Dirty()
    end)
    cb:SetScript("OnEnter", function(b) GameTooltip:SetOwner(b, "ANCHOR_TOP"); GameTooltip:AddLine("Show " .. ROLE_LABEL[r] .. "s", 1, 1, 1); GameTooltip:AddLine("Untick to hide them, also those you already asked. Someone new who listed several roles shows if any of them is ticked.", 0.9, 0.9, 0.9, true); GameTooltip:Show() end)
    cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    local t = Txt(f, "s"); t:SetPoint("LEFT", cb, "RIGHT", 0, 0); t:SetText(RoleText(r))
    G.fRoleChk[r] = cb
    rx = rx + (r == "heal" and 70 or 62)
  end
  G.fNearChk = Filter("fNear", "Near dungeon", rx, "")
  G.fNearChk:SetScript("OnEnter", function(b)
    local places = G.Places()
    GameTooltip:SetOwner(b, "ANCHOR_TOP"); GameTooltip:AddLine("Show only players near " .. G.T().name, 1, 1, 1, true)
    if places then GameTooltip:AddLine("In " .. table.concat(places, ", ") .. ", or already inside. Players whose location isn't known are hidden.", 0.9, 0.9, 0.9, true)
    else GameTooltip:AddLine("The addon doesn't know which zone this one is in, so the filter does nothing here.", 1, 0.5, 0.3, true) end
    GameTooltip:Show()
  end)
  rx = rx + 104
  G.hiddenT = Txt(f, "s", 0.6, 0.6, 0.6); G.hiddenT:SetPoint("TOPLEFT", rx + 2, -204)
  G.gearT = Txt(f, "s", 0.8, 0.8, 0.8); G.gearT:SetPoint("TOPRIGHT", -14, -204); G.gearT:SetWidth(170); G.gearT:SetJustifyH("RIGHT"); G.gearT:SetWordWrap(false)
  local hdr = CreateFrame("Frame", nil, f); hdr:SetSize(1060, 18); hdr:SetPoint("TOPLEFT", 12, -220)
  local hbg = hdr:CreateTexture(nil, "BACKGROUND"); hbg:SetAllPoints(); hbg:SetColorTexture(1, 1, 1, 0.08)
  for _, h in ipairs({ { "role", "Role (click)" }, { "name", "Name" }, { "class", "Class" }, { "gear", "Avg ilvl" }, { "gs", "GS v" }, { "stat", "Main stat" }, { "ep", "Epic" }, { "loc", "Location" }, { "note", "Note" }, { "why", "Status / why" } }) do
    local t = Txt(hdr, "s", 0.7, 0.7, 0.7); t:SetPoint("LEFT", COL[h[1]] + 2, 0); t:SetText(h[2])
  end
  G.listEmpty = Txt(f, "s", 0.55, 0.55, 0.55); G.listEmpty:SetPoint("TOPLEFT", 14, -246); G.listEmpty:SetWidth(740); G.listEmpty:SetJustifyV("TOP")
  for i = 1, 10 do
    local row = CreateFrame("Frame", nil, f); row:SetSize(1060, 22); row:SetPoint("TOPLEFT", 12, -218 - i * 22)
    row.bg = row:CreateTexture(nil, "BACKGROUND"); row.bg:SetAllPoints(); row.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.04 or 0)
    row.hl = row:CreateTexture(nil, "HIGHLIGHT"); row.hl:SetAllPoints(); row.hl:SetColorTexture(1, 0.82, 0, 0.10)
    row.chk = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate"); row.chk:SetSize(22, 22); row.chk:SetPoint("LEFT", COL.chk, 0)
    row.chk:SetScript("OnClick", function(s) if row.c then row.c.sel = s:GetChecked() or nil; G.Dirty() end end)
    row.role = CreateFrame("Button", nil, row); row.role:SetSize(80, 20); row.role:SetPoint("LEFT", COL.role, 0)
    row.roleI = row.role:CreateTexture(nil, "ARTWORK"); row.roleI:SetSize(18, 18); row.roleI:SetPoint("LEFT", 0, 0)
    row.roleT = Txt(row.role, "m"); row.roleT:SetPoint("LEFT", 21, 0); row.roleT:SetWidth(60); row.roleT:SetWordWrap(false)
    row.role:SetScript("OnClick", function()
      local c = row.c; if not c then return end
      local i2 = 1; for k, r in ipairs(ROLES) do if r == c.role then i2 = k end end
      c.role, c.roleFix, c.roleGear, c.roleUser = ROLES[i2 % 3 + 1], true, nil, true; G.Dirty()
    end)
    row.name = Txt(row, "m"); row.name:SetPoint("LEFT", COL.name, 0); row.name:SetWidth(146); row.name:SetWordWrap(false)
    row.class = Txt(row, "s"); row.class:SetPoint("LEFT", COL.class, 0); row.class:SetWidth(66); row.class:SetWordWrap(false)
    row.gear = Txt(row, "m"); row.gear:SetPoint("LEFT", COL.gear, 0); row.gear:SetWidth(44); row.gear:SetJustifyH("RIGHT"); row.gear:SetWordWrap(false)
    row.gs = Txt(row, "m"); row.gs:SetPoint("LEFT", COL.gs, 0); row.gs:SetWidth(34); row.gs:SetJustifyH("RIGHT"); row.gs:SetWordWrap(false)
    row.stat = Txt(row, "s"); row.stat:SetPoint("LEFT", COL.stat, 0); row.stat:SetWidth(68); row.stat:SetJustifyH("RIGHT"); row.stat:SetWordWrap(false)
    row.ep = Txt(row, "s", 0.64, 0.21, 0.93); row.ep:SetPoint("LEFT", COL.ep, 0); row.ep:SetWidth(28); row.ep:SetJustifyH("CENTER")
    row.loc = Txt(row, "s"); row.loc:SetPoint("LEFT", COL.loc, 0); row.loc:SetWidth(104); row.loc:SetWordWrap(false)
    row.msg = Txt(row, "s", 0.78, 0.78, 0.78); row.msg:SetPoint("LEFT", COL.note, 0); row.msg:SetWidth(198); row.msg:SetWordWrap(false)
    row.why = Txt(row, "s", 0.55, 0.85, 0.55); row.why:SetPoint("LEFT", COL.why, 0); row.why:SetWidth(68); row.why:SetWordWrap(false)
    row.tell = Btn(row, 56, 18, "Whisper", function() if row.c then G.Tell(row.c) end end); row.tell:SetPoint("LEFT", COL.tell, 0)
    row.inv = Btn(row, 46, 18, "Invite", function() if row.c then G.Approve(row.c) end end); row.inv:SetPoint("LEFT", COL.inv, 0)
    row.both = Btn(row, 56, 18, "Both", function() if row.c then G.WhisperInvite(row.c) end end); row.both:SetPoint("LEFT", COL.both, 0)
    row.both:SetScript("OnEnter", function(b)
      if not row.c then return end
      GameTooltip:SetOwner(b, "ANCHOR_TOP"); GameTooltip:AddLine("Whisper and invite")
      GameTooltip:AddLine("Sends: " .. G.WhisperText(row.c), 0.6, 0.8, 1, true); GameTooltip:Show()
    end)
    row.both:SetScript("OnLeave", function() GameTooltip:Hide() end)
    row:EnableMouse(true)
    row:SetScript("OnEnter", function(s)
      if not s.c then return end
      GameTooltip:SetOwner(s, "ANCHOR_RIGHT")
      GameTooltip:AddLine(s.c.name .. (s.c.class and (" (" .. s.c.class:lower() .. ")") or ""))
      if s.c.acts and s.c.acts ~= "" then GameTooltip:AddLine("Signed up for: " .. s.c.acts, 1, 0.82, 0, true) end
      if s.c.area then GameTooltip:AddLine("Location: " .. s.c.area, 0.9, 0.9, 0.9, true) end
      if s.c.title then GameTooltip:AddLine("Title: " .. s.c.title, 0.9, 0.9, 0.9, true) end
      if s.c.note and G.Unreadable(s.c.note) then GameTooltip:AddLine("Note: the game can't show it", 0.5, 0.5, 0.5)
      elseif s.c.note then GameTooltip:AddLine("Note: " .. s.c.note, 0.9, 0.9, 0.9, true)
      elseif s.c.acts then GameTooltip:AddLine("Note: none", 0.5, 0.5, 0.5) end
      if s.c.msg and not s.c.acts then GameTooltip:AddLine(s.c.msg, 0.8, 0.8, 0.8, true) end
      if s.c.roles then
        local l = {}; for _, r in ipairs(ROLES) do if s.c.roles[r] then l[#l + 1] = RoleText(r) end end
        GameTooltip:AddLine("Listed as: " .. table.concat(l, ", "), 0.8, 0.8, 0.8)
      end
      G.GearTip(s.c)
      if s.c.reply then GameTooltip:AddLine("Replied: " .. s.c.reply, 0.6, 1, 0.6, true) end
      GameTooltip:AddLine("Why here: " .. (s.c.why or ""), 0.6, 0.6, 0.6, true)
      GameTooltip:AddLine("Will be sent: " .. G.WhisperText(s.c), 0.6, 0.8, 1, true)
      GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    G.rows[i] = row
  end

  -- scrolling: mouse wheel over the panel, or the arrows
  G.off = 0
  f:EnableMouseWheel(true)
  f:SetScript("OnMouseWheel", function(_, d) G.off = (G.off or 0) - d * 3; G.Dirty() end)
  G.upBtn = Btn(f, 26, 18, "^", function() G.off = (G.off or 0) - #G.rows; G.Dirty() end); G.upBtn:SetPoint("TOPRIGHT", -42, -462)
  G.dnBtn = Btn(f, 26, 18, "v", function() G.off = (G.off or 0) + #G.rows; G.Dirty() end); G.dnBtn:SetPoint("TOPRIGHT", -14, -462)
  G.posT = Txt(f, "s", 0.7, 0.7, 0.7); G.posT:SetPoint("RIGHT", G.upBtn, "LEFT", -6, 0)

  -- messages (editable): {name} {dungeon} {extra} {key} {need} {keyprio}
  local wl = Txt(f, "s", 0.6, 0.6, 0.6); wl:SetPoint("BOTTOMLEFT", 12, 72); wl:SetText("Whisper")
  G.wBox = Box(f, 940, function() return G.DB().wtpl or G.DEF_W end, function(v) G.DB().wtpl = (v ~= "" and v ~= G.DEF_W) and v or nil end)
  G.wBox:SetPoint("BOTTOMLEFT", 70, 68)
  G.wReset = Btn(f, 50, 18, "Reset", function() G.DB().wtpl = nil; G.wBox.Reload(); G.Dirty() end); G.wReset:SetPoint("LEFT", G.wBox, "RIGHT", 4, 0)
  G.preview = Txt(f, "s", 0.55, 0.75, 1); G.preview:SetPoint("BOTTOMLEFT", 12, 42); G.preview:SetWidth(1060); G.preview:SetWordWrap(false)

  -- actions
  G.wsBtn = Btn(f, 170, 22, "", function() G.WhisperSelected() end); G.wsBtn:SetPoint("BOTTOMLEFT", 12, 12)
  G.wiBtn = Btn(f, 170, 22, "", function() G.WhisperSelected(true) end); G.wiBtn:SetPoint("LEFT", G.wsBtn, "RIGHT", 6, 0)
  G.topBtn = Btn(f, 110, 22, "Select top 3", function()
    local n = 0
    for _, c in ipairs(G.order) do if n < 3 and (c.score or 0) > 0 and not G.Contacted(c) then c.sel = true; n = n + 1 end end
    G.Dirty()
  end)
  G.topBtn:SetPoint("LEFT", G.wiBtn, "RIGHT", 6, 0)
  G.clrBtn = Btn(f, 90, 22, "Clear list", function()
    for k, c in pairs(G.cands) do if c.state ~= "whispered" and c.state ~= "decision" and c.state ~= "invited" then G.cands[k] = nil end end
    G.Dirty()
  end)
  G.clrBtn:SetPoint("LEFT", G.topBtn, "RIGHT", 6, 0)
  G.noteFs = Txt(f, "s", 1, 0.5, 0.3); G.noteFs:SetPoint("LEFT", G.clrBtn, "RIGHT", 8, 0); G.noteFs:SetWidth(120)

  f:SetScript("OnShow", function()
    G.nameBox.Reload(); G.extraBox.Reload(); G.wBox.Reload(); G.Fill()
    if ns and ns.LauncherUpdate then ns.LauncherUpdate() end
  end)
  f:SetScript("OnHide", function() G.menu:Hide(); if ns and ns.LauncherUpdate then ns.LauncherUpdate() end end)
  f:Hide()
end

function G.Fill()
  if not G.f then return end
  local g, t = G.DB(), G.T()
  local slots = G.Slots()
  local f, unknown, keys = G.Filled()
  local p, waiting = G.Pending()
  G.tmplBtn:SetText(t.name .. " (" .. t.size .. ")  v")
  local fs = G.tmplBtn:GetFontString(); if fs then fs:SetWidth(215); fs:SetWordWrap(false) end
  if not G.nameBox:HasFocus() and G.nameBox:GetText() ~= G.DName() then G.nameBox.Reload(); G.nameBox:SetCursorPosition(0) end
  local keyOn = t.keyReq and g.keyReq ~= false
  G.keyChk:SetChecked(keyOn); G.selfKeyChk:SetChecked(g.selfKey and true or false)
  for _, w in ipairs({ G.keyChk, G.keyLbl, G.selfKeyChk, G.selfKeyLbl }) do w:SetShown(t.keyReq and true or false) end
  for _, r in ipairs(ROLES) do
    local done = f[r] >= slots[r]
    G.roleBtns[r]:SetText(("%s%s|r %d/%d%s"):format(ROLE_HEX[r], ROLE_LABEL[r], f[r], slots[r], p[r] > 0 and (" |cff999999(" .. p[r] .. " asked)|r") or "") .. (done and "  |cff66ff66ok|r" or ""))
  end
  G.meBtn:SetText("Me: " .. RoleText(g.selfRole))
  local st = {}
  if keyOn then st[#st + 1] = keys > 0 and "|cff66ff66key ok|r" or "|cffffcc00no key yet|r" end
  st[#st + 1] = ("waiting %d/%d"):format(waiting, MAX_WAIT)
  if unknown > 0 then st[#st + 1] = unknown .. " role guessed" end
  G.status:SetText(table.concat(st, " · "))

  if G.gf then
    G.srcT:SetText(("Searched %dm ago: %d solo for %s, %d solo other, %d groups recruiting for it"):format(
      math.floor((time() - G.gf.t) / 60), G.gf.soloHere, t.name, G.gf.solo - G.gf.soloHere, G.gf.groups))
  else
    G.srcT:SetText("|cffffcc00Not searched yet|r: click Search Group Finder")
  end

  local dec = {}
  for _, c in pairs(G.cands) do if c.state == "decision" then dec[#dec + 1] = c end end
  table.sort(dec, function(a, b) return (a.replyT or 0) < (b.replyT or 0) end)
  G.decEmpty:SetShown(#dec == 0)
  for i, row in ipairs(G.decRows) do
    local c = dec[i]
    row.c = c
    if c then
      local tag = c.kind == "yes" and "|cff66ff66yes|r" or c.kind == "question" and "|cffffcc00question|r" or "|cffaaaaaaunclear|r"
      local keyTag = c.key and "  |cffffcc00claims key|r" or ""
      row.t:SetText(("%s  %s %s  %s %s: \"%s\"%s"):format(c.name, ClassText(c.class), RoleText(c.role), (G.GearCell(c)), tag, c.reply or "", keyTag))
      row:Show()
    else row:Hide() end
  end
  if #dec > 4 then G.decRows[4].t:SetText(G.decRows[4].t:GetText() .. ("  (+%d more)"):format(#dec - 4)) end

  local list = G.Rank()
  local nsel = 0
  for _, c in ipairs(list) do if c.sel then nsel = nsel + 1 end end
  G.listEmpty:SetShown(#list == 0)
  if #list == 0 and (G.hidden or 0) > 0 then
    G.listEmpty:SetText("Everyone is hidden by the filters above. Tick a role, or untick another filter.")
  elseif #list == 0 then
    G.listEmpty:SetText(("No one yet. Click Search Group Finder: players listed on their own for %s rank first.\n" ..
      "Searches made in Blizzard's Group Finder window are read too, and so are whispers about the group."):format(t.name))
  end
  local per = #G.rows
  G.off = math.max(0, math.min(G.off or 0, math.max(0, #list - per)))
  G.posT:SetText(#list > 0 and ("%d-%d of %d   (scroll with the mouse wheel)"):format(G.off + 1, math.min(#list, G.off + per), #list) or "")
  G.upBtn:SetEnabled(G.off > 0); G.dnBtn:SetEnabled(G.off + per < #list)
  for i, row in ipairs(G.rows) do
    local c = list[i + G.off]
    row.c = c
    local okRow, errRow = pcall(function()
    if c then
      row.chk:SetChecked(c.sel and true or false)
      local dim = (c.score or 0) < 0 or G.Contacted(c)
      row.name:SetText(dim and ("|cff888888" .. c.name .. "|r") or c.name)
      SetRoleIcon(row.roleI, c.role)
      local extra = ""
      if c.roles then
        local n = 0; for _, r in ipairs(ROLES) do if c.roles[r] then n = n + 1 end end
        if n > 1 then extra = " |cffaaaaaa+" .. (n - 1) .. "|r" end
      end
      row.roleT:SetText(RoleText(c.role) .. (c.roleGear and "|cffaaaaaa*|r" or "") .. extra)
      row.class:SetText(ClassText(c.class))
      local gtxt, stxt, etxt = G.GearCell(c)
      row.gear:SetText(gtxt); row.gs:SetText(G.GSText(c)); row.stat:SetText(stxt); row.ep:SetText(etxt)
      row.loc:SetText(c.area and ((G.Near(c) and "|cff66ff66" or "|cffbbbbbb") .. c.area .. "|r") or "|cff777777not known|r")
      row.msg:SetText(c.note and G.Unreadable(c.note) and "|cff777777note can't be shown|r" or c.note or ("|cff777777" .. (c.msg or c.reply or "") .. "|r"))
      row.why:SetText(G.StatusText(c) or c.why or "")
      local inGroup = G.Members()[c.name] and true or false
      row.chk:SetShown(not inGroup); if inGroup then c.sel = nil end
      row.tell:SetEnabled(not inGroup); row.inv:SetEnabled(not inGroup); row.both:SetEnabled(not inGroup)
      row:Show()
    else row:Hide() end
    end)
    if not okRow then
      row:Show(); row.name:SetText("|cffff5555row error|r"); row.msg:SetText(tostring(errRow))
      if not G.rowErrLogged then G.rowErrLogged = true; G.Log("row error " .. tostring(errRow)) end
    end
  end
  G.gearT:SetText(G.GearStatus())
  local miss = 0
  for _, c in pairs(G.cands) do if not G.GearOf(c) then miss = miss + 1 end end
  local asked = g.gearAskT and time() - g.gearAskT < 300
  -- after "Get gear" the lookup needs a few seconds from this reload; count them down, then light the button
  local need = IsMacClient and IsMacClient() and 1 + miss / 40 or 3 + miss / 25     -- the Mac's lookup is faster than the PC's
  local wait = asked and math.ceil(need - (GetTime() - (G.loadT or 0))) or 0
  if not asked then g.gearAskT = nil end
  if miss == 0 then g.gearAskT = nil; G.gearBtn:SetText("|cff66ff66Gear up to date|r")
  elseif asked and wait > 0 then G.gearBtn:SetText(("Looking up %d... %ds"):format(miss, wait))
  elseif asked then G.gearBtn:SetText(("|cff66ff66>> Load gear (%d) <<|r"):format(miss))
  else G.gearBtn:SetText(("Get gear (%d new)"):format(miss)) end
  G.f60Chk:SetChecked(g.f60 and true or false); G.fDistChk:SetChecked(g.fDistinct and true or false); G.fKeyChk:SetChecked(g.fKey and true or false)
  G.fNearChk:SetChecked(g.fNear and true or false)
  for r, cb in pairs(G.fRoleChk) do cb:SetChecked(not (g.fRole and g.fRole[r] == false)) end
  G.hiddenT:SetText((G.hidden or 0) > 0 and ("(" .. G.hidden .. " hidden)") or "")
  G.wsBtn:SetText(("Whisper selected (%d)"):format(nsel)); G.wiBtn:SetText(("Whisper + invite (%d)"):format(nsel))
  local first = list[1]
  G.preview:SetText("Preview: " .. G.WhisperText(first))
  G.noteFs:SetText((G.note and time() - (G.noteT or 0) < 8) and G.note or "")
end

function G.Toggle()
  if not G.f then G.Build() end
  if G.f:IsShown() then G.f:Hide() else G.f:Show() end
end

-- ---------- events ----------
local ev = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGOUT", "CHAT_MSG_WHISPER", "CHAT_MSG_SYSTEM", "GROUP_ROSTER_UPDATE",
                    "LFG_LIST_SEARCH_RESULTS_RECEIVED", "LFG_LIST_SEARCH_FAILED", "ADDON_ACTION_BLOCKED", "GET_ITEM_INFO_RECEIVED" }) do ev:RegisterEvent(e) end
ev:SetScript("OnEvent", function(_, e, ...)
  if e == "ADDON_LOADED" then
    if ... == "ForeverPlan" then
      local g = G.DB()
      if g.wtplV ~= 2 then g.wtplV, g.wtpl = 2, nil end     -- 25 Dec: new default message, old saved one dropped once
      -- the list survives a /reload (needed for the gear lookup round trip)
      if g.cands and g.candsT and time() - g.candsT < 3600 then G.cands, G.roleOf, G.keyOk = g.cands, g.roleOf or {}, g.keyOk or {} end
      g.cands, g.roleOf, g.keyOk, g.seen = nil, nil, nil, nil
      local okN, n, r = pcall(function() return UnitFullName("player") end)
      G.Log(("load: %d candidates kept, gear data %s, self %s/%s"):format((function() local k = 0; for _ in pairs(G.cands) do k = k + 1 end; return k end)(),
        ForeverPlanGatherGear and ("for " .. (function() local k = 0; for _ in pairs(ForeverPlanGatherGear.chars or {}) do k = k + 1 end; return k end)() .. " chars") or "none",
        tostring(okN and n), tostring(okN and r)))
      if g.gfSaved and time() - (g.gfSaved.t or 0) < 3600 then G.gf = g.gfSaved end
      g.gfSaved = nil
      -- the panel comes back after a /reload if it was open
      if g.wasOpen and time() - g.wasOpen < 120 then C_Timer.After(1, function() if not (G.f and G.f:IsShown()) then G.Toggle() end end) end
      g.wasOpen = nil
      G.loadT = GetTime()
      C_Timer.NewTicker(5, function() pcall(G.Tick) end)
      C_Timer.NewTicker(1, function() if G.f and G.f:IsShown() and G.DB().gearAskT then pcall(G.Fill) end end)
    end
    return
  end
  if e == "PLAYER_LOGOUT" then
    local g = G.DB()
    g.cands, g.candsT, g.roleOf, g.keyOk = G.cands, time(), G.roleOf, G.keyOk
    g.wasOpen = (G.f and G.f:IsShown()) and time() or nil
    g.gfSaved = G.gf
    g.gearReq = G.GearRequest()
    return
  end
  local ok, err = pcall(function(...)
    if e == "LFG_LIST_SEARCH_RESULTS_RECEIVED" then G.OnGFResults(); G.Dirty()
    elseif e == "LFG_LIST_SEARCH_FAILED" then G.Note("Group Finder search failed"); G.Log("gf search failed " .. tostring((...)))
    elseif e == "CHAT_MSG_WHISPER" then local text, sender = ...; G.OnWhisper(text, sender, select(12, ...))
    elseif e == "CHAT_MSG_SYSTEM" then G.OnSystem((...))
    elseif e == "GET_ITEM_INFO_RECEIVED" then
      if not G.itemT then G.itemT = true; C_Timer.After(0.5, function() G.itemT = nil; G.Dirty() end) end
    elseif e == "ADDON_ACTION_BLOCKED" then local who, fn = ...; if who == "ForeverPlan" then G.Log("blocked " .. tostring(fn)); G.Note("Blocked: " .. tostring(fn)) end
    elseif e == "GROUP_ROSTER_UPDATE" then
      for name in pairs(G.Members()) do local c = G.cands[name]; if c and c.state ~= "joined" then c.state = "joined"; if c.role then G.roleOf[name] = c.role end end end
      G.Dirty()
    end
  end, ...)
  if not ok then G.Log("error " .. tostring(err)) end
end)

SLASH_FOREVERPLANGATHER1 = "/fpg"
SlashCmdList.FOREVERPLANGATHER = function(raw)
  raw = raw or ""
  local msg = raw:lower()
  local gn = raw:match("^%s*[Gg][Ee][Aa][Rr]%s+(%S+)")
  if gn then
    local g = G.DB(); g.gearExtra = g.gearExtra or {}; g.gearExtra[gn] = true
    print("ForeverPlan Gather: " .. gn .. " will be looked up after /reload"); return
  end
  if msg == "reset" then G.cands, G.roleOf, G.keyOk = {}, {}, {}; G.Dirty(); print("ForeverPlan Gather: list cleared"); return end
  G.Toggle()
end
