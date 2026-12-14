--[[
    GreedMeter - Parser / Backend_Nampower
    Structured combat path when the nampower client DLL is present.

    Handles: damage, miss/avoid, healing, damage taken, dispels, hard CC apply/end,
             environmental damage, deaths.

    Interrupts stay on the chat backend (nampower has no reliable interrupt event).
    Non-damaging threat casts (Sunder, Growl, Torment, …) use AURA_CAST → AddThreatCast.

    SuperWoW GUID/pet helpers and threat remain independent of this backend.
]]

local OM = GreedMeter
local NS = GreedMeter.ParserNS
local Parser = NS.Parser

local NP = {}
NS.Backends.Nampower = NP

-- Victim states
local VICTIM_MISS = 0
local VICTIM_DODGE = 2
local VICTIM_PARRY = 3
local VICTIM_BLOCK = 5

local AA_CRIT = 128
local AA_GLANCING = 16384
local AA_CRUSHING = 32768
local SPELL_CRIT = 2

-- Match Main.lua HARD_CC_SPELLS (names). Duration = base estimate seconds.
local HARD_CC = {
    ["Sap"] = 45, ["Cheap Shot"] = 4, ["Kidney Shot"] = 4, ["Gouge"] = 4, ["Blind"] = 10,
    ["Concussion Blow"] = 5, ["Charge Stun"] = 1, ["Intercept Stun"] = 1, ["Intimidating Shout"] = 8,
    ["Polymorph"] = 50, ["Polymorph: Pig"] = 50, ["Polymorph: Turtle"] = 50, ["Impact"] = 2,
    ["Fear"] = 20, ["Howl of Terror"] = 15, ["Seduction"] = 15, ["Death Coil"] = 3, ["Pyroclasm"] = 3,
    ["Psychic Scream"] = 8, ["Blackout"] = 3,
    ["Bash"] = 3, ["Pounce"] = 3, ["Hibernate"] = 40,
    ["Hammer of Justice"] = 6, ["Repentance"] = 6,
    ["Scatter Shot"] = 4, ["Intimidation"] = 3, ["Wyvern Sting"] = 12,
    ["Freezing Trap Effect"] = 20, ["Freezing Trap"] = 20, ["Scare Beast"] = 20,
    ["War Stomp"] = 2, ["Tidal Charm"] = 3, ["Reckless Charge"] = 30, ["Shackle Undead"] = 50,
}

local PENDING_AURA_WINDOW = 2.0
-- pendingAuraCasts[targetGuid .. "|" .. spellId] = { casterGuid, time, spellName, duration }
local pendingAuraCasts = {}

local function HasBit(value, bit)
    value = tonumber(value)
    bit = tonumber(bit)
    if not value or not bit or bit == 0 then return false end
    return math.mod(math.floor(value / bit), 2) == 1
end

local function SpellName(spellId)
    spellId = tonumber(spellId)
    if not spellId then return nil end
    if type(GetSpellRecField) == "function" then
        local ok, name = pcall(GetSpellRecField, spellId, "name")
        if ok and name and name ~= "" then
            if OM.NoteSpellIcon then
                OM:NoteSpellIcon(name, spellId)
            end
            return name
        end
    end
    return "Spell " .. tostring(spellId)
end

local function CreditNampowerAbsorb(buffedUnit, amount, shieldHint)
    amount = tonumber(amount) or 0
    if amount <= 0 or not buffedUnit then return end
    if NS.H and NS.H.CreditAbsorb then
        NS.H.CreditAbsorb(buffedUnit, amount, shieldHint or "Absorb")
        return
    end
    local applicator, spell
    if NS.GetAbsorbApplicator then
        applicator, spell = NS.GetAbsorbApplicator(buffedUnit)
    end
    local src = applicator or buffedUnit
    local label = shieldHint
    if not label or label == "" or label == "Absorb" then
        label = spell or "Absorb"
    end
    if Parser.AddHealing then
        Parser:AddHealing(src, amount, label, true, buffedUnit, "hit")
    end
end

local function IsHardCCName(name)
    if not name or name == "" then return false end
    if HARD_CC[name] then return true end
    -- Rank / variant: known base name is a prefix of the combat name only
    -- (never the reverse — that matched fragments like "on" inside "Blackout").
    local k, v
    for k, v in pairs(HARD_CC) do
        if string.sub(name, 1, string.len(k)) == k then
            return true
        end
    end
    return false
end

local function HardCCDuration(name)
    if not name or name == "" then return 0 end
    if HARD_CC[name] then return HARD_CC[name] end
    local k, v
    for k, v in pairs(HARD_CC) do
        if string.sub(name, 1, string.len(k)) == k then
            return v
        end
    end
    return 0
end

local NAME_LOOKUP_UNITS = {
    "player", "pet", "target", "targettarget", "mouseover",
    "party1", "party2", "party3", "party4",
    "partypet1", "partypet2", "partypet3", "partypet4",
}

local function SafeUnitGUID(unit)
    if not unit then return nil end
    if type(GetUnitGUID) == "function" then
        local ok, g = pcall(GetUnitGUID, unit)
        if ok and type(g) == "string" and g ~= "" then
            return g
        end
    end
    if type(UnitGUID) == "function" then
        local ok, g = pcall(UnitGUID, unit)
        if ok and type(g) == "string" and g ~= "" then
            return g
        end
    end
    if UnitExists then
        local exists, g = UnitExists(unit)
        if exists and type(g) == "string" and g ~= "" and g ~= unit then
            return g
        end
    end
    return nil
