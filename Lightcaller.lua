--[[
Name: Lightcaller
Description: Paladin healer/buffer addon for Turtle WoW 1.12 / SuperWoW.
             Two-button design: /lcheal = healing decision (one press, one
             cast), /lcutil = buffs + seal + judgement + follow party1.
             Pressure-based target selection and Holy Light downranking
             mirrored from Tidecaller; Banzai-1.0 aggro integration.
Dependencies: Banzai-1.0 (AceLibrary, AceEvent-2.0, RosterLib-2.0)
Client: TurtleWoW 1.12 / SuperWoW -- Lua 5.0 compatible, no goto
--]]

-------------------------------------------------------------------------------
-- Saved Variables
-------------------------------------------------------------------------------

LightcallerDB = LightcallerDB or {
    DEBUG_MODE          = false,
    HEAL_THRESHOLD      = 90,       -- Only consider units below this hp%
    HS_THRESHOLD        = 50,       -- Emergency Holy Shock gate (hp% or crisis)
    TANK_OVERHEAL_FACTOR = 1.20,    -- Rank must cover this multiple of tank deficit
    DOWNRANK_AGGRESSIVENESS = 1.0,  -- 0.0-1.0 scales required threshold
    CRISIS_AGGRESSIVENESS   = 1.0,  -- 0.0-1.0 scales crisis threshold
    DEFICIT_WEIGHT          = 1.0,  -- 0.5-2.0 deficit vs aggro weight in pressure
    HL_RANKS_ENABLED   = { true, true, true, true, true, true, true, true }, -- R1-R8
    ENABLE_HOLY_SHOCK  = true,
    ENABLE_FLASH       = true,      -- Flash of Light (low-mana instant heal)
    ENABLE_HOLY_LIGHT  = true,
    SEAL_ENABLED       = "Seal of Wisdom",  -- nil/"" = none (also disables Judgement)
    BLESSING_SELF      = "",           -- nil/"" = none; "Kings"|"Wisdom"|"Sanctuary" (only learned blessings are offered; see RefreshBlessingOptions)
    BLESSING_PARTY1    = "Wisdom",     -- nil/"" = off; "Wisdom" cast on party1
    FOLLOW_ENABLED     = true,
    FOLLOW_TARGET_UNIT = "party1",
}

-------------------------------------------------------------------------------
-- Local Settings (runtime copy)
-------------------------------------------------------------------------------

local settings = {}
for k, v in pairs(LightcallerDB) do settings[k] = v end

-------------------------------------------------------------------------------
-- State
-------------------------------------------------------------------------------

local Banzai           = nil
local LightcallerEvents = nil
local inCombat         = false

local aggroCount       = {}   -- aggroCount[unitName] = rolling integer
local liveAggro        = {}   -- liveAggro[unitName]  = true/false
local losBlacklist     = {}   -- losBlacklist[unitName] = expiry timestamp
local lastHealTarget   = nil  -- name of unit targeted just before each cast

-------------------------------------------------------------------------------
-- Spell Data
-- Casts go through CastKnownSpell (spellbook slot, Pally Power model);
-- static IDs are a secondary buff-matching fallback.
-- Holy Light:   R1=635  R2=647  R3=653  R4=1022  R5=1026  R6=10261  R7=27102  R8=? (max learned rank used)
-- Flash of Light: 1400 (base name only; rank suffixes appended at cast time)
-- Holy Shock:   20473 (single spell, cooldown-gated)
-- Blessing of Kings: 20217 | Blessing of Wisdom: 19740 | Blessing of Sanctuary: 20911
-- Seals:        Seal of the Crusader 21183 | Seal of Righteousness 20288 |
--               Seal of Wisdom 20349 | Seal of Light 20271 | Seal of Justice 20375
-------------------------------------------------------------------------------

local HL_BASE  = { 60, 150, 370, 650, 1000, 1400, 1850, 2300 }   -- approx base heals, midpoint, untalented
local HL_MANA  = { 75, 115, 175, 245, 335, 445, 570, 710 }       -- approx mana costs
local HL_COEFF = 0.5714   -- 2.0s cast / 3.5s rule = 0.5714

local FLASH_BASE = { 70, 150, 370, 650, 1000, 1400, 1850, 2300 } -- same base values as HL (instant, no coeff penalty)
local FLASH_MANA = { 90, 130, 190, 260, 350, 460, 585, 725 }

local HS_BASE = 315       -- Holy Shock heal ~311-320 (octowow tooltip)
local HS_MANA = 260

-- Rank names for casting and known-probing. R1 has no suffix.
local HL_RANK_NAMES = {
    "Holy Light", "Holy Light(Rank 2)", "Holy Light(Rank 3)", "Holy Light(Rank 4)",
    "Holy Light(Rank 5)", "Holy Light(Rank 6)", "Holy Light(Rank 7)", "Holy Light(Rank 8)",
}
local FLASH_RANK_NAMES = {
    "Flash of Light", "Flash of Light(Rank 2)", "Flash of Light(Rank 3)", "Flash of Light(Rank 4)",
    "Flash of Light(Rank 5)", "Flash of Light(Rank 6)", "Flash of Light(Rank 7)", "Flash of Light(Rank 8)",
}

local SEAL_NAMES = {
    "Seal of the Crusader", "Seal of Righteousness", "Seal of Wisdom",
    "Seal of Light", "Seal of Justice",
}

-- Buff spell IDs (UnitBuff 3rd return = spellId on this client)
local BUFF_IDS = {
    ["Blessing of Kings"]      = { 20217, 20911 },
    ["Blessing of Wisdom"]     = { 19740, 20913 },
    ["Blessing of Sanctuary"]  = { 21084 },
}

-------------------------------------------------------------------------------
-- Utility
-------------------------------------------------------------------------------

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cffFFD100Lightcaller:|r " .. msg)
end

local function Debug(msg)
    if settings.DEBUG_MODE then
        DEFAULT_CHAT_FRAME:AddMessage("|cff88ffffLightcaller:|r " .. msg)
    end
end

-------------------------------------------------------------------------------
-- Known-rank detection (Pally Power model: scan the spellbook directly)
--
-- Pally Power (TurtleWoW) never probes names -- it walks the spellbook with
-- GetSpellName(i, BOOKTYPE_SPELL), matches the base name, and records the
-- book SLOT of the highest learned rank; casts go through CastSpell(slot,
-- BOOKTYPE_SPELL). Name-based probes (IsSpellKnown / GetSpellIdForName)
-- are fragile on this client (rank suffix format, octowow renames), so the
-- spellbook scan is primary and the probes are only a fallback.
--
-- Buff detection does NOT use slots: UnitBuff returns spell IDs, and slot
-- numbers must never be matched against them (SuperTotem rule). Buff IDs
-- come from the static tables, validated at runtime against the spellbook.
-------------------------------------------------------------------------------

local knownCache = {}      -- name -> true/false (probe fallback results)
local spellBookIndex = nil -- built lazily: canonicalName -> { slot, rankText, rankNum }
local spellKnownProbe = nil
do
    if type(IsSpellKnown) == "function" then
        spellKnownProbe = function(name)
            local ok, res = pcall(IsSpellKnown, name)
            return ok and (res == 1 or res == true)
        end
    elseif type(GetSpellIdForName) == "function" then
        spellKnownProbe = function(name)
            local ok, sid = pcall(GetSpellIdForName, name)
            return ok and sid and sid ~= 0
        end
    end
