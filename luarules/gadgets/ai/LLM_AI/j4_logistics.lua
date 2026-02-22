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

-- T2 transition thresholds
local T2_METAL_INCOME_THRESHOLD = 20  -- metal/s to trigger T2
local T2_ATTACK_COOLDOWN = 900        -- 30s after combat unit loss before T2 is safe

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

	-- T2 phase tracking
	self.t2Phase = "none"              -- none → build_factory → build_constructor → upgrade_mexes → t2_active
	self.t2FactoryDefId = nil          -- discovered T2 factory def
	self.t2FactoryBuilt = false        -- T2 factory completed
	self.t2FactoryBuildPending = false -- T2 factory construction ordered
	self.t2Constructors = {}           -- {[unitId] = {defId, task}}
	self.t2ConstructorCount = 0
	self.t2ConstructorReady = false    -- at least one T2 constructor built
	-- T2 build options (discovered from T2 constructor)
	self.fusionDefId = nil
	self.mohoMexDefId = nil
	self.antiNukeDefId = nil
	self.advancedAADefId = nil
	self.fusionCount = 0
	self.antiNukeBuilt = false
	self.advancedAACount = 0
	-- Attack tracking for safe T2 transition
	self.lastAttackFrame = 0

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

	-- T2 constructor need (highest priority when in build_constructor phase)
	if self.t2Phase == "build_constructor" and self.t2ConstructorCount == 0 then
		local pending = self.ai.j1 and self.ai.j1:GetPendingCount("t2_constructor") or 0
		if pending == 0 then
			return { category = "t2_constructor", priority = 7 }
		end
	end

	-- T1 constructor need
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
-- T2 Factory Discovery
------------------------------------------------------------------------

-- Scan T1 constructor build options for a T2 factory
function J4Logistics:DiscoverT2FactoryFromConstructor(conDefId)
	local buildOptions = UnitDefs[conDefId].buildOptions
	if not buildOptions then return end

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def and def.isFactory then
			local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
			if techLevel >= 2 then
				self.t2FactoryDefId = optDefId
				self.ai:Log("j4_t2_factory_discovered", {
					factory_name = def.name,
					factory_cost = def.metalCost,
				})
				return
			end
		end
	end
end

-- Scan T2 constructor build options for fusion, moho mex, anti-nuke, advanced AA
function J4Logistics:DiscoverT2BuildOptions(t2ConDefId)
	local buildOptions = UnitDefs[t2ConDefId].buildOptions
	if not buildOptions then return end

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def then
			-- Fusion reactor: high energy production, static, not mex/factory
			if not self.fusionDefId
				and def.energyMake and def.energyMake > 200
				and not (def.extractsMetal and def.extractsMetal > 0)
				and not def.isFactory
				and (not def.speed or def.speed == 0) then
				self.fusionDefId = optDefId
			end

			-- Moho mex: extracts metal with techlevel >= 2
			if not self.mohoMexDefId
				and def.extractsMetal and def.extractsMetal > 0 then
				local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
				if techLevel >= 2 then
					self.mohoMexDefId = optDefId
				end
			end

			-- Anti-nuke
			if not self.antiNukeDefId
				and def.customParams and def.customParams.unitgroup == "antinuke" then
				self.antiNukeDefId = optDefId
			end

			-- Advanced AA (flak): static AA with techlevel >= 2
			if not self.advancedAADefId
				and def.customParams and def.customParams.unitgroup == "aa"
				and (not def.speed or def.speed == 0) then
				local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
				if techLevel >= 2 then
					self.advancedAADefId = optDefId
				end
			end
		end
	end

	self.ai:Log("j4_t2_build_options", {
		fusion = self.fusionDefId and UnitDefs[self.fusionDefId].name or "none",
		moho_mex = self.mohoMexDefId and UnitDefs[self.mohoMexDefId].name or "none",
		anti_nuke = self.antiNukeDefId and UnitDefs[self.antiNukeDefId].name or "none",
		advanced_aa = self.advancedAADefId and UnitDefs[self.advancedAADefId].name or "none",
	})