end

local function GuidsEqual(a, b)
    if not a or not b then return false end
    if a == b then return true end
    return string.lower(tostring(a)) == string.lower(tostring(b))
end

local function NameFromGuid(guid)
    if not guid or guid == "" then return nil end
    if Parser.NameFromGuid then
        local n = Parser:NameFromGuid(guid)
        if n and n ~= "" then return n end
    end
    if type(GetNampowerVersion) == "function" or SUPERWOW_VERSION ~= nil then
        local ok, n = pcall(UnitName, guid)
        if ok and type(n) == "string" and n ~= "" and n ~= "Unknown" and n ~= UNKNOWNOBJECT then
            return n
        end
    end
    local my = SafeUnitGUID("player")
    if my and GuidsEqual(my, guid) then
        return UnitName("player")
    end
    local i
    for i = 1, table.getn(NAME_LOOKUP_UNITS) do
        local u = NAME_LOOKUP_UNITS[i]
        if UnitExists and UnitExists(u) then
            local g = SafeUnitGUID(u)
            if g and GuidsEqual(g, guid) then
                local n = UnitName(u)
                if n and n ~= "" then
                    return n
                end
            end
        end
    end
    if UnitInRaid and UnitInRaid("player") then
        for i = 1, 40 do
            local u = "raid" .. i
            if UnitExists(u) then
                local g = SafeUnitGUID(u)
                if g and GuidsEqual(g, guid) then
                    local n = UnitName(u)
                    if n and n ~= "" then return n end
                end
            end
            local pu = "raidpet" .. i
            if UnitExists(pu) then
                local g = SafeUnitGUID(pu)
                if g and GuidsEqual(g, guid) then
                    local n = UnitName(pu)
                    if n and n ~= "" then return n end
                end
            end
        end
    end
    return nil
end

local function CachePair(guid, name)
    if not guid or not name then return end
    if Parser.CacheGuid then
        Parser:CacheGuid(name, guid)
    end
end

-- When GUID->name fails for an outgoing hit, prefer current target only if GUID matches.
local function ResolveTargetName(targetGuid, isOutgoingSelf)
    local tgt = NameFromGuid(targetGuid)
    if tgt then return tgt end
    if not isOutgoingSelf then return nil end
    if not (UnitExists and UnitExists("target")) then return nil end
    local tname = UnitName("target")
    if not tname or tname == "" then return nil end
    if targetGuid then
        local g = SafeUnitGUID("target")
        if g and GuidsEqual(g, targetGuid) then
            CachePair(targetGuid, tname)
            return tname
        end
        -- Cannot verify GUID matches current target — do not guess
        return nil
    end
    return tname
end

-- ============================================================
-- GUID roster (CombatLedger-style): track player/party/pets by GUID
-- SuperWoW: UnitExists(unit) returns exists, guid as 2nd value.
-- ============================================================
local trackedGuids = {}       -- [guid] = true
local lastGuidRefresh = 0
local petGuidToOwner = {}     -- [petGuid] = ownerName
local guidToUnitName = {}     -- [guid] = unit name (pet or player)
local guardianOwnerCache = {} -- persistent across 10s RefreshTrackedGuids wipes
local guardianCacheCount = 0
local MAX_GUARDIAN_CACHE = 300

local function NormGuid(g)
    if not g then return nil end
    g = string.lower(tostring(g))
    local _, _, rest = string.find(g, "^0x(.+)$")
    if rest then return rest end
    return g
end

local function CacheGuardianOwner(guid, ownerName)
    if not guid or not ownerName or ownerName == "" then return end
    local key = NormGuid(guid)
    if not guardianOwnerCache[guid] then
        if guardianCacheCount >= MAX_GUARDIAN_CACHE then
            guardianOwnerCache = {}
            guardianCacheCount = 0
        end
        guardianCacheCount = guardianCacheCount + 1
    end
    guardianOwnerCache[guid] = ownerName
    if key then guardianOwnerCache[key] = ownerName end
end

local function GetUnitGuid(unit)
    if not unit then return nil end
    if type(GetUnitGUID) == "function" then
        local ok, g = pcall(GetUnitGUID, unit)
        if ok and g and g ~= "" then return g end
    end
    if type(UnitGUID) == "function" then
        local ok, g = pcall(UnitGUID, unit)
        if ok and g and g ~= "" then return g end
    end
    -- SuperWoW / OctoWoW: second return of UnitExists is the GUID
    if UnitExists then
        local exists, g = UnitExists(unit)
        if exists and type(g) == "string" and string.len(g) > 4 then
            return g
        end
    end
    return nil
end

local function RegisterGuid(guid, name, ownerName)
    if not guid then return end
    local key = NormGuid(guid)
    if not key then return end
    trackedGuids[key] = true
    trackedGuids[guid] = true -- also raw form from events
    if name and name ~= "" then
        guidToUnitName[key] = name
        guidToUnitName[guid] = name
        CachePair(guid, name)
    end
    if ownerName and ownerName ~= "" then
        petGuidToOwner[key] = ownerName
        petGuidToOwner[guid] = ownerName
        CacheGuardianOwner(guid, ownerName)
        if name and name ~= "" then
            local generic = name == "Pet" or name == "Bear" or name == "Wolf" or name == "Cat"
                or name == "Imp" or name == "Voidwalker" or name == "Succubus" or name == "Felhunter"
            if not generic then
                OM.heuristicPets = OM.heuristicPets or {}
                OM.heuristicPets[name] = ownerName
            end
        end
    end
