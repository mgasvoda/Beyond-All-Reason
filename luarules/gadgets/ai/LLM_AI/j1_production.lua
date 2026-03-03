-- J1 Production — Factory Build Queue
-- Manages factory build queues. Polls J2/J3/J4 for current needs each factory idle cycle.
-- Discovers combat unit archetypes from factory build options (raider, riot, skirm, etc.).
-- Uses per-factory pending tracking to avoid queue stacking (STGO is async, factory
-- orders always append, so we must track our own state).

J1Production = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitCommands = Spring.GetUnitCommands
local spGetTeamResources = Spring.GetTeamResources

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
	self.lastBudgetLogFrame = 0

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
-- Drain Calculation & Build Pools
------------------------------------------------------------------------

-- Calculate resource drain per second for building targetDefId at given buildSpeed
function J1Production:CalculateDrain(targetDefId, totalBuildSpeed)
	local def = UnitDefs[targetDefId]
	if not def or not def.buildTime or def.buildTime <= 0 then return 0, 0 end
	local metalPerSec = def.metalCost * totalBuildSpeed / def.buildTime
	local energyPerSec = def.energyCost * totalBuildSpeed / def.buildTime
	return metalPerSec, energyPerSec
end

-- Get total buildSpeed for a factory: its own + nearby nano turrets
function J1Production:GetFactoryBuildPool(factoryId)
	local factoryDefId = spGetUnitDefID(factoryId)
	if not factoryDefId then return 0 end
	local factoryDef = UnitDefs[factoryDefId]
	local totalSpeed = factoryDef and factoryDef.buildSpeed or 0

	local fx, _, fz = spGetUnitPosition(factoryId)
	if not fx then return totalSpeed end

	-- Find static builders (nano turrets) near this factory
	for uid, data in pairs(self.ai.units.other) do
		local def = data.defId and UnitDefs[data.defId]
		if def and def.isBuilder and (not def.speed or def.speed == 0) and not def.isFactory then
			local nx, _, nz = spGetUnitPosition(uid)
			if nx then
				local dx = nx - fx
				local dz = nz - fz
				local dist = math.sqrt(dx * dx + dz * dz)
				-- Nano turrets assist if within their buildDistance of the factory
				if dist <= (def.buildDistance or 0) then
					totalSpeed = totalSpeed + (def.buildSpeed or 0)
				end
			end
		end
	end

	return totalSpeed
end

-- Get buildSpeed for a single builder unit
function J1Production:GetBuilderBuildSpeed(builderId)
	local defId = spGetUnitDefID(builderId)
	if not defId then return 0 end
	local def = UnitDefs[defId]
	return def and def.buildSpeed or 0
end

------------------------------------------------------------------------
-- Committed Drain Accounting
------------------------------------------------------------------------

-- Calculate total resource drain from all active constructions
function J1Production:AccountCommittedDrain()
	local metalCommitted = 0
	local energyCommitted = 0

	-- Factories with active builds
	for fid, fd in pairs(self.factories) do
		if fd.pending and fd.currentBuildDefId and spGetUnitDefID(fid) then
			local buildPool = self:GetFactoryBuildPool(fid)
			local mDrain, eDrain = self:CalculateDrain(fd.currentBuildDefId, buildPool)
			metalCommitted = metalCommitted + mDrain
			energyCommitted = energyCommitted + eDrain
		end
	end

	-- T1 constructors with active build commands
	if self.ai.j4 then
		for conId, conData in pairs(self.ai.j4.constructors) do
			if spGetUnitDefID(conId) then
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds > 0 and cmds[1].id and cmds[1].id < 0 then
					local buildDefId = -cmds[1].id
					local buildSpeed = self:GetBuilderBuildSpeed(conId)
					local mDrain, eDrain = self:CalculateDrain(buildDefId, buildSpeed)
					metalCommitted = metalCommitted + mDrain
					energyCommitted = energyCommitted + eDrain
				end
			end
		end

		-- T2 constructors with active build commands
		for conId, conData in pairs(self.ai.j4.t2Constructors) do
			if spGetUnitDefID(conId) then
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds > 0 and cmds[1].id and cmds[1].id < 0 then
					local buildDefId = -cmds[1].id
					local buildSpeed = self:GetBuilderBuildSpeed(conId)
					local mDrain, eDrain = self:CalculateDrain(buildDefId, buildSpeed)
					metalCommitted = metalCommitted + mDrain
					energyCommitted = energyCommitted + eDrain
				end
			end
		end

		-- Commander with active build command
		local comId = self.ai.j4.commanderId
		if comId and spGetUnitDefID(comId) then
			local cmds = spGetUnitCommands(comId, 1)
			if cmds and #cmds > 0 and cmds[1].id and cmds[1].id < 0 then
				local buildDefId = -cmds[1].id
				local buildSpeed = self:GetBuilderBuildSpeed(comId)
				local mDrain, eDrain = self:CalculateDrain(buildDefId, buildSpeed)
				metalCommitted = metalCommitted + mDrain
				energyCommitted = energyCommitted + eDrain
			end
		end
	end

	return { metal = metalCommitted, energy = energyCommitted }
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
	factoryData.currentBuildDefId = unitDefId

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
-- Unified Resource Allocation
------------------------------------------------------------------------