end

-- Build/refresh the spellbook index. Returns true if the scan ran.
-- Rank parsing uses plain find/sub only (Lua 5.0: no string.match).
local function RebuildSpellBookIndex()
    if type(GetSpellName) ~= "function" or type(BOOKTYPE_SPELL) == "nil" then
        return false
    end
    spellBookIndex = {}
    local i = 1
    while true do
        local spellName, spellRank = GetSpellName(i, BOOKTYPE_SPELL)
        if not spellName then break end
        -- Base name = text before the first "(" (covers "(Rank N)" and any
        -- custom suffix octowow uses).
        local baseName = spellName
        local paren = string.find(spellName, "(", 1, true)
        if paren then
            baseName = string.sub(spellName, 1, paren - 1)
        end
        -- Rank number from the suffix, or 1 when there is no suffix.
        local rankNum = 1
        local rankText = spellRank
        if rankText then
            local s = string.find(rankText, "Rank ", 1, true)
            if s then
                local digits = string.sub(rankText, s + 5)
                local e = string.find(digits, "%D")
                if e then digits = string.sub(digits, 1, e - 1) end
                rankNum = tonumber(digits) or 1
            end
        end
        local entry = spellBookIndex[baseName]
        if not entry or rankNum >= entry.rankNum then
            spellBookIndex[baseName] = { slot = i, rankText = rankText, rankNum = rankNum }
        end
        i = i + 1
    end
    return true
end

local function GetSpellBookSlot(name)
    if not spellBookIndex then
        if not RebuildSpellBookIndex() then return nil end
    end
    local entry = spellBookIndex[name]
    if entry then return entry.slot end
    return nil
end

-- True if the spell is learned. Spellbook scan first (authoritative);
-- probe chain only when the scan is unavailable.
local function SpellKnown(name)
    local slot = GetSpellBookSlot(name)
    if slot then return true end
    if spellBookIndex then
        -- Scan ran and the spell is not in the book: definitively unknown.
        return false
    end
    -- No spellbook API: fall back to the probe chain / conservative default.
    if knownCache[name] ~= nil then return knownCache[name] end
    local known
    if spellKnownProbe then
        known = spellKnownProbe(name) and true or false
    else
        known = (string.find(name, "(Rank", 1, true) == nil)
    end
    knownCache[name] = known
    return known
end

-- Cast a known spell. Pally Power casts by spellbook slot; CastSpellByName
-- is the fallback when the slot is unknown (probe-only mode).
local function CastKnownSpell(name)
    local slot = GetSpellBookSlot(name)
    if slot and type(CastSpell) == "function" and type(BOOKTYPE_SPELL) then
        CastSpell(slot, BOOKTYPE_SPELL)
        return true
    end
    CastSpellByName(name)
    return true
end

local function ProbeKnownRanks()
    RebuildSpellBookIndex()
    for _, n in ipairs(HL_RANK_NAMES)    do SpellKnown(n) end
    for _, n in ipairs(FLASH_RANK_NAMES) do SpellKnown(n) end
    SpellKnown("Holy Shock")
    for _, n in ipairs(SEAL_NAMES)       do SpellKnown(n) end
    SpellKnown("Judgement")
    for _, b in ipairs({ "Blessing of Kings", "Blessing of Wisdom", "Blessing of Sanctuary" }) do
        SpellKnown(b)
    end
end

-------------------------------------------------------------------------------
-- Healing Power Scanner (shared implementation, third copy in this family)
-------------------------------------------------------------------------------

local LCL_Tooltip = CreateFrame("GameTooltip", "LightcallerScanTooltip", nil, "GameTooltipTemplate")
LCL_Tooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
local LCL_PREFIX = "LightcallerScanTooltip"

local healCache = {
    damage_and_healing = 0,
    healing_only       = 0,
    dirty              = true,
}

local healCacheFrame = CreateFrame("Frame")
healCacheFrame:RegisterEvent("UNIT_INVENTORY_CHANGED")
healCacheFrame:RegisterEvent("PLAYER_AURAS_CHANGED")
healCacheFrame:SetScript("OnEvent", function()
    if event == "UNIT_INVENTORY_CHANGED" and arg1 ~= "player" then return end
    healCache.dirty = true
end)

local function ScanHealingPower()
    local dah = 0
    local ho  = 0
    local countedSets = {}

    for slot = 1, 19 do
        local itemLink = GetInventoryItemLink("player", slot)
        if itemLink then
            local _, _, eqLink = string.find(itemLink, "(item:%d+:%d+:%d+:%d+)")
            if eqLink then
                LCL_Tooltip:ClearLines()
                LCL_Tooltip:SetHyperlink(eqLink)
                local setName = nil
                for line = 1, LCL_Tooltip:NumLines() do
                    local text = _G[LCL_PREFIX .. "TextLeft" .. line]:GetText()
                    if text then
                        local _, _, v
                        _, _, v = string.find(text, "Increases damage and healing done by magical spells and effects by up to (%d+)%%.")
                        if v and not string.find(text, "Set:") then dah = dah + tonumber(v) end
                        _, _, v = string.find(text, "Spell Damage %+(%d+)")
                        if v then dah = dah + tonumber(v) end
                        _, _, v = string.find(text, "^%+(%d+) Spell Damage and Healing")
                        if v then dah = dah + tonumber(v) end
                        _, _, v = string.find(text, "^%+(%d+) Damage and Healing Spells")
                        if v then dah = dah + tonumber(v) end
                        _, _, v = string.find(text, "^%+(%d+) Spell Power")
                        if v then dah = dah + tonumber(v) end

                        _, _, v = string.find(text, "Increases healing done by spells and effects by up to (%d+)%%.")
                        if v and not string.find(text, "Set:") then ho = ho + tonumber(v) end
                        _, _, v = string.find(text, "Healing Spells %+(%d+)")
                        if v then ho = ho + tonumber(v) end
                        _, _, v = string.find(text, "^%+(%d+) Healing Spells")
                        if v then ho = ho + tonumber(v) end
                        _, _, v = string.find(text, "Healing %+(%d+)")
                        if v then ho = ho + tonumber(v) end
                        _, _, v = string.find(text, "Increases your spell damage by up to %d+ and your healing by up to (%d+)%%%.")
                        if v then ho = ho + tonumber(v) end

                        _, _, v = string.find(text, "^(.+) %(%d/%d%)$")
                        if v then setName = v end

                        if setName then
                            _, _, v = string.find(text, "^Set: Increases damage and healing done by magical spells and effects by up to (%d+)%%%.")
                            if v then
                                local key = setName .. "|dah|" .. v
                                if not countedSets[key] then
                                    dah = dah + tonumber(v)
                                    countedSets[key] = true
                                end
                            end
                            _, _, v = string.find(text, "^Set: Increases healing done by spells and effects by up to (%d+)%%%.")
                            if v then
                                local key = setName .. "|ho|" .. v
                                if not countedSets[key] then
                                    ho = ho + tonumber(v)
                                    countedSets[key] = true
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if LCL_Tooltip:SetInventoryItem("player", 16) then
        for line = 1, LCL_Tooltip:NumLines() do
            local text = _G[LCL_PREFIX .. "TextLeft" .. line]:GetText()
            if text then
                if string.find(text, "^Brilliant Wizard Oil") then
                    dah = dah + 36; break
                elseif string.find(text, "^Lesser Wizard Oil") then
                    dah = dah + 16; break
                elseif string.find(text, "^Minor Wizard Oil") then
                    dah = dah + 8;  break
                elseif string.find(text, "^Wizard Oil") then
                    dah = dah + 24; break
                elseif string.find(text, "^Brilliant Mana Oil") then
                    ho = ho + 25;   break
                end
            end
        end
    end

    for i = 1, 32 do
        local texture = UnitBuff("player", i)
        if not texture then break end
        LCL_Tooltip:ClearLines()
        LCL_Tooltip:SetUnitBuff("player", i)
        for line = 1, LCL_Tooltip:NumLines() do
            local text = _G[LCL_PREFIX .. "TextLeft" .. line]:GetText()
            if text then
                local _, _, v
                _, _, v = string.find(text, "Increases damage and healing done by magical spells and effects by up to (%d+)%%%.")
                if v then dah = dah + tonumber(v) end
                _, _, v = string.find(text, "Healing done by magical spells is increased by up to (%d+)%%%.")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Increases healing done by magical spells by up to (%d+) for 3600 sec%%.")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Healing increased by up to (%d+)%%%.")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Healing spells increased by up to (%d+)%%%.")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Increases healing done by magical spells and effects by up to (%d+)%%%.")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Healing done is increased by up to (%d+)")
                if v then ho = ho + tonumber(v) end
                _, _, v = string.find(text, "Healing Bonus increased by (%d+)")
                if v then ho = ho + tonumber(v) end
            end
        end
    end

    healCache.damage_and_healing = dah
    healCache.healing_only       = ho
    healCache.dirty              = false
    Debug(string.format("HealPower scan: dah=%d ho=%d total=%d", dah, ho, dah + ho))
