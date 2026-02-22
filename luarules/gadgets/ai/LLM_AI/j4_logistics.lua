-- J4 Logistics — Economy Expansion & Constructor Management
-- Manages commander as primary builder: mexes -> energy -> factory -> expand loop.
-- Manages constructors: first assists factory, rest expand economy.
-- Commander pushes toward map center for metal command after opening.

J4Logistics = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitCommands = Spring.GetUnitCommands
local spTestBuildOrder = Spring.TestBuildOrder
local spPos2BuildPos = Spring.Pos2BuildPos
local spGetGroundHeight = Spring.GetGroundHeight
local spGetTeamResources = Spring.GetTeamResources

-- Commander mex range limit (fraction of map diagonal)
local COM_MEX_RANGE_FRACTION = 0.15

-- Commander names for detection
local COMMANDER_NAMES = {
	armcom = true,
	corcom = true,
	legcom = true,
}

function J4Logistics:Name()
	return "J4Logistics"
end

function J4Logistics:internalName()
	return "j4"
end

function J4Logistics:Init()
	self.commanderId = nil
	self.buildPhase = "init"
	self.mexDefId = nil
	self.mexName = nil
	self.energyDefId = nil
	self.energyName = nil
	self.factoryDefId = nil
	self.factoryName = nil
	self.mexCount = 0
	self.energyCount = 0
	self.factoryBuilt = false
	self.initialMexTarget = 3

	-- Constructor management
	self.constructors = {}         -- {[unitId] = {defId, task, targetId}}
	self.constructorCount = 0

	-- Nano turret management
	self.nanoTurretDefId = nil     -- discovered from constructor build options
	self.nanoTurretCount = 0       -- how many nano turrets we have
	self.nanoTurretOrdered = false -- is one currently being built
	self.factoryBuildPending = false -- is a new factory being built

	-- Performance counters (cumulative frame counts)
	self.overflowFrames = 0       -- metal > 80% storage
	self.metalStallFrames = 0     -- metal income < metal expense
	self.energyStallFrames = 0    -- energy income < energy expense * 1.1
	self.idleBuilderFrames = 0    -- constructor idle with no commands (excludes commander)

	self.ai:Log("j4_init", {})
end

------------------------------------------------------------------------
-- Production Triage API
------------------------------------------------------------------------

function J4Logistics:GetProductionNeed()
	if not self.factoryBuilt then return nil end
	local pending = self.ai.j1 and self.ai.j1:GetPendingCount("constructor") or 0
	local totalCons = self.constructorCount + pending
	if totalCons == 0 then
		return { category = "constructor", priority = 7 }
	end
	-- Income-scaled: ~1 per 4 metal/s, max 3
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local targetCons = math.min(3, math.max(1, math.floor((mInc or 0) / 4)))
	if totalCons < targetCons then
		return { category = "constructor", priority = 7 }
	end
	return nil
end

------------------------------------------------------------------------
-- Build Option Discovery
------------------------------------------------------------------------

function J4Logistics:DiscoverBuildOptions(comDefId)
	local buildOptions = UnitDefs[comDefId].buildOptions
	if not buildOptions then return end

	local cheapestEnergyCost = math.huge

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def then
			-- Mex: extracts metal
			if not self.mexDefId and def.extractsMetal and def.extractsMetal > 0 then
				self.mexDefId = optDefId
				self.mexName = def.name
			end

			-- Factory: is a factory (pick first one found = kbot lab)
			if not self.factoryDefId and def.isFactory then
				self.factoryDefId = optDefId
				self.factoryName = def.name
			end

			-- Energy: produces energy (via energyMake or negative energyUpkeep),
			-- not a mex, not a factory, not mobile
			local producesEnergy = (def.energyMake and def.energyMake > 0)
				or (def.energyUpkeep and def.energyUpkeep < 0)
			if producesEnergy
				and not (def.extractsMetal and def.extractsMetal > 0)
				and not def.isFactory
				and not (def.speed and def.speed > 0) then
				-- Pick cheapest energy building (solar equivalent)
				local cost = def.metalCost or math.huge
				if cost < cheapestEnergyCost then
					cheapestEnergyCost = cost
					self.energyDefId = optDefId
					self.energyName = def.name
				end
			end
		end
	end

	self.ai:Log("j4_build_options", {
		mex = self.mexName or "none",
		energy = self.energyName or "none",
		factory = self.factoryName or "none",
	})
end

