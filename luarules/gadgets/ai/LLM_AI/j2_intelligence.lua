-- J2 Intelligence — Scouting & Enemy Intel
-- Tracks enemy positions, manages scout units, provides targeting info to J3.
-- Maintains a threat grid (1024-elmo cells) for frontline detection and overmatch decisions.

J2Intelligence = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitCommands = Spring.GetUnitCommands
local spGetGroundHeight = Spring.GetGroundHeight

-- Commander names for threat decomposition
local COMMANDER_NAMES = {
	armcom = true,
	corcom = true,
	legcom = true,
}

-- Threat grid constants
local CELL_SIZE = 1024
local STALE_THRESHOLD = 3600       -- 2 minutes
local GRID_REBUILD_INTERVAL = 300  -- full rebuild every 10s as correction sweep

function J2Intelligence:Name()
	return "J2Intelligence"
end

function J2Intelligence:internalName()
	return "j2"
end

function J2Intelligence:Init()
	self.estimatedEnemyBase = nil  -- {x, y, z} set after game start
	self.enemyPositions = {}       -- {[unitId] = {x, z, name, lastSeen, isBuilding, metalCost, defId, cellIdx, archetype}}
	self.scoutIds = {}             -- {[unitId] = true}
	self.scoutCount = 0
	self.maxScouts = 2
	self.scoutWaypoints = {}
	self.scoutWaypointIdx = {}     -- {[unitId] = currentIdx}
	self.baseEstimateSet = false

	-- Threat grid
	self.gridCellsX = math.ceil(Game.mapSizeX / CELL_SIZE)
	self.gridCellsZ = math.ceil(Game.mapSizeZ / CELL_SIZE)
	self.threatGrid = {}           -- sparse: {[cellIdx] = totalMetalCost}
	self.lastGridRebuild = 0

	-- Archetype classification cache: {[defId] = archetype_string or false}
	self.archetypeCache = {}

	-- Enemy composition by archetype: {[archetype] = {count, metal}}
	self.enemyComposition = {}

	-- T2 detection
	self.enemyHasT2 = false
	self.enemyT2DetectedFrame = 0

	-- Performance counters (cumulative)
	self.totalEnemyKills = 0
	self.totalEnemyMetalKilled = 0
	self.totalEnemyBuildingsKilled = 0
	self.enemyComKilled = false
	self.scoutsLostTotal = 0

	self.ai:Log("j2_init", {
		grid_cells_x = self.gridCellsX,
		grid_cells_z = self.gridCellsZ,
	})
end

------------------------------------------------------------------------
-- Archetype Classification
------------------------------------------------------------------------

-- Classify a unit defId into an archetype string.
-- Returns: "air", "aa", "scout", "skirm", "raider", "assault", "riot", or nil (non-combat)
function J2Intelligence:ClassifyUnit(defId)
	if not defId then return nil end

	-- Check cache first
	local cached = self.archetypeCache[defId]
	if cached ~= nil then
		return cached or nil  -- false in cache means non-combat
	end

	local def = UnitDefs[defId]
	if not def then
		self.archetypeCache[defId] = false
		return nil
	end

	-- Skip buildings, unarmed units, and commanders
	if not def.speed or def.speed == 0 then
		self.archetypeCache[defId] = false
		return nil
	end
	if not def.weapons or #def.weapons == 0 then
		self.archetypeCache[defId] = false
		return nil
	end
	if COMMANDER_NAMES[def.name] then
		self.archetypeCache[defId] = false
		return nil
	end

	-- 1. Air units (bombers, fighters, gunships)
	if def.canFly then
		self.archetypeCache[defId] = "air"
		return "air"
	end

	-- 2. AA: check unitgroup tag (fast path), then weapon analysis
	if def.customParams and def.customParams.unitgroup == "aa" then
		self.archetypeCache[defId] = "aa"
		return "aa"
	end

	-- Analyze weapons: check for AA-only and find max ground weapon range
	local allAA = true
	local hasRealWeapon = false
	local maxGroundRange = 0
	for i = 1, #def.weapons do
		local weapon = def.weapons[i]
		local wDefId = weapon.weaponDef
		local wDef = wDefId and WeaponDefs[wDefId]
		if wDef and not (wDef.customParams and wDef.customParams.bogus) then
			hasRealWeapon = true
			-- Determine if this weapon can target ground units
			local canTargetGround = true
			if weapon.onlyTargets then
				canTargetGround = false
				for category, _ in pairs(weapon.onlyTargets) do
					if category ~= "vtol" then
						canTargetGround = true
						break
					end
				end
			end
			if canTargetGround then
				allAA = false
				if wDef.range and wDef.range > maxGroundRange then
					maxGroundRange = wDef.range
				end
			end
		end
	end

	if hasRealWeapon and allAA then
		self.archetypeCache[defId] = "aa"
		return "aa"
	end

	-- 3. Scout: very fast, very cheap
	if def.speed > 100 and def.metalCost < 40 then
		self.archetypeCache[defId] = "scout"
		return "scout"
	end

	-- 4. Skirm: long ground weapon range
	if maxGroundRange > 400 then
		self.archetypeCache[defId] = "skirm"
		return "skirm"
	end

	-- 5. Raider: fast and cheap
	if def.speed > 70 and def.metalCost < 100 then
		self.archetypeCache[defId] = "raider"
		return "raider"
	end

	-- 6. Assault: expensive
	if def.metalCost > 200 then
		self.archetypeCache[defId] = "assault"
		return "assault"
	end

	-- 7. Riot: fallback for remaining armed ground units
	self.archetypeCache[defId] = "riot"
	return "riot"
