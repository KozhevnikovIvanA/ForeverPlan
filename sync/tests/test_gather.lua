-- lua5.1 sync/tests/test_gather.lua : the Gather list's filters and Group Finder listings, against a small stand-in for the game
local now = 1798000000
function time() return now end
date = os.date
function UnitName() return "Me" end
SlashCmdList = {}
function CreateFrame() return { RegisterEvent = function() end, SetScript = function() end } end
assert(loadfile("addon/ForeverPlan/Gather.lua"))("ForeverPlan", {})
local G = ForeverPlanGather
G.Members = function() return {} end
G.Need = function() return { tank = 1, heal = 0, dps = 3 } end
G.GS = function() return 500 end
local gearRole = {}
G.GearRole = function(c) return gearRole[c.name] end

local function shown(fRole, cands)
  G.DB().fRole, G.cands = fRole, {}
  for name, c in pairs(cands) do c.name, c.state, c.src = name, c.state or "new", 2; G.cands[name] = c end
  local l = {}
  for _, c in ipairs(G.Rank()) do l[#l + 1] = c.name .. "=" .. c.role end
  table.sort(l)
  return table.concat(l, " ")
end
local function eq(a, b, what) if a ~= b then error(what .. ": got '" .. tostring(a) .. "', want '" .. tostring(b) .. "'", 2) end end
local function people()
  return {
    NewTank = { role = "tank", roleFix = true }, NewDps = { role = "dps", roleFix = true },
    NewBoth = { roles = { tank = true, dps = true }, roleFix = true },
    AskedTank = { role = "tank", sentT = 1, state = "declined" }, AskedDps = { role = "dps", invT = 1, state = "busy" },
    LeftDps = { role = "dps", roles = { tank = true, dps = true }, invT = 1, state = "joined" },
    Replied = { role = "dps", sentT = 1, state = "decision" },
  }
end
local none, tank = { tank = false, heal = false, dps = false }, { heal = false, dps = false }

eq(shown(none, people()), "", "nothing ticked"); eq(G.hidden, 7, "all counted as hidden")
eq(shown(tank, people()), "AskedTank=tank NewBoth=tank NewTank=tank", "tank only")
eq(shown({ tank = false, heal = false }, people()), "AskedDps=dps LeftDps=dps NewBoth=dps NewDps=dps Replied=dps", "dps only")
eq(shown({}, people()), "AskedDps=dps AskedTank=tank LeftDps=dps NewBoth=tank NewDps=dps NewTank=tank Replied=dps", "all ticked")

-- the gear can change a guessed role: the filter goes by the role that is shown
gearRole.Guess = "dps"
eq(shown(tank, { Guess = { role = "tank" } }), "", "gear says dps")
gearRole.Guess = "tank"
eq(shown(tank, { Guess = { role = "dps" } }), "Guess=tank", "gear says tank")

-- the other filters still leave people alone once asked
G.DB().f60 = true
eq(shown({}, { Low = { role = "dps", level = 58 }, LowAsked = { role = "dps", level = 58, sentT = 1, state = "whispered" } }), "LowAsked=dps", "60 only")

-- Group Finder: only people who are still listed on their own stay
G.DB().f60, G.DB().fRole = false, nil
G.T = function() return { name = "Strat", size = 5, tank = 1, heal = 1, dps = 3, words = {}, cat = 2, actId = 1603 } end
local res, info = {}, {}
local function list(id, name, extra)
  info[id] = { leaderName = name, numMembers = 1, activityIDs = { 1603 }, isDelisted = false }
  for k, v in pairs(extra or {}) do info[id][k] = v end
  res[#res + 1] = id
end
C_LFGList = { Search = function() end, GetAvailableCategories = function() return {} end,
  GetActivityInfoTable = function() return { fullName = "Stratholme" } end,
  GetSearchResults = function() return #res, res end, GetSearchResultInfo = function(id) return info[id] end,
  GetSearchResultPlayerInfo = function() return { assignedRole = "TANK", classFilename = "WARRIOR", level = 60 } end }
local function names()
  local l = {}
  for _, c in ipairs(G.Rank()) do l[#l + 1] = c.name end
  table.sort(l); return table.concat(l, " ")
end
G.cands = {}
G.GFSearch(); for i, n in ipairs({ "Asked", "Busy", "Joined", "New", "Stays", "Waits" }) do list(i, n) end; G.OnGFResults()
eq(names(), "Asked Busy Joined New Stays Waits", "all listed"); eq(G.gf.soloHere, 6, "listed for this")
local function ask(n, st) G.cands[n].sentT, G.cands[n].state = now, st end
ask("Asked", "declined"); ask("Busy", "busy"); ask("Joined", "joined"); ask("Waits", "whispered")
eq(G.StatusText(G.cands.Busy), "|cff888888in a group|r", "busy")

-- a listing taken down, or turned into a group, goes without a new search
info[4].isDelisted = true; info[2].numMembers = 3
G.Tick(); eq(names(), "Asked Joined Stays Waits", "taken down")

-- the same results sent again after a /reload: still for this instance, and not a new search
local t = G.gf.t
now = now + 100; G.gfIds, G.gfT = nil, nil
G.OnGFResults(); eq(G.gf.soloHere, 4, "for this instance after a reload"); eq(G.gf.t, t, "time of the real search")
eq(names(), "Asked Joined Stays Waits", "sent again")

-- a search that hides names proves nothing; a full one does, but a pending answer stays
res, info = {}, {}; G.GFSearch(); list(11, "Stays"); list(12, nil); G.OnGFResults()
eq(names(), "Asked Joined Stays Waits", "names hidden")
res, info = {}, {}; G.GFSearch(); list(21, "Stays"); G.OnGFResults()
eq(names(), "Stays Waits", "no longer listed")
G.Members = function() return { Joined = "party1" } end; UnitClass = function() end
eq(names(), "Joined Stays Waits", "group members stay"); G.Members = function() return {} end
res, info = {}, {}; G.GFSearch(); list(31, "Stays"); list(32, "Asked"); G.OnGFResults()
eq(names(), "Asked Stays Waits", "listed again"); eq(G.cands.Asked.state, "declined", "history kept")

-- location: the zone of the entrance or inside it, taken from the listing and kept fresh
local area = { [41] = "Eastern Plaguelands", [42] = "Stratholme", [43] = "Ironforge" }
C_LFGList.GetSearchResultPlayerInfo = function(id) return { assignedRole = "TANK", classFilename = "WARRIOR", level = 60, areaName = area[id] } end
local inst = "Stratholme (Service Gate)"
G.T = function() return { name = inst, size = 5, tank = 1, heal = 1, dps = 3, words = {}, cat = 2, actId = 1603 } end
G.cands, res, info = {}, {}, {}
G.GFSearch(); list(41, "Entrance"); list(42, "Inside"); list(43, "Far"); list(44, "Unknown"); G.OnGFResults()
eq(names(), "Entrance Far Inside Unknown", "location filter off")
G.DB().fNear = true
eq(names(), "Entrance Inside", "near Stratholme"); eq(G.hidden, 2, "hidden by location")
area[43] = "Eastern Plaguelands"; G.Tick(); eq(names(), "Entrance Far Inside", "moved")
ask("Far", "declined"); area[43] = "Ironforge"; G.Tick(); eq(names(), "Entrance Inside", "also those already asked")
inst = "Hall of Thanes"; eq(names(), "Far", "another instance")
inst = "Somewhere New"; eq(names(), "Entrance Far Inside Unknown", "zone not known: no filter")
local function near(i, a) inst = i; return G.Near({ area = a }) end
eq(near("Upper Blackrock Spire", "Burning Steppes"), true, "UBRS"); eq(near("Upper Blackrock Spire", "Blackrock Spire"), true, "inside UBRS")
eq(near("Wailing Caverns", "Barrens"), true, "with or without The"); eq(near("Scholomance", "Eastern Plaguelands"), false, "next zone")
print("gather ok")