end

------------------------------------------------------------------------
-- T2 Transition Logic
------------------------------------------------------------------------

function J4Logistics:ShouldStartT2()
	if self.t2Phase ~= "none" then return false end
	if not self.t2FactoryDefId then return false end

	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	if not mInc or mInc < T2_METAL_INCOME_THRESHOLD then return false end

	-- Don't start T2 if under recent attack
	local frame = spGetGameFrame()
	if self.lastAttackFrame > 0 and frame - self.lastAttackFrame < T2_ATTACK_COOLDOWN then
		return false
	end

	return true
end

-- Generic structure placement near base using spiral offset search
function J4Logistics:BuildStructureNearBase(builderId, structDefId, logEvent)
	if not builderId or not structDefId then return false end

	-- Anchor near existing factory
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
	if not baseX then
		local x, _, z = spGetUnitPosition(builderId)
		baseX, baseZ = x, z
	end
	if not baseX then return false end

	-- Spiral offset search
	local offsets = {
		{128, 0}, {-128, 0}, {0, 128}, {0, -128},
		{256, 0}, {-256, 0}, {0, 256}, {0, -256},
		{128, 128}, {-128, 128}, {128, -128}, {-128, -128},
		{256, 128}, {-256, 128}, {128, 256}, {-128, 256},
		{384, 0}, {-384, 0}, {0, 384}, {0, -384},
		{256, 256}, {-256, 256}, {256, -256}, {-256, -256},
	}

	for _, off in ipairs(offsets) do
		local tx = baseX + off[1]
		local tz = baseZ + off[2]
		local bx, by, bz = spPos2BuildPos(structDefId, tx, spGetGroundHeight(tx, tz) or 0, tz)
		local canBuild = spTestBuildOrder(structDefId, bx, by, bz, 0)
		if canBuild and canBuild > 0 then
			self.ai:SendOrder(builderId, -structDefId, { bx, by, bz, 0 }, 0)
			self.ai:Log(logEvent, {
				struct_name = UnitDefs[structDefId].name,
				target_x = bx,
				target_z = bz,
				builder_id = builderId,
			})
			return true
		end
	end
	return false
end

-- Upgrade nearest T1 mex to moho
function J4Logistics:UpgradeNextMex(builderId)
	if not self.mohoMexDefId then return false end

	local bx, _, bz = spGetUnitPosition(builderId)
	if not bx then return false end

	local bestDist = math.huge
	local bestMexId = nil
	local bestPos = nil

	for mexId, mexData in pairs(self.ai.units.mexes) do
		if mexData.techLevel < 2 and spGetUnitDefID(mexId) then
			local mx, my, mz = spGetUnitPosition(mexId)
			if mx then
				local dx = mx - bx
				local dz = mz - bz
				local dist = dx * dx + dz * dz
				if dist < bestDist then
					bestDist = dist
					bestMexId = mexId
					bestPos = { x = mx, y = my, z = mz }
				end
			end
		end
	end

	if not bestMexId or not bestPos then return false end

	-- Issue build order for moho at T1 mex position (engine overbuild handles replacement)
	self.ai:SendOrder(builderId, -self.mohoMexDefId, { bestPos.x, bestPos.y, bestPos.z, 0 }, 0)
	self.ai:Log("j4_upgrade_mex", {
		mex_id = bestMexId,
		target_x = bestPos.x,
		target_z = bestPos.z,
		builder_id = builderId,
	})
	return true
end

-- Check if any T1 mexes remain for upgrade
function J4Logistics:HasT1Mexes()
	for mexId, mexData in pairs(self.ai.units.mexes) do
		if mexData.techLevel < 2 and spGetUnitDefID(mexId) then
			return true
		end
	end
	return false
end

------------------------------------------------------------------------
-- T2 Constructor Task Assignment
------------------------------------------------------------------------