end

------------------------------------------------------------------------
-- Enemy Composition Tracking
------------------------------------------------------------------------

function J2Intelligence:AddToComposition(archetype, metalCost)
	if not archetype then return end
	local entry = self.enemyComposition[archetype]
	if not entry then
		entry = { count = 0, metal = 0 }
		self.enemyComposition[archetype] = entry
	end
	entry.count = entry.count + 1
	entry.metal = entry.metal + (metalCost or 0)
end

function J2Intelligence:RemoveFromComposition(archetype, metalCost)
	if not archetype then return end
	local entry = self.enemyComposition[archetype]
	if not entry then return end
	entry.count = entry.count - 1
	entry.metal = entry.metal - (metalCost or 0)
	if entry.count <= 0 then
		self.enemyComposition[archetype] = nil
	end
end

function J2Intelligence:RebuildComposition()
	for k in pairs(self.enemyComposition) do
		self.enemyComposition[k] = nil
	end
	for uid, data in pairs(self.enemyPositions) do
		if data.archetype then
			self:AddToComposition(data.archetype, data.metalCost)
		end
	end
end

function J2Intelligence:GetEnemyComposition()
	return self.enemyComposition
end

function J2Intelligence:EnemyHasT2()
	return self.enemyHasT2
end

function J2Intelligence:EnemyHasAir()
	local airData = self.enemyComposition.air
	return airData and airData.count > 0 or false
end

------------------------------------------------------------------------
-- Enemy Base Estimation
------------------------------------------------------------------------

function J2Intelligence:EstimateEnemyBase()
	if self.baseEstimateSet then return end
	if not self.ai._initialized then return end

	local mapSizeX = Game.mapSizeX
	local mapSizeZ = Game.mapSizeZ
	local startX = self.ai.startPos[1]
	local startZ = self.ai.startPos[3]

	-- Mirror our start position across map center
	local enemyX = mapSizeX - startX
	local enemyZ = mapSizeZ - startZ
	-- Clamp to valid map bounds
	enemyX = math.max(64, math.min(enemyX, mapSizeX - 64))
	enemyZ = math.max(64, math.min(enemyZ, mapSizeZ - 64))

	self.estimatedEnemyBase = {
		x = enemyX,
		y = spGetGroundHeight(enemyX, enemyZ) or 0,
		z = enemyZ,
	}
	self.baseEstimateSet = true

	-- Generate scout waypoints biased toward enemy half
	self:GenerateScoutWaypoints()

	self.ai:Log("j2_enemy_estimated", {
		enemy_x = enemyX,
		enemy_z = enemyZ,
	})
end

function J2Intelligence:GenerateScoutWaypoints()
	local mapSizeX = Game.mapSizeX
	local mapSizeZ = Game.mapSizeZ

	self.scoutWaypoints = {
		-- Map center (most valuable scouting location)
		{ x = mapSizeX * 0.5, z = mapSizeZ * 0.5 },
		-- Map quadrant centers
		{ x = mapSizeX * 0.25, z = mapSizeZ * 0.25 },
		{ x = mapSizeX * 0.75, z = mapSizeZ * 0.25 },
		{ x = mapSizeX * 0.75, z = mapSizeZ * 0.75 },
		{ x = mapSizeX * 0.25, z = mapSizeZ * 0.75 },
	}

	-- Add midpoint toward enemy (NOT the enemy base itself — scouts die there)
	if self.estimatedEnemyBase and self.ai._initialized and self.ai.startPos then
		local midX = (self.ai.startPos[1] + self.estimatedEnemyBase.x) * 0.5
		local midZ = (self.ai.startPos[3] + self.estimatedEnemyBase.z) * 0.5
		table.insert(self.scoutWaypoints, 1, { x = midX, z = midZ })
	end
