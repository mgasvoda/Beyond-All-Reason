-- Sidecar Bridge Widget
-- File IPC bridge between the BAR game and a Python sidecar process.
-- Captures allied chat, writes game state, polls for commands, and sends STGO orders.

local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name      = "Sidecar Bridge",
		desc      = "File IPC bridge for Claude AI sidecar",
		author    = "mgasvoda",
		date      = "Feb 2026",
		license   = "GNU GPL, v2 or later",
		layer     = 0,
		enabled   = true,
	}
end

------------------------------------------------------------------------
-- Localized Spring API
------------------------------------------------------------------------

local spEcho = Spring.Echo
local spGetGameFrame = Spring.GetGameFrame
local spGetMyPlayerID = Spring.GetMyPlayerID
local spGetMyTeamID = Spring.GetMyTeamID
local spGetMyAllyTeamID = Spring.GetMyAllyTeamID
local spGetPlayerInfo = Spring.GetPlayerInfo
local spGetTeamUnits = Spring.GetTeamUnits
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitHealth = Spring.GetUnitHealth
local spGetTeamResources = Spring.GetTeamResources
local spGetTeamInfo = Spring.GetTeamInfo
local spGetTeamList = Spring.GetTeamList
local spAreTeamsAllied = Spring.AreTeamsAllied
local spGetCameraPosition = Spring.GetCameraPosition
local spGetSelectedUnits = Spring.GetSelectedUnits
local spSendLuaRulesMsg = Spring.SendLuaRulesMsg
local spSendCommands = Spring.SendCommands
local spGetGroundHeight = Spring.GetGroundHeight
local spPos2BuildPos = Spring.Pos2BuildPos
local spTestBuildOrder = Spring.TestBuildOrder

------------------------------------------------------------------------
-- Configuration
------------------------------------------------------------------------

-- Resolve IPC directory as absolute path under the BAR data directory.
-- Spring's write directory is the data dir; we append sidecar_ipc/ to it.
local WRITE_DIR = "sidecar_ipc/"
local IPC_DIR   -- set in Initialize() to absolute path
local CHAT_FILE
local STATE_FILE
local COMMANDS_FILE

local CHAT_PREFIX = nil              -- nil = capture all allied chat; set to "!ai " to require prefix
local STATE_INTERVAL = 300           -- frames between state snapshots (~10s)
local POLL_INTERVAL = 15             -- frames between command file polls (~0.5s)
local MAP_MARK_WINDOW = 300          -- frames to keep map marks as context (~10s)

------------------------------------------------------------------------
-- State
------------------------------------------------------------------------

local aiTeamID = nil                 -- the AI teammate's team ID
local myAllyTeamID = nil
local myName = nil
local messageId = 0                  -- incrementing message counter
local lastStateDump = 0
local lastCommandPoll = 0
local lastCommandsContent = ""       -- detect changes in commands.json
local processedCommandIds = {}       -- track which command IDs we've executed
local highestProcessedId = 0         -- for pruning old IDs
local recentMapMarks = {}            -- {frame, x, y, z, label}
local ipcReady = false
local pendingThinking = false        -- show "thinking..." indicator

------------------------------------------------------------------------
-- JSON Helpers (minimal, no external deps)
------------------------------------------------------------------------

local function jsonEscape(s)
	s = s:gsub('\\', '\\\\')
	s = s:gsub('"', '\\"')
	s = s:gsub('\n', '\\n')
	s = s:gsub('\r', '\\r')
	s = s:gsub('\t', '\\t')
	return s
end

local function jsonString(s)
	return '"' .. jsonEscape(tostring(s)) .. '"'
end

local function jsonNumber(n)
	if n ~= n then return "0" end -- NaN guard
	-- Use %g for compact representation that preserves precision
	return string.format("%g", n)
end

------------------------------------------------------------------------
-- Minimal JSON Parser (for reading commands.json)
------------------------------------------------------------------------

local function skipWhitespace(str, pos)
	while pos <= #str do
		local c = str:sub(pos, pos)
		if c == ' ' or c == '\t' or c == '\n' or c == '\r' then
			pos = pos + 1
		else
			break
		end
	end
	return pos