end

local function WipeTable(t)
    local k
    for k in pairs(t) do
        t[k] = nil
    end
end

local function RefreshTrackedGuids()
    WipeTable(trackedGuids)
    WipeTable(petGuidToOwner)
    WipeTable(guidToUnitName)
    lastGuidRefresh = GetTime()

    local function add(unit, ownerUnit)
        if not UnitExists or not UnitExists(unit) then return end
        local guid = GetUnitGuid(unit)
        local name = UnitName(unit)
        local ownerName = nil
        if ownerUnit and UnitExists(ownerUnit) then
            ownerName = UnitName(ownerUnit)
        end
        RegisterGuid(guid, name, ownerName)
    end

    add("player", nil)
    add("pet", "player")

    local i
    if GetNumRaidMembers and GetNumRaidMembers() > 0 then
        for i = 1, 40 do
            add("raid" .. i, nil)
            add("raidpet" .. i, "raid" .. i)
            -- Some clients use raidNpet form
            add("raid" .. i .. "pet", "raid" .. i)
        end
    else
        for i = 1, 4 do
            add("party" .. i, nil)
            add("partypet" .. i, "party" .. i)
        end
    end
end

local function IsTrackedGuid(guid)
    if not guid then return false end
    if trackedGuids[guid] then return true end
    local n = NormGuid(guid)
    if n and trackedGuids[n] then return true end
    if guardianOwnerCache[guid] or (n and guardianOwnerCache[n]) then return true end
    return false
end

local function OwnerNameForGuid(guid)
    if not guid then return nil end
    local n = NormGuid(guid)
    return petGuidToOwner[guid] or (n and petGuidToOwner[n])
        or guardianOwnerCache[guid] or (n and guardianOwnerCache[n])
end

local function NameFromGuidOrPet(guid)
    if not guid then return nil end
    local n = NameFromGuid(guid)
    if n then return n end
    n = guidToUnitName[guid] or guidToUnitName[NormGuid(guid)]
    if n then return n end
    -- Live pet match
    if UnitExists and UnitExists("pet") then
        local pg = GetUnitGuid("pet")
        if pg and (pg == guid or NormGuid(pg) == NormGuid(guid)) then
            local pname = UnitName("pet")
            if pname then
                RegisterGuid(guid, pname, UnitName("player"))
                return pname
            end
        end
    end
    return nil
end

local function IsTrackedOwnerName(owner)
    if not owner or owner == "" then return false end
    if OM.players and OM.players[owner] then return true end
    if owner == UnitName("player") then return true end
    return false
end

local function IsNonZeroGuid(g)
    return type(g) == "string" and g ~= "" and g ~= "0x0000000000000000"
end

local function ResolveOwnerNameByGuid(oguid)
    if not IsNonZeroGuid(oguid) then return nil end
    local oname = NameFromGuidOrPet(oguid)
    if oname and oname ~= "" and oname ~= "Unknown" and oname ~= UNKNOWNOBJECT then
        return oname
    end
    if type(UnitNameFromGUID) == "function" then
        local ok, n = pcall(UnitNameFromGUID, oguid)
        if ok and n and n ~= "" and n ~= "Unknown" and n ~= UNKNOWNOBJECT then
            return n
        end
    end
    return nil
end

local OWNER_UNIT_FIELDS = { "summonedBy", "createdBy", "charmedBy" }

local function ResolveGuidOwner(guid)
    if not guid or guid == "" then return nil end
    local cached = OwnerNameForGuid(guid)
    if cached and cached ~= "" then return cached end

    -- Shared CombatHub v1.1.1+ owner cache (O(1) when available)
    if CombatHub and type(CombatHub.GetOwnerGUID) == "function" then
        local oguid = CombatHub:GetOwnerGUID(guid)
        if oguid and oguid ~= "" then
            local oname = (CombatHub.ResolveUnitName and CombatHub:ResolveUnitName(oguid)) or NameFromGuidOrPet(oguid)
            if oname and oname ~= "" and oname ~= "Unknown" then
                return oname
            end
        end
    end

    local guidStr = tostring(guid)
    -- SuperWoW: UnitName("<guid>owner")
    if type(UnitName) == "function" then
        local ok, oname = pcall(UnitName, guidStr .. "owner")
        if ok and oname and oname ~= "" and oname ~= "Unknown" and oname ~= UNKNOWNOBJECT then
            return oname
        end
    end
    -- Nampower: GetUnitGUID("<guid>owner")
    if type(GetUnitGUID) == "function" then
        local ok, oguid = pcall(GetUnitGUID, guidStr .. "owner")
        if ok then
            local oname = ResolveOwnerNameByGuid(oguid)
            if oname then return oname end
        end
    end
    -- Nampower: GetUnitField(guid, field) -> check summonedBy, createdBy, charmedBy individually
    -- (Avoids GetUnitData full-table copy and never short-circuits on "0x0000000000000000")
    if type(GetUnitField) == "function" then
        local i
        for i = 1, 3 do
            local ok, oguid = pcall(GetUnitField, guid, OWNER_UNIT_FIELDS[i])
            if ok and IsNonZeroGuid(oguid) then
                local oname = ResolveOwnerNameByGuid(oguid)
                if oname then return oname end
            end
        end
    elseif type(GetUnitData) == "function" then
        local ok, data = pcall(GetUnitData, guid)
        if ok and type(data) == "table" then
            local oguid = (IsNonZeroGuid(data.summonedBy) and data.summonedBy)
                or (IsNonZeroGuid(data.createdBy) and data.createdBy)
                or (IsNonZeroGuid(data.charmedBy) and data.charmedBy)
            if oguid then
                local oname = ResolveOwnerNameByGuid(oguid)
                if oname then return oname end
            end
        end
    end
    return nil