function J4Logistics:AssignT2ConstructorTasks()
	for conId, conData in pairs(self.t2Constructors) do
		if not spGetUnitDefID(conId) then
			self.t2Constructors[conId] = nil
			self.t2ConstructorCount = self.t2ConstructorCount - 1
		else
			local cmds = spGetUnitCommands(conId, 1)
			if cmds and #cmds == 0 then
				self:AssignT2ConstructorTask(conId, conData)
			end
		end
	end
end

function J4Logistics:AssignT2ConstructorTask(conId, conData)
	-- Priority 1: Upgrade nearest T1 mex to moho
	if self:UpgradeNextMex(conId) then
		conData.task = "upgrade_mex"
		self.ai:Log("j4_t2_constructor_task", { unit_id = conId, task = "upgrade_mex" })
		return
	end

	-- Priority 2: Build anti-nuke (if enemy has T2, only need 1)
	if not self.antiNukeBuilt and self.antiNukeDefId then
		local enemyHasT2 = self.ai.j2 and self.ai.j2:EnemyHasT2()
		if enemyHasT2 then
			if self:BuildStructureNearBase(conId, self.antiNukeDefId, "j4_build_anti_nuke") then
				conData.task = "build_anti_nuke"
				self.ai:Log("j4_t2_constructor_task", { unit_id = conId, task = "build_anti_nuke" })
				return
			end
		end
	end

	-- Priority 3: Build advanced AA (if enemy has air, cap at 2)
	if self.advancedAADefId and self.advancedAACount < 2 then
		local enemyHasAir = self.ai.j2 and self.ai.j2:EnemyHasAir()
		if enemyHasAir then
			if self:BuildStructureNearBase(conId, self.advancedAADefId, "j4_build_advanced_aa") then
				conData.task = "build_advanced_aa"
				self.ai:Log("j4_t2_constructor_task", { unit_id = conId, task = "build_advanced_aa" })
				return
			end
		end
	end

	-- Priority 4: Build fusion (when energy tight or metal floating)
	if self.fusionDefId then
		local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
		local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")
		local energyTight = eInc and eExp and eExp > 0 and eInc < eExp * 1.3
		local metalFloating = mCur and mStor and mStor > 0 and mCur > mStor * 0.5
		if energyTight or metalFloating then
			if self:BuildStructureNearBase(conId, self.fusionDefId, "j4_build_fusion") then
				conData.task = "build_fusion"
				self.ai:Log("j4_t2_constructor_task", { unit_id = conId, task = "build_fusion" })
				return
			end
		end
	end

	-- Priority 5: Fallback — build T1 energy
	if self:BuildEnergyWith(conId) then
		conData.task = "build_energy"
		self.ai:Log("j4_t2_constructor_task", { unit_id = conId, task = "build_energy" })
		return
	end
end

------------------------------------------------------------------------
-- Build Power Allocation
------------------------------------------------------------------------