end

local function GetEffectiveHealingPower()
    if healCache.dirty then
        ScanHealingPower()
    end
    -- Ironclad (2/2): +2% healing from armor contribution. Approximate with a
    -- flat bonus estimate; exact armor scan not worth the tooltip cost here.
    local base = healCache.damage_and_healing + healCache.healing_only
    return base
end

-- Healing Light (3/3): +12% healed by HL/Flash/Holy Shock.
local HEALING_LIGHT_MOD = 1.12

local function HLEffectiveHeal(rank)
    return (HL_BASE[rank] + GetEffectiveHealingPower() * HL_COEFF) * HEALING_LIGHT_MOD
end

local function FlashEffectiveHeal(rank)
    return (FLASH_BASE[rank] + GetEffectiveHealingPower() * 1.0) * HEALING_LIGHT_MOD
end

local function HSEffectiveHeal()
    return HS_BASE * HEALING_LIGHT_MOD
end

-------------------------------------------------------------------------------
-- Member helpers
-------------------------------------------------------------------------------

local function TANK_SCORE_FLOOR() return 5 end

local function IsTankLike(unit)
    local name = UnitName(unit)
    if not name then return false end
    return liveAggro[name] or (aggroCount[name] or 0) >= TANK_SCORE_FLOOR()
end

local function TargetAndRecord(unit)
    lastHealTarget = UnitName(unit)
    TargetUnit(unit)
end

local function GetHP(unit)
    local max = UnitHealthMax(unit)
    if not max or max == 0 then return 100 end
    return (UnitHealth(unit) / max) * 100
end

local function GetDeficit(unit)
    return 1.0 - (UnitHealth(unit) / UnitHealthMax(unit))
end

local HEAL_RANGE = 40

local function IsUnitInRange(unit)
    if unit == "player" then return true end
    if not UnitPosition then return true end
    local px, py = UnitPosition("player")
    if not px then return true end
    local ux, uy = UnitPosition(unit)
    if not ux then return false end
    local dx = px - ux
    local dy = py - uy
    return math.sqrt(dx*dx + dy*dy) <= HEAL_RANGE
end

local function IterateMembers(callback)
    callback("player")
    local numRaid = GetNumRaidMembers()
    if numRaid > 0 then
        for i = 1, numRaid do callback("raid" .. i) end
    else
        for i = 1, GetNumPartyMembers() do callback("party" .. i) end
    end
end

-------------------------------------------------------------------------------
-- Pressure Score (Tidecaller model)
-- Defined BEFORE BuildCandidates so the sort callback resolves it as an
-- upvalue (Lua 5.0 would otherwise treat it as a global nil at call time).
-------------------------------------------------------------------------------

local function ComputePressure(unit)
    local name = UnitName(unit)
    if not name then return 0 end

    local deficit  = GetDeficit(unit)
    local score    = aggroCount[name] or 0
    local dw       = settings.DEFICIT_WEIGHT or 1.0
    local pressure = deficit * 0.50 * dw

    if liveAggro[name] then
        pressure = pressure + 0.25
    end
    pressure = pressure + math.min(score, 30) / 30 * 0.25

    if pressure < 0 then pressure = 0 end
    if pressure > 1 then pressure = 1 end

    local hp = GetHP(unit)
    if hp < 20 and pressure < 0.75 then pressure = 0.75 end

    return pressure
end

-------------------------------------------------------------------------------
-- Candidate building
-------------------------------------------------------------------------------

-- Builds the candidate list: valid, in-range, below heal threshold.
-- Returns candidates sorted by pressure descending.
local function BuildCandidates()
    local candidates = {}
    local now = GetTime()
    IterateMembers(function(unit)
        if not UnitExists(unit) then return end
        if UnitIsDeadOrGhost(unit) then return end
        if not UnitIsConnected(unit) then return end
        if unit ~= "player" and UnitIsVisible(unit) ~= 1 then return end
        if not IsUnitInRange(unit) then return end
        local uName = UnitName(unit)
        if uName and losBlacklist[uName] and now < losBlacklist[uName] then
            Debug("LoS blacklist: skipping " .. uName)
            return
        end
        if GetHP(unit) < settings.HEAL_THRESHOLD then
            table.insert(candidates, unit)
        end
    end)
    table.sort(candidates, function(a, b)
        return ComputePressure(a) > ComputePressure(b)
    end)
    return candidates
end

-------------------------------------------------------------------------------
-- Rank selection
-------------------------------------------------------------------------------

-- Highest known+enabled Holy Light rank (ceiling/fallback).
local function MaxKnownHLRank()
    local enabled = settings.HL_RANKS_ENABLED or {}
    for r = 8, 1, -1 do
        if enabled[r] ~= false and SpellKnown(HL_RANK_NAMES[r]) then return r end
    end
    return nil
end