end

-- Resolve event attacker to a name suitable for AddDamage (pet name if pet,
-- so isPet + ResolveSource still run). Refresh GUID roster every event is cheap enough.
local function ResolveAttacker(guid, isSelf)
    local now = GetTime()
    if (not next(trackedGuids)) or (now - (lastGuidRefresh or 0)) > 10.0 then
        RefreshTrackedGuids()
    elseif UnitExists and UnitExists("pet") and not next(petGuidToOwner) then
        RefreshTrackedGuids()
    end
    if isSelf and (not guid or guid == "") then
        return UnitName("player")
    end
    local name = NameFromGuidOrPet(guid)
    local owner = ResolveGuidOwner(guid)

    if owner and IsTrackedOwnerName(owner) then
        if name and OM.IsTotemName and OM:IsTotemName(name) then
            if OM.SetPetOwner then OM:SetPetOwner(name, owner) end
            RegisterGuid(guid, name, owner)
            return name
        end
        local petLabel = guidToUnitName[guid] or guidToUnitName[NormGuid(guid)] or name
        if (not petLabel or petLabel == owner) and type(UnitName) == "function" and guid then
            local okn, n2 = pcall(UnitName, guid)
            if okn and n2 and n2 ~= "" and n2 ~= "Unknown" then
                petLabel = n2
            end
        end
        if not petLabel or petLabel == "" or petLabel == owner then
            petLabel = "Pet"
            if UnitExists and UnitExists("pet") and owner == UnitName("player") then
                petLabel = UnitName("pet") or "Pet"
            end
        end
        RegisterGuid(guid, petLabel, owner)
        -- Return "PetName (Owner)" so AddDamage marks isPet=true and NormalizeName
        -- resolves to the exact owner even for temporary item/spell guardians.
        if not string.find(petLabel, " %(.+%)$") then
            return petLabel .. " (" .. owner .. ")"
        end
        return petLabel
    end

    if name then return name end
    if isSelf then return UnitName("player") end
    return nil
end

local function IsTrackedName(name)
    if not name then return false end
    if OM.players and OM.players[name] then return true end
    if name == UnitName("player") then return true end
    local _, _, _, owner = string.find(name, "^(.+) %((.+)%)$")
    if owner and IsTrackedOwnerName(owner) then return true end
    if OM.ResolvePetOwner and OM:ResolvePetOwner(name) then return true end
    if OM.GetPetOwner and OM:GetPetOwner(name) then return true end
    if OM.heuristicPets and OM.heuristicPets[name] then return true end
    if UnitExists and UnitExists("pet") and UnitName("pet") == name then return true end
    return false
end

local function IsTrackedAttacker(guid, name)
    if IsTrackedGuid(guid) then return true end
    if IsTrackedName(name) then return true end
    return false
end

local function PrunePendingAuras(now)
    local k, v
    for k, v in pairs(pendingAuraCasts) do
        if not v.time or (now - v.time) > PENDING_AURA_WINDOW then
            pendingAuraCasts[k] = nil
        end
    end
end

-- ---------- combat handlers ----------

local function OnAutoAttack(isSelf)
    local attackerGuid, targetGuid = arg1, arg2
    local totalDamage = tonumber(arg3) or 0
    local hitInfo = tonumber(arg4) or 0
    local victimState = tonumber(arg5)
    -- arg6 subDamageCount, arg7 blockedAmount, arg8 totalAbsorb, arg9 totalResist
    local blockedAmount = tonumber(arg7) or 0
    local totalAbsorb = tonumber(arg8) or 0
    local totalResist = tonumber(arg9) or 0

    local src = ResolveAttacker(attackerGuid, isSelf)
    local tgt = ResolveTargetName(targetGuid, isSelf and true or false)
    if src and attackerGuid then CachePair(attackerGuid, src) end
    if tgt and targetGuid then CachePair(targetGuid, tgt) end

    local srcTracked = IsTrackedAttacker(attackerGuid, src)
    local tgtTracked = IsTrackedName(tgt)

    if totalAbsorb > 0 and tgt then
        CreditNampowerAbsorb(tgt, totalAbsorb, "Absorb")
    end

    if totalDamage > 0 then
        local hitType = "hit"
        if HasBit(hitInfo, AA_CRIT) then
            hitType = "crit"
        elseif HasBit(hitInfo, AA_GLANCING) then
            hitType = "glance"
        elseif HasBit(hitInfo, AA_CRUSHING) then
            hitType = "crush"
        end
        local partial = (victimState == VICTIM_BLOCK or blockedAmount > 0 or totalResist > 0) and true or false
        if srcTracked then
            Parser:AddDamage(src, totalDamage, "Auto Attack", tgt, hitType, partial, false)
        end
        if tgtTracked then
            Parser:AddDamageTaken(tgt, totalDamage, src or "Unknown", "Auto Attack", hitType, partial, false)
        end
    elseif totalAbsorb == 0 and totalResist == 0
        and victimState ~= 6 and victimState ~= 7 and victimState ~= 8 then
        local avoid = nil
        if victimState == VICTIM_DODGE then
            avoid = "dodge"
        elseif victimState == VICTIM_PARRY then
            avoid = "parry"
        elseif victimState == VICTIM_BLOCK then
            avoid = "block"
        elseif victimState == VICTIM_MISS or victimState == nil then
            avoid = "miss"
        end
        if avoid then
            if srcTracked then
                Parser:AddMiss(src, "Auto Attack", tgt, avoid)
            end
            if tgtTracked then
                Parser:AddTakenAvoid(tgt, "Auto Attack", src or "Unknown", avoid)
            end
        end
    end
