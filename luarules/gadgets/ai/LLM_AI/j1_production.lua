-- J1 Production — Factory Build Queue
-- Manages factory build queues. Polls J2/J3/J4 for current needs each factory idle cycle.
-- Discovers combat unit archetypes from factory build options (raider, riot, skirm, etc.).
-- Uses per-factory pending tracking to avoid queue stacking (STGO is async, factory
-- orders always append, so we must track our own state).

J1Production = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID

-- Archetype categories that count as combat (used in BuildUnit resolution)
local COMBAT_ARCHETYPES = {
	raider = true, riot = true, skirm = true, assault = true, aa = true,
}

-- When the requested archetype isn't available, try the fallback
local ARCHETYPE_FALLBACK = {
	assault = "riot",     -- both tanky brawlers
	riot    = "raider",   -- edge case
	skirm   = "riot",     -- next-best general purpose
	raider  = "riot",     -- edge case, should always exist
	aa      = "skirm",    -- long range is next-best vs air
}

function J1Production:Name()
	return "J1Production"
end

function J1Production:internalName()
	return "j1"
end

function J1Production:Init()
	self.factories = {}       -- {[factoryId] = {defId, scoutDefId, combatDefId, combatUnits, constructorDefId, pending}}
	self.totalProduced = 0
	self.scoutDefId = nil     -- best scout unit discovered (shared across factories)
	self.combatDefId = nil    -- best combat unit discovered
	self.constructorDefId = nil -- best constructor unit discovered
	self.pendingBuilds = { scout = 0, constructor = 0, t2_constructor = 0 }  -- in-production counts
	self.unitToFactory = {}   -- {[unitId] = factoryId} maps in-construction units to their factory

	self.ai:Log("j1_init", {})
end

------------------------------------------------------------------------
-- Public API
------------------------------------------------------------------------

function J1Production:GetScoutDefId()
	return self.scoutDefId
end

function J1Production:GetCombatDefId()
	return self.combatDefId
end

function J1Production:GetConstructorDefId()
	return self.constructorDefId
end

function J1Production:GetPendingCount(category)
	return self.pendingBuilds[category] or 0
end

------------------------------------------------------------------------
-- Factory Analysis
------------------------------------------------------------------------