-- Lowest known rank whose effective heal covers `required`; mana step-down,
-- floor at lowest known rank. Crisis mode skips the mana gate.
local function PickHLRank(unit, crisis)
    local missing  = UnitHealthMax(unit) - UnitHealth(unit)
    local factor   = IsTankLike(unit) and (settings.TANK_OVERHEAL_FACTOR or 1.20) or 1.0
    local aggr     = crisis and (settings.CRISIS_AGGRESSIVENESS or 1.0) or (settings.DOWNRANK_AGGRESSIVENESS or 1.0)
    local required = missing * factor * aggr
    local mana     = UnitMana("player")
    local enabled  = settings.HL_RANKS_ENABLED or {}

    local maxKnown = MaxKnownHLRank()
    if not maxKnown then return nil, required, 0 end

    local intended = maxKnown
    for r = 1, 8 do
        if enabled[r] ~= false and SpellKnown(HL_RANK_NAMES[r]) and HLEffectiveHeal(r) >= required then
            intended = r
            break
        end
    end

    if not crisis then
        while intended > 1 and mana < HL_MANA[intended] do
            intended = intended - 1
            while intended > 1 and not (enabled[intended] ~= false and SpellKnown(HL_RANK_NAMES[intended])) do
                intended = intended - 1
            end
        end
    end

    return intended, required, HLEffectiveHeal(intended)
end

-- Flash of Light: lowest known rank covering required (instant; no cast-time
-- downrank penalty concerns beyond mana).
local function PickFlashRank(unit)
    local missing = UnitHealthMax(unit) - UnitHealth(unit)
    local factor  = IsTankLike(unit) and (settings.TANK_OVERHEAL_FACTOR or 1.20) or 1.0
    local required = missing * factor
    local mana    = UnitMana("player")

    local maxKnown = nil
    for r = 8, 1, -1 do
        if SpellKnown(FLASH_RANK_NAMES[r]) then maxKnown = r; break end
    end
    if not maxKnown then return nil end

    local intended = maxKnown
    for r = 1, 8 do
        if SpellKnown(FLASH_RANK_NAMES[r]) and FlashEffectiveHeal(r) >= required then
            intended = r
            break
        end
    end
    while intended > 1 and mana < FLASH_MANA[intended] do
        intended = intended - 1
        while intended > 1 and not SpellKnown(FLASH_RANK_NAMES[intended]) do
            intended = intended - 1
        end
    end
    return intended
end

-------------------------------------------------------------------------------
-- Heal decision: /lcheal
--
--   1. Crisis (pressure >= 0.80):
--        Holy Shock off CD  -> Holy Shock (instant, no mana gate)
--        else               -> Holy Light crisis rank (no mana gate)
--   2. Someone < HS_THRESHOLD and Holy Shock off CD -> Holy Shock
--   3. Mana < 50% -> Flash of Light on top target
--   4. Else -> Holy Light ladder rank on top target
-------------------------------------------------------------------------------

-- Returns true if the spell is off cooldown. GetSpellCooldown(name) is
-- supported on this client (Mooncaller uses it for Swiftmend); returns
-- start, duration -- start==0 means ready.
local function IsSpellReady(name)
    local start, duration = GetSpellCooldown(name)
    if not start or start == 0 then return true end
    return (start + duration) <= GetTime()
end

local function HealMembers()
    ProbeKnownRanks()

    local candidates = BuildCandidates()
    if table.getn(candidates) == 0 then
        Debug("HealMembers: no candidates below threshold")
        if settings.FOLLOW_ENABLED then
            local fu = settings.FOLLOW_TARGET_UNIT or "party1"
            if UnitExists(fu) then FollowUnit(fu) end
        end
        return
    end

    local topUnit     = candidates[1]
    local topPressure = ComputePressure(topUnit)
    local topHP       = GetHP(topUnit)

    -- 1. Crisis path
    if topPressure >= 0.80 then
        local hsReady = settings.ENABLE_HOLY_SHOCK
                        and SpellKnown("Holy Shock")
                        and IsSpellReady("Holy Shock")
        if hsReady then
            TargetAndRecord(topUnit)
            CastKnownSpell("Holy Shock")
            TargetLastTarget()
            Debug(string.format("Holy Shock CRISIS on %s (pressure=%.2f)", UnitName(topUnit) or "?", topPressure))
            return
        end
        local rank, req, eff = PickHLRank(topUnit, true)
        if rank then
            TargetAndRecord(topUnit)
            CastKnownSpell(HL_RANK_NAMES[rank])
            TargetLastTarget()
            Debug(string.format("Holy Light R%d CRISIS on %s (pressure=%.2f)", rank, UnitName(topUnit) or "?", topPressure))
        end
        return
    end

    -- 2. Emergency Holy Shock: anyone below the gate, spell off cooldown
    if settings.ENABLE_HOLY_SHOCK
       and SpellKnown("Holy Shock")
       and IsSpellReady("Holy Shock") then
        for _, unit in ipairs(candidates) do
            if GetHP(unit) < (settings.HS_THRESHOLD or 50) then
                TargetAndRecord(unit)
                CastKnownSpell("Holy Shock")
                TargetLastTarget()
                Debug(string.format("Holy Shock on %s (%d%% hp)", UnitName(unit) or "?", math.floor(GetHP(unit))))
                return
            end
        end
    end

    -- 3. Low mana -> instant Flash of Light
    local manaPct = (UnitMana("player") / UnitManaMax("player")) * 100
    if manaPct < 50 and settings.ENABLE_FLASH then
        local fr = PickFlashRank(topUnit)
        if fr then
            TargetAndRecord(topUnit)
            CastKnownSpell(FLASH_RANK_NAMES[fr])
            TargetLastTarget()
            Debug(string.format("Flash of Light R%d on %s (mana=%d%%)", fr, UnitName(topUnit) or "?", math.floor(manaPct)))
            return
        end
    end

    -- 4. Normal: Holy Light ladder
    if settings.ENABLE_HOLY_LIGHT then
        local rank, req, eff = PickHLRank(topUnit, false)
        if rank then
            TargetAndRecord(topUnit)
            CastKnownSpell(HL_RANK_NAMES[rank])
            TargetLastTarget()
            Debug(string.format("Holy Light R%d on %s (pressure=%.2f eff=%.0f)", rank, UnitName(topUnit) or "?", topPressure, eff))
            return
        end
    end

    -- 5. Fallback: Flash of Light if Holy Light unavailable
    if settings.ENABLE_FLASH then
        local fr = PickFlashRank(topUnit)
        if fr then
            TargetAndRecord(topUnit)
            CastKnownSpell(FLASH_RANK_NAMES[fr])
            TargetLastTarget()
            Debug(string.format("Flash of Light R%d fallback on %s", fr, UnitName(topUnit) or "?"))
        end
    end
end

-------------------------------------------------------------------------------
-- Buff checking (Pally Power model: icon/texture matching)
--
-- Pally Power tracks buffs by comparing the buff TEXTURE returned by
-- UnitBuff against the known icon path of each buff/seal. That is
-- independent of spell IDs (octowow may renumber them) and of tooltip
-- text (rank suffixes, custom names). We do the same: resolve each seal's
-- icon from the spellbook via GetSpellTexture(slot), then compare against
-- UnitBuff textures. Static IDs remain only as a secondary check.
-------------------------------------------------------------------------------

local function HasBuffById(unit, spellId)
    if not spellId or not unit then return false end
    for i = 1, 32 do
        local _, _, buffId = UnitBuff(unit, i)
        if not buffId then break end
        if buffId == spellId then return true end
    end
    return false