end

local function OnSpellDamage(isSelf)
    local targetGuid, casterGuid = arg1, arg2
    local spellId, amount = arg3, tonumber(arg4) or 0
    local mitigation, hitInfo = arg5, tonumber(arg6) or 0
    -- arg7 = spellSchool, arg8 = effectAuraStr "effect1,effect2,effect3,auraType"
    local effectAuraStr = arg8

    local src = ResolveAttacker(casterGuid, isSelf)
    local tgt = ResolveTargetName(targetGuid, isSelf and true or false)
    if src and casterGuid then CachePair(casterGuid, src) end
    if tgt and targetGuid then CachePair(targetGuid, tgt) end

    local spell = SpellName(spellId) or "Unknown"
    local hitType = "hit"
    if HasBit(hitInfo, SPELL_CRIT) then hitType = "crit" end

    local partial = false
    local absorbAmt = 0
    if mitigation and type(mitigation) == "string" then
        local _, _, ab, bl, rs = string.find(mitigation, "(%d+),(%d+),(%d+)")
        absorbAmt = tonumber(ab) or 0
        if ab and ((tonumber(bl) or 0) > 0 or (tonumber(rs) or 0) > 0) then
            partial = true
        end
    end
    if absorbAmt > 0 and tgt then
        CreditNampowerAbsorb(tgt, absorbAmt, "Absorb")
    end

    -- DoT tick vs upfront hit (CombatLedger-style):
    -- effectAuraStr is "effect1,effect2,effect3[,auraType]".
    -- Upfront Immolate/Rake hits have 3 fields; ticks add auraType as a 4th field.
    -- Only the 4th field identifies periodic (never treat a 3-field effect code as a DoT).
    -- SPELL_AURA_PERIODIC_DAMAGE=3, PERIODIC_LEECH=53, PERIODIC_DAMAGE_PERCENT=89
    local isPeriodic = false
    if effectAuraStr and type(effectAuraStr) == "string" and effectAuraStr ~= "" then
        local _, _, f4 = string.find(effectAuraStr, "^[^,]*,[^,]*,[^,]*,([^,]*)")
        if f4 then
            local aura = tonumber(f4)
            if aura == 3 or aura == 53 or aura == 89 then
                isPeriodic = true
            end
        end
    end
    -- Siphon Life etc. always tick-shaped when no aura type is present
    if not isPeriodic and spellId then
        local sid = tonumber(spellId)
        if sid == 18881 then
            isPeriodic = true
        end
    end

    if amount > 0 then
        if IsTrackedAttacker(casterGuid, src) then
            Parser:AddDamage(src, amount, spell, tgt, hitType, partial, isPeriodic)
        end
        if IsTrackedName(tgt) then
            Parser:AddDamageTaken(tgt, amount, src or "Unknown", spell, hitType, partial, isPeriodic)
        end
    end
end

local function OnSpellMiss(isSelf)
    -- Nampower SPELL_MISS_*: arg1=casterGuid, arg2=targetGuid, arg3=spellId, arg4=missInfo
    -- (Documented opposite of SPELL_DAMAGE_EVENT which is target, caster.)
    local casterGuid, targetGuid, spellId, missType = arg1, arg2, arg3, arg4
    local src = ResolveAttacker(casterGuid, isSelf)
    -- isSelf here means player is the caster (outgoing miss), not the target
    local tgt = ResolveTargetName(targetGuid, isSelf and true or false)
    if src then CachePair(casterGuid, src) end
    if tgt and targetGuid then CachePair(targetGuid, tgt) end

    local spell = SpellName(spellId) or "Unknown"
    -- Nampower SpellMissInfo enum:
    -- 1=Miss, 2=Resist, 3=Dodge, 4=Parry, 5=Block, 6=Evade, 7=Immune, 8=Immune2, 9=Deflect, 10=Absorb, 11=Reflect
    local missNum = tonumber(missType)
    local avoid = "miss"
    local lower = string.lower(tostring(missType or ""))
    if missNum == 2 or string.find(lower, "resist", 1, true) then
        if IsTrackedAttacker(casterGuid, src) then
            Parser:AddResist(src, spell, tgt)
        end
        return
    elseif missNum == 10 or string.find(lower, "absorb", 1, true) then
        -- Full absorb: amount lives on SPELL_DAMAGE mitigation when present;
        -- this miss-type is only a fallback signal with no amount.
        return
    elseif missNum == 3 or string.find(lower, "dodge", 1, true) then
        avoid = "dodge"
    elseif missNum == 4 or string.find(lower, "parry", 1, true) then
        avoid = "parry"
    elseif missNum == 5 or string.find(lower, "block", 1, true) then
        avoid = "block"
    end

    if IsTrackedAttacker(casterGuid, src) then
        Parser:AddMiss(src, spell, tgt, avoid)
    end
    if IsTrackedName(tgt) then
        Parser:AddTakenAvoid(tgt, spell, src or "Unknown", avoid)
    end
