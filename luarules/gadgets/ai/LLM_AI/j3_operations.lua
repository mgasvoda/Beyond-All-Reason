-- J3 Operations — Combat Unit Management
-- Manages a single army pool with two states: ATTACKING and DEFENDING.
-- ATTACKING: army has overmatch → FIGHT toward nearest enemy threat cell.
-- DEFENDING: no overmatch → MOVE to midpoint between base and enemy.
-- Uses overmatch (metal value comparison) to decide when to push.

J3Operations = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitHealth = Spring.GetUnitHealth
local spGetUnitPosition = Spring.GetUnitPosition
local spGetGroundHeight = Spring.GetGroundHeight

-- Overmatch constants
local OVERMATCH_RATIO = 1.0  -- attack at parity (don't wait for huge advantage)
local MIN_ATTACK_SIZE = 6    -- never attack with fewer than 6 units
local ORDER_INTERVAL = 90    -- re-issue orders every 3s to keep army cohesive
local PATIENCE_FRAMES = 3600 -- after 2 min defending, attack anyway
local COM_THREAT_DISCOUNT = 0.7  -- discount commander threat by 70% (beatable with mass)

function J3Operations:Name()
	return "J3Operations"
end

function J3Operations:internalName()
	return "j3"
end

function J3Operations:Init()
	self.state = "DEFENDING"
	self.army = {}               -- {[unitId] = true}
	self.armyCount = 0
	self.lastOrderFrame = 0
	self.defendingSince = 0      -- frame when we entered DEFENDING
	self.committedAttack = false  -- true when patience expired; stay attacking

	-- Performance counters (cumulative)
	self.totalMetalLost = 0
	self.totalUnitsLost = 0
	self.attackingFrames = 0
	self.defendingFrames = 0

	self.ai:Log("j3_init", {})
end

------------------------------------------------------------------------
-- Unit Claiming
------------------------------------------------------------------------

function J3Operations:ClaimNewCombat()
	local hadUnits = self.armyCount > 0
	for uid, data in pairs(self.ai.units.mobile) do
		if not self.army[uid] then
			-- Skip units claimed by J2 as scouts
			if not (self.ai.j2 and self.ai.j2.scoutIds[uid]) then
				-- Only claim units that are fully constructed
				local _, _, _, _, buildProgress = spGetUnitHealth(uid)
				if buildProgress and buildProgress >= 1 then
					self.army[uid] = true
					self.armyCount = self.armyCount + 1
				end
			end
		end
	end
	-- Start patience timer when first combat unit is claimed
	if not hadUnits and self.armyCount > 0 and self.defendingSince == 0 then
		self.defendingSince = spGetGameFrame()
	end
end

function J3Operations:PruneDead()
	for uid, _ in pairs(self.army) do
		if not spGetUnitDefID(uid) then
			self.army[uid] = nil
			self.armyCount = self.armyCount - 1
		end
	end
end

------------------------------------------------------------------------
-- Army Value
------------------------------------------------------------------------

function J3Operations:GetArmyMetalValue()
	local total = 0
	for uid, _ in pairs(self.army) do
		local defId = spGetUnitDefID(uid)
		if defId then
			local def = UnitDefs[defId]
			total = total + (def and def.metalCost or 0)
		end
	end
	return total
end

------------------------------------------------------------------------
-- Overmatch Check
------------------------------------------------------------------------

function J3Operations:HasOvermatch()
	local target = self.ai.j2 and self.ai.j2:GetBestAttackTarget()
	local armyMetal = self:GetArmyMetalValue()
	local targetThreat = target and target.threat or 0

	if self.armyCount < MIN_ATTACK_SIZE then return false end

	if self.committedAttack then return true end

	if targetThreat > 0 then
		local comThreat = target and target.commander_threat or 0
		local effectiveThreat = targetThreat - comThreat * COM_THREAT_DISCOUNT
		return armyMetal >= effectiveThreat * OVERMATCH_RATIO
	end

	return true
end

------------------------------------------------------------------------
-- Production Triage API (counter-based combat production)
------------------------------------------------------------------------

-- What to build to counter each enemy archetype
local COUNTER_TABLE = {
	raider  = "riot",     -- AoE/brawlers stop swarms
	riot    = "skirm",    -- outrange and kite
	skirm   = "raider",   -- close distance, flank
	assault = "skirm",    -- outrange
	aa      = "riot",     -- ground DPS beats AA
	air     = "aa",       -- AA counters air
	-- scout = nil (don't counter scouts specifically)
}

local AA_RATIO = 4  -- target 1 AA per 4 army units when enemy has air

function J3Operations:CountOwnAA()
	if not self.ai.j2 then return 0 end
	local count = 0
	for uid, _ in pairs(self.army) do
		local defId = spGetUnitDefID(uid)
		if defId and self.ai.j2:ClassifyUnit(defId) == "aa" then
			count = count + 1
		end
	end
	return count
end

function J3Operations:DetermineCounter()
	if not self.ai.j2 then return nil end
	local comp = self.ai.j2:GetEnemyComposition()
	if not comp then return nil end

	-- Find dominant ground enemy archetype by metal value (ignore scouts and air)
	local dominantArch = nil
	local dominantMetal = 0
	local totalGroundMetal = 0
	for arch, data in pairs(comp) do
		if arch ~= "scout" and arch ~= "air" then
			totalGroundMetal = totalGroundMetal + data.metal
			if data.metal > dominantMetal then
				dominantMetal = data.metal
				dominantArch = arch
			end
		end
	end

	-- Need enough intel before reacting (200 metal = ~3-4 units)
	if totalGroundMetal < 200 then return nil end

	local counter = dominantArch and COUNTER_TABLE[dominantArch]
	if counter then
		return counter, dominantArch, dominantMetal, totalGroundMetal
	end
	return nil
end

function J3Operations:GetProductionNeed()
	if not self.ai.j2 then return nil end
	local comp = self.ai.j2:GetEnemyComposition()
	if not comp then return nil end

	-- Tier 1: AA mixing when enemy has air (priority 6)
	local airData = comp.air
	if airData and airData.metal > 0 then
		local ownAA = self:CountOwnAA()
		local targetAA = math.ceil(self.armyCount / AA_RATIO)
		if targetAA < 1 then targetAA = 1 end

		if ownAA < targetAA then
			self.ai:Log("j3_counter_recommendation", {
				tier = "aa_mixing",
				recommended_counter = "aa",
				enemy_air_metal = math.floor(airData.metal),
				own_aa_count = ownAA,
				target_aa_count = targetAA,
				army_size = self.armyCount,
			})
			return { category = "aa", priority = 6 }
		end
	end

	-- Tier 2: Ground counter (priority 5)
	local counter, dominantArch, dominantMetal, totalGroundMetal = self:DetermineCounter()
	if counter then
		local hasT2 = self.ai.j4 and self.ai.j4.t2FactoryBuilt or false
		self.ai:Log("j3_counter_recommendation", {
			tier = "ground_counter",
			dominant_enemy_archetype = dominantArch,
			dominant_enemy_metal = math.floor(dominantMetal),
			recommended_counter = counter,
			total_enemy_combat_metal = math.floor(totalGroundMetal),
			has_t2 = hasT2,
		})

		-- When T2 factory is built and we don't have overmatch, prefer assault bots
		if hasT2 and not self:HasOvermatch() then
			return { category = "assault", priority = 5 }
		end

		return { category = counter, priority = 5 }
	end

	-- Tier 3: T2 baseline — when T2 is active and no specific counter, build assault
	if self.ai.j4 and self.ai.j4.t2FactoryBuilt then
		return { category = "assault", priority = 4 }
	end

	return nil
end

function J3Operations:GetBuildRequests()
	local requests = {}
	if not self.ai.j2 then return requests end
	local comp = self.ai.j2:GetEnemyComposition()
	if not comp then return requests end

	-- AA mixing when enemy has air (priority 6)
	local airData = comp.air
	if airData and airData.metal > 0 then
		local ownAA = self:CountOwnAA()
		local targetAA = math.max(1, math.ceil(self.armyCount / AA_RATIO))
		if ownAA < targetAA then
			requests[#requests + 1] = {
				type = "t1_unit", priority = 6, unitCategory = "aa", source = "j3",
			}
		end
	end

	-- Ground counter (priority 5)
	local counter, dominantArch = self:DetermineCounter()
	if counter then
		local hasT2 = self.ai.j4 and self.ai.j4.t2FactoryBuilt or false
		if hasT2 and not self:HasOvermatch() then
			requests[#requests + 1] = {
				type = "t2_unit", priority = 5, unitCategory = "assault", source = "j3",
			}
		else
			-- Use appropriate tech level for the counter
			local unitType = hasT2 and "t2_unit" or "t1_unit"
			requests[#requests + 1] = {
				type = unitType, priority = 5, unitCategory = counter, source = "j3",
			}
		end
	end

	-- T2 baseline: when T2 is active and no specific counter, build assault
	if self.ai.j4 and self.ai.j4.t2FactoryBuilt then
		requests[#requests + 1] = {
			type = "t2_unit", priority = 4, unitCategory = "assault", source = "j3",
		}
	end

	-- Default combat fallback (lowest priority)
	requests[#requests + 1] = {
		type = "t1_unit", priority = 3, unitCategory = "combat", source = "j3",
	}

	return requests
end

------------------------------------------------------------------------
-- Positioning
------------------------------------------------------------------------

function J3Operations:GetDefensePosition()
	if not self.ai._initialized or not self.ai.startPos then return nil end

	local startX = self.ai.startPos[1]
	local startZ = self.ai.startPos[3]

	local enemyBase = self.ai.j2 and self.ai.j2:GetEstimatedEnemyBase()
	if not enemyBase then
		return { x = startX, y = spGetGroundHeight(startX, startZ) or 0, z = startZ }
	end

	-- Midpoint between our base and enemy base
	local midX = (startX + enemyBase.x) * 0.5
	local midZ = (startZ + enemyBase.z) * 0.5
	return {
		x = midX,
		y = spGetGroundHeight(midX, midZ) or 0,
		z = midZ,
	}
end

------------------------------------------------------------------------
-- Order Execution
------------------------------------------------------------------------

function J3Operations:IssueArmyOrders()
	local unitIds = {}
	for uid, _ in pairs(self.army) do
		if spGetUnitDefID(uid) then
			unitIds[#unitIds + 1] = uid
		end
	end
	if #unitIds == 0 then return end

	-- Determine target position
	local targetPos
	if self.state == "ATTACKING" then
		local target = self.ai.j2 and self.ai.j2:GetBestAttackTarget()
		if target then
			targetPos = target
		end
	else
		targetPos = self:GetDefensePosition()
	end

	if not targetPos then return end

	-- Delegate movement/formation to Micro
	Micro.IssueFightOrders(self.ai, unitIds, targetPos)

	self.lastOrderFrame = spGetGameFrame()

	local target = self.ai.j2 and self.ai.j2:GetBestAttackTarget()
	self.ai:Log("j3_orders_issued", {
		state = self.state,
		unit_count = #unitIds,
		army_metal = self:GetArmyMetalValue(),
		target_threat = target and target.threat or 0,
	})
end

------------------------------------------------------------------------
-- Update (every 30 frames, offset 15)
------------------------------------------------------------------------

function J3Operations:Update()
	local frame = spGetGameFrame()
	if frame % 30 ~= 15 then return end

	-- Prune dead units
	self:PruneDead()

	-- Claim new combat units into army
	self:ClaimNewCombat()

	-- Determine state based on overmatch
	local target = self.ai.j2 and self.ai.j2:GetBestAttackTarget()
	local armyMetal = self:GetArmyMetalValue()
	local targetThreat = target and target.threat or 0
	local hasOvermatch = self:HasOvermatch()

	if self.armyCount >= MIN_ATTACK_SIZE then
		-- Patience: if we've been defending too long, attack anyway
		if not hasOvermatch and self.defendingSince > 0
			and frame - self.defendingSince >= PATIENCE_FRAMES then
			hasOvermatch = true
			self.committedAttack = true
			self.ai:Log("j3_patience_expired", {
				defending_frames = frame - self.defendingSince,
				army_metal = armyMetal,
				target_threat = targetThreat,
			})
		end
	else
		-- Too few units: cancel committed attack, go back to defending
		if self.committedAttack then
			self.committedAttack = false
		end
	end

	-- Track time in each state (30 frames per update tick)
	if self.state == "ATTACKING" then
		self.attackingFrames = self.attackingFrames + 30
	elseif self.armyCount > 0 then
		self.defendingFrames = self.defendingFrames + 30
	end

	local newState = hasOvermatch and "ATTACKING" or "DEFENDING"

	if newState ~= self.state then
		self.state = newState
		if newState == "DEFENDING" then
			self.defendingSince = frame
		else
			self.defendingSince = 0
		end
		self:IssueArmyOrders()
		self.ai:Log("j3_state_change", {
			new_state = self.state,
			army_size = self.armyCount,
			army_metal = armyMetal,
			target_threat = targetThreat,
		})
	elseif frame - self.lastOrderFrame >= ORDER_INTERVAL then
		-- Re-issue orders periodically to keep army cohesive
		-- and to pick up newly joined units
		self:IssueArmyOrders()
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

function J3Operations:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	if self.army[uid] then
		-- Track combat losses
		local defId = spGetUnitDefID(uid)
		if defId then
			local def = UnitDefs[defId]
			self.totalMetalLost = self.totalMetalLost + (def and def.metalCost or 0)
		end
		self.totalUnitsLost = self.totalUnitsLost + 1

		self.army[uid] = nil
		self.armyCount = self.armyCount - 1
	end
end

------------------------------------------------------------------------
-- Performance Metrics API
------------------------------------------------------------------------

function J3Operations:GetPerformanceMetrics()
	return {
		army_size = self.armyCount,
		army_metal = self:GetArmyMetalValue(),
		state = self.state,
		total_metal_lost = self.totalMetalLost,
		total_units_lost = self.totalUnitsLost,
		attacking_frames = self.attackingFrames,
		defending_frames = self.defendingFrames,
	}
end
