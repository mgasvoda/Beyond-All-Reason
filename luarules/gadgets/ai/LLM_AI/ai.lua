-- LLM_AI ai.lua
-- Core AI controller with J-staff modular architecture.
-- Extends ShardAI for lifecycle compatibility with AILoader.lua.
-- Provides shared infrastructure: logging, order execution, unit registry.
-- Modules (J1-J4) handle specific domains: production, intel, operations, logistics.

LLM_AI = class(ShardAI)

-- Cache Spring API calls as locals
local spEcho = Spring.Echo
local spGetGameFrame = Spring.GetGameFrame
local spGetTeamResources = Spring.GetTeamResources
local spGetTeamUnits = Spring.GetTeamUnits
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitHealth = Spring.GetUnitHealth
local spGetUnitCommands = Spring.GetUnitCommands
local spTestBuildOrder = Spring.TestBuildOrder
local spPos2BuildPos = Spring.Pos2BuildPos
local spGetGroundHeight = Spring.GetGroundHeight
local spSendLuaRulesMsg = Spring.SendLuaRulesMsg

-- Log tag for external parsing
local LOG_TAG = "[LLMAI]"

-- Commander unit names (for registry categorization)
local COMMANDER_NAMES = {
	armcom = true,
	corcom = true,
	legcom = true,
}

function LLM_AI:Name()
	return "LLM_AI"
end

function LLM_AI:internalName()
	return "llm_ai"
end

------------------------------------------------------------------------
-- Logging
------------------------------------------------------------------------