-- Find an idle factory matching the required tech level for a unit type
function J1Production:FindIdleFactory(unitType)
	local requiredTech = (unitType == "t2_unit") and 2 or 1
	for fid, fd in pairs(self.factories) do
		if not fd.pending and spGetUnitDefID(fid) then
			if unitType == "t2_unit" then
				if fd.techLevel >= 2 then return fid, fd end
			else
				-- t1_unit: prefer T1 factories, but T2 can also build T1 units
				if fd.techLevel < 2 then return fid, fd end
			end
		end
	end
	-- Fallback: t1_unit requests can use T2 factory if no T1 available
	if unitType == "t1_unit" then
		for fid, fd in pairs(self.factories) do
			if not fd.pending and spGetUnitDefID(fid) then
				return fid, fd
			end
		end
	end
	return nil, nil
end

-- Estimate drain for a build request (returns 0,0 if no idle builder available)
function J1Production:EstimateRequestDrain(req)
	if req.type == "t1_unit" or req.type == "t2_unit" then
		local fid, fd = self:FindIdleFactory(req.type)
		if not fid then return 0, 0 end
		local buildPool = self:GetFactoryBuildPool(fid)
		-- Resolve the actual unit defId to calculate drain
		local unitDefId = self:ResolveUnitDefIdForRequest(fd, req)
		if not unitDefId then return 0, 0 end
		return self:CalculateDrain(unitDefId, buildPool)
	elseif req.type == "base_building" or req.type == "field_building" then
		if not req.buildDefId then return 0, 0 end
		local role = (req.type == "base_building") and "base" or "field"
		local builderId = self.ai.j4 and self.ai.j4:FindIdleBuilder(role)
		if not builderId then return 0, 0 end
		local buildSpeed = self:GetBuilderBuildSpeed(builderId)
		return self:CalculateDrain(req.buildDefId, buildSpeed)
	end
	return 0, 0
end

-- Resolve the unit defId a factory would build for a given request
function J1Production:ResolveUnitDefIdForRequest(factoryData, req)
	local category = req.unitCategory or "combat"
	if category == "scout" then
		return factoryData.scoutDefId or factoryData.combatDefId
	elseif category == "constructor" then
		return factoryData.constructorDefId
	elseif category == "t2_constructor" then
		if factoryData.techLevel < 2 then return nil end
		return factoryData.constructorDefId
	elseif COMBAT_ARCHETYPES[category] then
		return self:ResolveCombatDefId(factoryData, category)
	else
		return factoryData.combatDefId or factoryData.scoutDefId
	end
end

