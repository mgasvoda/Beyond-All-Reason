-- Micro — Unit movement and formation utilities
-- Stateless helper functions for issuing combat orders.
-- J3 (and future modules) call these to control unit groups.

Micro = {}

local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetGroundHeight = Spring.GetGroundHeight

-- Formation constants
Micro.SPREAD_DISTANCE = 100  -- elmos between units in line formation

------------------------------------------------------------------------
-- Geometry Helpers
------------------------------------------------------------------------

-- Compute centroid of a group of units
function Micro.GetGroupCentroid(unitIds)
	local cx, cz, validCount = 0, 0, 0
	for _, uid in ipairs(unitIds) do
		local ux, _, uz = spGetUnitPosition(uid)
		if ux then
			cx = cx + ux
			cz = cz + uz
			validCount = validCount + 1
		end
	end
	if validCount > 0 then
		cx = cx / validCount
		cz = cz / validCount
	end
	return cx, cz, validCount
end

------------------------------------------------------------------------
-- Formations
------------------------------------------------------------------------

-- Compute line formation positions perpendicular to the attack direction.
-- Returns array of {uid=, x=, y=, z=} entries.
function Micro.LineFormation(unitIds, targetPos, spreadDistance)
	spreadDistance = spreadDistance or Micro.SPREAD_DISTANCE
	local count = #unitIds
	if count == 0 then return {} end

	local cx, cz = Micro.GetGroupCentroid(unitIds)

	-- Direction from centroid to target
	local dx = targetPos.x - cx
	local dz = targetPos.z - cz
	local dist = math.sqrt(dx * dx + dz * dz)

	-- Perpendicular direction for the line
	local perpX, perpZ
	if dist > 1 then
		perpX = -dz / dist
		perpZ = dx / dist
	else
		perpX = 1
		perpZ = 0
	end

	local halfWidth = (count - 1) * spreadDistance * 0.5
	local positions = {}
	for i, uid in ipairs(unitIds) do
		local offset = -halfWidth + (i - 1) * spreadDistance
		local tx = targetPos.x + perpX * offset
		local tz = targetPos.z + perpZ * offset
		local ty = spGetGroundHeight(tx, tz) or targetPos.y or 0
		positions[#positions + 1] = { uid = uid, x = tx, y = ty, z = tz }
	end
	return positions
end

------------------------------------------------------------------------
-- Order Issuance
------------------------------------------------------------------------

-- CMD constants
local CMD_FIGHT = 16

-- Issue FIGHT orders to a group toward a target position.
-- Small groups (<=3) get a single group order; larger groups get
-- individual orders in a line formation.
function Micro.IssueFightOrders(ai, unitIds, targetPos)
	local count = #unitIds
	if count == 0 then return end

	if count <= 3 then
		ai:SendGroupOrder(unitIds, CMD_FIGHT, { targetPos.x, targetPos.y, targetPos.z }, 0)
	else
		local positions = Micro.LineFormation(unitIds, targetPos)
		for _, pos in ipairs(positions) do
			ai:SendOrder(pos.uid, CMD_FIGHT, { pos.x, pos.y, pos.z }, 0)
		end
	end
end