end

function J2Intelligence:RefineEnemyBase()
	if not self.estimatedEnemyBase then return end

	-- Only refine from buildings NEAR the current estimate (within 2000 elmos)
	-- to avoid drifting from scattered forward mexes
	local estX = self.estimatedEnemyBase.x
	local estZ = self.estimatedEnemyBase.z
	local maxDist = 2000 * 2000

	local sumX, sumZ, count = 0, 0, 0
	for uid, data in pairs(self.enemyPositions) do
		if data.isBuilding then
			local dx = data.x - estX
			local dz = data.z - estZ
			if dx * dx + dz * dz < maxDist then
				sumX = sumX + data.x
				sumZ = sumZ + data.z
				count = count + 1
			end
		end
	end

	if count >= 2 then
		local newX = sumX / count
		local newZ = sumZ / count
		self.estimatedEnemyBase = {
			x = newX,
			y = spGetGroundHeight(newX, newZ) or 0,
			z = newZ,
		}
	end
end

------------------------------------------------------------------------
-- Threat Grid
------------------------------------------------------------------------

function J2Intelligence:PosToCell(x, z)
	local cx = math.floor(x / CELL_SIZE)
	local cz = math.floor(z / CELL_SIZE)
	cx = math.max(0, math.min(cx, self.gridCellsX - 1))
	cz = math.max(0, math.min(cz, self.gridCellsZ - 1))
	return cz * self.gridCellsX + cx, cx, cz
end

function J2Intelligence:CellToPos(cellIdx)
	local cx = cellIdx % self.gridCellsX
	local cz = math.floor(cellIdx / self.gridCellsX)
	local worldX = (cx + 0.5) * CELL_SIZE
	local worldZ = (cz + 0.5) * CELL_SIZE
	return worldX, worldZ
end

-- Sum enemy metal in target cell + 8 neighbors (3x3 area)
function J2Intelligence:GetAreaThreat(cellIdx)
	local cx = cellIdx % self.gridCellsX
	local cz = math.floor(cellIdx / self.gridCellsX)
	local total = 0
	for dz = -1, 1 do
		for dx = -1, 1 do
			local nx = cx + dx
			local nz = cz + dz
			if nx >= 0 and nx < self.gridCellsX and nz >= 0 and nz < self.gridCellsZ then
				local nIdx = nz * self.gridCellsX + nx
				total = total + (self.threatGrid[nIdx] or 0)
			end
		end
	end
	return total
end

-- Full recalculation from all tracked enemies (correction sweep)
function J2Intelligence:RebuildThreatGrid()
	for k in pairs(self.threatGrid) do
		self.threatGrid[k] = nil
	end
	for uid, data in pairs(self.enemyPositions) do
		if data.isArmed and data.cellIdx and data.metalCost then
			self.threatGrid[data.cellIdx] = (self.threatGrid[data.cellIdx] or 0) + data.metalCost
		end
	end
	self.lastGridRebuild = spGetGameFrame()
end

-- Subtract enemy's metal from its grid cell (only armed units are in the grid)
function J2Intelligence:RemoveFromGrid(data)
	if data.isArmed and data.cellIdx and data.metalCost then
		self.threatGrid[data.cellIdx] = (self.threatGrid[data.cellIdx] or 0) - data.metalCost
		if self.threatGrid[data.cellIdx] <= 0 then
			self.threatGrid[data.cellIdx] = nil
		end
	end
end

-- Sum commander metal in target cell + 8 neighbors (3x3 area)
function J2Intelligence:GetAreaCommanderThreat(cellIdx)
	local cx = cellIdx % self.gridCellsX
	local cz = math.floor(cellIdx / self.gridCellsX)
	local total = 0
	for uid, data in pairs(self.enemyPositions) do
		if data.isArmed and data.cellIdx then
			local dcx = data.cellIdx % self.gridCellsX
			local dcz = math.floor(data.cellIdx / self.gridCellsX)
			if math.abs(dcx - cx) <= 1 and math.abs(dcz - cz) <= 1 then
				local def = data.defId and UnitDefs[data.defId]
				if def and COMMANDER_NAMES[def.name] then
					total = total + data.metalCost
				end
			end
		end
	end
	return total
