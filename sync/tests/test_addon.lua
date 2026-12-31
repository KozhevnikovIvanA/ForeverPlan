-- lua5.1 sync/tests/test_addon.lua : runs the addon's Sync.lua against a small stand-in for the game
local now, frames = 1798000000, {}
function time() return now end
date = os.date
function UnitName() return "Evan" end
function GetRealmName() return "" end
C_Timer = { After = function(_, f) f() end }
local printed = {}
local realprint = print
function print(s) printed[#printed + 1] = s end
function CreateFrame() local f = { RegisterEvent = function() end }; function f:SetScript(_, h) self.h = h end; frames[#frames + 1] = f; return f end
local function fire(e, a) for _, f in ipairs(frames) do f.h(f, e, a) end end
local function login(db, data)
  frames, printed = {}, {}
  ForeverPlanDB, ForeverPlan_Sync = db, data
  local ns = {}
  assert(loadfile("addon/ForeverPlan/Sync.lua"))("ForeverPlan", ns)
  fire("ADDON_LOADED", "ForeverPlan")
  assert(not ns.SY.err, ns.SY.err)
  return ns.SY
end
local function eq(a, b, what) if a ~= b then error((what or "") .. ": got " .. tostring(a) .. ", want " .. tostring(b), 2) end end

local function data()
  return { v = 1, to = "mac", t = now,
    sales = { { t = 1797900005, subj = "Auction successful: Flask (3)", bid = 100, money = 95, cut = 5, dep = 0, type = "seller", item = "Flask", char = "Evan", c = 1, src = "pc" },
              { t = 1797900100, subj = "Auction won: Herb (5)", bid = 50, money = 0, type = "buyer", item = "Herb", char = "Evan", c = 2, src = "pc" } },
    posts = { { t = 1797800000, id = 1, q = 1, p = 10, src = "pc" } },
    crafts = { { t = 1797800000, sid = 7, n = 4, out = 1, src = "pc" } },
    dep = { [1] = { t = 20, u = 2 } }, postTie = {},
    set = { trade = { t = 1797950000, v = { floors = { [13510] = 111 }, off = { [5] = true } } } },
    chars = { Evan = { recipes = { Alchemy = { time = 50, list = { [3] = { name = "new" } } }, Cooking = { time = 5, list = {} } }, bank = { [9] = 2 }, bankTime = 99 } } }
end
local function db()
  return { sales = { { t = 1797900000, subj = "Auction successful: Flask (3)", bid = 100, money = 0, type = "seller", char = "Evan-" },
                     { t = 1797900102, subj = "Auction won: Herb (5)", bid = 50, money = 0, type = "buyer", char = "Evan-" } },
           posts = { { t = 1797800000, id = 1, q = 1, p = 11 }, { t = 1797800500, id = 2, q = 1, p = 1 } }, crafts = {},
           dep = { [1] = { t = 30, u = 1 } }, trade = { floors = { [13510] = 5 }, st = { live = 1 } },
           chars = { ["Evan-"] = { recipes = { Alchemy = { time = 40 }, Cooking = { time = 6, mine = 1 } }, bank = {}, bankTime = 1 } } }
end

-- 1. the mail seen on both machines is not added again; the second of two identical ones is
local d = db()
local trade = d.trade
login(d, data())
eq(#d.sales, 3, "mails"); eq(d.sales[3].src or d.sales[2].src, "pc", "marked as imported")
eq(#d.posts, 3, "posts"); eq(d.posts[3].t, 1797800500, "posts stay in time order"); eq(#d.crafts, 1, "crafts")
eq(d.dep[1].u, 1, "newer own deposit kept")
eq(d.chars["Evan-"].recipes.Alchemy.list[3].name, "new", "newer recipes"); eq(d.chars["Evan-"].recipes.Cooking.mine, 1, "own newer recipes kept")
eq(d.chars["Evan-"].bankTime, 99, "bank")
eq(d.trade, trade, "same table"); eq(d.trade.floors[13510], 111, "settings taken"); eq(d.trade.st.live, 1, "live state kept")
eq(d.seenMailN["Auction won: Herb (5)|0|" .. math.floor(1797900100 / 1800)], 2, "mail marked as seen")
assert(printed[1]:find("1 auction mail, 1 post, 1 craft"), printed[1])

-- 2. the same data again changes nothing
fire("PLAYER_LOGOUT"); login(d, data())
eq(#d.sales, 3); eq(#d.posts, 3); eq(#d.crafts, 1); eq(#printed, 0, "silent when nothing is new")

-- 3. a craft batch that grew on the other machine is updated, not added
local x = data(); x.crafts[1].n = 9
login(d, x); eq(#d.crafts, 1); eq(d.crafts[1].n, 9, "grown batch")

-- 4. a setting changed here is stamped, sent, and not overwritten by older data
now = now + 100; d.trade.floors[13510] = 222
fire("PLAYER_LOGOUT"); eq(d.sync.t.trade, now, "stamped"); eq(d.sync.out.trade.floors[13510], 222, "sent"); eq(d.sync.out.trade.st, nil, "no live state")
login(d, data()); eq(d.trade.floors[13510], 222, "own newer setting kept")

-- 5. first run without data: nothing is stamped, "mine" stamps everything
local e = db(); local SY = login(e, nil)
fire("PLAYER_LOGOUT"); eq(e.sync.t.trade, nil); eq(next(e.sync.out), nil)
login(e, nil).Mine(); fire("PLAYER_LOGOUT"); eq(e.sync.t.trade, now); eq(e.sync.mine, nil)

-- 6. an empty saved file (first login) does not fail
login({}, data())
realprint("addon sync: ok")