-- Core allocation: budget income across all concurrent builds
function J1Production:RunAllocation()
	-- 1. Budget
	local mCur, mStor, mPull, mInc = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc = spGetTeamResources(self.ai.id, "energy")
	local availMetal = mInc or 0
	local availEnergy = eInc or 0

	-- 2. Committed drain (subtract active constructions)
	local committed = self:AccountCommittedDrain()
	availMetal = availMetal - committed.metal
	availEnergy = availEnergy - committed.energy

	-- Budget snapshot logging (every 300 frames / 10s)
	local frame = spGetGameFrame()
	if frame - self.lastBudgetLogFrame >= 300 then
		self.lastBudgetLogFrame = frame
		self.ai:Log("j1_budget_snapshot", {
			metal_income = mInc or 0,
			energy_income = eInc or 0,
			metal_committed = committed.metal,
			energy_committed = committed.energy,
			metal_available = availMetal,
			energy_available = availEnergy,
		})
	end

	-- 3. Collect requests from all modules
	local allRequests = {}
	for _, module in ipairs({self.ai.j2, self.ai.j3, self.ai.j4}) do
		if module and module.GetBuildRequests then
			for _, req in ipairs(module:GetBuildRequests()) do
				allRequests[#allRequests + 1] = req
			end
		end
	end

	if #allRequests == 0 then return {} end

	-- 4. Sort by priority descending
	table.sort(allRequests, function(a, b) return a.priority > b.priority end)

	-- 5. Allocate: one per type, fit within budget
	local allocated = {}
	local approvedCount = 0
	local deferred = {}  -- {[type] = highest-priority request rejected by budget}

	for _, req in ipairs(allRequests) do
		if not allocated[req.type] then
			local mDrain, eDrain = self:EstimateRequestDrain(req)
			-- Skip if no idle builder (drain = 0,0)
			if mDrain > 0 or eDrain > 0 then
				if mDrain <= availMetal and eDrain <= availEnergy then
					req.metalDrain = mDrain
					req.energyDrain = eDrain
					allocated[req.type] = req
					availMetal = availMetal - mDrain
					availEnergy = availEnergy - eDrain
					approvedCount = approvedCount + 1
				elseif not deferred[req.type] then
					-- Remember highest-priority request per type rejected by budget
					deferred[req.type] = req
				end
			end
		end
		-- Stop early if all 4 types have an allocation
		if approvedCount >= 4 then break end
	end

	-- Idle builder guarantee: if a type has an idle builder but no approved build,
	-- force-approve the best deferred request. The engine handles resource stalls
	-- gracefully (slows builds) and an idle builder is always worse than a slow one.
	for buildType, req in pairs(deferred) do
		if not allocated[buildType] then
			allocated[buildType] = req
			approvedCount = approvedCount + 1
		end
	end

	-- 6. Log allocation results
	self.ai:Log("j1_allocation", {
		metal_income = mInc or 0,
		energy_income = eInc or 0,
		metal_committed = committed.metal,
		energy_committed = committed.energy,
		requests_total = #allRequests,
		approved = approvedCount,
	})

	return allocated
end

-- Execute factory build for an approved unit request
function J1Production:ExecuteFactoryBuild(req)
	local fid, fd = self:FindIdleFactory(req.type)
	if not fid or not fd then return end

	local category = req.unitCategory or "combat"
	-- Route t2_constructor only to T2 factories
	if category == "t2_constructor" and fd.techLevel < 2 then return end

	self:BuildUnit(fid, fd, category)
end

-- Execute all approved builds from allocation
function J1Production:ExecuteApprovedBuilds(allocated)
	for buildType, req in pairs(allocated) do
		if buildType == "t1_unit" or buildType == "t2_unit" then
			self:ExecuteFactoryBuild(req)
		elseif buildType == "base_building" or buildType == "field_building" then
			if self.ai.j4 then
				self.ai.j4:ExecuteApprovedBuild(req)
			end
		end
	end
end

------------------------------------------------------------------------
-- Update (every 15 frames, offset 7)
------------------------------------------------------------------------

function J1Production:Update()
	local frame = spGetGameFrame()
	if frame % 15 ~= 7 then return end

	-- Clean up dead factories
	for fid, fd in pairs(self.factories) do
		if not spGetUnitDefID(fid) then
			self.factories[fid] = nil
		end
	end

	-- Run unified allocation (replaces old GetBestProductionNeed + ShouldPauseFactory)
	local allocated = self:RunAllocation()
	self:ExecuteApprovedBuilds(allocated)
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
		self.factories[builderId].currentBuildDefId = nil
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