function J4Logistics:ShouldPauseFactory()
	-- Pause factory production when stalling AND T2 constructor is building high-cost project
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	local metalStalling = mInc and mExp and mExp > 0 and mInc < mExp * 0.9
	local energyStalling = eInc and eExp and eExp > 0 and eInc < eExp * 0.9

	if not (metalStalling or energyStalling) then return false end

	-- Check if any T2 constructor is actively building a high-cost project
	for conId, conData in pairs(self.t2Constructors) do
		if conData.task == "build_fusion" or conData.task == "build_anti_nuke"
			or conData.task == "upgrade_mex" then
			local cmds = spGetUnitCommands(conId, 1)
			if cmds and #cmds > 0 then
				return true
			end
		end
	end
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
			-- Skip constructors assigned to build T2 factory (managed by phase machine)
			if conData.task == "build_t2_factory" then
				-- Only clear the task if the constructor is truly idle (order failed or completed)
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds == 0 and self.t2FactoryBuilt then
					conData.task = "idle"
				end
			else
				-- Check if idle (no commands)
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds == 0 then
					self:AssignSingleConstructor(conId, conData)
				end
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
		t2_phase = self.t2Phase,
		t2_factory_built = self.t2FactoryBuilt,
		t2_constructor_count = self.t2ConstructorCount,
		fusion_count = self.fusionCount,
		anti_nuke_built = self.antiNukeBuilt,
		advanced_aa_count = self.advancedAACount,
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
		-- T2 phase state machine (runs before constructor assignment to reserve builders)
		if self.t2Phase == "none" then
			if self:ShouldStartT2() then
				self.t2Phase = "build_factory"
				self.ai:Log("j4_t2_transition_start", {
					metal_income = select(4, spGetTeamResources(self.ai.id, "metal")) or 0,
				})
			end
		elseif self.t2Phase == "build_factory" then
			if self.t2FactoryBuilt then
				self.t2Phase = "build_constructor"
				self.ai:Log("j4_t2_phase_advance", { phase = "build_constructor" })
			elseif self.t2FactoryBuildPending then
				-- Only reset if the assigned builder is dead (not just idle — it may be walking)
				local builderAlive = false
				for conId, conData in pairs(self.constructors) do
					if conData.task == "build_t2_factory" then
						if spGetUnitDefID(conId) then
							builderAlive = true
						else
							conData.task = "idle"
						end
						break
					end
				end
				-- Check commander fallback
				if not builderAlive and self.commanderId and spGetUnitDefID(self.commanderId) then
					builderAlive = true  -- commander may be building it
				end
				if not builderAlive then
					self.t2FactoryBuildPending = false
				end
			else
				-- Find an idle T1 constructor to build T2 factory
				for conId, conData in pairs(self.constructors) do
					if spGetUnitDefID(conId) then
						local cmds = spGetUnitCommands(conId, 1)
						if cmds and #cmds == 0 then
							if self:BuildStructureNearBase(conId, self.t2FactoryDefId, "j4_build_t2_factory") then
								self.t2FactoryBuildPending = true

								conData.task = "build_t2_factory"
								break
							end
						end
					end
				end
				-- Fallback: use commander if no constructors available
				if not self.t2FactoryBuildPending and self.commanderId and spGetUnitDefID(self.commanderId) then
					local cmds = spGetUnitCommands(self.commanderId, 1)
					if cmds and #cmds == 0 then
						if self:BuildStructureNearBase(self.commanderId, self.t2FactoryDefId, "j4_build_t2_factory") then
							self.t2FactoryBuildPending = true
							self.t2FactoryOrderFrame = frame
						end
					end
				end
			end
		elseif self.t2Phase == "build_constructor" then
			-- J1 handles building T2 constructor via GetProductionNeed()
			if self.t2ConstructorReady then
				self.t2Phase = "upgrade_mexes"
				self.ai:Log("j4_t2_phase_advance", { phase = "upgrade_mexes" })
			end
		elseif self.t2Phase == "upgrade_mexes" then
			if self.t2ConstructorCount > 0 then
				self:AssignT2ConstructorTasks()
				if not self:HasT1Mexes() then
					self.t2Phase = "t2_active"
					self.ai:Log("j4_t2_phase_advance", { phase = "t2_active" })
				end
			else
				-- All T2 constructors lost — revert to build_constructor
				self.t2ConstructorReady = false
				self.t2Phase = "build_constructor"
				self.ai:Log("j4_t2_phase_revert", { phase = "build_constructor" })
			end
		elseif self.t2Phase == "t2_active" then
			if self.t2ConstructorCount > 0 then
				self:AssignT2ConstructorTasks()
			else
				-- All T2 constructors lost — revert to build_constructor
				self.t2ConstructorReady = false
				self.t2Phase = "build_constructor"
				self.ai:Log("j4_t2_phase_revert", { phase = "build_constructor" })
			end
		end

		-- Assign T1 constructor tasks (after T2 phase machine to respect reserved builders)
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
		local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
		self.factoryBuilt = true
		self.factoryBuildPending = false
		if self.buildPhase == "factory" then
			self.buildPhase = "expand"
		end
		-- T2 factory completion
		if techLevel >= 2 then
			self.t2FactoryBuilt = true
			self.t2FactoryBuildPending = false
			self.ai:Log("j4_t2_factory_complete", { factory_name = def.name })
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

	-- Track T2 build completion counts
	if self.fusionDefId and defId == self.fusionDefId then
		self.fusionCount = self.fusionCount + 1
		self.ai:Log("j4_fusion_complete", { count = self.fusionCount })
	end
	if self.antiNukeDefId and defId == self.antiNukeDefId then
		self.antiNukeBuilt = true
		self.ai:Log("j4_anti_nuke_complete", {})
	end
	if self.advancedAADefId and defId == self.advancedAADefId then
		self.advancedAACount = self.advancedAACount + 1
		self.ai:Log("j4_advanced_aa_complete", { count = self.advancedAACount })
	end

	-- Track constructor completion with role assignment
	-- First constructor: base_support (energy + nanos, stays near base)
	-- Additional constructors: expand (mexes, goes outward)
	-- Only track true constructors (no weapons) — some combat units like armspid have isBuilder
	local isTrueConstructor = self.ai.units.constructors and self.ai.units.constructors[uid]
		and (not def.weapons or #def.weapons == 0)
	if isTrueConstructor then
		local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
		if techLevel >= 2 then
			-- T2 constructor
			self.t2Constructors[uid] = { defId = defId, task = "idle" }
			self.t2ConstructorCount = self.t2ConstructorCount + 1
			self.t2ConstructorReady = true
			self:DiscoverT2BuildOptions(defId)
			self.ai:Log("j4_t2_constructor_ready", {
				unit_id = uid,
				unit_name = def.name,
				count = self.t2ConstructorCount,
			})
		else
			-- T1 constructor
			local role = self.constructorCount == 0 and "base_support" or "expand"
			self.constructors[uid] = { defId = defId, task = "idle", targetId = nil, role = role }
			self.constructorCount = self.constructorCount + 1
			self.ai:Log("j4_constructor_ready", {
				unit_id = uid,
				unit_name = def.name,
				count = self.constructorCount,
				role = role,
			})

			-- Discover nano turret and T2 factory from first T1 constructor's build options
			if not self.nanoTurretDefId then
				self:DiscoverConstructorBuildOptions(defId)
			end
			if not self.t2FactoryDefId then
				self:DiscoverT2FactoryFromConstructor(defId)
			end
		end
	end
end

function J4Logistics:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	if uid == self.commanderId then
		self.commanderId = nil
		-- Reset T2 factory pending if commander was building it
		if self.t2FactoryBuildPending then
			self.t2FactoryBuildPending = false
		end
		self.ai:Log("j4_commander_lost", {})
	end

	if self.constructors[uid] then
		-- Reset pending flags if this constructor was building something
		if self.constructors[uid].task == "build_nano" then
			self.nanoTurretOrdered = false
		elseif self.constructors[uid].task == "build_factory" then
			self.factoryBuildPending = false
		elseif self.constructors[uid].task == "build_t2_factory" then
			self.t2FactoryBuildPending = false
		end
		self.constructors[uid] = nil
		self.constructorCount = self.constructorCount - 1
		self.ai:Log("j4_constructor_lost", { unit_id = uid, count = self.constructorCount })
	end

	-- T2 constructor deaths
	if self.t2Constructors[uid] then
		self.t2Constructors[uid] = nil
		self.t2ConstructorCount = self.t2ConstructorCount - 1
		if self.t2ConstructorCount <= 0 then
			self.t2ConstructorReady = false
		end
		self.ai:Log("j4_t2_constructor_lost", { unit_id = uid, count = self.t2ConstructorCount })
	end

	-- Track combat unit deaths for T2 transition safety
	if self.ai.units.mobile[uid] then
		self.lastAttackFrame = spGetGameFrame()
	end
end
