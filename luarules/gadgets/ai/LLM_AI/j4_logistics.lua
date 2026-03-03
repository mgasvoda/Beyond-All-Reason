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

-- Generate energy placement as compact 6x2 blocks with clear gaps between them
-- spacing: distance between buildings within a block
-- maxRadius: how far from center to place blocks
-- minRadius: factory exclusion zone (block centers must be at least this far)
local function GenerateEnergyBlockPositions(spacing, maxRadius, minRadius)
	local BLOCK_COLS = 6
	local BLOCK_ROWS = 2
	local blockW = (BLOCK_COLS - 1) * spacing
	local blockH = (BLOCK_ROWS - 1) * spacing
	local gap = 150  -- elmo gap between blocks for unit paths

	local stepX = blockW + gap
	local stepZ = blockH + gap
	local minRSq = minRadius * minRadius

	-- Center the grid symmetrically around origin
	local halfX = math.floor(maxRadius / stepX) * stepX
	local halfZ = math.floor(maxRadius / stepZ) * stepZ

	-- Collect block anchor points (centers of each 6x2 block)
	local anchors = {}
	for bx = -halfX, halfX, stepX do
		for bz = -halfZ, halfZ, stepZ do
			local distSq = bx * bx + bz * bz
			if distSq >= minRSq then
				anchors[#anchors + 1] = {bx, bz, distSq}
			end
		end
	end
	table.sort(anchors, function(a, b) return a[3] < b[3] end)

	-- Expand each anchor into individual building positions (6 cols x 2 rows)
	local positions = {}
	for _, a in ipairs(anchors) do
		local ox = a[1] - blockW * 0.5
		local oz = a[2] - blockH * 0.5
		for col = 0, BLOCK_COLS - 1 do
			for row = 0, BLOCK_ROWS - 1 do
				positions[#positions + 1] = {
					math.floor(ox + col * spacing),
					math.floor(oz + row * spacing),
				}
			end
		end
	end
	return positions
end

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

	-- Cached energy placement grid (generated on first use)
	self.energyOffsets = nil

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
-- Build Requests API (for unified allocation)
------------------------------------------------------------------------

function J4Logistics:GetBuildRequests()
	local requests = {}
	if not self.factoryBuilt then return requests end

	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	-- T2 constructor need (when in build_constructor phase)
	if self.t2Phase == "build_constructor" and self.t2ConstructorCount == 0 then
		local pending = self.ai.j1 and self.ai.j1:GetPendingCount("t2_constructor") or 0
		if pending == 0 then
			requests[#requests + 1] = {
				type = "t2_unit", priority = 7, unitCategory = "t2_constructor", source = "j4",
			}
		end
	end

	-- T1 constructor need
	local pending = self.ai.j1 and self.ai.j1:GetPendingCount("constructor") or 0
	local totalCons = self.constructorCount + pending
	if totalCons == 0 then
		requests[#requests + 1] = {
			type = "t1_unit", priority = 7, unitCategory = "constructor", source = "j4",
		}
	else
		local targetCons = math.min(3, math.max(1, math.floor((mInc or 0) / 4)))
		if totalCons < targetCons then
			requests[#requests + 1] = {
				type = "t1_unit", priority = 7, unitCategory = "constructor", source = "j4",
			}
		end
	end

	-- Mex upgrade (base constructor task, T2 constructors only)
	if self.mohoMexDefId and self:HasT1Mexes() and self.t2ConstructorCount > 0 then
		requests[#requests + 1] = {
			type = "base_building", priority = 8, buildDefId = self.mohoMexDefId,
			taskName = "upgrade_mex", source = "j4",
		}
	end

	-- Anti-nuke (base task, only if enemy has T2)
	if self.antiNukeDefId and not self.antiNukeBuilt then
		local enemyHasT2 = self.ai.j2 and self.ai.j2:EnemyHasT2()
		if enemyHasT2 then
			requests[#requests + 1] = {
				type = "base_building", priority = 7, buildDefId = self.antiNukeDefId,
				taskName = "build_anti_nuke", source = "j4",
			}
		end
	end

	-- Fusion reactor (base task, when energy tight or metal floating)
	if self.fusionDefId then
		local energyTight = eInc and eExp and eExp > 0 and eInc < eExp * 1.3
		local metalFloating = mCur and mStor and mStor > 0 and mCur > mStor * 0.5
		if energyTight or metalFloating then
			requests[#requests + 1] = {
				type = "base_building", priority = 6, buildDefId = self.fusionDefId,
				taskName = "build_fusion", source = "j4",
			}
		end
	end

	-- Nano turret (base task, only when floating on both resources)
	if self.nanoTurretDefId and not self.nanoTurretOrdered then
		local metalFloating = mCur and mStor and mStor > 0 and mCur > mStor * 0.5
		local energyFloating = eCur and eStor and eStor > 0 and eCur > eStor * 0.3
			and eInc and eExp and eExp > 0 and eInc > eExp * 1.3
		local mIncOk = mInc and mInc > (self.nanoTurretCount + 1) * 6
		if metalFloating and energyFloating and mIncOk then
			requests[#requests + 1] = {
				type = "base_building", priority = 4, buildDefId = self.nanoTurretDefId,
				taskName = "build_nano", source = "j4",
			}
		end
	end

	-- Energy stall fix (base task, high priority when actively stalling)
	if self.energyDefId and eInc and eExp and eExp > 0 and eInc < eExp * 1.1 then
		requests[#requests + 1] = {
			type = "base_building", priority = 6, buildDefId = self.energyDefId,
			taskName = "build_energy", source = "j4",
		}
	end

	-- Energy (base task, filler — always requested at low priority)
	if self.energyDefId then
		requests[#requests + 1] = {
			type = "base_building", priority = 2, buildDefId = self.energyDefId,
			taskName = "build_energy", source = "j4",
		}
	end

	-- Field mex (expand constructor task)
	if self.mexDefId then
		requests[#requests + 1] = {
			type = "field_building", priority = 5, buildDefId = self.mexDefId,
			taskName = "build_mex", source = "j4",
		}
	end

	-- Field energy stall fix
	if self.energyDefId and eInc and eExp and eExp > 0 and eInc < eExp * 1.1 then
		requests[#requests + 1] = {
			type = "field_building", priority = 6, buildDefId = self.energyDefId,
			taskName = "build_energy", source = "j4",
		}
	end

	return requests
end

------------------------------------------------------------------------
-- Build Option Discovery
------------------------------------------------------------------------

function J4Logistics:DiscoverBuildOptions(comDefId)
	local buildOptions = UnitDefs[comDefId].buildOptions
	if not buildOptions then return end

	local cheapestSolarCost = math.huge
	local cheapestWindCost = math.huge
	local solarDefId = nil
	local windDefId = nil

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

			-- Wind generator: variable energy based on wind speed
			if def.windGenerator and def.windGenerator > 0
				and not def.isFactory
				and not (def.speed and def.speed > 0) then
				local cost = def.metalCost or math.huge
				if cost < cheapestWindCost then
					cheapestWindCost = cost
					windDefId = optDefId
				end
			end

			-- Solar/static energy: fixed energy output, not a wind generator
			local producesEnergy = (def.energyMake and def.energyMake > 0)
				or (def.energyUpkeep and def.energyUpkeep < 0)
			if producesEnergy
				and not (def.windGenerator and def.windGenerator > 0)
				and not (def.extractsMetal and def.extractsMetal > 0)
				and not def.isFactory
				and not (def.speed and def.speed > 0) then
				local cost = def.metalCost or math.huge
				if cost < cheapestSolarCost then
					cheapestSolarCost = cost
					solarDefId = optDefId
				end
			end
		end
	end

	-- Choose energy type: wind if average wind speed > 14, else solar
	local avgWind = ((Game.windMin or 0) + (Game.windMax or 0)) * 0.5
	if windDefId and avgWind > 14 then
		self.energyDefId = windDefId
		self.energyName = UnitDefs[windDefId].name
	elseif solarDefId then
		self.energyDefId = solarDefId
		self.energyName = UnitDefs[solarDefId].name
	elseif windDefId then
		-- Fallback to wind if no solar available
		self.energyDefId = windDefId
		self.energyName = UnitDefs[windDefId].name
	end

	self.ai:Log("j4_build_options", {
		mex = self.mexName or "none",
		energy = self.energyName or "none",
		factory = self.factoryName or "none",
		avg_wind = avgWind,
		wind_unit = windDefId and UnitDefs[windDefId].name or "none",
		solar_unit = solarDefId and UnitDefs[solarDefId].name or "none",
	})
end

------------------------------------------------------------------------
-- Mex Spot Selection
------------------------------------------------------------------------

-- Nearest mex spot (used during opening)
-- rangeCenter: optional {x, y, z} — if set, maxRange is measured from this
--   point instead of from builderX/builderZ (prevents range drift)
function J4Logistics:FindNearestBuildableSpot(builderX, builderZ, maxRange, rangeCenter)
	local spots = self.ai.map:GetMetalSpots()
	if not self.mexDefId or not spots then return nil end

	local bestDist = math.huge
	local bestSpot = nil
	local maxRangeSq = maxRange and (maxRange * maxRange) or nil
	local rcX = rangeCenter and rangeCenter[1] or builderX
	local rcZ = rangeCenter and rangeCenter[3] or builderZ

	for i = 1, #spots do
		local spot = spots[i]
		-- Distance from builder (for "nearest" ranking)
		local dx = spot.x - builderX
		local dz = spot.z - builderZ
		local dist = dx * dx + dz * dz

		-- Distance from range center (for maxRange check)
		local inRange = true
		if maxRangeSq then
			local rx = spot.x - rcX
			local rz = spot.z - rcZ
			inRange = (rx * rx + rz * rz) <= maxRangeSq
		end

		if inRange and dist < bestDist then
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
-- rangeCenter: optional {x, y, z} — if set, maxRange is measured from this
--   point instead of from builderX/builderZ (prevents range drift)
function J4Logistics:FindBestBuildableSpot(builderX, builderZ, maxRange, rangeCenter)
	local spots = self.ai.map:GetMetalSpots()
	if not self.mexDefId or not spots then return nil end

	local mapCenterX = Game.mapSizeX * 0.5
	local mapCenterZ = Game.mapSizeZ * 0.5
	local frontBias = 0.3
	local rcX = rangeCenter and rangeCenter[1] or builderX
	local rcZ = rangeCenter and rangeCenter[3] or builderZ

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

		-- Range check against rangeCenter (not builder position)
		local inRange = true
		if maxRange then
			local rx = spot.x - rcX
			local rz = spot.z - rcZ
			inRange = math.sqrt(rx * rx + rz * rz) <= maxRange
		end

		if dist > 1 and inRange then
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

	-- Limit commander mex range: search from current position but measure
	-- distance from START position so the range circle doesn't drift
	local maxRange = nil
	if builderId == self.commanderId and self.ai._initialized and self.ai.startPos then
		local mapDiag = math.sqrt(Game.mapSizeX * Game.mapSizeX + Game.mapSizeZ * Game.mapSizeZ)
		maxRange = COM_MEX_RANGE_FRACTION * mapDiag
	end

	local spot
	if useFrontBias then
		spot = self:FindBestBuildableSpot(x, z, maxRange, self.ai.startPos)
	else
		spot = self:FindNearestBuildableSpot(x, z, maxRange, self.ai.startPos)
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

	-- Generate block-based placement on first call (cached for this energy type)
	if not self.energyOffsets then
		local def = UnitDefs[self.energyDefId]
		local isWind = def.windGenerator and def.windGenerator > 0
		-- Wind turbines are small (~32 elmo footprint), solar is larger (~64 elmo)
		local spacing = isWind and 56 or 96
		-- Reserve 200 elmos around factory for nano turrets + unit exit paths
		local factoryExclusion = 200
		self.energyOffsets = GenerateEnergyBlockPositions(spacing, 640, factoryExclusion)
	end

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

	local bx, by, bz, canBuild
	for _, off in ipairs(self.energyOffsets) do
		local tx = x + off[1]
		local tz = z + off[2]
		bx, by, bz = spPos2BuildPos(self.energyDefId, tx, spGetGroundHeight(tx, tz) or 0, tz)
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
-- Allocation Execution (called by J1)
------------------------------------------------------------------------

-- Find an idle builder for the given role ("base" or "field")
function J4Logistics:FindIdleBuilder(role)
	if role == "base" then
		-- Try T2 constructors first (highest buildSpeed for base tasks)
		for conId, conData in pairs(self.t2Constructors) do
			if spGetUnitDefID(conId) then
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds == 0 then
					return conId
				end
			end
		end
		-- Then base_support T1 constructors
		for conId, conData in pairs(self.constructors) do
			if conData.role == "base_support" and conData.task ~= "build_t2_factory" then
				if spGetUnitDefID(conId) then
					local cmds = spGetUnitCommands(conId, 1)
					if cmds and #cmds == 0 then
						return conId
					end
				end
			end
		end
		-- Then commander (if in expand phase and idle)
		if self.buildPhase == "expand" and self.commanderId and spGetUnitDefID(self.commanderId) then
			local cmds = spGetUnitCommands(self.commanderId, 1)
			if cmds and #cmds == 0 then
				return self.commanderId
			end
		end
	elseif role == "field" then
		-- Expand-role T1 constructors
		for conId, conData in pairs(self.constructors) do
			if conData.role == "expand" and conData.task ~= "build_t2_factory" then
				if spGetUnitDefID(conId) then
					local cmds = spGetUnitCommands(conId, 1)
					if cmds and #cmds == 0 then
						return conId
					end
				end
			end
		end
	end
	return nil
end

-- Execute an approved build request from J1's allocation
function J4Logistics:ExecuteApprovedBuild(req)
	local role = (req.type == "base_building") and "base" or "field"
	local builderId = self:FindIdleBuilder(role)
	if not builderId then return end

	local taskName = req.taskName
	if taskName == "upgrade_mex" then
		if self:UpgradeNextMex(builderId) then
			self:SetBuilderTask(builderId, "upgrade_mex")
		end
	elseif taskName == "build_anti_nuke" then
		if self:BuildStructureNearBase(builderId, self.antiNukeDefId, "j4_build_anti_nuke") then
			self:SetBuilderTask(builderId, "build_anti_nuke")
		end
	elseif taskName == "build_fusion" then
		if self:BuildStructureNearBase(builderId, self.fusionDefId, "j4_build_fusion") then
			self:SetBuilderTask(builderId, "build_fusion")
		end
	elseif taskName == "build_nano" then
		if self:BuildNanoTurretNearFactory(builderId) then
			self:SetBuilderTask(builderId, "build_nano")
		end
	elseif taskName == "build_energy" then
		if self:BuildEnergyWith(builderId) then
			self:SetBuilderTask(builderId, "build_energy")
		end
	elseif taskName == "build_mex" then
		if self:BuildMexWith(builderId, true) then
			self:SetBuilderTask(builderId, "build_mex")
		end
	end
end

-- Set task on the appropriate builder data table
function J4Logistics:SetBuilderTask(builderId, task)
	if self.t2Constructors[builderId] then
		self.t2Constructors[builderId].task = task
	elseif self.constructors[builderId] then
		self.constructors[builderId].task = task
	end
	-- Track commander allocation timing for ExpandEconomy fallback
	if builderId == self.commanderId then
		self.lastCommanderAllocFrame = spGetGameFrame()
	end
	self.ai:Log("j4_allocated_task", { builder_id = builderId, task = task })
end

------------------------------------------------------------------------
-- Constructor Lifecycle Management
------------------------------------------------------------------------

-- Prune dead constructors and clear stale T2 factory builder tasks
function J4Logistics:PruneDeadConstructors()
	for conId, conData in pairs(self.constructors) do
		if not spGetUnitDefID(conId) then
			if conData.task == "build_nano" then
				self.nanoTurretOrdered = false
			end
			self.constructors[conId] = nil
			self.constructorCount = self.constructorCount - 1
		else
			-- Clear T2 factory builder task if factory is done
			if conData.task == "build_t2_factory" then
				local cmds = spGetUnitCommands(conId, 1)
				if cmds and #cmds == 0 and self.t2FactoryBuilt then
					conData.task = "idle"
				end
			end
		end
	end

	-- Prune dead T2 constructors
	for conId, conData in pairs(self.t2Constructors) do
		if not spGetUnitDefID(conId) then
			self.t2Constructors[conId] = nil
			self.t2ConstructorCount = self.t2ConstructorCount - 1
		end
	end
end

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
		-- Prune dead constructors and clear stale tasks
		self:PruneDeadConstructors()

		-- T2 phase state machine (manages phase transitions; actual task assignment
		-- for T2 constructors now goes through J1 allocation via GetBuildRequests)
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
				-- Find an idle T1 constructor to build T2 factory (stays direct — special case)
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
			-- J1 handles building T2 constructor via GetBuildRequests()
			if self.t2ConstructorReady then
				self.t2Phase = "upgrade_mexes"
				self.ai:Log("j4_t2_phase_advance", { phase = "upgrade_mexes" })
			end
		elseif self.t2Phase == "upgrade_mexes" then
			if self.t2ConstructorCount > 0 then
				-- T2 constructor tasks now go through J1 allocation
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
			if self.t2ConstructorCount <= 0 then
				-- All T2 constructors lost — revert to build_constructor
				self.t2ConstructorReady = false
				self.t2Phase = "build_constructor"
				self.ai:Log("j4_t2_phase_revert", { phase = "build_constructor" })
			end
			-- T2 constructor tasks go through J1 allocation
		end

		-- T1 constructor tasks now go through J1 allocation (no more AssignConstructorTasks here)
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
		-- Commander expand tasks now go through J1 allocation as "base" builder.
		-- ExpandEconomy only runs as fallback when no allocation was made for the commander.
		-- J1 runs at offset 7 (after J4 at offset 3), so the commander stays idle here
		-- and gets assigned via ExecuteApprovedBuild from J1.
		-- Fallback: if commander has been idle for 2+ cycles (30 frames), force a build.
		if not self.lastCommanderAllocFrame then self.lastCommanderAllocFrame = 0 end
		if frame - self.lastCommanderAllocFrame > 30 then
			self:ExpandEconomy()
		end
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
	-- First constructor: expand (field — grab mexes for metal income ASAP)
	-- Additional constructors: base_support (energy + nanos, stays near base)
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
			-- T1 constructor: first goes to field for mexes, rest support base
			local role = self.constructorCount == 0 and "expand" or "base_support"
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

	-- Track combat unit deaths for T2 transition safety (exclude scouts —
	-- scout deaths in enemy territory are expected and don't indicate a base threat)
	if self.ai.units.mobile[uid] then
		local isScout = self.ai.j2 and self.ai.j2.scoutIds and self.ai.j2.scoutIds[uid]
		if not isScout then
			self.lastAttackFrame = spGetGameFrame()
		end
	end
end
