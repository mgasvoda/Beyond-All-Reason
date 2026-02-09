-- LLM_AI ai.lua
-- Phase 0: Minimal validation AI
-- Logs game state as JSON via Spring.Echo, builds one mex to validate order execution.
-- Extends ShardAI for lifecycle compatibility with AILoader.lua.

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

-- Mex unit names per faction
local MEX_NAMES = {
	armada = "armmex",
	cortex = "cormex",
	legion = "legmex",
}

-- Commander unit names (for detection)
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
	-- Build a simple JSON-ish log line for external parsing
	-- Format: [LLMAI]{"event":"type","frame":N,"team":N,...data}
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
				-- Simple array or object serialization
				parts[#parts + 1] = '"' .. k .. '":' .. self:TableToJson(v)
			end
		end
	end
	spEcho(LOG_TAG .. "{" .. table.concat(parts, ",") .. "}")
end

function LLM_AI:TableToJson(t)
	-- Simple JSON serializer for flat tables/arrays
	if #t > 0 then
		-- Array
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
		-- Object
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
	-- Serialize a single-unit single-command order in STGO format
	-- and send via SendLuaRulesMsg for AILoader synced code to execute.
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

	local optStr = tostring(options)
	local msg = "&id:" .. unitId
		.. "&cmd:" .. cmdId
		.. "&parameters:" .. paramStr
		.. "&options:" .. optStr
		.. "&method:1-1"

	-- Wrap in STGO protocol: @Shard[STGO]...[STGO]Shard@
	spSendLuaRulesMsg("@Shard[STGO]" .. msg .. "[STGO]Shard@")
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
	})
end

------------------------------------------------------------------------
-- Mex Building Logic
------------------------------------------------------------------------

function LLM_AI:GetMexDefId()
	if self._mexDefId then return self._mexDefId end

	-- Find the mex from the commander's build options (faction-correct)
	if self._commanderId then
		local comDefId = spGetUnitDefID(self._commanderId)
		if comDefId and UnitDefs[comDefId] then
			local buildOptions = UnitDefs[comDefId].buildOptions
			if buildOptions then
				for _, optDefId in ipairs(buildOptions) do
					local optDef = UnitDefs[optDefId]
					if optDef and optDef.extractsMetal and optDef.extractsMetal > 0 then
						self._mexDefId = optDefId
						self._mexName = optDef.name
						return optDefId
					end
				end
			end
		end
	end

	-- Fallback: try known mex names
	for _, mexName in pairs(MEX_NAMES) do
		local def = UnitDefNames[mexName]
		if def then
			self._mexDefId = def.id
			self._mexName = mexName
			return def.id
		end
	end
	return nil
end

function LLM_AI:FindNearestBuildableSpot(builderPos)
	local spots = self.map:GetMetalSpots()
	local mexDefId = self:GetMexDefId()
	if not mexDefId or not spots then return nil end

	local bestDist = math.huge
	local bestSpot = nil

	for i = 1, #spots do
		local spot = spots[i]
		local dx = spot.x - builderPos.x
		local dz = spot.z - builderPos.z
		local dist = dx * dx + dz * dz -- squared distance is fine for comparison

		if dist < bestDist then
			-- Check if we can build here
			local bx, by, bz = spPos2BuildPos(mexDefId, spot.x, spot.y or 0, spot.z)
			local canBuild = spTestBuildOrder(mexDefId, bx, by, bz, 0)
			-- canBuild: 0 = blocked, 1 = can build but overlapping, 2 = can build
			if canBuild and canBuild > 0 then
				bestDist = dist
				bestSpot = { x = bx, y = by, z = bz }
			end
		end
	end

	return bestSpot
end

function LLM_AI:TryBuildMex(unitId)
	local mexDefId = self:GetMexDefId()
	if not mexDefId then
		self:Log("error", { msg = "no_mex_def_found" })
		return false
	end

	local x, y, z = spGetUnitPosition(unitId)
	if not x then return false end

	local spot = self:FindNearestBuildableSpot({ x = x, y = y, z = z })
	if not spot then
		self:Log("error", { msg = "no_buildable_spot_found" })
		return false
	end

	self:Log("order_issued", {
		order = "build_mex",
		builder_id = unitId,
		mex_type = self._mexName,
		target_x = spot.x,
		target_y = spot.y,
		target_z = spot.z,
	})

	-- Build command: cmd = negative UnitDefID, params = {x, y, z, facing}
	self:SendOrder(unitId, -mexDefId, { spot.x, spot.y, spot.z, 0 }, 0)
	return true