end

local function OnSpellHeal(isSelf)
    local targetGuid, casterGuid = arg1, arg2
    local spellId, amount = arg3, tonumber(arg4) or 0
    local critFlag = arg5
    local src = ResolveAttacker(casterGuid, isSelf)
    local tgt = NameFromGuidOrPet(targetGuid)
    if src and casterGuid then CachePair(casterGuid, src) end
    if tgt and targetGuid then CachePair(targetGuid, tgt) end
    if amount <= 0 or not IsTrackedAttacker(casterGuid, src) then return end
    local spell = SpellName(spellId) or "Unknown"
    local hitType = "hit"
    if critFlag == 1 or critFlag == "1" or critFlag == true then hitType = "crit" end
    Parser:AddHealing(src, amount, spell, false, tgt, hitType)
end

local function OnDispel()
    local casterGuid, targetGuid, spellId = arg1, arg2, arg3
    local src = NameFromGuid(casterGuid)
    local tgt = NameFromGuid(targetGuid)
    if src then CachePair(casterGuid, src) end
    if tgt then CachePair(targetGuid, tgt) end
    if not src or not IsTrackedName(src) then return end
    local spell = SpellName(spellId) or "Dispel"
    Parser:AddDispel(src, spell, tgt)
end

local recentThreatCast = {}
local recentThreatCastPrune = 0

local function ShouldCountThreatCast(casterKey, spellId, targetGuid)
    local now = GetTime()
    if (now - recentThreatCastPrune) > 5.0 then
        recentThreatCastPrune = now
        local k, ts
        for k, ts in pairs(recentThreatCast) do
            if (now - ts) > 1.0 then
                recentThreatCast[k] = nil
            end
        end
    end
    local key = tostring(casterKey or "") .. "|" .. tostring(spellId or "") .. "|" .. tostring(targetGuid or "")
    local prev = recentThreatCast[key]
    if prev and (now - prev) < 0.05 then
        return false
    end
    recentThreatCast[key] = now
    return true
end

-- AURA_CAST: spellId, casterGuid, targetGuid [, effect, ...]
-- Used for hard-CC correlation and for non-damaging threat apps (Sunder,
-- Growl, Torment, Demo Shout, …) so estimates work without falling back
-- to chat while Nampower owns combat.
local function OnAuraCast()
    local spellId, casterGuid, targetGuid = arg1, arg2, arg3
    spellId = tonumber(spellId)
    if not spellId then return end
    local name = SpellName(spellId)
    if not name or name == "" then return end

    local src = nil
    if casterGuid then
        src = ResolveAttacker(casterGuid, false)
        if src then CachePair(casterGuid, src) end
    end

    -- Absorb shields: remember caster so later absorbed damage can be credited
    if name and NS.IsAbsorbShield and NS.IsAbsorbShield(name) then
        local tgtName = nil
        if targetGuid then
            tgtName = NameFromGuid(targetGuid)
            if tgtName then CachePair(targetGuid, tgtName) end
        end
        if src and tgtName then
            if NS.NoteRecentAbsorbCaster then
                NS.NoteRecentAbsorbCaster(name, src, tgtName)
            end
            if NS.SetAbsorbAura then
                NS.SetAbsorbAura(tgtName, name, src)
            end
        end
    end

    -- Flat threat casts: pet Growl / VW Torment / player Sunder, etc.
    -- AddThreatCast resolves pets → owner and filters to known abilities.
    if src and Parser.AddThreatCast and ShouldCountThreatCast(casterGuid or src, spellId, targetGuid) then
        Parser:AddThreatCast(src, name)
    end

    -- Hard CC path (unchanged)
    if not IsHardCCName(name) then return end

    local now = GetTime()
    PrunePendingAuras(now)
    local key = tostring(targetGuid or "") .. "|" .. tostring(spellId)
    pendingAuraCasts[key] = {
        casterGuid = casterGuid,
        time = now,
        spellName = name,
        duration = HardCCDuration(name),
    }
end

-- BUFF_ADDED / BUFF_REMOVED: guid, luaSlot, spellId, stackCount, auraLevel, auraSlot, state
-- state: 0=added, 1=removed, 2=stack/modified. Skip state == 2 for add/remove transitions.
-- No caster on these events. Pair with AURA_CAST (caster+target) when possible.
local function OnBuffAdded()
    if tonumber(arg7) == 2 then return end
    local guid, spellId = arg1, tonumber(arg3)
    if not guid or not spellId then return end
    local name = SpellName(spellId)
    if not name or not NS.IsAbsorbShield or not NS.IsAbsorbShield(name) then return end
    local tgt = NameFromGuid(guid)
    if tgt then CachePair(guid, tgt) end
    if not tgt then return end
    local applicator = nil
    if NS.GetRecentAbsorbCaster then
        applicator = NS.GetRecentAbsorbCaster(name)
    end
    if NS.GetAbsorbApplicator and not applicator then
        local app = NS.GetAbsorbApplicator(tgt)
        applicator = app
    end
    applicator = applicator or tgt
    if NS.SetAbsorbAura then
        NS.SetAbsorbAura(tgt, name, applicator)
    end
    if NS.NoteRecentAbsorbCaster then
        NS.NoteRecentAbsorbCaster(name, applicator, tgt)
    end
end