end

-- Icon path of a spell's book slot (nil if unknown). Used for buff-texture
-- matching, Pally Power style.
local function GetSpellIcon(name)
    local slot = GetSpellBookSlot(name)
    if not slot or type(GetSpellTexture) ~= "function" or type(BOOKTYPE_SPELL) == "nil" then
        return nil
    end
    local ok, tex = pcall(GetSpellTexture, slot, BOOKTYPE_SPELL)
    if ok and tex then return tex end
    return nil
end

-- Seal icon set: { ["Interface\\...\\icon.tga"] = sealName, ... } built from
-- the spellbook icons of all known seals. Rebuilt whenever the spellbook is
-- rescanned (RebuildSpellBookIndex replaces spellBookIndex; the set keys off
-- its identity).
local sealIconSet = nil
local sealIconVersion = nil

local function BuildSealIconSet()
    local set = {}
    for _, seal in ipairs(SEAL_NAMES) do
        local tex = GetSpellIcon(seal)
        if tex then set[tex] = seal end
    end
    return set
end

local function GetSealIconSet()
    if not sealIconSet or sealIconVersion ~= spellBookIndex then
        sealIconSet = BuildSealIconSet()
        sealIconVersion = spellBookIndex
    end
    return sealIconSet
end


local SEAL_BUFF_IDS = {
    [21183] = "Seal of the Crusader",
    [20288] = "Seal of Righteousness",
    [20349] = "Seal of Wisdom",
    [20271] = "Seal of Light",
    [20375] = "Seal of Justice",
}
local currentSeal = nil
local function RefreshSeal()
    currentSeal = nil

    -- 1. Icon match (Pally Power style).
    local iconSet = GetSealIconSet()
    for i = 1, 32 do
        local tex = UnitBuff("player", i)
        if not tex then break end
        local name = iconSet[tex]
        if name then
            currentSeal = name
            break
        end
    end
    if currentSeal then return end

    -- 2. Static spell IDs.
    for i = 1, 32 do
        local _, _, buffId = UnitBuff("player", i)
        if not buffId then break end
        local name = SEAL_BUFF_IDS[buffId]
        if name then
            currentSeal = name
            break
        end
    end
    if currentSeal then return end

    -- 3. Tooltip prefix scan.
    for i = 1, 32 do
        local texture = UnitBuff("player", i)
        if not texture then break end
        LCL_Tooltip:ClearLines()
        LCL_Tooltip:SetUnitBuff("player", i)
        for line = 1, LCL_Tooltip:NumLines() do
            local text = _G[LCL_PREFIX .. "TextLeft" .. line]:GetText()
            if text then
                for _, seal in ipairs(SEAL_NAMES) do
                    if string.find(text, seal, 1, true) == 1 then
                        currentSeal = seal
                        break
                    end
                end
            end
            if currentSeal then break end
        end
        if currentSeal then break end
    end
end

-------------------------------------------------------------------------------
-- Utility pass: /lcutil
-- One action per press, priority order:
--   1. Follow party1 (if enabled)
--   2. Seal: cast selected seal if missing or wrong
--   3. Judgement (only if a seal is selected)
--   4. Self blessing (Kings/Wisdom/Sanctuary per selection, if missing)
--   5. Party1 blessing (Wisdom if selected, if missing)
-- Only the FIRST applicable action fires per press.
-------------------------------------------------------------------------------

local function DoFollow()
    if not settings.FOLLOW_ENABLED then return false end
    local fu = settings.FOLLOW_TARGET_UNIT or "party1"
    if not UnitExists(fu) then return false end
    -- No IsFollowing API on this client; FollowUnit is idempotent enough
    -- (re-issuing to an already-followed unit does not stutter in practice
    -- on Turtle WoW). Tidecaller/Mooncaller call it the same way.
    FollowUnit(fu)
    Debug("Following " .. fu)
    -- NOTE: returns nil, NOT true. DoFollow used to return true, which made
    -- UtilPass's first-action-per-press gate fire every single press while
    -- party1 existed -- DoSeal/DoJudgement/DoBuffs were never reached once
    -- the seal was already active (symptom: "seal works, blessings never").
    -- Sibling addons (Tidecaller/Mooncaller) call FollowUnit unconditionally;
    -- the follow intent is satisfied by the call, so it must not consume the
    -- press.
    return nil
end

local function DoSeal()
    local want = settings.SEAL_ENABLED
    if not want or want == "" then return false end
    if not SpellKnown(want) then
        Debug("Seal not known: " .. want)
        return false
    end
    RefreshSeal()
    if currentSeal == want then return false end
    CastKnownSpell(want)
    Debug("Cast seal: " .. want .. (currentSeal and (" (was " .. currentSeal .. ")") or ""))
    return true
end

local function DoJudgement()
    local want = settings.SEAL_ENABLED
    if not want or want == "" then return false end   -- no seal => no judgement
    if not SpellKnown("Judgement") then return false end
    if not IsSpellReady("Judgement") then return false end
    if not UnitExists("target") or not UnitIsConnected("target") then return false end
    if UnitIsDeadOrGhost("target") then return false end
    CastKnownSpell("Judgement")
    Debug("Judgement on " .. (UnitName("target") or "?"))
    return true
end


-- Blessing spell name lookup. Defined here (NOT in the slash-command
-- section below) because DoBuffs calls it at runtime; a later definition
-- resolves as a nil global on this client.
local BLESSING_NAMES = {
    { key = "Kings",     spell = "Blessing of Kings" },
    { key = "Wisdom",    spell = "Blessing of Wisdom" },
    { key = "Sanctuary", spell = "Blessing of Sanctuary" },
}

local function BlessSpell(key)
    for _, b in ipairs(BLESSING_NAMES) do
        if b.key == key then return b.spell end
    end
    return nil
end

-- Blessing presence check: icon match first (Pally Power style, immune to
-- ID renumbering), static IDs as fallback.
local function HasBlessing(unit, spellName)
    local icon = GetSpellIcon(spellName)
    if icon then
        for i = 1, 32 do
            local tex = UnitBuff(unit, i)
            if not tex then break end
            if tex == icon then return true end
        end
    end
    local ids = BUFF_IDS[spellName]
    if ids then
        return HasBuffById(unit, ids[1])
    end
    return false
end