------------------------------------------------------------------------
-- Mex Spot Selection
------------------------------------------------------------------------

-- Nearest mex spot (used during opening)
function J4Logistics:FindNearestBuildableSpot(builderX, builderZ, maxRange)
	local spots = self.ai.map:GetMetalSpots()
	if not self.mexDefId or not spots then return nil end

	local bestDist = math.huge
	local bestSpot = nil
	local maxRangeSq = maxRange and (maxRange * maxRange) or nil

	for i = 1, #spots do
		local spot = spots[i]
		local dx = spot.x - builderX
		local dz = spot.z - builderZ
		local dist = dx * dx + dz * dz

		if (not maxRangeSq or dist <= maxRangeSq) and dist < bestDist then
			local bx, by, bz = spPos2BuildPos(self.mexDefId, spot.x, spot.y or 0, spot.z)
			local canBuild = spTestBuildOrder(self.mexDefId, bx, by, bz, 0)
			if canBuild and canBuild > 0 then
				bestDist = dist
				bestSpot = { x = bx, y = by, z = bz }
			end
		end
	end

	return bestSpot
end

-- Front-biased mex spot (used during expand phase)
-- Prefers spots toward map center for metal command
function J4Logistics:FindBestBuildableSpot(builderX, builderZ, maxRange)
	local spots = self.ai.map:GetMetalSpots()
	if not self.mexDefId or not spots then return nil end

	local mapCenterX = Game.mapSizeX * 0.5
	local mapCenterZ = Game.mapSizeZ * 0.5
	local frontBias = 0.3

	-- Direction from builder to map center
	local toCenterX = mapCenterX - builderX
	local toCenterZ = mapCenterZ - builderZ
	local toCenterLen = math.sqrt(toCenterX * toCenterX + toCenterZ * toCenterZ)
	if toCenterLen > 0 then
		toCenterX = toCenterX / toCenterLen
		toCenterZ = toCenterZ / toCenterLen
	end

	local bestScore = math.huge
	local bestSpot = nil

	for i = 1, #spots do
		local spot = spots[i]
		local dx = spot.x - builderX
		local dz = spot.z - builderZ
		local dist = math.sqrt(dx * dx + dz * dz)

		if dist > 1 and (not maxRange or dist <= maxRange) then
			local dirX = dx / dist
			local dirZ = dz / dist
			local dotProduct = dirX * toCenterX + dirZ * toCenterZ
			-- Spots toward center get lower score (preferred)
			local score = dist * (1.0 - frontBias * math.max(0, dotProduct))

			if score < bestScore then
				local bx, by, bz = spPos2BuildPos(self.mexDefId, spot.x, spot.y or 0, spot.z)
				local canBuild = spTestBuildOrder(self.mexDefId, bx, by, bz, 0)
				if canBuild and canBuild > 0 then
					bestScore = score
					bestSpot = { x = bx, y = by, z = bz }
				end
			end
		end
	end

	return bestSpot
end

------------------------------------------------------------------------
-- Parameterized Building Logic
------------------------------------------------------------------------

function J4Logistics:BuildMexWith(builderId, useFrontBias)
	if not builderId or not self.mexDefId then return false end

	local x, _, z = spGetUnitPosition(builderId)
	if not x then return false end

	-- Limit commander mex range to stay near base
	local maxRange = nil
	if builderId == self.commanderId then
		local mapDiag = math.sqrt(Game.mapSizeX * Game.mapSizeX + Game.mapSizeZ * Game.mapSizeZ)
		maxRange = COM_MEX_RANGE_FRACTION * mapDiag
	end

	local spot
	if useFrontBias then
		spot = self:FindBestBuildableSpot(x, z, maxRange)
	else
		spot = self:FindNearestBuildableSpot(x, z, maxRange)
	end

	if not spot then
		self.ai:Log("j4_no_mex_spot", { builder_id = builderId })
		return false
	end

	self.ai:Log("j4_build_mex", {
		mex_type = self.mexName,
		target_x = spot.x,
		target_z = spot.z,
		builder_id = builderId,
	})

	self.ai:SendOrder(builderId, -self.mexDefId, { spot.x, spot.y, spot.z, 0 }, 0)
	return true
end