local function OnBuffRemoved()
    if tonumber(arg7) == 2 then return end
    local guid, spellId = arg1, tonumber(arg3)
    if not guid or not spellId then return end
    local name = SpellName(spellId)
    if not name or not NS.IsAbsorbShield or not NS.IsAbsorbShield(name) then return end
    local tgt = NameFromGuid(guid)
    if tgt and NS.ClearAbsorbAura then
        NS.ClearAbsorbAura(tgt, name)
    end
end

-- DEBUFF_ADDED: guid, luaSlot, spellId, stackCount, auraLevel, auraSlot, state
local function OnDebuffAdded()
    if tonumber(arg7) == 2 then return end
    local guid, spellId = arg1, tonumber(arg3)
    if not guid or not spellId then return end
    local name = SpellName(spellId)
    if not IsHardCCName(name) then return end

    local now = GetTime()
    PrunePendingAuras(now)
    local key = tostring(guid) .. "|" .. tostring(spellId)
    local pending = pendingAuraCasts[key]
    -- Also try match by spellId only if unique enough (AOE CC)
    if not pending then
        local k, v
        for k, v in pairs(pendingAuraCasts) do
            if v.spellName and name and (v.spellName == name or string.find(name, v.spellName, 1, true)) then
                if v.time and (now - v.time) <= PENDING_AURA_WINDOW then
                    pending = v
                    pendingAuraCasts[k] = nil
                    break
                end
            end
        end
    else
        pendingAuraCasts[key] = nil
    end

    local targetName = NameFromGuid(guid)
    if not targetName then return end
    CachePair(guid, targetName)

    -- Only track enemy CC (AddEnemyCC ignores group members)
    local dur = HardCCDuration(name)
    if pending and pending.duration and pending.duration > 0 then
        dur = pending.duration
    end
    Parser:AddEnemyCC(name, targetName, dur)
end

-- DEBUFF_REMOVED: guid, luaSlot, spellId, stackCount, auraLevel, auraSlot, state
local function OnDebuffRemoved()
    if tonumber(arg7) == 2 then return end
    local guid, spellId = arg1, tonumber(arg3)
    if not guid or not spellId then return end
    local name = SpellName(spellId)
    if not IsHardCCName(name) then return end
    local targetName = NameFromGuid(guid)
    if targetName and Parser.FinishCC then
        Parser:FinishCC(targetName, name)
    end
end

local function OnUnitDied()
    local guid = arg1
    local name = NameFromGuid(guid) or arg2
    if name and IsTrackedName(name) then
        local lastHit = NS.state and NS.state.lastHitOn and NS.state.lastHitOn[name] or nil
        Parser:AddDeath(name, lastHit)
    end
end

local ENV_DMG_NAMES = {
    [0] = "Exhausted",
    [1] = "Drowning",
    [2] = "Fall",
    [3] = "Lava",
    [4] = "Slime",
    [5] = "Fire",
    [6] = "FallToVoid",
}

local SCHOOL_NAMES = {
    [0] = "Physical",
    [1] = "Holy",
    [2] = "Fire",
    [3] = "Nature",
    [4] = "Frost",
    [5] = "Shadow",
    [6] = "Arcane",
}

local function OnEnvironmental(isSelf)
    local unitGuid, dmgType, damage = arg1, tonumber(arg2), tonumber(arg3) or 0
    local absorb = tonumber(arg4) or 0
    local name = NameFromGuidOrPet(unitGuid)
    if isSelf and not name then name = UnitName("player") end
    if not name or not IsTrackedName(name) then return end
    if absorb > 0 then
        CreditNampowerAbsorb(name, absorb, "Absorb")
    end
    if damage <= 0 then return end
    local label = (dmgType and ENV_DMG_NAMES[dmgType]) or tostring(arg2 or "Environmental")
    Parser:AddDamageTaken(name, damage, "Environment", label, "hit")
end

local function OnDamageShield(isSelf)
    local unitGuid, targetGuid = arg1, arg2
    local damage = tonumber(arg3) or 0
    local school = tonumber(arg4)
    if damage <= 0 then return end
    local src = ResolveAttacker(unitGuid, isSelf)
    local tgt = ResolveTargetName(targetGuid, isSelf and true or false)
    if src and unitGuid then CachePair(unitGuid, src) end
    if tgt and targetGuid then CachePair(targetGuid, tgt) end
    local schoolName = school and SCHOOL_NAMES[school]
    local label = schoolName and ("Damage Shield (" .. schoolName .. ")") or "Damage Shield"
    if IsTrackedAttacker(unitGuid, src) then
        Parser:AddDamage(src, damage, label, tgt, "hit")
    end
    if IsTrackedName(tgt) then
        Parser:AddDamageTaken(tgt, damage, src or "Unknown", label, "hit")
    end
end

-- ---------- enable / detect ----------

local CVARS = {
    "NP_EnableAutoAttackEvents",
    "NP_EnableSpellHealEvents",
    "NP_EnableSpellEnergizeEvents",
    "NP_EnableAuraCastEvents",
    "NP_EnableSpellStartEvents",
    "NP_EnableSpellGoEvents",
}

function NP.Available()
    if type(GetNampowerVersion) == "function" then return true end
    if type(WriteCustomFile) == "function" then return true end
    if type(GetSpellRecField) == "function" then return true end
    if type(GetUnitData) == "function" then return true end
    return false
end