end

------------------------------------------------------------------------
-- AI Lifecycle (overrides ShardAI)
------------------------------------------------------------------------

function LLM_AI:Init()
	if self.loaded == true then return end
	self.loaded = true

	-- Set up game/map from the API (same as ShardAI but skip module loading)
	self.game = self.api.game
	self.map = self.api.map
	self.game.ai = self
	self.map.ai = self

	-- Phase 0 state
	self._commanderId = nil
	self._mexBuilt = false
	self._mexOrdered = false
	self._initialized = false

	self:Log("init", {
		ai_name = self:Name(),
		team_id = self.id,
		ally_id = self.allyId,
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

	-- Check for idle commander every 0.5s (engine doesn't fire UnitIdle for
	-- units that never had a command, so we must poll)
	if not self._mexOrdered and self._commanderId and frame % 15 == 0 then
		local cmds = spGetUnitCommands(self._commanderId, 1)
		if cmds and #cmds == 0 then
			self:Log("commander_idle", { unit_id = self._commanderId })
			local success = self:TryBuildMex(self._commanderId)
			if success then
				self._mexOrdered = true
			end
		end
	end

	-- Periodic full state logging (every 10 seconds = 300 frames)
	if frame > 0 and frame % 300 == 0 then
		self:LogFullState()
	end
end

------------------------------------------------------------------------
-- Event Handlers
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

	-- Detect commander
	if COMMANDER_NAMES[name] and unit:Team() == self.id then
		self._commanderId = uid
		self:Log("commander_detected", { unit_id = uid, unit_name = name })
	end
end

function LLM_AI:UnitBuilt(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()
	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]
	local name = def and def.name or "unknown"

	self:Log("unit_built", { unit_id = uid, unit_name = name })

	-- Check if it's our mex
	if self._mexOrdered and name == self._mexName then
		self._mexBuilt = true
		self:Log("mex_complete", { unit_id = uid, unit_name = name })
	end
end

function LLM_AI:UnitIdle(unit, unitDefId, teamId)
	if not unit then return end
	local uid = unit:ID()

	-- Only act on our commander, and only once
	if uid == self._commanderId and not self._mexOrdered then
		self:Log("commander_idle", { unit_id = uid })
		local success = self:TryBuildMex(uid)
		if success then
			self._mexOrdered = true
		end
	end
end

function LLM_AI:UnitDead(unit, unitDefId, teamId, attackerId, attackerDefId, attackerTeamId)
	if not unit then return end
	local uid = unit:ID()
	local defId = spGetUnitDefID(uid)
	local def = defId and UnitDefs[defId]

	self:Log("unit_dead", {
		unit_id = uid,
		unit_name = def and def.name or "unknown",
	})

	if uid == self._commanderId then
		self._commanderId = nil
	end
end

function LLM_AI:UnitDamaged(unit, attacker, damage)
	-- Minimal logging for Phase 0 — skip to avoid spam
end

function LLM_AI:UnitEnteredLos(unitID, unitTeam, allyTeam, unitDefID)
	-- Log enemy units entering line of sight
	if unitTeam ~= self.id then
		local def = unitDefID and UnitDefs[unitDefID]
		self:Log("enemy_spotted", {
			unit_id = unitID,
			unit_name = def and def.name or "unknown",
			unit_team = unitTeam,
		})
	end
end

function LLM_AI:UnitLeftLos(unitID, unitTeam, allyTeam, unitDefID)
end

function LLM_AI:UnitEnteredRadar(unitID, unitTeam, allyTeam, unitDefID)
end

function LLM_AI:UnitLeftRadar(unitID, unitTeam, allyTeam, unitDefID)
end

function LLM_AI:GameEnd()
	self.gameend = true
	self:Log("game_end", {})
end

function LLM_AI:GameMessage(text)
end

function LLM_AI:UnitMoveFailed(unit)
end