end

------------------------------------------------------------------------
-- Public API for J3
------------------------------------------------------------------------

function J2Intelligence:GetBestAttackTarget()
	-- Find nearest enemy-occupied cell from our start position
	if self.ai._initialized and self.ai.startPos then
		local startX = self.ai.startPos[1]
		local startZ = self.ai.startPos[3]
		local bestDist = math.huge
		local bestCellIdx = nil

		for cellIdx, metal in pairs(self.threatGrid) do
			if metal > 0 then
				local wx, wz = self:CellToPos(cellIdx)
				local dx = wx - startX
				local dz = wz - startZ
				local dist = dx * dx + dz * dz
				if dist < bestDist then
					bestDist = dist
					bestCellIdx = cellIdx
				end
			end
		end

		if bestCellIdx then
			local wx, wz = self:CellToPos(bestCellIdx)
			local areaThreat = self:GetAreaThreat(bestCellIdx)
			local comThreat = self:GetAreaCommanderThreat(bestCellIdx)
			return {
				x = wx,
				y = spGetGroundHeight(wx, wz) or 0,
				z = wz,
				threat = areaThreat,
				commander_threat = comThreat,
			}
		end
	end

	-- Fallback: estimated enemy base with zero threat (triggers old behavior in J3)
	if self.estimatedEnemyBase then
		return {
			x = self.estimatedEnemyBase.x,
			y = self.estimatedEnemyBase.y,
			z = self.estimatedEnemyBase.z,
			threat = 0,
		}
	end
	return nil
end

function J2Intelligence:GetEstimatedEnemyBase()
	return self.estimatedEnemyBase
end

------------------------------------------------------------------------
-- Production Triage API
------------------------------------------------------------------------

function J2Intelligence:GetProductionNeed()
	local pending = self.ai.j1 and self.ai.j1:GetPendingCount("scout") or 0
	if self.scoutCount + pending < self.maxScouts then
		return { category = "scout", priority = 8 }
	end
	return nil
end

function J2Intelligence:GetBuildRequests()
	local requests = {}
	local pending = self.ai.j1 and self.ai.j1:GetPendingCount("scout") or 0
	if self.scoutCount + pending < self.maxScouts then
		requests[#requests + 1] = {
			type = "t1_unit", priority = 8, unitCategory = "scout", source = "j2",
		}
	end
	return requests
end

------------------------------------------------------------------------
-- Scout Management
------------------------------------------------------------------------

