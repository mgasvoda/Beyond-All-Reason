-- J1 Production — Factory Build Queue
-- Manages factory build queues. Polls J2/J4 for current needs each factory idle cycle.
-- Discovers separate scout and combat unit types from factory build options.
-- Uses per-factory pending tracking to avoid queue stacking (STGO is async, factory
-- orders always append, so we must track our own state).

J1Production = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID

function J1Production:Name()
	return "J1Production"
end

function J1Production:internalName()
	return "j1"
end

function J1Production:Init()
	self.factories = {}       -- {[factoryId] = {defId, scoutDefId, combatDefId, constructorDefId, pending}}
	self.totalProduced = 0
	self.scoutDefId = nil     -- best scout unit discovered (shared across factories)
	self.combatDefId = nil    -- best combat unit discovered
	self.constructorDefId = nil -- best constructor unit discovered
	self.pendingBuilds = { scout = 0, constructor = 0 }  -- in-production counts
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
	local bestCombatDefId = nil
	local bestCombatDist = math.huge  -- distance from ideal cost (70M)
	local bestConDefId = nil
	local bestConCost = math.huge

	local IDEAL_COMBAT_COST = 70  -- prefer mid-cost units for throughput

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def and def.speed and def.speed > 0 then
			-- Scout candidate: cheapest mobile unit with decent speed
			if def.metalCost and def.speed > 2.0 and def.metalCost < bestScoutCost then
				bestScoutCost = def.metalCost
				bestScoutDefId = optDefId
			end

			-- Combat candidate: armed mobile unit closest to ideal cost
			-- Prefer units that balance throughput and combat power
			if def.weapons and #def.weapons > 0
				and def.metalCost and def.metalCost >= 40 and def.metalCost <= 200 then
				local dist = math.abs(def.metalCost - IDEAL_COMBAT_COST)
				if dist < bestCombatDist then
					bestCombatDist = dist
					bestCombatDefId = optDefId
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

	self.factories[factoryId] = {
		defId = factoryDefId,
		scoutDefId = bestScoutDefId,
		combatDefId = bestCombatDefId,
		constructorDefId = bestConDefId,
		pending = false,  -- true when we've sent a build order, cleared on UnitBuilt
	}

	-- Set global best if not yet set
	if bestScoutDefId and not self.scoutDefId then
		self.scoutDefId = bestScoutDefId
	end
	if bestCombatDefId and not self.combatDefId then
		self.combatDefId = bestCombatDefId
	end
	if bestConDefId and not self.constructorDefId then
		self.constructorDefId = bestConDefId
	end

	local scoutName = bestScoutDefId and UnitDefs[bestScoutDefId].name or "none"
	local combatName = bestCombatDefId and UnitDefs[bestCombatDefId].name or "none"
	local combatCost = bestCombatDefId and UnitDefs[bestCombatDefId].metalCost or 0
	local conName = bestConDefId and UnitDefs[bestConDefId].name or "none"

	self.ai:Log("j1_factory_analyzed", {
		factory_id = factoryId,
		scout_unit = scoutName,
		combat_unit = combatName,
		combat_cost = combatCost,
		constructor_unit = conName,
	})
end

------------------------------------------------------------------------
-- Factory Production
------------------------------------------------------------------------

function J1Production:GetBestProductionNeed()
	-- Poll modules for current production needs (scouts, constructors)
	local bestNeed = nil

	-- Poll J2 (intelligence) for scout needs
	if self.ai.j2 then
		local need = self.ai.j2:GetProductionNeed()
		if need and (not bestNeed or need.priority > bestNeed.priority) then
			bestNeed = need
		end
	end

	-- Poll J4 (logistics) for constructor needs
	if self.ai.j4 then
		local need = self.ai.j4:GetProductionNeed()
		if need and (not bestNeed or need.priority > bestNeed.priority) then
			bestNeed = need
		end
	end

	return bestNeed
end

function J1Production:BuildUnit(factoryId, factoryData, category)
	-- Resolve unit def for the category
	local unitDefId
	if category == "scout" then
		unitDefId = factoryData.scoutDefId or factoryData.combatDefId
	elseif category == "constructor" then
		unitDefId = factoryData.constructorDefId
	else
		unitDefId = factoryData.combatDefId or factoryData.scoutDefId
	end

	if not unitDefId then return end

	-- Factory build order: cmd = -unitDefId, params = 0,0,0,0
	self.ai:SendOrder(factoryId, -unitDefId, { 0, 0, 0, 0 }, 0)
	self.totalProduced = self.totalProduced + 1
	factoryData.pending = true

	-- Track pending builds for triage de-duplication
	if category == "scout" or category == "constructor" then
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

	for factoryId, factoryData in pairs(self.factories) do
		-- Verify factory is still alive
		if not spGetUnitDefID(factoryId) then
			self.factories[factoryId] = nil
		elseif not factoryData.pending then
			-- No pending build for this factory — decide what to build next
			local bestNeed = self:GetBestProductionNeed()
			if bestNeed then
				self:BuildUnit(factoryId, factoryData, bestNeed.category)
			else
				self:BuildUnit(factoryId, factoryData, "combat")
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

	-- Decrement pending build counts
	if defId == self.scoutDefId then
		self.pendingBuilds.scout = math.max(0, (self.pendingBuilds.scout or 0) - 1)
	elseif defId == self.constructorDefId then
		self.pendingBuilds.constructor = math.max(0, (self.pendingBuilds.constructor or 0) - 1)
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