function NP.Enable()
    local i
    for i = 1, table.getn(CVARS) do
        pcall(SetCVar, CVARS[i], "1")
    end

    pendingAuraCasts = {}
    if RefreshTrackedGuids then RefreshTrackedGuids() end

    local f = NP.frame
    if not f then
        f = CreateFrame("Frame", "GreedMeterNampowerFrame")
        NP.frame = f
    end

    f:UnregisterAllEvents()
    -- Damage / miss / heal
    f:RegisterEvent("AUTO_ATTACK_SELF")
    f:RegisterEvent("AUTO_ATTACK_OTHER")
    f:RegisterEvent("SPELL_DAMAGE_EVENT_SELF")
    f:RegisterEvent("SPELL_DAMAGE_EVENT_OTHER")
    f:RegisterEvent("SPELL_MISS_SELF")
    f:RegisterEvent("SPELL_MISS_OTHER")
    -- BY_* only: ON_SELF also fires for the same heal and would double-count
    f:RegisterEvent("SPELL_HEAL_BY_SELF")
    f:RegisterEvent("SPELL_HEAL_BY_OTHER")
    -- Dispel
    f:RegisterEvent("SPELL_DISPEL_BY_SELF")
    f:RegisterEvent("SPELL_DISPEL_BY_OTHER")
    -- CC (aura correlation)
    f:RegisterEvent("AURA_CAST_ON_SELF")
    f:RegisterEvent("AURA_CAST_ON_OTHER")
    f:RegisterEvent("BUFF_ADDED_SELF")
    f:RegisterEvent("BUFF_ADDED_OTHER")
    f:RegisterEvent("BUFF_REMOVED_SELF")
    f:RegisterEvent("BUFF_REMOVED_OTHER")
    f:RegisterEvent("DEBUFF_ADDED_SELF")
    f:RegisterEvent("DEBUFF_ADDED_OTHER")
    f:RegisterEvent("DEBUFF_REMOVED_SELF")
    f:RegisterEvent("DEBUFF_REMOVED_OTHER")
    -- Misc
    f:RegisterEvent("DAMAGE_SHIELD_SELF")
    f:RegisterEvent("DAMAGE_SHIELD_OTHER")
    f:RegisterEvent("ENVIRONMENTAL_DMG_SELF")
    f:RegisterEvent("ENVIRONMENTAL_DMG_OTHER")
    f:RegisterEvent("UNIT_DIED")
    f:RegisterEvent("UNIT_PET")
    f:RegisterEvent("PLAYER_ENTERING_WORLD")
    f:RegisterEvent("PARTY_MEMBERS_CHANGED")
    f:RegisterEvent("RAID_ROSTER_UPDATE")

    f:SetScript("OnEvent", function()
        local ev = event
        if ev == "AUTO_ATTACK_SELF" then
            OnAutoAttack(true)
        elseif ev == "AUTO_ATTACK_OTHER" then
            OnAutoAttack(false)
        elseif ev == "SPELL_DAMAGE_EVENT_SELF" then
            OnSpellDamage(true)
        elseif ev == "SPELL_DAMAGE_EVENT_OTHER" then
            OnSpellDamage(false)
        elseif ev == "SPELL_MISS_SELF" then
            OnSpellMiss(true)
        elseif ev == "SPELL_MISS_OTHER" then
            OnSpellMiss(false)
        elseif ev == "SPELL_HEAL_BY_SELF" then
            OnSpellHeal(true)
        elseif ev == "SPELL_HEAL_BY_OTHER" then
            OnSpellHeal(false)
        elseif ev == "DAMAGE_SHIELD_SELF" then
            OnDamageShield(true)
        elseif ev == "DAMAGE_SHIELD_OTHER" then
            OnDamageShield(false)
        elseif ev == "SPELL_DISPEL_BY_SELF" or ev == "SPELL_DISPEL_BY_OTHER" then
            OnDispel()
        elseif ev == "AURA_CAST_ON_SELF" or ev == "AURA_CAST_ON_OTHER" then
            OnAuraCast()
        elseif ev == "BUFF_ADDED_SELF" or ev == "BUFF_ADDED_OTHER" then
            OnBuffAdded()
        elseif ev == "BUFF_REMOVED_SELF" or ev == "BUFF_REMOVED_OTHER" then
            OnBuffRemoved()
        elseif ev == "DEBUFF_ADDED_SELF" or ev == "DEBUFF_ADDED_OTHER" then
            OnDebuffAdded()
        elseif ev == "DEBUFF_REMOVED_SELF" or ev == "DEBUFF_REMOVED_OTHER" then
            OnDebuffRemoved()
        elseif ev == "ENVIRONMENTAL_DMG_SELF" then
            OnEnvironmental(true)
        elseif ev == "ENVIRONMENTAL_DMG_OTHER" then
            OnEnvironmental(false)
        elseif ev == "UNIT_DIED" then
            OnUnitDied()
        elseif ev == "UNIT_PET" or ev == "PLAYER_ENTERING_WORLD"
            or ev == "PARTY_MEMBERS_CHANGED" or ev == "RAID_ROSTER_UPDATE" then
            RefreshTrackedGuids()
        end
    end)

    NS.useNampowerCombat = true
    NS.useNampowerDispel = true
    NS.useNampowerCC = true
    NS.combatBackend = "nampower"
    return true
end

function NP.Disable()
    if NP.frame then
        NP.frame:UnregisterAllEvents()
        NP.frame:SetScript("OnEvent", nil)
    end
    NS.useNampowerCombat = false
    NS.useNampowerDispel = false
    NS.useNampowerCC = false
    pendingAuraCasts = {}
end
