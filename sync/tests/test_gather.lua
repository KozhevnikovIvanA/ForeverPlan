-- lua5.1 sync/tests/test_gather.lua : the Gather list's filters, against a small stand-in for the game
function time() return 1798000000 end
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
print("gather filters ok")