function LLM_AI:Log(eventType, data)
	local frame = spGetGameFrame()
	local parts = {
		'"event":"' .. eventType .. '"',
		'"frame":' .. frame,
		'"team":' .. (self.id or -1),
	}
	if data then
		for k, v in pairs(data) do
			if type(v) == "string" then
				parts[#parts + 1] = '"' .. k .. '":"' .. v .. '"'
			elseif type(v) == "number" then
				parts[#parts + 1] = '"' .. k .. '":' .. string.format("%.1f", v)
			elseif type(v) == "boolean" then
				parts[#parts + 1] = '"' .. k .. '":' .. tostring(v)
			elseif type(v) == "table" then
				parts[#parts + 1] = '"' .. k .. '":' .. self:TableToJson(v)
			end
		end
	end
	spEcho(LOG_TAG .. "{" .. table.concat(parts, ",") .. "}")
end

function LLM_AI:TableToJson(t)
	if #t > 0 then
		local items = {}
		for i = 1, #t do
			local v = t[i]
			if type(v) == "table" then
				items[i] = self:TableToJson(v)
			elseif type(v) == "string" then
				items[i] = '"' .. v .. '"'
			else
				items[i] = tostring(v)
			end
		end
		return "[" .. table.concat(items, ",") .. "]"
	else
		local items = {}
		for k, v in pairs(t) do
			if type(v) == "table" then
				items[#items + 1] = '"' .. tostring(k) .. '":' .. self:TableToJson(v)
			elseif type(v) == "string" then
				items[#items + 1] = '"' .. tostring(k) .. '":"' .. v .. '"'
			elseif type(v) == "number" then
				items[#items + 1] = '"' .. tostring(k) .. '":' .. string.format("%.1f", v)
			elseif type(v) == "boolean" then
				items[#items + 1] = '"' .. tostring(k) .. '":' .. tostring(v)
			end
		end
		return "{" .. table.concat(items, ",") .. "}"
	end
end

------------------------------------------------------------------------
-- Order Execution (STGO protocol)
------------------------------------------------------------------------

function LLM_AI:SendOrder(unitId, cmdId, params, options)
	-- Method 1-1: single unit, single command
	options = options or 0

	local paramStr
	if type(params) == "table" then
		local parts = {}
		for i = 1, #params do
			parts[i] = tostring(params[i])
		end
		paramStr = table.concat(parts, ",")
	else
		paramStr = tostring(params)
	end

	local msg = "&id:" .. unitId
		.. "&cmd:" .. cmdId
		.. "&parameters:" .. paramStr
		.. "&options:" .. tostring(options)
		.. "&method:1-1"

	spSendLuaRulesMsg("@Shard[STGO]" .. msg .. "[STGO]Shard@")
end

function LLM_AI:SendGroupOrder(unitIds, cmdId, params, options)
	-- Method 1-2: array of unit IDs, single command
	if not unitIds or #unitIds == 0 then return end
	options = options or 0

	local idParts = {}
	for i = 1, #unitIds do
		idParts[i] = tostring(unitIds[i])
	end
	-- Use comma separator (not pipe) — STGO's StringToTable creates nested
	-- arrays for pipes, but GiveOrderToUnitArray needs a flat array of IDs
	local idStr = table.concat(idParts, ",")

	local paramStr
	if type(params) == "table" then
		local parts = {}
		for i = 1, #params do
			parts[i] = tostring(params[i])
		end
		paramStr = table.concat(parts, ",")
	else
		paramStr = tostring(params)
	end

	local msg = "&id:" .. idStr
		.. "&cmd:" .. cmdId
		.. "&parameters:" .. paramStr
		.. "&options:" .. tostring(options)
		.. "&method:1-2"

	spSendLuaRulesMsg("@Shard[STGO]" .. msg .. "[STGO]Shard@")
end

------------------------------------------------------------------------
-- Shared Unit Registry
------------------------------------------------------------------------

function LLM_AI:InitRegistry()
	self.units = {
		commanders = {},
		factories = {},
		mexes = {},
		energy = {},
		constructors = {},
		mobile = {},
		other = {},
	}
	self.unitCount = {
		commanders = 0,
		factories = 0,
		mexes = 0,
		energy = 0,
		constructors = 0,
		mobile = 0,
		other = 0,
	}
end

function LLM_AI:RegisterUnit(uid, defId, def, name)
	if not def then return "other" end

	local category

	if COMMANDER_NAMES[name] then
		category = "commanders"
	elseif def.isFactory then
		category = "factories"
	elseif def.extractsMetal and def.extractsMetal > 0 then
		category = "mexes"
	elseif ((def.energyMake and def.energyMake > 0) or (def.energyUpkeep and def.energyUpkeep < 0))
		and not (def.extractsMetal and def.extractsMetal > 0)
		and not def.isFactory
		and not (def.speed and def.speed > 0) then
		category = "energy"
	elseif def.speed and def.speed > 0 and def.isBuilder and not COMMANDER_NAMES[name] then
		category = "constructors"
	elseif def.speed and def.speed > 0 and def.weapons and #def.weapons > 0 then
		category = "mobile"
	else
		category = "other"
	end

	self.units[category][uid] = { defId = defId, name = name, techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1 }
	self.unitCount[category] = self.unitCount[category] + 1

	return category
end

function LLM_AI:UnregisterUnit(uid)
	for category, units in pairs(self.units) do
		if units[uid] then
			units[uid] = nil
			self.unitCount[category] = self.unitCount[category] - 1
			return category
		end
	end
	return nil
end

------------------------------------------------------------------------
-- State Collection
------------------------------------------------------------------------

function LLM_AI:CollectResources()
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(self.id, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(self.id, "energy")
	return {
		metal_current = mCur or 0,
		metal_income = mInc or 0,
		metal_expense = mExp or 0,
		metal_storage = mStor or 0,
		energy_current = eCur or 0,
		energy_income = eInc or 0,
		energy_expense = eExp or 0,
		energy_storage = eStor or 0,
	}
end

function LLM_AI:CollectUnits()
	local unitIds = spGetTeamUnits(self.id)
	if not unitIds then return {} end

	local units = {}
	for i = 1, #unitIds do
		local uid = unitIds[i]
		local defId = spGetUnitDefID(uid)
		local def = defId and UnitDefs[defId]
		local x, y, z = spGetUnitPosition(uid)
		local health, maxHealth = spGetUnitHealth(uid)

		units[#units + 1] = {
			id = uid,
			name = def and def.name or "unknown",
			x = x or 0,
			y = y or 0,
			z = z or 0,
			health = health or 0,
			max_health = maxHealth or 0,
		}
	end
	return units
end

function LLM_AI:CollectMetalSpots()
	local spots = self.map:GetMetalSpots()
	local result = {}
	for i = 1, #spots do
		local s = spots[i]
		result[i] = { x = s.x, y = s.y or 0, z = s.z }
	end
	return result
end

function LLM_AI:LogFullState()
	self:Log("state_snapshot", {
		resources = self:CollectResources(),
		units = self:CollectUnits(),
		unit_counts = self.unitCount,
	})
end

function LLM_AI:LogPerformanceSnapshot()
	local perf = {}
	-- Collect metrics from each module that supports it
	if self.j2 and self.j2.GetPerformanceMetrics then
		perf.j2 = self.j2:GetPerformanceMetrics()
	end
	if self.j3 and self.j3.GetPerformanceMetrics then
		perf.j3 = self.j3:GetPerformanceMetrics()
	end
	if self.j4 and self.j4.GetPerformanceMetrics then
		perf.j4 = self.j4:GetPerformanceMetrics()
	end
	self:Log("perf_snapshot", perf)
end

------------------------------------------------------------------------
-- AI Lifecycle
------------------------------------------------------------------------

function LLM_AI:Init()
	if self.loaded == true then return end
	self.loaded = true

	-- Set up game/map from the API
	self.game = self.api.game
	self.map = self.api.map
	self.game.ai = self
	self.map.ai = self

	-- Shared state
	self:InitRegistry()
	self._initialized = false
	self.modules = {}

	-- Load J-staff modules (replicating ShardAI module loading pattern)
	local modules = self.api.shard_include("modules")
	if modules and next(modules) ~= nil then
		for i, m in ipairs(modules) do
			local newmodule = m()
			local internalname = newmodule:internalName()
			if internalname ~= "error" and self[internalname] == nil then
				self[internalname] = newmodule
				table.insert(self.modules, newmodule)
				newmodule:SetAI(self)
			end
		end
		for i, m in ipairs(self.modules) do
			m:Init()
		end
	end

	self:Log("init", {
		ai_name = self:Name(),
		team_id = self.id,
		ally_id = self.allyId,
		module_count = #self.modules,
	})
end

function LLM_AI:Update()
	if self.gameend then return end
	local frame = spGetGameFrame()

	-- One-time initialization after first frame (startPos available)
	if not self._initialized and frame > 1 then
		self._initialized = true
		local startX, startY, startZ = self.startPos[1], self.startPos[2], self.startPos[3]
		self:Log("game_start", {
			start_x = startX,
			start_y = startY,
			start_z = startZ,
			side = self.side or "unknown",
			metal_spots = #(self.map:GetMetalSpots()),
		})
	end

	-- Update all modules
	for i, m in ipairs(self.modules) do
		local ok, err = pcall(m.Update, m)
		if not ok then
			self:Log("module_error", { module = m:Name(), error = tostring(err) })
		end
	end

	-- Periodic full state logging (every 10 seconds = 300 frames)
	if frame > 0 and frame % 300 == 0 then
		self:LogFullState()
		self:LogPerformanceSnapshot()
	end
end

------------------------------------------------------------------------
-- Event Handlers (log + registry + broadcast to modules)
------------------------------------------------------------------------

function LLM_AI:UnitCreated(unit, unitDefId, teamId, builderId)
	if not unit then return end
	local uid = unit:ID()
	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	local name = def and def.name or "unknown"

	self:Log("unit_created", {
		unit_id = uid,
		unit_name = name,
		builder_id = builderId or -1,
	})

	-- Register in shared unit registry (our team only)
	if unit:Team() == self.id then
		local category = self:RegisterUnit(uid, defId, def, name)
		self:Log("unit_registered", { unit_id = uid, category = category })
	end

	-- Broadcast to modules
	for i, m in ipairs(self.modules) do
		m:UnitCreated(unit, unitDefId, teamId, builderId)
	end
end

function LLM_AI:UnitBuilt(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()
	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	local name = def and def.name or "unknown"

	-- Skip critters
	if name:sub(1, 8) == "critter_" then return end

	self:Log("unit_built", { unit_id = uid, unit_name = name })

	for i, m in ipairs(self.modules) do
		m:UnitBuilt(unit, unitDefId, teamId)
	end
end

function LLM_AI:UnitIdle(unit, unitDefId, teamId)
	if not unit then return end

	for i, m in ipairs(self.modules) do
		m:UnitIdle(unit, unitDefId, teamId)
	end
end

function LLM_AI:UnitDead(unit, unitDefId, teamId, attackerId, attackerDefId, attackerTeamId)
	if not unit then return end
	local uid = unit:ID()
	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	local name = def and def.name or "unknown"

	-- Skip critters
	if name:sub(1, 8) == "critter_" then return end

	local unitTeam = unit:Team()
	self:Log("unit_dead", {
		unit_id = uid,
		unit_name = name,
		unit_team = unitTeam,
		metal_cost = def and def.metalCost or 0,
		is_own = unitTeam == self.id,
		attacker_team = attackerTeamId or -1,
	})

	-- Remove from registry
	self:UnregisterUnit(uid)

	-- Broadcast to modules (Shard framework passes only the unit)
	for i, m in ipairs(self.modules) do
		m:UnitDead(unit)
	end
end

function LLM_AI:UnitDamaged(unit, attacker, damage)
	-- Skip to avoid spam — modules can override if needed
end

function LLM_AI:UnitEnteredLos(unitID, unitTeam, allyTeam, unitDefID)
	if unitTeam == self.id then return end

	local def = unitDefID and UnitDefs[unitDefID]
	local name = def and def.name or "unknown"

	-- Skip critters (neutral Gaia units like goldfish, gulls, ducks)
	if name:sub(1, 8) == "critter_" then return end

	self:Log("enemy_spotted", {
		unit_id = unitID,
		unit_name = name,
		unit_team = unitTeam,
	})

	for i, m in ipairs(self.modules) do
		m:UnitEnteredLos(unitID, unitTeam, allyTeam, unitDefID)
	end
end

function LLM_AI:UnitLeftLos(unitID, unitTeam, allyTeam, unitDefID)
	for i, m in ipairs(self.modules) do
		m:UnitLeftLos(unitID, unitTeam, allyTeam, unitDefID)
	end
end

function LLM_AI:UnitEnteredRadar(unitID, unitTeam, allyTeam, unitDefID)
	for i, m in ipairs(self.modules) do
		m:UnitEnteredRadar(unitID, unitTeam, allyTeam, unitDefID)
	end
end

function LLM_AI:UnitLeftRadar(unitID, unitTeam, allyTeam, unitDefID)
	for i, m in ipairs(self.modules) do
		m:UnitLeftRadar(unitID, unitTeam, allyTeam, unitDefID)
	end
end

function LLM_AI:GameEnd()
	self.gameend = true
	-- Log final performance snapshot before ending
	self:LogPerformanceSnapshot()
	self:Log("game_end", {
		final_frame = spGetGameFrame(),
	})
	for i, m in ipairs(self.modules) do
		m:GameEnd()
	end
end

function LLM_AI:GameMessage(text)
	for i, m in ipairs(self.modules) do
		m:GameMessage(text)
	end
end

function LLM_AI:UnitMoveFailed(unit)
	for i, m in ipairs(self.modules) do
		m:UnitMoveFailed(unit)
	end
end