function J4Logistics:BuildEnergyWith(builderId)
	if not builderId or not self.energyDefId then return false end

	-- Anchor energy near the factory/base, not wherever the builder happens to be
	local x, _, z
	for fid, _ in pairs(self.ai.units.factories) do
		if spGetUnitDefID(fid) then
			x, _, z = spGetUnitPosition(fid)
			if x then break end
		end
	end
	-- Fallback to builder position if no factory exists yet
	if not x then
		x, _, z = spGetUnitPosition(builderId)
	end
	if not x then return false end

	-- Build energy in a line extending away from base toward map center
	local mapCenterX = Game.mapSizeX * 0.5
	local mapCenterZ = Game.mapSizeZ * 0.5
	local dirX = (mapCenterX - x) > 0 and 1 or -1
	local dirZ = (mapCenterZ - z) > 0 and 1 or -1

	local offsets = {
		{dirX * 128, 0}, {dirX * 256, 0}, {dirX * 384, 0},
		{0, dirZ * 128}, {0, dirZ * 256}, {0, dirZ * 384},
		{dirX * 128, dirZ * 128}, {dirX * 256, dirZ * 128},
		{-dirX * 128, 0}, {0, -dirZ * 128},
	}

	local bx, by, bz, canBuild
	for _, off in ipairs(offsets) do
		bx, by, bz = spPos2BuildPos(self.energyDefId, x + off[1], spGetGroundHeight(x + off[1], z + off[2]) or 0, z + off[2])
		canBuild = spTestBuildOrder(self.energyDefId, bx, by, bz, 0)
		if canBuild and canBuild > 0 then
			break
		end
	end

	if not canBuild or canBuild == 0 then
		self.ai:Log("j4_no_energy_spot", { builder_id = builderId })
		return false
	end

	self.ai:Log("j4_build_energy", {
		energy_type = self.energyName,
		target_x = bx,
		target_z = bz,
		builder_id = builderId,
	})

	self.ai:SendOrder(builderId, -self.energyDefId, { bx, by, bz, 0 }, 0)
	return true
end

-- Thin wrappers for commander (backward-compatible names)
function J4Logistics:BuildMex()
	-- Opening phase uses nearest, expand phase uses front-biased
	return self:BuildMexWith(self.commanderId, self.buildPhase == "expand")
end

function J4Logistics:BuildEnergy()
	return self:BuildEnergyWith(self.commanderId)
end

function J4Logistics:BuildFactory()
	return self:BuildFactoryWith(self.commanderId)
end

function J4Logistics:BuildFactoryWith(builderId)
	if not builderId or not self.factoryDefId then return false end

	-- Try to build near existing factory for nano turret coverage
	local baseX, baseZ
	for fid, _ in pairs(self.ai.units.factories) do
		if spGetUnitDefID(fid) then
			local fx, _, fz = spGetUnitPosition(fid)
			if fx then
				baseX, baseZ = fx, fz
				break
			end
		end
	end

	-- Fallback to builder position
	if not baseX then
		local x, _, z = spGetUnitPosition(builderId)
		baseX, baseZ = x, z
	end
	if not baseX then return false end

	local offsets = {
		{96, 96}, {-96, -96}, {96, -96}, {-96, 96},
		{0, 128}, {128, 0}, {-128, 0}, {0, -128},
		{256, 0}, {-256, 0}, {0, 256}, {0, -256},
		{256, 256}, {-256, 256}, {256, -256}, {-256, -256},
	}

	local bx, by, bz, canBuild
	for _, off in ipairs(offsets) do
		bx, by, bz = spPos2BuildPos(self.factoryDefId, baseX + off[1], spGetGroundHeight(baseX + off[1], baseZ + off[2]) or 0, baseZ + off[2])
		canBuild = spTestBuildOrder(self.factoryDefId, bx, by, bz, 0)
		if canBuild and canBuild > 0 then
			break
		end
	end

	if not canBuild or canBuild == 0 then
		self.ai:Log("j4_no_factory_spot", { builder_id = builderId })
		return false
	end

	self.ai:Log("j4_build_factory", {
		factory_type = self.factoryName,
		target_x = bx,
		target_z = bz,
		builder_id = builderId,
	})

	self.ai:SendOrder(builderId, -self.factoryDefId, { bx, by, bz, 0 }, 0)
	return true
end

------------------------------------------------------------------------
-- Nano Turret Support
------------------------------------------------------------------------

function J4Logistics:DiscoverConstructorBuildOptions(conDefId)
	local buildOptions = UnitDefs[conDefId].buildOptions
	if not buildOptions then return end

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def and def.isBuilder
			and (not def.speed or def.speed == 0)
			and not def.isFactory
			and not (def.extractsMetal and def.extractsMetal > 0) then
			-- Static builder that is not a factory or mex = nano turret
			self.nanoTurretDefId = optDefId
			self.ai:Log("j4_nano_discovered", {
				nano_name = def.name,
				nano_cost = def.metalCost,
			})
			break
		end
	end