local function DoBuffs()
    -- Self blessing (radio selection)
    local selfSpell = BlessSpell(settings.BLESSING_SELF)
    if selfSpell and SpellKnown(selfSpell) and not HasBlessing("player", selfSpell) then
        CastKnownSpell(selfSpell)
        Debug(string.format("%s on player", selfSpell))
        return true
    elseif settings.BLESSING_SELF and settings.BLESSING_SELF ~= "" then
        -- Selected but not cast: say why (visible without /lcdebug).
        if not selfSpell then
            Debug("Self blessing: unknown selection '" .. settings.BLESSING_SELF .. "'")
        elseif not SpellKnown(selfSpell) then
            Debug("Self blessing: " .. selfSpell .. " not in spellbook")
        elseif HasBlessing("player", selfSpell) then
            Debug("Self blessing: already present on player")
        end
    end
    -- Party1 blessing (checkbox; dual-box starting point)
    local p1Spell = BlessSpell(settings.BLESSING_PARTY1)
    if p1Spell and SpellKnown(p1Spell) and UnitExists("party1")
       and not UnitIsDeadOrGhost("party1") and UnitIsConnected("party1")
       and IsUnitInRange("party1") and not HasBlessing("party1", p1Spell) then
        TargetAndRecord("party1")
        CastKnownSpell(p1Spell)
        TargetLastTarget()
        Debug(p1Spell .. " on party1 (" .. (UnitName("party1") or "?") .. ")")
        return true
    elseif settings.BLESSING_PARTY1 and settings.BLESSING_PARTY1 ~= "" then
        -- Selected but not cast: say why (visible without /lcdebug).
        if not UnitExists("party1") then
            Debug("Party1 blessing: party1 does not exist")
        elseif not SpellKnown(p1Spell) then
            Debug("Party1 blessing: " .. p1Spell .. " not in spellbook")
        elseif HasBlessing("party1", p1Spell) then
            Debug("Party1 blessing: already present on party1")
        end
    end
    return false
end

local function UtilPass()
    ProbeKnownRanks()

    if DoFollow()    then return end
    if DoSeal()      then return end
    if DoJudgement() then return end
    if DoBuffs()     then return end

    Debug("UtilPass: nothing to do")
end

-------------------------------------------------------------------------------
-- Banzai / Aggro Tracking
-------------------------------------------------------------------------------

local function OnUnitGainedAggro(unitId)
    local name = UnitName(unitId)
    if not name then return end
    liveAggro[name]  = true
    aggroCount[name] = math.min((aggroCount[name] or 0) + 10, 30)
    Debug("Banzai: " .. name .. " gained aggro (score=" .. aggroCount[name] .. ")")
end

local function OnUnitLostAggro(unitId)
    local name = UnitName(unitId)
    if not name then return end
    liveAggro[name] = nil
    Debug("Banzai: " .. name .. " lost aggro")
end

local function InitBanzai()
    if LightcallerEvents then return end
    if not (AceLibrary and AceLibrary:HasInstance("Banzai-1.0")
                       and AceLibrary:HasInstance("AceEvent-2.0")) then
        Print("WARNING: Banzai-1.0 or AceEvent-2.0 not found. Aggro features disabled.")
        return
    end
    Banzai = AceLibrary("Banzai-1.0")
    LightcallerEvents = {
        Banzai_UnitGainedAggro = function(self, unitId)
            OnUnitGainedAggro(unitId)
        end,
        Banzai_UnitLostAggro = function(self, unitId)
            OnUnitLostAggro(unitId)
        end,
    }
    AceLibrary("AceEvent-2.0"):embed(LightcallerEvents)
    LightcallerEvents:RegisterEvent("Banzai_UnitGainedAggro", "Banzai_UnitGainedAggro")
    LightcallerEvents:RegisterEvent("Banzai_UnitLostAggro",   "Banzai_UnitLostAggro")
    Print("Banzai-1.0 integration active.")
end

-------------------------------------------------------------------------------
-- Event Frame
-------------------------------------------------------------------------------

local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("VARIABLES_LOADED")
eventFrame:RegisterEvent("PLAYER_ALIVE")
eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
eventFrame:RegisterEvent("LEARNED_SPELL_IN_TAB")
eventFrame:RegisterEvent("UI_ERROR_MESSAGE")

eventFrame:SetScript("OnEvent", function()
    if event == "ADDON_LOADED" and arg1 == "Lightcaller" then
        for k, v in pairs(LightcallerDB) do settings[k] = v end
        if not LightcallerDB.HL_RANKS_ENABLED then
            LightcallerDB.HL_RANKS_ENABLED = { true, true, true, true, true, true, true, true }
        end
        settings.HL_RANKS_ENABLED = LightcallerDB.HL_RANKS_ENABLED
        Print("Loaded. /lc for help, /lcui for settings.")

    elseif event == "LEARNED_SPELL_IN_TAB" then
        knownCache = {}
        spellBookIndex = nil   -- force a rescan; seal icon set follows

    elseif event == "VARIABLES_LOADED" then
        InitBanzai()

    elseif event == "PLAYER_REGEN_DISABLED" then
        inCombat = true

    elseif event == "PLAYER_REGEN_ENABLED" then
        inCombat = false
        for k in pairs(liveAggro)    do liveAggro[k]    = nil end
        for k in pairs(aggroCount)   do aggroCount[k]   = nil end
        for k in pairs(losBlacklist) do losBlacklist[k] = nil end
        lastHealTarget = nil

    elseif event == "UI_ERROR_MESSAGE" then
        if arg1 and lastHealTarget and
           (arg1 == ERR_SPELL_OUT_OF_RANGE or arg1 == SPELL_FAILED_LINE_OF_SIGHT) then
            local isRange = (arg1 == ERR_SPELL_OUT_OF_RANGE)
            local duration = isRange and 5 or 2
            losBlacklist[lastHealTarget] = GetTime() + duration
            Debug(string.format("Spell blocked (%s): blacklisting %s for %ds",
                  arg1, lastHealTarget, duration))
            lastHealTarget = nil
            HealMembers()
        end
    end
end)

-------------------------------------------------------------------------------
-- Settings GUI: /lcui
-------------------------------------------------------------------------------

local uiFrame = nil

local function MakeCheckbox(parent, label, x, y, getSetting, setSetting)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    cb:SetWidth(20)
    cb:SetHeight(20)
    -- On 1.12 GetChecked() returns 1 or nil; store the state ourselves and
    -- set the button with a literal 1 (SetChecked(true) does not stick).
    cb.checked = getSetting() and true or false
    cb:SetChecked(cb.checked and 1 or nil)
    local lbl = cb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    lbl:SetPoint("LEFT", cb, "RIGHT", 2, 0)
    lbl:SetText(label)
    lbl:SetTextColor(0.85, 0.85, 0.85)
    lbl:SetJustifyH("LEFT")
    cb:SetScript("OnClick", function()
        cb.checked = not cb.checked
        cb:SetChecked(cb.checked and 1 or nil)
        setSetting(cb.checked)
    end)
    return cb
end

-- Sync one checkbox's visual + bookkeeping state to a value (used by radio
-- groups so external changes, e.g. /lcseal, are reflected in the UI).
local function SetCheckbox(cb, on)
    cb.checked = on and true or false
    cb:SetChecked(cb.checked and 1 or nil)
end

