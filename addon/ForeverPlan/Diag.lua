-- Diag.lua: loads first. Records which function the game blocked when it shows
-- "ForeverPlan has been blocked from an action only available to the Blizzard UI".
local seen = {}
local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_ACTION_BLOCKED")
f:RegisterEvent("ADDON_ACTION_FORBIDDEN")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function(_, e, addon, func)
  if e == "PLAYER_LOGIN" then
    for _, s in ipairs(seen) do print("|cff66ccffFP diag:|r " .. s) end
    return
  end
  local line = e .. " " .. tostring(addon) .. " " .. tostring(func) .. " @" .. string.format("%.1f", GetTime())
  seen[#seen + 1] = line
  ForeverPlanDiag = ForeverPlanDiag or {}
  table.insert(ForeverPlanDiag, { line = line, stack = debugstack and debugstack(2, 20, 0) or "" })
  print("|cff66ccffFP diag:|r " .. line)
end)
