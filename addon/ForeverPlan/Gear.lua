-- Gear.lua: settings for the Gear window (upgrades on the AH). Edit freely.
-- weights: points per stat for your class. int/spi/sta/agi/str = attributes; sp = spell power (damage and healing),
-- spelldmg = spell damage, shadow/holy = school damage, heal = healing, mp5 = mana per 5 sec, spellcrit = % spell crit,
-- armor = per armor point, wanddps = per DPS on a wand/ranged slot, meleedps = per DPS on a melee weapon.
-- rules: ahead = also show items up to this many levels above you (0 = only what you can wear now); perSlot = best-value picks per slot (plus the
-- strongest one); maxPrice = copper; minGain = smallest score gain worth listing.
ForeverPlan_Gear = {
  rules = { ahead = 0, perSlot = 3, minQuality = 2, maxPrice = 100000, minGain = 2 },
  weights = {
    PRIEST  = { int = 1, spi = 1, sta = 0.7, sp = 1.1, spelldmg = 1, shadow = 0.9, holy = 0.3, heal = 0.45, mp5 = 2, spellcrit = 10, armor = 0.02, wanddps = 3, meleedps = 0, agi = 0.1, str = 0.05 },
    MAGE    = { int = 1, spi = 0.5, sta = 0.7, sp = 1.1, spelldmg = 1, mp5 = 2, spellcrit = 10, armor = 0.02, wanddps = 3, meleedps = 0 },
    WARLOCK = { int = 0.8, spi = 0.6, sta = 1, sp = 1.1, spelldmg = 1, shadow = 1, mp5 = 2, spellcrit = 10, armor = 0.02, wanddps = 3, meleedps = 0 },
    DRUID   = { int = 1, spi = 0.8, sta = 0.8, agi = 0.6, str = 0.6, sp = 1, spelldmg = 0.9, heal = 0.5, mp5 = 2, armor = 0.03, meleedps = 1 },
    SHAMAN  = { int = 0.9, spi = 0.5, sta = 0.8, agi = 0.5, str = 0.9, sp = 1, spelldmg = 0.9, heal = 0.5, mp5 = 2, armor = 0.03, meleedps = 3 },
    PALADIN = { str = 1, int = 0.6, sta = 0.8, agi = 0.4, spi = 0.3, sp = 0.6, heal = 0.4, mp5 = 1.5, armor = 0.03, meleedps = 3 },
    HUNTER  = { agi = 1, sta = 0.7, int = 0.4, str = 0.1, spi = 0.2, armor = 0.03, wanddps = 4, meleedps = 0.5 },
    ROGUE   = { agi = 1, str = 0.6, sta = 0.7, armor = 0.03, meleedps = 4 },
    WARRIOR = { str = 1, agi = 0.7, sta = 0.8, armor = 0.05, meleedps = 4 },
  },
  -- what each class can use: armor and weapon subclasses (0 misc/rings, 1 cloth, 2 leather, 3 mail, 4 plate, 6 shield;
  -- weapons: 0/1 axe 1h/2h, 2 bow, 3 gun, 4/5 mace 1h/2h, 6 polearm, 7/8 sword 1h/2h, 10 staff, 13 fist, 15 dagger,
  -- 16 thrown, 18 crossbow, 19 wand)
  usable = {
    PRIEST  = { armor = { 0, 1 }, weapon = { 4, 10, 15, 19 } },
    MAGE    = { armor = { 0, 1 }, weapon = { 7, 10, 15, 19 } },
    WARLOCK = { armor = { 0, 1 }, weapon = { 7, 10, 15, 19 } },
    DRUID   = { armor = { 0, 1, 2 }, weapon = { 4, 5, 10, 13, 15 } },
    SHAMAN  = { armor = { 0, 1, 2, 6 }, weapon = { 0, 1, 4, 5, 10, 13, 15 } },
    PALADIN = { armor = { 0, 1, 2, 3, 6 }, weapon = { 0, 1, 4, 5, 6, 7, 8 } },
    HUNTER  = { armor = { 0, 1, 2 }, weapon = { 0, 1, 2, 3, 6, 7, 8, 10, 13, 15, 18 } },
    ROGUE   = { armor = { 0, 1, 2 }, weapon = { 2, 3, 4, 7, 13, 15, 16, 18 } },
    WARRIOR = { armor = { 0, 1, 2, 3, 6 }, weapon = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 13, 15, 16, 18 } },
  },
}