local function BuildUIFrame()
    local f = CreateFrame("Frame", "LightcallerUIFrame", UIParent)
    f:SetWidth(230)
    f:SetHeight(330)
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 60)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function() f:StartMoving() end)
    f:SetScript("OnDragStop", function() f:StopMovingOrSizing() end)
    f:SetFrameStrata("DIALOG")

    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(f)
    bg:SetTexture(0.06, 0.06, 0.10, 0.88)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -10)
    title:SetText("Lightcaller")
    title:SetTextColor(1.0, 0.82, 0.0)

    -- Healing spells
    local hl = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    hl:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -32)
    hl:SetText("Healing spells (/lcheal)")
    hl:SetTextColor(1.0, 0.82, 0.0)

    MakeCheckbox(f, "Holy Shock", 14, -48,
        function() return settings.ENABLE_HOLY_SHOCK end,
        function(v) settings.ENABLE_HOLY_SHOCK = v; LightcallerDB.ENABLE_HOLY_SHOCK = v end)

    MakeCheckbox(f, "Flash of Light", 14, -70,
        function() return settings.ENABLE_FLASH end,
        function(v) settings.ENABLE_FLASH = v; LightcallerDB.ENABLE_FLASH = v end)

    MakeCheckbox(f, "Holy Light", 14, -92,
        function() return settings.ENABLE_HOLY_LIGHT end,
        function(v) settings.ENABLE_HOLY_LIGHT = v; LightcallerDB.ENABLE_HOLY_LIGHT = v end)

    -- Seal choice (radio-style: clicking one clears the others)
    local sealLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    sealLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -118)
    sealLabel:SetText("Seal (none = no Judgement)")
    sealLabel:SetTextColor(1.0, 0.82, 0.0)

    local sealCbs = {}
    local function SetSeal(name)
        settings.SEAL_ENABLED       = name
        LightcallerDB.SEAL_ENABLED  = name
        for _, entry in ipairs(sealCbs) do
            SetCheckbox(entry.cb, entry.name == name)
        end
    end
    local sy = -134
    for _, seal in ipairs(SEAL_NAMES) do
        local sName = seal   -- closure capture (Lua 5.0 for-loop var is shared)
        local cb = MakeCheckbox(f, sName, 14, sy,
            function() return settings.SEAL_ENABLED == sName end,
            function(v) if v then SetSeal(sName) end end)
        table.insert(sealCbs, { cb = cb, name = seal })
        sy = sy - 22
    end
    -- "None" option (radio: selecting a seal clears this one)
    local noneCb = MakeCheckbox(f, "None", 14, sy,
        function() return not settings.SEAL_ENABLED or settings.SEAL_ENABLED == "" end,
        function(v) if v then SetSeal("") end end)
    table.insert(sealCbs, { cb = noneCb, name = "" })

    -- Blessing choice: self row and party1 row (dual-box starting point;
    -- expand later for pally-power integration).
    local blessLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    blessLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 12, sy - 26)
    blessLabel:SetText("Blessing (/lcutil)")
    blessLabel:SetTextColor(1.0, 0.82, 0.0)

    -- Row 1: self blessing (radio; None disables). Only blessings the
    -- paladin has actually learned are listed -- an unlearned option could
    -- never cast and read as "selecting does nothing".
    local selfLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    selfLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 12, sy - 42)
    selfLabel:SetText("Self:")
    selfLabel:SetTextColor(0.85, 0.85, 0.85)

    local blessNames = { "Kings", "Wisdom", "Sanctuary" }
    local selfCbs = {}
    local function SetSelfBless(name)
        settings.BLESSING_SELF       = name
        LightcallerDB.BLESSING_SELF  = name
        for _, entry in ipairs(selfCbs) do
            SetCheckbox(entry.cb, entry.name == name)
        end
    end
    local by = sy - 58
    local selfBlessCount = 0
    for _, bn in ipairs(blessNames) do
        local bName = bn   -- closure capture (Lua 5.0 for-loop var is shared)
        if SpellKnown(BlessSpell(bName)) then
            local cb = MakeCheckbox(f, bName, 14, by,
                function() return settings.BLESSING_SELF == bName end,
                function(v) if v then SetSelfBless(bName) end end)
            table.insert(selfCbs, { cb = cb, name = bName })
            selfBlessCount = selfBlessCount + 1
        else
            Debug("UI: self blessing option hidden (not learned): " .. bName)
        end
        by = by - 22
    end
    local noneSelfCb = MakeCheckbox(f, "None", 14, by,
        function() return not settings.BLESSING_SELF or settings.BLESSING_SELF == "" end,
        function(v) if v then SetSelfBless("") end end)
    table.insert(selfCbs, { cb = noneSelfCb, name = "" })

    -- Row 2: party1 blessing (checkbox; off = don't touch party1)
    local party1Cb = MakeCheckbox(f, "Party1: Wisdom", 14, by - 26,
        function() return settings.BLESSING_PARTY1 == "Wisdom" end,
        function(v)
            local name = v and "Wisdom" or ""
            settings.BLESSING_PARTY1      = name
            LightcallerDB.BLESSING_PARTY1 = name
        end)

    -- Follow
    local followLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    followLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 12, by - 52)
    followLabel:SetText("Follow (/lcutil)")
    followLabel:SetTextColor(1.0, 0.82, 0.0)

    MakeCheckbox(f, "Follow party1", 14, by - 68,
        function() return settings.FOLLOW_ENABLED end,
        function(v) settings.FOLLOW_ENABLED = v; LightcallerDB.FOLLOW_ENABLED = v end)

    -- Size the frame to fit: last element sits at by-68, plus margin.
    f:SetHeight(math.abs(by - 68) + 30)

    f:Hide()
    uiFrame = f
    uiFrame.sealCbs = sealCbs
    uiFrame.selfCbs = selfCbs
    uiFrame.selfBlessCount = selfBlessCount
    uiFrame.party1Cb = party1Cb
    return f
end

-- Push saved settings into the visible UI (checkbox visuals can drift when
-- the DB changes from elsewhere, e.g. /lcseal).
local function RefreshUI()
    if not uiFrame then return end
    for _, entry in ipairs(uiFrame.sealCbs or {}) do
        SetCheckbox(entry.cb, entry.name == (settings.SEAL_ENABLED or ""))
    end
    for _, entry in ipairs(uiFrame.selfCbs or {}) do
        SetCheckbox(entry.cb, entry.name == (settings.BLESSING_SELF or ""))
    end
    SetCheckbox(uiFrame.party1Cb, settings.BLESSING_PARTY1 == "Wisdom")
    -- heal/follow checkboxes resync from their own bookkeeping on next click;
    -- they are simple toggles and never change behind the UI's back.
end

-------------------------------------------------------------------------------
-- Slash Commands
-------------------------------------------------------------------------------

local function PrintUsage()
    Print("Commands:")
    Print("  /lcheal     - Healing decision (one press, one cast)")
    Print("  /lcutil     - Buffs + seal + judgement + follow party1")
    Print("  /lcui       - Toggle settings window")
    Print("  /lcseal     - Cycle seal choice (none -> Crusader -> Righteousness -> Wisdom -> Light -> Justice)")
    Print("  /lcbless    - Cycle self blessing (learned blessings only: none -> Kings -> Wisdom -> Sanctuary)")
    Print("  /lcpbless   - Toggle party1 Wisdom blessing")
    Print("  /lcdebug    - Toggle debug output")
    Print("  /lcstatus   - Show healing power and known ranks")
    Print("  /lc         - Show this help")
end

SLASH_LCHEAL1 = "/lcheal"
SlashCmdList["LCHEAL"] = function()
    HealMembers()
end

SLASH_LCUTIL1 = "/lcutil"
SlashCmdList["LCUTIL"] = function()
    UtilPass()
end