end

local parseValue -- forward declaration

local function parseString(str, pos)
	if str:sub(pos, pos) ~= '"' then return nil, pos end
	pos = pos + 1
	local result = {}
	while pos <= #str do
		local c = str:sub(pos, pos)
		if c == '\\' then
			pos = pos + 1
			local esc = str:sub(pos, pos)
			if esc == '"' then result[#result + 1] = '"'
			elseif esc == '\\' then result[#result + 1] = '\\'
			elseif esc == 'n' then result[#result + 1] = '\n'
			elseif esc == 'r' then result[#result + 1] = '\r'
			elseif esc == 't' then result[#result + 1] = '\t'
			else result[#result + 1] = esc end
			pos = pos + 1
		elseif c == '"' then
			return table.concat(result), pos + 1
		else
			result[#result + 1] = c
			pos = pos + 1
		end
	end
	return nil, pos
end

local function parseNumber(str, pos)
	local startPos = pos
	if str:sub(pos, pos) == '-' then pos = pos + 1 end
	while pos <= #str and str:sub(pos, pos):match('[%d.]') do
		pos = pos + 1
	end
	-- handle scientific notation
	if pos <= #str and (str:sub(pos, pos) == 'e' or str:sub(pos, pos) == 'E') then
		pos = pos + 1
		if pos <= #str and (str:sub(pos, pos) == '+' or str:sub(pos, pos) == '-') then
			pos = pos + 1
		end
		while pos <= #str and str:sub(pos, pos):match('%d') do
			pos = pos + 1
		end
	end
	local num = tonumber(str:sub(startPos, pos - 1))
	return num, pos
end

local function parseArray(str, pos)
	if str:sub(pos, pos) ~= '[' then return nil, pos end
	pos = skipWhitespace(str, pos + 1)
	local arr = {}
	if str:sub(pos, pos) == ']' then return arr, pos + 1 end
	while pos <= #str do
		local val
		val, pos = parseValue(str, pos)
		arr[#arr + 1] = val
		pos = skipWhitespace(str, pos)
		if str:sub(pos, pos) == ',' then
			pos = skipWhitespace(str, pos + 1)
		elseif str:sub(pos, pos) == ']' then
			return arr, pos + 1
		else
			return arr, pos
		end
	end
	return arr, pos
end

local function parseObject(str, pos)
	if str:sub(pos, pos) ~= '{' then return nil, pos end
	pos = skipWhitespace(str, pos + 1)
	local obj = {}
	if str:sub(pos, pos) == '}' then return obj, pos + 1 end
	while pos <= #str do
		local key
		key, pos = parseString(str, pos)
		if not key then return obj, pos end
		pos = skipWhitespace(str, pos)
		if str:sub(pos, pos) == ':' then pos = skipWhitespace(str, pos + 1) end
		local val
		val, pos = parseValue(str, pos)
		obj[key] = val
		pos = skipWhitespace(str, pos)
		if str:sub(pos, pos) == ',' then
			pos = skipWhitespace(str, pos + 1)
		elseif str:sub(pos, pos) == '}' then
			return obj, pos + 1
		else
			return obj, pos
		end
	end
	return obj, pos
end

parseValue = function(str, pos)
	pos = skipWhitespace(str, pos)
	local c = str:sub(pos, pos)
	if c == '"' then
		return parseString(str, pos)
	elseif c == '{' then
		return parseObject(str, pos)
	elseif c == '[' then
		return parseArray(str, pos)
	elseif c == 't' then
		return true, pos + 4
	elseif c == 'f' then
		return false, pos + 5
	elseif c == 'n' then
		return nil, pos + 4
	else
		return parseNumber(str, pos)
	end
end

local function jsonParse(str)
	if not str or str == "" then return nil end
	local ok, result = pcall(function()
		local val, _ = parseValue(str, 1)
		return val
	end)
	if ok then return result end
	return nil
end

------------------------------------------------------------------------
-- File I/O Helpers
------------------------------------------------------------------------

local function ensureDir()
	-- Create the IPC directory if it doesn't exist.
	-- We try opening a test file; if it fails, mkdir via os.execute.
	local testFile = io.open(IPC_DIR .. ".sidecar_test", "w")
	if testFile then
		testFile:close()
		os.remove(IPC_DIR .. ".sidecar_test")
		return true
	end
	os.execute("mkdir -p " .. IPC_DIR)
	testFile = io.open(IPC_DIR .. ".sidecar_test", "w")
	if testFile then
		testFile:close()
		os.remove(IPC_DIR .. ".sidecar_test")
		return true
	end
	return false
end

local function writeFile(path, content)
	-- Write atomically: write to .tmp then rename.
	-- If os.rename fails (Spring sandbox), fall back to direct write.
	local tmpPath = path .. ".tmp"
	local f = io.open(tmpPath, "w")
	if not f then
		-- Fallback: write directly
		f = io.open(path, "w")
		if not f then return false end
		f:write(content)
		f:close()
		return true
	end
	f:write(content)
	f:close()
	local ok = os.rename(tmpPath, path)
	if not ok then
		-- os.rename may fail in sandbox; try direct write
		f = io.open(path, "w")
		if not f then return false end
		f:write(content)
		f:close()
		os.remove(tmpPath)
	end
	return true
end

local function readFile(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local content = f:read("*a")
	f:close()
	return content
end

------------------------------------------------------------------------
-- AI Team Discovery
------------------------------------------------------------------------

local function findAITeam()
	local myTeam = spGetMyTeamID()
	local teams = spGetTeamList()
	for i = 1, #teams do
		local teamID = teams[i]
		if teamID ~= myTeam then
			local _, _, _, isAI = spGetTeamInfo(teamID, false)
			if isAI and spAreTeamsAllied(myTeam, teamID) then
				return teamID
			end
		end
	end
	return nil
end

------------------------------------------------------------------------
-- Camera Ground Position
------------------------------------------------------------------------

local function getCameraGroundPos()
	local cx, cy, cz = spGetCameraPosition()
	if not cx then return nil, nil end
	-- Project camera position down to ground level.
	-- Use Spring.TraceScreenRay from screen center if available,
	-- otherwise estimate from camera pos.
	local vsx, vsy = Spring.GetViewGeometry()
	if vsx and vsy then
		local desc, coords = Spring.TraceScreenRay(vsx / 2, vsy / 2, true)
		if desc == "ground" and coords then
			return coords[1], coords[3]
		end
	end
	-- Fallback: use camera XZ directly (rough approximation)
	return cx, cz
end

------------------------------------------------------------------------
-- STGO Protocol (reuse AILoader format)
------------------------------------------------------------------------

local function sendSTGO(unitId, cmdId, params, options)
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

	local msg = "@Shard[STGO]"
		.. "&id:" .. unitId
		.. "&cmd:" .. cmdId
		.. "&parameters:" .. paramStr
		.. "&options:" .. tostring(options)
		.. "&method:1-1"
		.. "[STGO]Shard@"

	spSendLuaRulesMsg(msg)
end

local function sendSTGOGroup(unitIds, cmdId, params, options)
	-- Send individual 1-1 orders to each unit.
	-- Method 1-2 (GiveOrderToUnitArray) crashes in AILoader when
	-- triggered from LuaUI, so we loop with 1-1 instead.
	if not unitIds or #unitIds == 0 then return end
	for i = 1, #unitIds do
		sendSTGO(unitIds[i], cmdId, params, options)
	end
end

------------------------------------------------------------------------
-- State Snapshot
------------------------------------------------------------------------

local function buildStateJson(frame)
	if not aiTeamID then return nil end

	-- Resources
	local mCur, mStor, mPull, mInc, mExp = spGetTeamResources(aiTeamID, "metal")
	local eCur, eStor, ePull, eInc, eExp = spGetTeamResources(aiTeamID, "energy")

	-- Units
	local unitList = spGetTeamUnits(aiTeamID)
	local unitEntries = {}
	if unitList then
		for i = 1, #unitList do
			local uid = unitList[i]
			local defId = spGetUnitDefID(uid)
			if defId then
				local def = UnitDefs[defId]
				local x, y, z = spGetUnitPosition(uid)
				local health, maxHealth, _, _, buildProgress = spGetUnitHealth(uid)
				local entry = '{"id":' .. uid
					.. ',"def_id":' .. defId
					.. ',"name":' .. jsonString(def and def.name or "unknown")
					.. ',"x":' .. jsonNumber(x or 0)
					.. ',"y":' .. jsonNumber(y or 0)
					.. ',"z":' .. jsonNumber(z or 0)
					.. ',"health":' .. jsonNumber(health or 0)
					.. ',"max_health":' .. jsonNumber(maxHealth or 0)
					.. ',"build_progress":' .. jsonNumber(buildProgress or 1)
					.. ',"is_builder":' .. tostring(def and def.isBuilder or false)
					.. ',"is_factory":' .. tostring(def and def.isFactory or false)
					.. '}'
				unitEntries[#unitEntries + 1] = entry
			end
		end
	end

	-- Camera
	local camX, camZ = getCameraGroundPos()

	-- Selected units
	local selected = spGetSelectedUnits()
	local selectedEntries = {}
	if selected then
		for i = 1, #selected do
			selectedEntries[i] = tostring(selected[i])
		end
	end

	-- Map info
	local mapSizeX = Game.mapSizeX or 8192
	local mapSizeZ = Game.mapSizeZ or 8192

	local json = '{"frame":' .. frame
		.. ',"ai_team":' .. aiTeamID
		.. ',"resources":{"metal":' .. jsonNumber(mCur or 0)
			.. ',"metal_storage":' .. jsonNumber(mStor or 0)
			.. ',"metal_income":' .. jsonNumber(mInc or 0)
			.. ',"metal_expense":' .. jsonNumber(mExp or 0)
			.. ',"energy":' .. jsonNumber(eCur or 0)
			.. ',"energy_storage":' .. jsonNumber(eStor or 0)
			.. ',"energy_income":' .. jsonNumber(eInc or 0)
			.. ',"energy_expense":' .. jsonNumber(eExp or 0)
		.. '}'
		.. ',"units":[' .. table.concat(unitEntries, ",") .. ']'
		.. ',"map":{"name":' .. jsonString(Game.mapName or "unknown")
			.. ',"size_x":' .. mapSizeX
			.. ',"size_z":' .. mapSizeZ
		.. '}'
		.. ',"camera":{"x":' .. jsonNumber(camX or 0) .. ',"z":' .. jsonNumber(camZ or 0) .. '}'
		.. ',"selected_units":[' .. table.concat(selectedEntries, ",") .. ']'
	.. '}'

	return json
end

------------------------------------------------------------------------
-- Chat Capture & Write
------------------------------------------------------------------------

local function writeChatMessage(playerName, text, frame)
	messageId = messageId + 1

	-- Position context
	local camX, camZ = getCameraGroundPos()
	local markX, markZ = nil, nil

	-- Check recent map marks (within window)
	for i = #recentMapMarks, 1, -1 do
		local mark = recentMapMarks[i]
		if frame - mark.frame <= MAP_MARK_WINDOW then
			markX = mark.x
			markZ = mark.z
			break
		end
	end

	local entry = '{"id":' .. messageId
		.. ',"frame":' .. frame
		.. ',"player":' .. jsonString(playerName)
		.. ',"text":' .. jsonString(text)
		.. ',"camera_x":' .. jsonNumber(camX or 0)
		.. ',"camera_z":' .. jsonNumber(camZ or 0)
	if markX then
		entry = entry .. ',"mark_x":' .. jsonNumber(markX)
			.. ',"mark_z":' .. jsonNumber(markZ)
	end
	entry = entry .. '}'

	-- Read existing chat file, append to messages array
	local existing = readFile(CHAT_FILE)
	local messages = {}
	if existing then
		local parsed = jsonParse(existing)
		if parsed and parsed.messages then
			messages = parsed.messages
		end
	end

	-- Build new JSON manually (append the new entry)
	-- Re-serialize existing messages + new one
	local allEntries = {}
	if existing then
		-- Extract the existing messages array content and append
		local arrayStart = existing:find('%[')
		local arrayEnd = existing:find('%]%s*}%s*$')
		if arrayStart and arrayEnd then
			local arrayContent = existing:sub(arrayStart + 1, arrayEnd - 1):match('^%s*(.-)%s*$')
			if arrayContent and arrayContent ~= "" then
				allEntries[#allEntries + 1] = arrayContent
			end
		end
	end
	allEntries[#allEntries + 1] = entry

	local json = '{"messages":[' .. table.concat(allEntries, ",") .. ']}'
	writeFile(CHAT_FILE, json)

	-- Also write a fresh state snapshot whenever chat happens
	local stateJson = buildStateJson(frame)
	if stateJson then
		writeFile(STATE_FILE, stateJson)
	end
	lastStateDump = frame

	spEcho("[SidecarBridge] Chat captured: " .. text)
	pendingThinking = true
end

------------------------------------------------------------------------
-- Command Execution
------------------------------------------------------------------------

local function getAIConstructors()
	if not aiTeamID then return {} end
	local units = spGetTeamUnits(aiTeamID)
	local constructors = {}
	if units then
		for i = 1, #units do
			local uid = units[i]
			local defId = spGetUnitDefID(uid)
			if defId then
				local def = UnitDefs[defId]
				if def and def.isBuilder and not def.isFactory and (def.speed and def.speed > 0) then
					constructors[#constructors + 1] = uid
				end
			end
		end
	end
	return constructors
end

local function getAIFactories()
	if not aiTeamID then return {} end
	local units = spGetTeamUnits(aiTeamID)
	local factories = {}
	if units then
		for i = 1, #units do
			local uid = units[i]
			local defId = spGetUnitDefID(uid)
			if defId then
				local def = UnitDefs[defId]
				if def and def.isFactory then
					factories[#factories + 1] = uid
				end
			end
		end
	end
	return factories
end

local function getAIMobileUnits()
	if not aiTeamID then return {} end
	local units = spGetTeamUnits(aiTeamID)
	local mobile = {}
	if units then
		for i = 1, #units do
			local uid = units[i]
			local defId = spGetUnitDefID(uid)
			if defId then
				local def = UnitDefs[defId]
				if def and not def.isBuilding and not def.isFactory
					and (def.speed and def.speed > 0) and not def.isBuilder then
					mobile[#mobile + 1] = uid
				end
			end
		end
	end
	return mobile
end

local function findNearestUnit(units, tx, tz)
	local bestDist = math.huge
	local bestUid = nil
	for i = 1, #units do
		local uid = units[i]
		local x, _, z = spGetUnitPosition(uid)
		if x then
			local dx = x - tx
			local dz = z - tz
			local dist = dx * dx + dz * dz
			if dist < bestDist then
				bestDist = dist
				bestUid = uid
			end
		end
	end
	return bestUid
end

local function findUnitDefByName(name)
	for defId, def in pairs(UnitDefs) do
		if def.name == name then
			return defId
		end
	end
	return nil
end

local function findValidBuildPos(builderUid, defId, targetX, targetZ)
	-- Try the target position first, then spiral outward
	local y = spGetGroundHeight(targetX, targetZ)
	if not y then return nil end

	local bx, by, bz = spPos2BuildPos(defId, targetX, y, targetZ)
	if bx then
		local result = spTestBuildOrder(defId, bx, by, bz, 0)
		if result and result ~= 0 then
			return bx, by, bz
		end
	end

	-- Spiral search for valid build position
	local offsets = {
		{32, 0}, {-32, 0}, {0, 32}, {0, -32},
		{64, 0}, {-64, 0}, {0, 64}, {0, -64},
		{64, 64}, {-64, 64}, {64, -64}, {-64, -64},
		{128, 0}, {-128, 0}, {0, 128}, {0, -128},
	}
	for _, off in ipairs(offsets) do
		local ox, oz = targetX + off[1], targetZ + off[2]
		y = spGetGroundHeight(ox, oz)
		if y then
			bx, by, bz = spPos2BuildPos(defId, ox, y, oz)
			if bx then
				local result = spTestBuildOrder(defId, bx, by, bz, 0)
				if result and result ~= 0 then
					return bx, by, bz
				end
			end
		end
	end
	return nil
end

local function executeCommand(cmd)
	if not cmd or not cmd.type then
		spEcho("[SidecarBridge] executeCommand: nil cmd or no type")
		return
	end

	local cmdType = cmd.type
	spEcho("[SidecarBridge] Executing command type=" .. tostring(cmdType))

	if cmdType == "build" then
		-- Build a structure at a position
		spEcho("[SidecarBridge] Build: unit_def=" .. tostring(cmd.unit_def)
			.. " x=" .. tostring(cmd.x) .. " z=" .. tostring(cmd.z)
			.. " count=" .. tostring(cmd.count))
		local defId = findUnitDefByName(cmd.unit_def)
		if not defId then
			spEcho("[SidecarBridge] Unknown unit def: " .. tostring(cmd.unit_def))
			return
		end

		local count = cmd.count or 1
		local targetX = cmd.x or 0
		local targetZ = cmd.z or 0

		local constructors = getAIConstructors()
		spEcho("[SidecarBridge] Found " .. #constructors .. " constructors on AI team " .. tostring(aiTeamID))
		if #constructors == 0 then
			spEcho("[SidecarBridge] No constructors available")
			return
		end

		-- Copy the pool so we can remove assigned builders
		local available = {}
		for i = 1, #constructors do
			available[i] = constructors[i]
		end

		for i = 1, count do
			local builder = findNearestUnit(available, targetX, targetZ)
			if not builder then break end

			local bx, by, bz = findValidBuildPos(builder, defId, targetX + (i - 1) * 64, targetZ)
			if bx then
				-- Build command: cmd ID is negative defId
				sendSTGO(builder, -defId, {bx, by, bz}, 0)
				spEcho("[SidecarBridge] Ordered build: " .. cmd.unit_def .. " at " .. bx .. "," .. bz)
			else
				spEcho("[SidecarBridge] No valid build position for " .. cmd.unit_def)
			end

			-- Remove the assigned builder from the pool so the next
			-- iteration picks a different one
			for j = 1, #available do
				if available[j] == builder then
					table.remove(available, j)
					break
				end
			end
		end

	elseif cmdType == "move" then
		local mobile = getAIMobileUnits()
		if #mobile > 0 then
			local targetX = cmd.x or 0
			local targetZ = cmd.z or 0
			local y = spGetGroundHeight(targetX, targetZ) or 0
			-- CMD.MOVE = 10
			sendSTGOGroup(mobile, 10, {targetX, y, targetZ}, 0)
			spEcho("[SidecarBridge] Ordered move to " .. targetX .. "," .. targetZ)
		end

	elseif cmdType == "attack" then
		local mobile = getAIMobileUnits()
		if #mobile > 0 then
			local targetX = cmd.x or 0
			local targetZ = cmd.z or 0
			local y = spGetGroundHeight(targetX, targetZ) or 0
			-- CMD.FIGHT = 16 (attack-move)
			sendSTGOGroup(mobile, 16, {targetX, y, targetZ}, 0)
			spEcho("[SidecarBridge] Ordered attack-move to " .. targetX .. "," .. targetZ)
		end

	elseif cmdType == "defend" then
		local mobile = getAIMobileUnits()
		if #mobile > 0 then
			local targetX = cmd.x or 0
			local targetZ = cmd.z or 0
			local y = spGetGroundHeight(targetX, targetZ) or 0
			-- CMD.FIGHT = 16 (defend = attack-move to position)
			sendSTGOGroup(mobile, 16, {targetX, y, targetZ}, 0)
			spEcho("[SidecarBridge] Ordered defend at " .. targetX .. "," .. targetZ)
		end

	elseif cmdType == "guard" then
		-- Guard a specific unit or the player's selected unit
		local mobile = getAIMobileUnits()
		if #mobile > 0 then
			local targetId = cmd.target_unit
			if not targetId then
				local selected = spGetSelectedUnits()
				if selected and #selected > 0 then
					targetId = selected[1]
				end
			end
			if targetId then
				-- CMD.GUARD = 25
				sendSTGOGroup(mobile, 25, {targetId}, 0)
				spEcho("[SidecarBridge] Ordered guard on unit " .. targetId)
			end
		end

	elseif cmdType == "produce" then
		-- Queue production at factory
		local factories = getAIFactories()
		if #factories == 0 then
			spEcho("[SidecarBridge] No factories available")
			return
		end

		local defId = findUnitDefByName(cmd.unit_def)
		if not defId then
			spEcho("[SidecarBridge] Unknown unit def for production: " .. tostring(cmd.unit_def))
			return
		end

		local count = cmd.count or 1
		local factory = factories[1] -- Use first factory

		for _ = 1, count do
			-- Build command: cmd ID is negative defId
			sendSTGO(factory, -defId, {0, 0, 0}, 0)
		end
		spEcho("[SidecarBridge] Ordered production of " .. count .. "x " .. cmd.unit_def)

	elseif cmdType == "status" then
		-- Status commands are chat-only; no game action needed
		spEcho("[SidecarBridge] Status command (chat only)")

	else
		spEcho("[SidecarBridge] Unknown command type: " .. tostring(cmdType))
	end
end

local function processCommands()
	local content = readFile(COMMANDS_FILE)
	if not content or content == "" then return end
	if content == lastCommandsContent then return end
	lastCommandsContent = content

	local parsed = jsonParse(content)
	if not parsed then
		spEcho("[SidecarBridge] Failed to parse commands.json")
		return
	end

	local commands = parsed.commands
	if not commands then
		spEcho("[SidecarBridge] No 'commands' key in commands.json")
		return
	end

	spEcho("[SidecarBridge] Found " .. #commands .. " commands in commands.json")
	for i = 1, #commands do
		local cmd = commands[i]
		local cmdId = cmd.id
		spEcho("[SidecarBridge] Command " .. i .. ": id=" .. tostring(cmdId)
			.. " type=" .. tostring(cmd.type)
			.. " already_processed=" .. tostring(processedCommandIds[cmdId] or false))
		if cmdId and not processedCommandIds[cmdId] then
			processedCommandIds[cmdId] = true
			if cmdId > highestProcessedId then
				highestProcessedId = cmdId
			end
			-- Execute the command
			executeCommand(cmd)
			-- Show chat response
			if cmd.chat_response then
				spSendCommands("say a:[AI] " .. cmd.chat_response)
				pendingThinking = false
			end
		end
	end

	-- Prune old processed IDs to prevent unbounded growth.
	-- Keep only IDs within a reasonable window of the highest seen.
	if highestProcessedId > 100 then
		local cutoff = highestProcessedId - 100
		for id in pairs(processedCommandIds) do
			if id < cutoff then
				processedCommandIds[id] = nil
			end
		end
	end
end

------------------------------------------------------------------------
-- Widget Call-ins
------------------------------------------------------------------------

function widget:Initialize()
	myAllyTeamID = spGetMyAllyTeamID()
	myName = spGetPlayerInfo(spGetMyPlayerID(), false)

	-- Resolve IPC path. io.open in LuaUI resolves relative to the Spring
	-- write directory. Use Spring.GetWriteDir() if available to build an
	-- absolute path so the sidecar can find the same directory.
	local writeDir = Spring.GetWriteDir and Spring.GetWriteDir() or nil
	if writeDir then
		IPC_DIR = writeDir .. WRITE_DIR
	else
		-- Relative path fallback — resolves from Spring write dir
		IPC_DIR = WRITE_DIR
	end
	CHAT_FILE = IPC_DIR .. "chat.json"
	STATE_FILE = IPC_DIR .. "state.json"
	COMMANDS_FILE = IPC_DIR .. "commands.json"

	-- Find AI teammate
	aiTeamID = findAITeam()
	if not aiTeamID then
		spEcho("[SidecarBridge] No AI teammate found. Widget will wait for AI team.")
	else
		spEcho("[SidecarBridge] Found AI teammate: team " .. aiTeamID)
	end

	-- Set up IPC directory
	ipcReady = ensureDir()
	if not ipcReady then
		spEcho("[SidecarBridge] WARNING: Could not create IPC directory: " .. IPC_DIR)
	else
		spEcho("[SidecarBridge] IPC directory ready: " .. IPC_DIR)
		-- Clean slate: remove stale commands from previous session to avoid
		-- ID collisions (messageId resets to 0 each session).
		os.remove(COMMANDS_FILE)
		lastCommandsContent = ""
		processedCommandIds = {}
		highestProcessedId = 0
		-- Write initial empty files
		writeFile(CHAT_FILE, '{"messages":[]}')
	end
end

function widget:AddConsoleLine(msg, priority)
	if not ipcReady then return end

	-- Engine may deliver multiple lines concatenated with newlines.
	-- Process each line individually (matches gui_chat.lua pattern).
	for line in msg:gmatch("[^\n]+") do
		-- Strip frame prefix
		line = line:match('^%[f=[0-9]+%] (.*)$') or line

		-- Check if it's a player message: <PlayerName> text
		local playerName = line:match('^<(.-)> ')
		if playerName then
			local text = line:sub(#playerName + 4) -- skip "<name> "

			-- Check for allied chat prefix
			if text:find('^Allies: ') then
				text = text:sub(9)

				-- Ignore our own [AI] responses to prevent feedback loops
				if text:find('^%[AI%]') then
					text = nil
				end

				-- If CHAT_PREFIX is set, require and strip it; otherwise capture all allied chat
				if text and CHAT_PREFIX then
					local escapedPrefix = CHAT_PREFIX:gsub('([%(%)%.%%%+%-%*%?%[%^%$])', '%%%1')
					if text:find('^' .. escapedPrefix) then
						text = text:sub(#CHAT_PREFIX + 1)
					else
						text = nil
					end
				end

				if text and text ~= "" then
					local frame = spGetGameFrame()
					writeChatMessage(playerName, text, frame)
				end
			end
		end
	end
end

function widget:MapDrawCmd(playerID, cmdType, x, y, z, label)
	if cmdType == "point" then
		local frame = spGetGameFrame()
		recentMapMarks[#recentMapMarks + 1] = {
			frame = frame,
			x = x,
			y = y,
			z = z,
			label = label,
		}
		-- Clean old marks
		local cutoff = frame - MAP_MARK_WINDOW * 2
		local newMarks = {}
		for i = 1, #recentMapMarks do
			if recentMapMarks[i].frame > cutoff then
				newMarks[#newMarks + 1] = recentMapMarks[i]
			end
		end
		recentMapMarks = newMarks
	end
end

function widget:GameFrame(frame)
	if not ipcReady then return end

	-- Re-check for AI team if we don't have one
	if not aiTeamID then
		if frame % 300 == 0 then
			aiTeamID = findAITeam()
			if aiTeamID then
				spEcho("[SidecarBridge] Found AI teammate: team " .. aiTeamID)
			end
		end
		return
	end

	-- Periodic state snapshot
	if frame - lastStateDump >= STATE_INTERVAL then
		local stateJson = buildStateJson(frame)
		if stateJson then
			writeFile(STATE_FILE, stateJson)
		end
		lastStateDump = frame
	end

	-- Poll for commands
	if frame - lastCommandPoll >= POLL_INTERVAL then
		processCommands()
		lastCommandPoll = frame
	end
end

function widget:Shutdown()
	spEcho("[SidecarBridge] Shutting down")
	-- Clean up IPC files (guard against nil if Initialize failed)
	if CHAT_FILE then os.remove(CHAT_FILE) end
	if STATE_FILE then os.remove(STATE_FILE) end
	if COMMANDS_FILE then os.remove(COMMANDS_FILE) end
end