end

function J4Logistics:BuildNanoTurretNearFactory(conId)
	if not self.nanoTurretDefId then return false end

	-- Find the first alive factory
	local factoryId = nil
	for fid, _ in pairs(self.ai.units.factories) do
		if spGetUnitDefID(fid) then
			factoryId = fid
			break
		end
	end
	if not factoryId then return false end

	local fx, _, fz = spGetUnitPosition(factoryId)
	if not fx then return false end

	-- Try offsets within 400 elmos (nano build range) of factory
	local offsets = {
		{200, 0}, {-200, 0}, {0, 200}, {0, -200},
		{200, 200}, {-200, 200}, {200, -200}, {-200, -200},
		{300, 0}, {-300, 0}, {0, 300}, {0, -300},
	}

	for _, off in ipairs(offsets) do
		local tx = fx + off[1]
		local tz = fz + off[2]
		local bx, by, bz = spPos2BuildPos(self.nanoTurretDefId, tx, spGetGroundHeight(tx, tz) or 0, tz)
		local canBuild = spTestBuildOrder(self.nanoTurretDefId, bx, by, bz, 0)
		if canBuild and canBuild > 0 then
			self.ai:SendOrder(conId, -self.nanoTurretDefId, { bx, by, bz, 0 }, 0)
			self.nanoTurretOrdered = true
			self.ai:Log("j4_build_nano", {
				nano_name = UnitDefs[self.nanoTurretDefId].name,
				target_x = bx,
				target_z = bz,
				builder_id = conId,
			})
			return true
		end
	end

	self.ai:Log("j4_no_nano_spot", { builder_id = conId })
	return false
end

------------------------------------------------------------------------
-- Constructor Task Assignment
------------------------------------------------------------------------

function J4Logistics:AssignConstructorTasks()
	for conId, conData in pairs(self.constructors) do
		-- Verify alive
		if not spGetUnitDefID(conId) then
			if conData.task == "build_nano" then
				self.nanoTurretOrdered = false
			end
			self.constructors[conId] = nil
			self.constructorCount = self.constructorCount - 1
		else
			-- Check if idle (no commands)
			local cmds = spGetUnitCommands(conId, 1)
			if cmds and #cmds == 0 then
				self:AssignSingleConstructor(conId, conData)
			end
		end
	end
end

function J4Logistics:AssignSingleConstructor(conId, conData)
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	if conData.role == "base_support" then
		-- Base support: energy first, nano turrets only when floating
		self:AssignBaseSupportTask(conId, conData, mCur, mStor, mInc, eCur, eStor, eInc, eExp)
	else
		-- Expand: mexes + fallback energy (goes outward)
		self:AssignExpandTask(conId, conData, mCur, mStor, mInc, eCur, eStor, eInc, eExp)
	end
end

