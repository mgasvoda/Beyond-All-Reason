-- J2 Intelligence — Scouting & Enemy Intel
-- Tracks enemy positions, manages scout units, provides targeting info to J3.

J2Intelligence = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitCommands = Spring.GetUnitCommands
local spGetGroundHeight = Spring.GetGroundHeight

function J2Intelligence:Name()
	return "J2Intelligence"
end

function J2Intelligence:internalName()
	return "j2"
end

function J2Intelligence:Init()
	self.estimatedEnemyBase = nil  -- {x, y, z} set after game start
	self.enemyPositions = {}       -- {[unitId] = {x, z, name, lastSeen}}
	self.scoutIds = {}             -- {[unitId] = true}
	self.scoutCount = 0
	self.maxScouts = 2
	self.scoutsRequested = 0
	self.scoutWaypoints = {}
	self.scoutWaypointIdx = {}     -- {[unitId] = currentIdx}
	self.baseEstimateSet = false

	self.ai:Log("j2_init", {})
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
		-- Map quadrant centers
		{ x = mapSizeX * 0.25, z = mapSizeZ * 0.25 },
		{ x = mapSizeX * 0.75, z = mapSizeZ * 0.25 },
		{ x = mapSizeX * 0.75, z = mapSizeZ * 0.75 },
		{ x = mapSizeX * 0.25, z = mapSizeZ * 0.75 },
		-- Map center
		{ x = mapSizeX * 0.5, z = mapSizeZ * 0.5 },
	}

	-- Add estimated enemy base as first priority waypoint
	if self.estimatedEnemyBase then
		table.insert(self.scoutWaypoints, 1, {
			x = self.estimatedEnemyBase.x,
			z = self.estimatedEnemyBase.z,
		})
	end
end

function J2Intelligence:RefineEnemyBase()
	-- Average position of known enemy static buildings
	local sumX, sumZ, count = 0, 0, 0
	for uid, data in pairs(self.enemyPositions) do
		-- Only use buildings (no speed) for base estimation
		if data.isBuilding then
			sumX = sumX + data.x
			sumZ = sumZ + data.z
			count = count + 1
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
-- Public API for J3
------------------------------------------------------------------------

function J2Intelligence:GetBestAttackTarget()
	local frame = spGetGameFrame()
	local sumX, sumZ, count = 0, 0, 0

	for uid, data in pairs(self.enemyPositions) do
		-- Only use recent sightings (last 60 seconds = 1800 frames)
		if frame - data.lastSeen < 1800 then
			sumX = sumX + data.x
			sumZ = sumZ + data.z
			count = count + 1
		end
	end

	if count > 0 then
		local avgX = sumX / count
		local avgZ = sumZ / count
		return {
			x = avgX,
			y = spGetGroundHeight(avgX, avgZ) or 0,
			z = avgZ,
		}
	end

	return self.estimatedEnemyBase
end

function J2Intelligence:GetEstimatedEnemyBase()
	return self.estimatedEnemyBase
end

------------------------------------------------------------------------
-- Scout Management
------------------------------------------------------------------------

function J2Intelligence:SendScoutToExplore(uid)
	if not self.scoutWaypoints or #self.scoutWaypoints == 0 then return end

	-- Get or initialize waypoint index for this scout
	local idx = self.scoutWaypointIdx[uid] or 1
	local waypoint = self.scoutWaypoints[idx]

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

function J2Intelligence:ClaimScout(uid)
	if self.scoutIds[uid] then return false end
	self.scoutIds[uid] = true
	self.scoutCount = self.scoutCount + 1
	self.scoutsRequested = math.max(0, self.scoutsRequested - 1)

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

	-- Request scouts from J1 if needed
	if self.ai.j1 and self.scoutCount < self.maxScouts
		and self.scoutsRequested < (self.maxScouts - self.scoutCount) then
		self.ai.j1:RequestUnit("scout", 8)  -- high priority for early scouting
		self.scoutsRequested = self.scoutsRequested + 1
	end

	-- Direct idle scouts to next waypoint
	for uid, _ in pairs(self.scoutIds) do
		if spGetUnitDefID(uid) then
			local cmds = spGetUnitCommands(uid, 1)
			if cmds and #cmds == 0 then
				self:SendScoutToExplore(uid)
			end
		end
	end

	-- Prune old enemy sightings (older than 2 minutes = 3600 frames)
	for uid, data in pairs(self.enemyPositions) do
		if frame - data.lastSeen > 3600 then
			self.enemyPositions[uid] = nil
		end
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

	self.enemyPositions[unitID] = {
		x = x,
		z = z,
		name = def and def.name or "unknown",
		lastSeen = spGetGameFrame(),
		isBuilding = isBuilding,
	}

	-- Refine enemy base estimate when we spot enemy buildings
	if isBuilding then
		self:RefineEnemyBase()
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

	if self.scoutIds[uid] then
		self.scoutIds[uid] = nil
		self.scoutWaypointIdx[uid] = nil
		self.scoutCount = self.scoutCount - 1
		self.ai:Log("j2_scout_lost", { unit_id = uid, scout_count = self.scoutCount })
	end
end
