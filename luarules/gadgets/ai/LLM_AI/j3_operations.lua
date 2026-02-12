-- J3 Operations — Combat Unit Management
-- Gathers combat units into attack groups.
-- Launches attack-move when group reaches threshold.

J3Operations = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetGroundHeight = Spring.GetGroundHeight

function J3Operations:Name()
	return "J3Operations"
end

function J3Operations:internalName()
	return "j3"
end

function J3Operations:Init()
	self.state = "GATHERING"
	self.combatGroup = {}      -- {[unitId] = true}
	self.combatGroupCount = 0
	self.attackThreshold = 8
	self.retreatThreshold = 3
	self.lastRequestFrame = 0

	self.ai:Log("j3_init", {})
end

------------------------------------------------------------------------
-- Unit Claiming
------------------------------------------------------------------------

function J3Operations:ClaimNewCombat()
	-- Scan mobile units registry for unclaimed combat units
	for uid, data in pairs(self.ai.units.mobile) do
		if not self.combatGroup[uid] then
			-- Skip units claimed by J2 as scouts
			if not (self.ai.j2 and self.ai.j2.scoutIds[uid]) then
				self.combatGroup[uid] = true
				self.combatGroupCount = self.combatGroupCount + 1
			end
		end
	end
end

function J3Operations:PruneDead()
	for uid, _ in pairs(self.combatGroup) do
		if not spGetUnitDefID(uid) then
			self.combatGroup[uid] = nil
			self.combatGroupCount = self.combatGroupCount - 1
		end
	end
end

------------------------------------------------------------------------
-- Attack Execution
------------------------------------------------------------------------

function J3Operations:LaunchAttack()
	if not self.ai.j2 then return end

	local target = self.ai.j2:GetBestAttackTarget()
	if not target then return end

	local unitIds = {}
	for uid, _ in pairs(self.combatGroup) do
		if spGetUnitDefID(uid) then
			unitIds[#unitIds + 1] = uid
		end
	end

	if #unitIds == 0 then return end

	-- CMD.FIGHT = 16 (attack-move to target position)
	self.ai:SendGroupOrder(unitIds, 16, { target.x, target.y, target.z }, 0)

	self.ai:Log("j3_attack_order", {
		unit_count = #unitIds,
		target_x = target.x,
		target_z = target.z,
		state = self.state,
	})
end

------------------------------------------------------------------------
-- Update (every 30 frames, offset 15)
------------------------------------------------------------------------

function J3Operations:Update()
	local frame = spGetGameFrame()
	if frame % 30 ~= 15 then return end

	-- Request combat units from J1 every 3 seconds (90 frames)
	if self.ai.j1 and frame - self.lastRequestFrame >= 90 then
		self.ai.j1:RequestUnit("combat", 5)
		self.lastRequestFrame = frame
	end

	-- Prune dead units
	self:PruneDead()

	-- Claim new combat units
	self:ClaimNewCombat()

	-- State machine
	if self.state == "GATHERING" then
		if self.combatGroupCount >= self.attackThreshold then
			self.state = "ATTACKING"
			self:LaunchAttack()
			self.ai:Log("j3_state_change", {
				new_state = "ATTACKING",
				group_size = self.combatGroupCount,
			})
		end
	elseif self.state == "ATTACKING" then
		if self.combatGroupCount <= self.retreatThreshold then
			self.state = "GATHERING"
			self.ai:Log("j3_state_change", {
				new_state = "GATHERING",
				group_size = self.combatGroupCount,
			})
		else
			-- Re-issue attack command every 5 seconds (150 frames)
			if frame % 150 == 15 then
				self:LaunchAttack()
			end
		end
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

function J3Operations:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()

	if self.combatGroup[uid] then
		self.combatGroup[uid] = nil
		self.combatGroupCount = self.combatGroupCount - 1

		-- Check if we need to retreat
		if self.state == "ATTACKING" and self.combatGroupCount <= self.retreatThreshold then
			self.state = "GATHERING"
			self.ai:Log("j3_state_change", {
				new_state = "GATHERING",
				group_size = self.combatGroupCount,
				reason = "losses",
			})
		end
	end
end