SLASH_LCUI1 = "/lcui"
SlashCmdList["LCUI"] = function()
    if not uiFrame then BuildUIFrame() end
    RefreshUI()
    if uiFrame:IsShown() then
        uiFrame:Hide()
    else
        uiFrame:Show()
    end
end

SLASH_LCSEAL1 = "/lcseal"
SlashCmdList["LCSEAL"] = function()
    local order = { "", "Seal of the Crusader", "Seal of Righteousness",
                    "Seal of Wisdom", "Seal of Light", "Seal of Justice" }
    local cur = settings.SEAL_ENABLED or ""
    local nextIdx = 1
    for i, name in ipairs(order) do
        if name == cur then nextIdx = i + 1; break end
    end
    if nextIdx > table.getn(order) then nextIdx = 1 end
    settings.SEAL_ENABLED      = order[nextIdx]
    LightcallerDB.SEAL_ENABLED = order[nextIdx]
    RefreshUI()
    if order[nextIdx] == "" then
        Print("Seal: none (Judgement disabled)")
    else
        Print("Seal: " .. order[nextIdx])
    end
end

SLASH_LCBLESS1 = "/lcbless"
SlashCmdList["LCBLESS"] = function()
    -- Cycle only through blessings the paladin has learned (plus "none").
    local order = { "" }
    for _, b in ipairs(BLESSING_NAMES) do
        if SpellKnown(b.spell) then table.insert(order, b.key) end
    end
    local cur = settings.BLESSING_SELF or ""
    local nextIdx = 1
    for i, name in ipairs(order) do
        if name == cur then nextIdx = i + 1; break end
    end
    if nextIdx > table.getn(order) then nextIdx = 1 end
    settings.BLESSING_SELF      = order[nextIdx]
    LightcallerDB.BLESSING_SELF = order[nextIdx]
    RefreshUI()
    if order[nextIdx] == "" then
        Print("Self blessing: none")
    else
        Print("Self blessing: " .. order[nextIdx])
    end
end

SLASH_LCPLESS1 = "/lcpbless"
SlashCmdList["LCPBLESS"] = function()
    if settings.BLESSING_PARTY1 == "Wisdom" then
        settings.BLESSING_PARTY1      = ""
        LightcallerDB.BLESSING_PARTY1 = ""
        Print("Party1 blessing: off")
    else
        settings.BLESSING_PARTY1      = "Wisdom"
        LightcallerDB.BLESSING_PARTY1 = "Wisdom"
        Print("Party1 blessing: Wisdom")
    end
    RefreshUI()
end

SLASH_LCDEBUG1 = "/lcdebug"
SlashCmdList["LCDEBUG"] = function()
    settings.DEBUG_MODE    = not settings.DEBUG_MODE
    LightcallerDB.DEBUG_MODE = settings.DEBUG_MODE
    Print("Debug mode: " .. (settings.DEBUG_MODE and "ON" or "OFF"))
end

SLASH_LCSTATUS1 = "/lcstatus"
SlashCmdList["LCSTATUS"] = function()
    Print("=== Lightcaller Status ===")
    ProbeKnownRanks()

    healCache.dirty = true
    local hp = GetEffectiveHealingPower()
    Print(string.format("  +Damage & healing: %d   +Healing only: %d   total: %d",
          healCache.damage_and_healing, healCache.healing_only, hp))
    Print(string.format("  Healing Light mod: x%.2f   Tank factor: %.2f",
          HEALING_LIGHT_MOD, settings.TANK_OVERHEAL_FACTOR or 1.20))

    -- Known ranks
    local hlParts, flParts = {}, {}
    for r = 1, 8 do
        table.insert(hlParts, "R" .. r .. ":" .. (SpellKnown(HL_RANK_NAMES[r]) and "Y" or "n"))
        table.insert(flParts, "R" .. r .. ":" .. (SpellKnown(FLASH_RANK_NAMES[r]) and "Y" or "n"))
    end
    Print("  Holy Light known: " .. table.concat(hlParts, " "))
    Print("  Flash known:      " .. table.concat(flParts, " "))
    Print("  Holy Shock known: " .. (SpellKnown("Holy Shock") and "Y" or "n"))
    if spellBookIndex then
        local count = 0
        for _ in pairs(spellBookIndex) do count = count + 1 end
        Print("  Spellbook scan: active (" .. count .. " distinct spells indexed)")
    else
        Print("  Spellbook scan: UNAVAILABLE (GetSpellName/BOOKTYPE_SPELL missing)")
        if not spellKnownProbe then
            Print("  WARNING: no known-spell API; assuming base ranks only.")
        end
    end

    -- Seal spellbook slots + icons (diagnostics for the icon-match path)
    local sealParts = {}
    for _, seal in ipairs(SEAL_NAMES) do
        local slot = GetSpellBookSlot(seal)
        local icon = GetSpellIcon(seal)
        table.insert(sealParts, string.format("%s:slot=%s:icon=%s",
              string.sub(seal, 10, 14), slot or "-", icon and "y" or "n"))
    end
    Print("  Seals: " .. table.concat(sealParts, "  "))
    local iconSet = GetSealIconSet()
    local iconCount = 0
    for _ in pairs(iconSet) do iconCount = iconCount + 1 end
    Print("  Seal icon set: " .. iconCount .. " icons")

    Print("  Seal: " .. ((settings.SEAL_ENABLED and settings.SEAL_ENABLED ~= "") and settings.SEAL_ENABLED or "none"))
    RefreshSeal()
    Print("  Active seal buff: " .. (currentSeal or "none detected"))
    Print("  Self blessing: " .. ((settings.BLESSING_SELF and settings.BLESSING_SELF ~= "") and settings.BLESSING_SELF or "none")
          .. "   Party1 blessing: " .. ((settings.BLESSING_PARTY1 and settings.BLESSING_PARTY1 ~= "") and settings.BLESSING_PARTY1 or "off"))
    Print("  Follow: " .. ((settings.FOLLOW_ENABLED and "ON" or "OFF") .. " -> " .. (settings.FOLLOW_TARGET_UNIT or "party1")))

    -- Per-member pressure
    Print("  --- Pressure (current HP) ---")
    IterateMembers(function(uid)
        if not UnitExists(uid) then return end
        if UnitIsDeadOrGhost(uid) then return end
        local name = UnitName(uid) or uid
        local hpct = math.floor(GetHP(uid))
        local p    = ComputePressure(uid)
        Print(string.format("  %s: %d%% hp  pressure=%.2f  tank=%s",
              name, hpct, p, IsTankLike(uid) and "yes" or "no"))
    end)

    -- Sanity check: blessing keys must resolve to real spell names, and
    -- report which are learned (the UI only offers learned ones).
    local blessParts = {}
    for _, b in ipairs(BLESSING_NAMES) do
        table.insert(blessParts, b.key .. "=" .. (SpellKnown(b.spell) and "known" or "not-learned"))
    end
    Print("  Blessings: " .. table.concat(blessParts, "  "))
    Print("  Self blessing selection: '" .. (settings.BLESSING_SELF or "") .. "'")
end

SLASH_LC1 = "/lc"
SlashCmdList["LC"] = PrintUsage

-- Build the settings window now that BuildUIFrame is defined.
BuildUIFrame()