-- Base support constructor: energy is the default, nanos only when truly floating
function J4Logistics:AssignBaseSupportTask(conId, conData, mCur, mStor, mInc, eCur, eStor, eInc, eExp)
	-- Build nano turrets when floating on both metal and energy
	if not self.nanoTurretOrdered and self.nanoTurretDefId then
		local metalFloating = mCur and mStor and mStor > 0 and mCur > mStor * 0.5
		local energyFloating = eCur and eStor and eStor > 0 and eCur > eStor * 0.3
			and eInc and eExp and eExp > 0 and eInc > eExp * 1.3
		local mIncOk = mInc and mInc > (self.nanoTurretCount + 1) * 6
		if metalFloating and energyFloating and mIncOk then
			if self:BuildNanoTurretNearFactory(conId) then
				conData.task = "build_nano"
				self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_nano", role = "base_support" })
				return
			end
		end
	end

	-- Default: build energy (base support constructor's primary job is eco infrastructure)
	if self:BuildEnergyWith(conId) then
		conData.task = "build_energy"
		self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_energy", role = "base_support" })
		return
	end
end

-- Expand constructor: mexes first, fallback to energy/nanos
function J4Logistics:AssignExpandTask(conId, conData, mCur, mStor, mInc, eCur, eStor, eInc, eExp)
	-- Priority 0: Build mexes (front-biased, goes outward)
	if self:BuildMexWith(conId, true) then
		conData.task = "build_mex"
		self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_mex", role = "expand" })
		return
	end

	-- Priority 1: Fix energy stall
	if eInc and eExp and eExp > 0 and eInc < eExp * 1.1 then
		if self:BuildEnergyWith(conId) then
			conData.task = "build_energy"
			self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_energy", role = "expand" })
			return
		end
	end

	-- Priority 2: Build nano turret when floating on both resources
	if not self.nanoTurretOrdered and self.nanoTurretDefId then
		local metalFloating = mCur and mStor and mStor > 0 and mCur > mStor * 0.5
		local energyFloating = eCur and eStor and eStor > 0 and eCur > eStor * 0.3
			and eInc and eExp and eExp > 0 and eInc > eExp * 1.3
		local mIncOk = mInc and mInc > (self.nanoTurretCount + 1) * 6
		if metalFloating and energyFloating and mIncOk then
			if self:BuildNanoTurretNearFactory(conId) then
				conData.task = "build_nano"
				self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_nano", role = "expand" })
				return
			end
		end
	end

	-- Priority 3: Build energy if floating metal
	if mCur and mStor and mStor > 0 and mCur > mStor * 0.7 then
		if self:BuildEnergyWith(conId) then
			conData.task = "build_energy"
			self.ai:Log("j4_constructor_task", { unit_id = conId, task = "build_energy", role = "expand" })
			return
		end
	end
end

-- (Removed: ConstructorExpandEconomy — replaced by role-based AssignBaseSupportTask / AssignExpandTask)

------------------------------------------------------------------------
-- Expand Economy (continuous after factory is built)
------------------------------------------------------------------------

function J4Logistics:ExpandEconomy()
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	-- Priority 1: Prevent energy stall ONLY if actively stalling (income < expense)
	if eInc and eExp and eExp > 0 and eInc < eExp * 1.1 then
		if self:BuildEnergy() then
			return
		end
		-- Energy spot not found — fall through to try mexes instead
	end

	-- Priority 2: Always try to expand mexes — this is the primary growth driver
	if self:BuildMex() then
		return
	end

	-- Priority 3: Build energy only if floating metal (>70% storage full)
	if mCur and mStor and mStor > 0 and mCur > mStor * 0.7 then
		self:BuildEnergy()
	end
end

------------------------------------------------------------------------
-- Performance Metrics
------------------------------------------------------------------------

function J4Logistics:TrackEcoMetrics()
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	-- Metal overflow: storage > 80% full
	if mCur and mStor and mStor > 0 and mCur > mStor * 0.8 then
		self.overflowFrames = self.overflowFrames + 15
	end

	-- Metal stall: income < expense
	if mInc and mExp and mExp > 0 and mInc < mExp then
		self.metalStallFrames = self.metalStallFrames + 15
	end

	-- Energy stall: income < expense * 1.1
	if eInc and eExp and eExp > 0 and eInc < eExp * 1.1 then
		self.energyStallFrames = self.energyStallFrames + 15
	end

	-- Idle builder frames (constructors only, not commander)
	for conId, _ in pairs(self.constructors) do
		if spGetUnitDefID(conId) then
			local cmds = spGetUnitCommands(conId, 1)
			if cmds and #cmds == 0 then
				self.idleBuilderFrames = self.idleBuilderFrames + 15
			end
		end
	end
end

function J4Logistics:GetPerformanceMetrics()
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")
	return {
		metal_income = mInc or 0,
		energy_income = eInc or 0,
		metal_current = mCur or 0,
		metal_storage = mStor or 0,
		energy_current = eCur or 0,
		mex_count = self.mexCount,
		energy_count = self.energyCount,
		constructor_count = self.constructorCount,
		nano_turret_count = self.nanoTurretCount,
		overflow_frames = self.overflowFrames,
		metal_stall_frames = self.metalStallFrames,
		energy_stall_frames = self.energyStallFrames,
		idle_builder_frames = self.idleBuilderFrames,
	}
end

------------------------------------------------------------------------
-- Update (every 15 frames, offset 3)
------------------------------------------------------------------------

function J4Logistics:Update()
	local frame = spGetGameFrame()
	if frame % 15 ~= 3 then return end

	-- Track eco performance metrics (15 frames per tick)
	self:TrackEcoMetrics()

	-- Manage constructors (runs regardless of commander state)
	if self.buildPhase == "expand" then
		self:AssignConstructorTasks()
	end

	if not self.commanderId then return end

	-- Verify commander is still alive
	if not spGetUnitDefID(self.commanderId) then
		self.commanderId = nil
		return
	end

	-- Check if commander is idle (no commands)
	local cmds = spGetUnitCommands(self.commanderId, 1)
	if not cmds or #cmds > 0 then return end

	-- State machine
	if self.buildPhase == "init" then
		-- Waiting for build options discovery (happens in UnitCreated)
		if self.mexDefId then
			self.buildPhase = "mex"
		end
	elseif self.buildPhase == "mex" then
		if self.mexCount < self.initialMexTarget then
			if not self:BuildMex() then
				-- No buildable spots nearby, move on
				self.buildPhase = "energy"
			end
		else
			self.buildPhase = "energy"
		end
	elseif self.buildPhase == "energy" then
		if self:BuildEnergy() then
			self.buildPhase = "factory"
		end
	elseif self.buildPhase == "factory" then
		if self.factoryBuilt then
			self.buildPhase = "expand"
		else
			self:BuildFactory()
		end
	elseif self.buildPhase == "expand" then
		self:ExpandEconomy()
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

function J4Logistics:UnitCreated(unit, unitDefId, teamId, builderId)
	if not unit then return end
	local uid = unit:ID()
	if unit:Team() ~= self.ai.id then return end

	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	if not def then return end

	-- Detect commander
	if COMMANDER_NAMES[def.name] then
		self.commanderId = uid
		self:DiscoverBuildOptions(defId)
		if self.mexDefId then
			self.buildPhase = "mex"
		end
		self.ai:Log("j4_commander_detected", { unit_id = uid, unit_name = def.name })
	end
end

function J4Logistics:UnitBuilt(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()
	if unit:Team() ~= self.ai.id then return end

	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	if not def then return end

	-- Track mex completion
	if def.extractsMetal and def.extractsMetal > 0 then
		self.mexCount = self.mexCount + 1
		self.ai:Log("j4_mex_complete", { count = self.mexCount })
	end

	-- Track energy completion
	if self.energyDefId and defId == self.energyDefId then
		self.energyCount = self.energyCount + 1
	end

	-- Track factory completion
	if def.isFactory then
		self.factoryBuilt = true
		self.factoryBuildPending = false
		if self.buildPhase == "factory" then
			self.buildPhase = "expand"
		end
		self.ai:Log("j4_factory_complete", { factory_name = def.name, count = self.ai.unitCount.factories })
	end

	-- Track nano turret completion — guard the nearest factory so it auto-assists
	if self.nanoTurretDefId and defId == self.nanoTurretDefId then
		self.nanoTurretCount = self.nanoTurretCount + 1
		self.nanoTurretOrdered = false

		-- Issue guard order on nearest factory so the nano assists production
		for fid, _ in pairs(self.ai.units.factories) do
			if spGetUnitDefID(fid) then
				-- CMD.GUARD = 25
				self.ai:SendOrder(uid, 25, { fid }, 0)
				break
			end
		end

		self.ai:Log("j4_nano_complete", {
			nano_name = def.name,
			count = self.nanoTurretCount,
		})
	end

	-- Track constructor completion with role assignment
	-- First constructor: base_support (energy + nanos, stays near base)
	-- Additional constructors: expand (mexes, goes outward)
	if self.ai.units.constructors and self.ai.units.constructors[uid] then
		local role = self.constructorCount == 0 and "base_support" or "expand"
		self.constructors[uid] = { defId = defId, task = "idle", targetId = nil, role = role }
		self.constructorCount = self.constructorCount + 1
		self.ai:Log("j4_constructor_ready", {
			unit_id = uid,
			unit_name = def.name,
			count = self.constructorCount,
			role = role,
		})

		-- Discover nano turret from first constructor's build options
		if not self.nanoTurretDefId then
			self:DiscoverConstructorBuildOptions(defId)
		end
	end
end

function J4Logistics:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	if uid == self.commanderId then
		self.commanderId = nil
		self.ai:Log("j4_commander_lost", {})
	end

	if self.constructors[uid] then
		-- Reset pending flags if this constructor was building something
		if self.constructors[uid].task == "build_nano" then
			self.nanoTurretOrdered = false
		elseif self.constructors[uid].task == "build_factory" then
			self.factoryBuildPending = false
		end
		self.constructors[uid] = nil
		self.constructorCount = self.constructorCount - 1
		self.ai:Log("j4_constructor_lost", { unit_id = uid, count = self.constructorCount })
	end
end