function J2Intelligence:SendScoutToExplore(uid)
	if not self.scoutWaypoints or #self.scoutWaypoints == 0 then return end

	-- Get or initialize waypoint index for this scout
	local idx = self.scoutWaypointIdx[uid] or 1
	local waypoint = nil

	-- Try each waypoint starting from current index, skip high-threat areas
	for attempt = 1, #self.scoutWaypoints do
		local wp = self.scoutWaypoints[idx]
		if wp then
			local cellIdx = self:PosToCell(wp.x, wp.z)
			local areaThreat = self:GetAreaThreat(cellIdx)
			if areaThreat < 200 then
				waypoint = wp
				break
			end
		end
		idx = (idx % #self.scoutWaypoints) + 1
	end

	-- Fallback: if all waypoints are dangerous, pick the least threatening one
	if not waypoint then
		local bestThreat = math.huge
		for i, wp in ipairs(self.scoutWaypoints) do
			local cellIdx = self:PosToCell(wp.x, wp.z)
			local areaThreat = self:GetAreaThreat(cellIdx)
			if areaThreat < bestThreat then
				bestThreat = areaThreat
				waypoint = wp
				idx = i
			end
		end
	end

	if not waypoint then
		idx = 1
		waypoint = self.scoutWaypoints[1]
	end

	-- Advance to next waypoint for next time
	self.scoutWaypointIdx[uid] = (idx % #self.scoutWaypoints) + 1

	local y = spGetGroundHeight(waypoint.x, waypoint.z) or 0

	-- CMD.MOVE = 10
	self.ai:SendOrder(uid, 10, { waypoint.x, y, waypoint.z }, 0)
end

-- Check each scout for nearby threats and issue flee commands
function J2Intelligence:ManageScoutSafety()
	local DANGER_RADIUS_SQ = 800 * 800   -- flee if armed enemy within ~800 elmos
	local SAFE_DISTANCE = 1200            -- run this far from nearest threat

	for uid, _ in pairs(self.scoutIds) do
		if spGetUnitDefID(uid) then
			local sx, _, sz = spGetUnitPosition(uid)
			if sx then
				-- Find nearest armed enemy
				local nearestDistSq = math.huge
				local nearestX, nearestZ
				for enemyId, data in pairs(self.enemyPositions) do
					if data.isArmed then
						local dx = data.x - sx
						local dz = data.z - sz
						local distSq = dx * dx + dz * dz
						if distSq < nearestDistSq then
							nearestDistSq = distSq
							nearestX = data.x
							nearestZ = data.z
						end
					end
				end

				if nearestDistSq < DANGER_RADIUS_SQ and nearestX then
					-- Flee away from nearest threat
					local dx = sx - nearestX
					local dz = sz - nearestZ
					local dist = math.sqrt(dx * dx + dz * dz)
					if dist > 1 then
						local fleeX = sx + (dx / dist) * SAFE_DISTANCE
						local fleeZ = sz + (dz / dist) * SAFE_DISTANCE
						-- Clamp to map bounds
						fleeX = math.max(64, math.min(fleeX, Game.mapSizeX - 64))
						fleeZ = math.max(64, math.min(fleeZ, Game.mapSizeZ - 64))
						local fleeY = spGetGroundHeight(fleeX, fleeZ) or 0
						-- CMD.MOVE = 10
						self.ai:SendOrder(uid, 10, { fleeX, fleeY, fleeZ }, 0)
					end
				end
			end
		end
	end
end

function J2Intelligence:ClaimScout(uid)
	if self.scoutIds[uid] then return false end
	self.scoutIds[uid] = true
	self.scoutCount = self.scoutCount + 1

	self.ai:Log("j2_scout_claimed", { unit_id = uid, scout_count = self.scoutCount })
	self:SendScoutToExplore(uid)
	return true
end

------------------------------------------------------------------------
-- Update (every 30 frames, offset 0)
------------------------------------------------------------------------

function J2Intelligence:Update()
	local frame = spGetGameFrame()
	if frame % 30 ~= 0 then return end

	-- Estimate enemy base on first run
	self:EstimateEnemyBase()

	-- Prune dead scouts
	for uid, _ in pairs(self.scoutIds) do
		if not spGetUnitDefID(uid) then
			self.scoutIds[uid] = nil
			self.scoutWaypointIdx[uid] = nil
			self.scoutCount = self.scoutCount - 1
		end
	end

	-- Flee scouts from nearby threats (overrides current orders if in danger)
	self:ManageScoutSafety()

	-- Direct idle scouts to next waypoint (threat-aware waypoint selection)
	for uid, _ in pairs(self.scoutIds) do
		if spGetUnitDefID(uid) then
			local cmds = spGetUnitCommands(uid, 1)
			if cmds and #cmds == 0 then
				self:SendScoutToExplore(uid)
			end
		end
	end

	-- Prune old enemy sightings (older than 2 minutes)
	for uid, data in pairs(self.enemyPositions) do
		if frame - data.lastSeen > STALE_THRESHOLD then
			self:RemoveFromGrid(data)
			self:RemoveFromComposition(data.archetype, data.metalCost)
			self.enemyPositions[uid] = nil
		end
	end

	-- Periodic full grid + composition rebuild as correction sweep
	if frame - self.lastGridRebuild >= GRID_REBUILD_INTERVAL then
		self:RebuildThreatGrid()
		self:RebuildComposition()
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

function J2Intelligence:UnitEnteredLos(unitID, unitTeam, allyTeam, unitDefID)
	if unitTeam == self.ai.id then return end

	local x, y, z = spGetUnitPosition(unitID)
	if not x then return end

	local def = unitDefID and UnitDefs[unitDefID]
	local isBuilding = def and (not def.speed or def.speed == 0)
	local metalCost = def and def.metalCost or 0
	local isArmed = def and def.weapons and #def.weapons > 0
	local newCellIdx = self:PosToCell(x, z)

	-- Classify archetype for composition tracking
	local archetype = self:ClassifyUnit(unitDefID)

	-- Remove old cell and composition contribution if unit was previously tracked
	local old = self.enemyPositions[unitID]
	if old then
		self:RemoveFromGrid(old)
		self:RemoveFromComposition(old.archetype, old.metalCost)
	end

	self.enemyPositions[unitID] = {
		x = x,
		z = z,
		name = def and def.name or "unknown",
		lastSeen = spGetGameFrame(),
		isBuilding = isBuilding,
		isArmed = isArmed,
		metalCost = metalCost,
		defId = unitDefID,
		cellIdx = newCellIdx,
		archetype = archetype,
	}

	-- Update composition
	self:AddToComposition(archetype, metalCost)

	-- Only count armed units (combat + static defenses) in threat grid
	if isArmed then
		self.threatGrid[newCellIdx] = (self.threatGrid[newCellIdx] or 0) + metalCost
	end

	-- Refine enemy base estimate when we spot enemy buildings
	if isBuilding then
		self:RefineEnemyBase()
	end

	-- Detect enemy T2
	if not self.enemyHasT2 and def then
		local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
		if techLevel >= 2 then
			self.enemyHasT2 = true
			self.enemyT2DetectedFrame = spGetGameFrame()
			self.ai:Log("j2_enemy_t2_detected", {
				unit_name = def.name,
				unit_id = unitID,
			})
		end
	end
end

function J2Intelligence:UnitBuilt(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()
	if unit:Team() ~= self.ai.id then return end

	-- Try to claim as scout if we need scouts
	if self.scoutCount < self.maxScouts then
		local scoutDefId = self.ai.j1 and self.ai.j1:GetScoutDefId()
		if scoutDefId then
			local defId = spGetUnitDefID(uid)
			if defId == scoutDefId then
				self:ClaimScout(uid)
				return
			end
		end

		-- Fallback: claim any mobile unit if we have no scouts yet
		if self.scoutCount == 0 and self.ai.units.mobile[uid] then
			self:ClaimScout(uid)
		end
	end
end

function J2Intelligence:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	-- Handle scout deaths
	if self.scoutIds[uid] then
		self.scoutIds[uid] = nil
		self.scoutWaypointIdx[uid] = nil
		self.scoutCount = self.scoutCount - 1
		self.scoutsLostTotal = self.scoutsLostTotal + 1
		self.ai:Log("j2_scout_lost", { unit_id = uid, scout_count = self.scoutCount })
	end

	-- Handle enemy deaths: remove from tracking, update threat grid + composition, track kills
	local enemy = self.enemyPositions[uid]
	if enemy then
		self:RemoveFromGrid(enemy)
		self:RemoveFromComposition(enemy.archetype, enemy.metalCost)
		self.enemyPositions[uid] = nil

		-- Track kill statistics
		self.totalEnemyKills = self.totalEnemyKills + 1
		self.totalEnemyMetalKilled = self.totalEnemyMetalKilled + (enemy.metalCost or 0)
		if enemy.isBuilding then
			self.totalEnemyBuildingsKilled = self.totalEnemyBuildingsKilled + 1
		end
		-- Check for commander kill
		local def = enemy.defId and UnitDefs[enemy.defId]
		if def and (def.name == "armcom" or def.name == "corcom" or def.name == "legcom") then
			self.enemyComKilled = true
		end
	end
end

------------------------------------------------------------------------
-- Performance Metrics API
------------------------------------------------------------------------

function J2Intelligence:GetPerformanceMetrics()
	local enemyTracked = 0
	local enemyArmedTracked = 0
	local enemyBuildingsTracked = 0
	local enemyMetalTracked = 0
	for _, data in pairs(self.enemyPositions) do
		enemyTracked = enemyTracked + 1
		if data.isArmed then enemyArmedTracked = enemyArmedTracked + 1 end
		if data.isBuilding then enemyBuildingsTracked = enemyBuildingsTracked + 1 end
		enemyMetalTracked = enemyMetalTracked + (data.metalCost or 0)
	end
	-- Serialize enemy composition for logging
	local compSummary = {}
	for arch, data in pairs(self.enemyComposition) do
		compSummary[arch] = { count = data.count, metal = math.floor(data.metal) }
	end

	return {
		enemy_units_tracked = enemyTracked,
		enemy_armed_tracked = enemyArmedTracked,
		enemy_buildings_tracked = enemyBuildingsTracked,
		enemy_metal_tracked = enemyMetalTracked,
		enemy_composition = compSummary,
		scout_count = self.scoutCount,
		scouts_lost_total = self.scoutsLostTotal,
		total_enemy_kills = self.totalEnemyKills,
		total_enemy_metal_killed = self.totalEnemyMetalKilled,
		total_enemy_buildings_killed = self.totalEnemyBuildingsKilled,
		enemy_com_killed = self.enemyComKilled,
		enemy_has_t2 = self.enemyHasT2,
	}
end
