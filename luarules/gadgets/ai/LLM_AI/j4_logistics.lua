-- J4 Logistics — Economy Expansion
-- Manages commander as primary builder: mexes → energy → factory → expand loop.

J4Logistics = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitCommands = Spring.GetUnitCommands
local spTestBuildOrder = Spring.TestBuildOrder
local spPos2BuildPos = Spring.Pos2BuildPos
local spGetGroundHeight = Spring.GetGroundHeight
local spGetTeamResources = Spring.GetTeamResources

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

	self.ai:Log("j4_init", {})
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

			-- Energy: produces energy, not a mex, not a factory
			if def.energyMake and def.energyMake > 0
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
-- Building Logic (ported from Phase 0 ai.lua)
------------------------------------------------------------------------

function J4Logistics:FindNearestBuildableSpot(builderX, builderZ)
	local spots = self.ai.map:GetMetalSpots()
	if not self.mexDefId or not spots then return nil end

	local bestDist = math.huge
	local bestSpot = nil

	for i = 1, #spots do
		local spot = spots[i]
		local dx = spot.x - builderX
		local dz = spot.z - builderZ
		local dist = dx * dx + dz * dz

		if dist < bestDist then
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

function J4Logistics:BuildMex()
	if not self.commanderId or not self.mexDefId then return false end

	local x, _, z = spGetUnitPosition(self.commanderId)
	if not x then return false end

	local spot = self:FindNearestBuildableSpot(x, z)
	if not spot then
		self.ai:Log("j4_no_mex_spot", {})
		return false
	end

	self.ai:Log("j4_build_mex", {
		mex_type = self.mexName,
		target_x = spot.x,
		target_z = spot.z,
	})

	self.ai:SendOrder(self.commanderId, -self.mexDefId, { spot.x, spot.y, spot.z, 0 }, 0)
	return true
end

function J4Logistics:BuildEnergy()
	if not self.commanderId or not self.energyDefId then return false end

	local x, _, z = spGetUnitPosition(self.commanderId)
	if not x then return false end

	-- Build energy near commander
	local bx, by, bz = spPos2BuildPos(self.energyDefId, x + 64, spGetGroundHeight(x + 64, z) or 0, z)
	local canBuild = spTestBuildOrder(self.energyDefId, bx, by, bz, 0)

	-- Try a few offsets if first position is blocked
	if not canBuild or canBuild == 0 then
		local offsets = { {-64, 0}, {0, 64}, {0, -64}, {128, 0}, {-128, 0}, {0, 128}, {0, -128} }
		for _, off in ipairs(offsets) do
			bx, by, bz = spPos2BuildPos(self.energyDefId, x + off[1], spGetGroundHeight(x + off[1], z + off[2]) or 0, z + off[2])
			canBuild = spTestBuildOrder(self.energyDefId, bx, by, bz, 0)
			if canBuild and canBuild > 0 then
				break
			end
		end
	end

	if not canBuild or canBuild == 0 then
		self.ai:Log("j4_no_energy_spot", {})
		return false
	end

	self.ai:Log("j4_build_energy", {
		energy_type = self.energyName,
		target_x = bx,
		target_z = bz,
	})

	self.ai:SendOrder(self.commanderId, -self.energyDefId, { bx, by, bz, 0 }, 0)
	return true
end

function J4Logistics:BuildFactory()
	if not self.commanderId or not self.factoryDefId then return false end

	local x, _, z = spGetUnitPosition(self.commanderId)
	if not x then return false end

	-- Build factory near commander but offset
	local bx, by, bz = spPos2BuildPos(self.factoryDefId, x + 96, spGetGroundHeight(x + 96, z + 96) or 0, z + 96)
	local canBuild = spTestBuildOrder(self.factoryDefId, bx, by, bz, 0)

	-- Try offsets if blocked
	if not canBuild or canBuild == 0 then
		local offsets = { {-96, -96}, {96, -96}, {-96, 96}, {0, 128}, {128, 0}, {-128, 0}, {0, -128} }
		for _, off in ipairs(offsets) do
			bx, by, bz = spPos2BuildPos(self.factoryDefId, x + off[1], spGetGroundHeight(x + off[1], z + off[2]) or 0, z + off[2])
			canBuild = spTestBuildOrder(self.factoryDefId, bx, by, bz, 0)
			if canBuild and canBuild > 0 then
				break
			end
		end
	end

	if not canBuild or canBuild == 0 then
		self.ai:Log("j4_no_factory_spot", {})
		return false
	end

	self.ai:Log("j4_build_factory", {
		factory_type = self.factoryName,
		target_x = bx,
		target_z = bz,
	})

	self.ai:SendOrder(self.commanderId, -self.factoryDefId, { bx, by, bz, 0 }, 0)
	return true
end

------------------------------------------------------------------------
-- Expand Economy (continuous after factory is built)
------------------------------------------------------------------------

function J4Logistics:ExpandEconomy()
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.ai.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.ai.id, "energy")

	-- Priority 1: Prevent energy stall
	if eInc and eExp and eInc < eExp * 1.2 then
		self:BuildEnergy()
		return
	end

	-- Priority 2: More mexes if spots available
	if self:BuildMex() then
		return
	end

	-- Priority 3: More energy (always useful)
	self:BuildEnergy()
end

------------------------------------------------------------------------
-- Update (every 15 frames, offset 3)
------------------------------------------------------------------------

function J4Logistics:Update()
	local frame = spGetGameFrame()
	if frame % 15 ~= 3 then return end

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
		if self.mexCount < 2 then
			self:BuildMex()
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
		if self.buildPhase == "factory" then
			self.buildPhase = "expand"
		end
		self.ai:Log("j4_factory_complete", { factory_name = def.name })
	end
end

function J4Logistics:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	if uid == self.commanderId then
		self.commanderId = nil
		self.ai:Log("j4_commander_lost", {})
	end
end
