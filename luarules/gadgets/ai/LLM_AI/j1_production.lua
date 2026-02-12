-- J1 Production — Factory Build Queue
-- Manages factory build queues. Receives requests from J2 (scouts) and J3 (combat).
-- Discovers separate scout and combat unit types from factory build options.

J1Production = class(Module)

local spGetGameFrame = Spring.GetGameFrame
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitCommands = Spring.GetUnitCommands

function J1Production:Name()
	return "J1Production"
end

function J1Production:internalName()
	return "j1"
end

function J1Production:Init()
	self.factories = {}       -- {[factoryId] = {defId, scoutDefId, combatDefId}}
	self.requestQueue = {}    -- sorted list of {category, priority, frame}
	self.totalProduced = 0
	self.scoutDefId = nil     -- best scout unit discovered (shared across factories)
	self.combatDefId = nil    -- best combat unit discovered

	self.ai:Log("j1_init", {})
end

------------------------------------------------------------------------
-- Request System
------------------------------------------------------------------------

function J1Production:RequestUnit(category, priority)
	priority = priority or 5
	table.insert(self.requestQueue, {
		category = category,
		priority = priority,
		frame = spGetGameFrame(),
	})
	-- Sort: highest priority first, then FIFO within same priority
	table.sort(self.requestQueue, function(a, b)
		if a.priority ~= b.priority then
			return a.priority > b.priority
		end
		return a.frame < b.frame
	end)
end

function J1Production:GetScoutDefId()
	return self.scoutDefId
end

function J1Production:GetCombatDefId()
	return self.combatDefId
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
	local bestCombatCost = 0

	for _, optDefId in ipairs(buildOptions) do
		local def = UnitDefs[optDefId]
		if def and def.speed and def.speed > 0 then
			-- Scout candidate: cheapest mobile unit with decent speed
			if def.metalCost and def.speed > 2.0 and def.metalCost < bestScoutCost then
				bestScoutCost = def.metalCost
				bestScoutDefId = optDefId
			end

			-- Combat candidate: mobile with weapons, strongest affordable
			if def.weapons and #def.weapons > 0
				and def.metalCost and def.metalCost <= 200
				and def.metalCost > bestCombatCost then
				bestCombatCost = def.metalCost
				bestCombatDefId = optDefId
			end
		end
	end

	self.factories[factoryId] = {
		defId = factoryDefId,
		scoutDefId = bestScoutDefId,
		combatDefId = bestCombatDefId,
	}

	-- Set global best if not yet set
	if bestScoutDefId and not self.scoutDefId then
		self.scoutDefId = bestScoutDefId
	end
	if bestCombatDefId and not self.combatDefId then
		self.combatDefId = bestCombatDefId
	end

	local scoutName = bestScoutDefId and UnitDefs[bestScoutDefId].name or "none"
	local combatName = bestCombatDefId and UnitDefs[bestCombatDefId].name or "none"

	self.ai:Log("j1_factory_analyzed", {
		factory_id = factoryId,
		scout_unit = scoutName,
		combat_unit = combatName,
	})
end

------------------------------------------------------------------------
-- Factory Production
------------------------------------------------------------------------

function J1Production:FillFactory(factoryId, factoryData)
	-- Determine what to build
	local category = "combat"  -- default

	if #self.requestQueue > 0 then
		local request = table.remove(self.requestQueue, 1)
		category = request.category
	end

	-- Resolve unit def for the category
	local unitDefId
	if category == "scout" then
		unitDefId = factoryData.scoutDefId or factoryData.combatDefId
	else
		unitDefId = factoryData.combatDefId or factoryData.scoutDefId
	end

	if not unitDefId then return end

	-- Factory build order: cmd = -unitDefId, params = 0,0,0,0
	self.ai:SendOrder(factoryId, -unitDefId, { 0, 0, 0, 0 }, 0)
	self.totalProduced = self.totalProduced + 1

	local unitName = UnitDefs[unitDefId] and UnitDefs[unitDefId].name or "unknown"
	self.ai:Log("j1_factory_build", {
		factory_id = factoryId,
		unit_name = unitName,
		category = category,
		queue_remaining = #self.requestQueue,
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
		else
			-- Check if factory is idle
			local cmds = spGetUnitCommands(factoryId, 1)
			if cmds and #cmds == 0 then
				self:FillFactory(factoryId, factoryData)
			end
		end
	end
end

------------------------------------------------------------------------
-- Event Handlers
------------------------------------------------------------------------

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
end

function J1Production:UnitDead(unit)
	if not unit then return end
	local uid = unit:ID()
	-- Remove dead factory from tracking
	if self.factories[uid] then
		self.factories[uid] = nil
		self.ai:Log("j1_factory_lost", { factory_id = uid })
	end
end