function J1Production:AnalyzeFactory(factoryId, factoryDefId)
	local buildOptions = UnitDefs[factoryDefId].buildOptions
	if not buildOptions then return end

	local bestScoutDefId = nil
	local bestScoutCost = math.huge
	local bestConDefId = nil
	local bestConCost = math.huge

	-- Combat units by archetype: {[archetype] = defId}, keep cheapest per archetype
	local combatUnits = {}
	local combatUnitCosts = {}  -- track cost to pick cheapest

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def and def.speed and def.speed > 0 then
			-- Scout candidate: cheapest mobile unit with decent speed
			if def.metalCost and def.speed > 2.0 and def.metalCost < bestScoutCost then
				bestScoutCost = def.metalCost
				bestScoutDefId = optDefId
			end

			-- Combat candidate: classify by archetype using J2
			if def.weapons and #def.weapons > 0 and def.metalCost then
				local archetype = self.ai.j2 and self.ai.j2:ClassifyUnit(optDefId)
				if archetype and COMBAT_ARCHETYPES[archetype] then
					local existingCost = combatUnitCosts[archetype]
					if not existingCost or def.metalCost < existingCost then
						combatUnits[archetype] = optDefId
						combatUnitCosts[archetype] = def.metalCost
					end
				end
			end

			-- Constructor candidate: cheapest mobile builder (no weapons)
			if def.isBuilder and (not def.weapons or #def.weapons == 0)
				and def.metalCost and def.metalCost < bestConCost then
				bestConCost = def.metalCost
				bestConDefId = optDefId
			end
		end
	end

	-- Default combat unit is the raider (cheap, fast, good for map control)
	local defaultCombatDefId = combatUnits.raider

	local factoryDef = UnitDefs[factoryDefId]
	local techLevel = tonumber(factoryDef.customParams and factoryDef.customParams.techlevel) or 1

	self.factories[factoryId] = {
		defId = factoryDefId,
		techLevel = techLevel,
		scoutDefId = bestScoutDefId,
		combatDefId = defaultCombatDefId,
		combatUnits = combatUnits,  -- {[archetype] = defId}
		constructorDefId = bestConDefId,
		pending = false,  -- true when we've sent a build order, cleared on UnitBuilt
	}

	-- Set global best if not yet set
	if bestScoutDefId and not self.scoutDefId then
		self.scoutDefId = bestScoutDefId
	end
	if defaultCombatDefId and not self.combatDefId then
		self.combatDefId = defaultCombatDefId
	end
	if bestConDefId and not self.constructorDefId then
		self.constructorDefId = bestConDefId
	end

	-- Build log data for all discovered archetypes
	local combatLog = {}
	for arch, defId in pairs(combatUnits) do
		combatLog[arch] = UnitDefs[defId] and UnitDefs[defId].name or "unknown"
	end
	local scoutName = bestScoutDefId and UnitDefs[bestScoutDefId].name or "none"
	local defaultName = defaultCombatDefId and UnitDefs[defaultCombatDefId].name or "none"
	local conName = bestConDefId and UnitDefs[bestConDefId].name or "none"

	self.ai:Log("j1_factory_analyzed", {
		factory_id = factoryId,
		tech_level = techLevel,
		scout_unit = scoutName,
		combat_units = combatLog,
		default_combat = defaultName,
		constructor_unit = conName,
	})
end

------------------------------------------------------------------------
-- Factory Production
------------------------------------------------------------------------

function J1Production:GetBestProductionNeed()
	-- Poll modules for current production needs (scouts, constructors, combat archetypes)
	local bestNeed = nil

	-- Poll J2 (intelligence) for scout needs (priority 8)
	if self.ai.j2 then
		local need = self.ai.j2:GetProductionNeed()
		if need and (not bestNeed or need.priority > bestNeed.priority) then
			bestNeed = need
		end
	end

	-- Poll J4 (logistics) for constructor needs (priority 7)
	if self.ai.j4 then
		local need = self.ai.j4:GetProductionNeed()
		if need and (not bestNeed or need.priority > bestNeed.priority) then
			bestNeed = need
		end
	end

	-- Poll J3 (operations) for counter-based combat needs (priority 5-6)
	if self.ai.j3 then
		local need = self.ai.j3:GetProductionNeed()
		if need and (not bestNeed or need.priority > bestNeed.priority) then
			bestNeed = need
		end
	end

	return bestNeed
end

function J1Production:ResolveCombatDefId(factoryData, archetype)
	-- Try the exact archetype first
	if factoryData.combatUnits and factoryData.combatUnits[archetype] then
		return factoryData.combatUnits[archetype]
	end
	-- Try the fallback archetype
	local fallback = ARCHETYPE_FALLBACK[archetype]
	if fallback and factoryData.combatUnits and factoryData.combatUnits[fallback] then
		return factoryData.combatUnits[fallback]
	end
	-- Final fallback: default combat unit (raider)
	return factoryData.combatDefId
end

function J1Production:BuildUnit(factoryId, factoryData, category)
	-- Resolve unit def for the category
	local unitDefId
	if category == "scout" then
		unitDefId = factoryData.scoutDefId or factoryData.combatDefId
	elseif category == "constructor" then
		unitDefId = factoryData.constructorDefId
	elseif category == "t2_constructor" then
		-- Only T2 factories can build T2 constructors
		if factoryData.techLevel < 2 then return end
		unitDefId = factoryData.constructorDefId
	elseif COMBAT_ARCHETYPES[category] then
		-- Archetype-specific combat unit (raider, riot, skirm, assault, aa)
		unitDefId = self:ResolveCombatDefId(factoryData, category)
	else
		-- Generic "combat" fallback: build default (raider)
		unitDefId = factoryData.combatDefId or factoryData.scoutDefId
	end

	if not unitDefId then return end

	-- Factory build order: cmd = -unitDefId, params = 0,0,0,0
	self.ai:SendOrder(factoryId, -unitDefId, { 0, 0, 0, 0 }, 0)
	self.totalProduced = self.totalProduced + 1
	factoryData.pending = true

	-- Track pending builds for triage de-duplication
	if category == "scout" or category == "constructor" or category == "t2_constructor" then
		self.pendingBuilds[category] = (self.pendingBuilds[category] or 0) + 1
	end

	local unitName = UnitDefs[unitDefId] and UnitDefs[unitDefId].name or "unknown"
	self.ai:Log("j1_factory_build", {
		factory_id = factoryId,
		unit_name = unitName,
		category = category,
	})
end

------------------------------------------------------------------------
-- Update (every 15 frames, offset 7)
------------------------------------------------------------------------

function J1Production:Update()
	local frame = spGetGameFrame()
	if frame % 15 ~= 7 then return end

	-- Check if J4 wants factories paused for build power allocation
	local shouldPause = self.ai.j4 and self.ai.j4:ShouldPauseFactory() or false

	for factoryId, factoryData in pairs(self.factories) do
		-- Verify factory is still alive
		if not spGetUnitDefID(factoryId) then
			self.factories[factoryId] = nil
		elseif not factoryData.pending then
			-- Check factory pause
			if shouldPause then
				self.ai:Log("j1_factory_paused", { factory_id = factoryId })
			else
				-- No pending build for this factory — decide what to build next
				local bestNeed = self:GetBestProductionNeed()
				if bestNeed then
					-- Route t2_constructor only to T2 factories; T1 factories build combat
					if bestNeed.category == "t2_constructor" and factoryData.techLevel < 2 then
						self:BuildUnit(factoryId, factoryData, "combat")
					else
						self:BuildUnit(factoryId, factoryData, bestNeed.category)
					end
				else
					-- Default production: T2 factories build assault, T1 build combat (raider)
					if factoryData.techLevel >= 2 then
						self:BuildUnit(factoryId, factoryData, "assault")
					else
						self:BuildUnit(factoryId, factoryData, "combat")
					end
				end
			end
		end
		-- If pending, do nothing — wait for UnitBuilt to clear it
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

function J1Production:UnitCreated(unit, unitDefId, teamId, builderId)
	if not unit then return end
	if unit:Team() ~= self.ai.id then return end

	-- Track which factory is building which unit
	if builderId and self.factories[builderId] then
		self.unitToFactory[unit:ID()] = builderId
	end
end

function J1Production:UnitBuilt(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()
	if unit:Team() ~= self.ai.id then return end

	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	if not def then return end

	-- Detect completed factory
	if def.isFactory then
		self:AnalyzeFactory(uid, defId)
	end

	-- Clear pending flag for the specific factory that built this unit
	local builderId = self.unitToFactory[uid]
	if builderId and self.factories[builderId] then
		self.factories[builderId].pending = false
	end
	self.unitToFactory[uid] = nil

	-- Decrement pending build counts only for factory-produced units
	if builderId and self.factories[builderId] then
		if defId == self.scoutDefId then
			self.pendingBuilds.scout = math.max(0, (self.pendingBuilds.scout or 0) - 1)
		elseif def.isBuilder and def.speed and def.speed > 0 then
			-- Constructor built — determine T1 or T2 based on tech level
			local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
			if techLevel >= 2 then
				self.pendingBuilds.t2_constructor = math.max(0, (self.pendingBuilds.t2_constructor or 0) - 1)
			else
				self.pendingBuilds.constructor = math.max(0, (self.pendingBuilds.constructor or 0) - 1)
			end
		end
	end
end

function J1Production:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()
	-- Remove dead factory from tracking
	if self.factories[uid] then
		self.factories[uid] = nil
		self.ai:Log("j1_factory_lost", { factory_id = uid })
	end
	-- Clean up unit-to-factory mapping
	self.unitToFactory[uid] = nil
end
