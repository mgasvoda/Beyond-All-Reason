# LLM-Powered AI System for Beyond All Reason

## Context

We want to build an AI that uses an LLM as its decision-making brain. The existing BARb AI is a C++ engine-level AI (Circuit AI) configured via JSON/AngelScript — it can't be extended for LLM integration without forking a separate C++ project. Instead, we'll build a Lua-based AI within the game mod that communicates with an external LLM process.

## Key Constraints

| Constraint | Detail |
|-----------|--------|
| **Lua sandbox** | No sockets, no FFI, no process spawning |
| **Synced vs Unsynced** | AI decision logic runs **unsynced** (via AILoader.lua). Order execution happens in **synced** code via `@Shard[STGO]` message deserialization. |
| **VFS.RAW** | Available to **unsynced code only**. Can read loose files from the engine data directory. Synced code restricted to archives. |
| **File I/O** | `io.open()` available in widgets (LuaUI). Availability in unsynced gadgets needs verification — may need widget relay. |
| **Output** | `Spring.Echo()` → infolog/stdout. Reliable, capturable by external process. |
| **Game state** | Full Spring API access: units, resources, map, LOS, spatial queries, pathfinding |
| **Order flow** | Unsynced AI → `Spring.SendLuaRulesMsg(@Shard[STGO]...)` → synced AILoader `RecvLuaMsg()` → `Spring.GiveOrderToUnit()` |

## Architecture: Lua AI + File-Based IPC with Widget Relay

```
┌─────────────────────────────────────────┐     ┌──────────────────────┐
│  Recoil Engine                          │     │  External Process    │
│                                         │     │  (Python)            │
│  UNSYNCED                               │     │                      │
│  ┌─────────────────────────────────┐    │     │  ┌────────────────┐  │
│  │ LLM AI Gadget (unsynced side)   │    │     │  │ bridge.py      │  │
│  │                                 │    │     │  │                │  │
│  │ • Collects game state per tick  │    │     │  │ Tails infolog  │  │
│  │ • Spring.Echo(JSON state)  ─────┼────┼─────┼──│ for [LLMAI]    │  │
│  │ • Receives commands from widget │    │     │  │ tagged lines   │  │
│  │ • Issues orders via STGO proto  │    │     │  │                │  │
│  └──────────────▲──────────────────┘    │     │  │ Calls LLM API  │  │
│                 │ Script.LuaUI.RecvCmd  │     │  │                │  │
│  ┌──────────────┴──────────────────┐    │     │  │ Writes cmds to │  │
│  │ LLM Bridge Widget (LuaUI)      │    │     │  │ commands.json  │  │
│  │                                 │◄───┼─────┼──│                │  │
│  │ • Polls commands.json via       │    │file  │  └────────────────┘  │
│  │   io.open() every N frames      │    │     │                      │
│  │ • Relays to gadget via          │    │     │  ┌────────────────┐  │
│  │   SendLuaRulesMsg()             │    │     │  │ Replay/Log     │  │
│  └─────────────────────────────────┘    │     │  │ Analyzer       │  │
│                                         │     │  └────────────────┘  │
│  SYNCED                                 │     └──────────────────────┘
│  ┌─────────────────────────────────┐    │
│  │ AILoader.lua / LLM AI (synced)  │    │
│  │ • Deserializes STGO orders      │    │
│  │ • Spring.GiveOrderToUnit()      │    │
│  └─────────────────────────────────┘    │
└─────────────────────────────────────────┘
```

**Why widget relay?** The AI's decision logic runs as an unsynced gadget (via AILoader.lua). While `VFS.RAW` works in unsynced code, `io.open()` for reading external files is only confirmed available in LuaUI widgets. A companion widget handles file I/O and relays commands to the AI gadget. This is a proven pattern — several existing widgets already use `io.open()` for config persistence.

**Communication protocol:**
- **Game → External** (state): `Spring.Echo()` JSON lines tagged `[LLMAI]` → infolog/stdout → Python bridge tails/captures
- **External → Game** (commands): Python writes `commands.json` → Widget reads via `io.open()` → Widget sends to gadget via `Spring.SendLuaRulesMsg()` or `Script.LuaUI` callback

## Implementation Phases

### Phase 0: Minimal Validation (CURRENT SCOPE)
Build the absolute minimum to validate the integration: a Lua AI that logs game state and builds a single mex. This proves the AI framework, logging pipeline, and order execution all work end-to-end.

**New files:**
- `luarules/gadgets/ai/LLM_AI/boot.lua` — Bootstrap (pattern: `luarules/gadgets/ai/STAI/boot.lua`)
- `luarules/gadgets/ai/LLM_AI/ai.lua` — Main AI class, standalone (not extending Shard to keep it simple)
- `luarules/gadgets/ai/LLM_AI/modules/state_logger.lua` — Logs game state as JSON via `Spring.Echo()`
- `luarules/gadgets/ai/LLM_AI/modules/order_executor.lua` — Issues orders via `Spring.SendLuaRulesMsg()` / STGO protocol

**Modified files:**
- `luaai.lua` — Register `LLM_AI` entry

**Behavior:**
1. On game start, log initial state (commander position, resources, nearest metal spots)
2. Every ~300 frames (10s), log full state snapshot (units, resources, map info)
3. Log all events (unit built, unit died, unit idle) as they occur
4. On first idle commander event, find nearest unoccupied metal spot and order commander to build a mex there
5. After mex is built, log success and go idle

**What this validates:**
- AI registration and loading via AILoader.lua
- Game state access (Spring API queries from unsynced AI code)
- Structured JSON logging via Spring.Echo()
- Order execution via STGO protocol (build command)
- Event callback wiring (UnitIdle, UnitBuilt, etc.)

**Verification:** Start a skirmish with LLM_AI as an opponent. Confirm in infolog: JSON state lines appear, commander builds a mex.

### Phase 1: Full Game State Logger
Expand logging to capture comprehensive game state for LLM context building.

### Phase 2: External Process Bridge
Establish bidirectional communication between game and external Python process.

**New files:**
- `luaui/Widgets/api_llmai_bridge.lua` — Widget that polls `commands.json`, relays to gadget
- `external/bridge.py` — Reads infolog, writes command file, manages LLM lifecycle
- `external/protocol.py` — Shared protocol definitions (command schemas)

**Communication flow:**
1. AI gadget logs state via `Spring.Echo("[LLMAI]{...json...}")`
2. `bridge.py` tails infolog, parses `[LLMAI]` lines
3. `bridge.py` sends state to LLM, receives decision
4. `bridge.py` writes `commands.json` to engine data dir
5. Widget polls file, parses commands
6. Widget sends commands to AI gadget via `Spring.SendLuaRulesMsg()`
7. AI gadget validates + executes orders via STGO protocol

**Command format** (JSON):
```json
{
  "seq": 42,
  "commands": [
    {"type": "build", "builder_id": 123, "unit_type": "armlab", "pos": [1024, 0, 2048]},
    {"type": "move", "unit_ids": [456, 789], "pos": [2048, 0, 1024]},
    {"type": "attack", "unit_ids": [456], "target_id": 999},
    {"type": "produce", "factory_id": 321, "unit_type": "armwar", "count": 3}
  ]
}
```

**Verification:** Run headless game, start bridge.py, confirm round-trip: state appears in bridge → mock commands written → AI executes orders in game.

### Phase 3: LLM Integration
Connect the bridge to an actual LLM and iterate on prompt engineering.

**New files:**
- `external/llm_client.py` — LLM API wrapper (Claude/OpenAI/local)
- `external/prompts/` — Prompt templates for different decision types
- `external/context_builder.py` — Transforms raw state into LLM-friendly context

**Approach:**
- Start with strategic decisions only (build order, factory choice, army composition)
- Keep tactical control simple (attack-move toward enemy, retreat damaged units)
- Use structured output / tool-use format for reliable command parsing
- Log all LLM decisions + reasoning for analysis
- Gradually expand decision space as reliability improves

### Phase 4: Commander Mode (Optional)
COH3-inspired mode where AI controls part of the player's army.

**New files:**
- `luarules/gadgets/ai_commander_mode.lua` — Synced gadget for unit delegation
- `luaui/Widgets/gui_commander_mode.lua` — UI for assigning/recalling units

**How it works:**
- Player selects units → custom keybind → "Delegate to AI"
- Gadget tracks which units are AI-controlled vs player-controlled
- AI only issues orders to delegated units
- Player can reclaim units at any time
- Shared economy (no separate resource pool)
- Visual indicator on AI-controlled units (icon/color)

## Key Files to Reference

| File | Why |
|------|-----|
| `luarules/gadgets/AILoader.lua` | AI lifecycle, STGO protocol, synced/unsynced split |
| `luarules/gadgets/ai/STAI/boot.lua` | Bootstrap pattern to follow |
| `luarules/gadgets/ai/shard_runtime/shardai.lua` | Base AI class with module system |
| `luarules/gadgets/ai/shard_runtime/spring_lua/game.lua` | Game API wrapper, order serialization |
| `luaai.lua` | AI registration |
| `luaui/Widgets/__defs_write.lua` | Example of `io.open()` in widget context |
| `luarules/gadgets/ai_simpleai.lua` | Simplest AI example (synced, direct orders) |

## Lua Performance Considerations

### Frame Budget

The game runs at **30 FPS**. AILoader calls `AI:Update()` **every frame** — throttling is the AI's responsibility. Based on how ScavengersAI, RaptorsAI, and STAI handle this:

| Update Tier | Frequency | Budget | Use For |
|-------------|-----------|--------|---------|
| Hot loop | Every frame | Minimal — check flags, process queued orders | Command execution, state flag checks |
| Tactical | Every 5-15 frames (167-500ms) | Moderate — iterate own units | Squad management, idle unit assignment, regroup checks |
| Strategic | Every 30-120 frames (1-4s) | Heavy — spatial queries, full state collection | Game state logging, threat assessment, build decisions |
| Analytical | Every 300+ frames (10s+) | Expensive — full map analysis | LLM state snapshots (the main logging output) |

### Spatial Awareness Design

The AI does **not** need to maintain its own threat map. Instead, use the engine's spatial queries with frame-staggered processing:

**Pattern from STAI**: 256-elmo grid cells, each storing unit presence/threat. Updated periodically, queried for pathfinding cost and target selection. This is the right scale for an LLM AI — but we can simplify since the LLM makes decisions at 5-10 second intervals, not per-frame.

**Recommended approach for LLM AI:**
1. **No per-frame spatial processing** — the LLM doesn't need real-time threat maps
2. **Snapshot-based**: Every 300-900 frames (10-30s), collect a full state snapshot:
   - `Spring.GetTeamUnits(myTeam)` → own unit positions, types, health, orders
   - `Spring.GetTeamUnits(enemyTeam)` or visible enemies → known threat picture
   - Resource state (income, storage, expenditure)
   - Factory queues, builder tasks
3. **Event-driven supplements**: Between snapshots, log important events (unit died, unit built, enemy spotted) via gadget callbacks — these are free since the engine pushes them
4. **Stagger unit queries**: If processing 200 units, spread across 10 frames (20 units/frame) using `unitID % 10 == frame % 10`

### Key Optimization Patterns to Follow

```lua
-- 1. Cache Spring API calls as locals (2x faster than global lookup)
local spGetUnitPosition = Spring.GetUnitPosition
local spGetTeamUnits = Spring.GetTeamUnits
local spGetUnitHealth = Spring.GetUnitHealth

-- 2. Frame-stagger expensive work
function LLM_AI:Update()
    local frame = Spring.GetGameFrame()
    if frame % 300 == 0 then self:CollectFullState() end  -- Every 10s
    if frame % 15 == 0 then self:ProcessIdleUnits() end   -- Every 0.5s
    self:ExecuteQueuedOrders()                              -- Every frame
end

-- 3. Reuse tables (avoid GC pressure)
local stateBuffer = {}  -- Reused each snapshot
function LLM_AI:CollectFullState()
    for k in pairs(stateBuffer) do stateBuffer[k] = nil end  -- Clear, don't recreate
    -- ... fill stateBuffer ...
end

-- 4. Batch orders
Spring.GiveOrderArrayToUnitArray(unitIDs, orders, true)  -- Not one-at-a-time
```

### Memory Budget

AILoader enforces: **200 MB base + 50 MB per AI** before forced GC. Our AI should stay well under this since:
- State snapshots are serialized to `Spring.Echo()` and discarded
- No persistent spatial grid (engine handles spatial queries)
- Command queue is small (LLM responds every 5-30 seconds)

### Manager Hierarchy — Keep It Flat

Unlike BARb (which has economy/military/builder/factory managers in C++), our Lua AI should use a **flat module structure** with a thin coordinator:

```
LLM_AI
├── StateCollector    — Gathers snapshots (strategic tier, every 10-30s)
├── EventLogger       — Logs unit events as they happen (free, event-driven)
├── CommandReader     — Reads LLM responses from bridge widget (tactical tier, every 0.5s)
├── OrderExecutor     — Queues and issues orders (hot loop, every frame)
└── UnitTracker       — Maintains unit roster + idle list (tactical tier, every 15 frames)
```

Each module owns its own frame-stagger interval. The main `Update()` just calls each module's `Update(frame)`. No cross-module dependencies beyond shared unit roster data.

**Why flat?** The LLM is the "brain" — it handles the strategic reasoning that traditional AIs encode in manager hierarchies. The Lua side just needs to be a fast, reliable sensor/actuator layer. Keep Lua processing minimal; push complexity to the external process where we have unlimited compute.

## Alternatives Considered

**Native Engine AI (like Circuit AI):** Would give full system access (sockets, files, processes) and lower latency. But requires C++ development, platform-specific builds, and doesn't integrate with the mod's existing Lua ecosystem. Much higher barrier to entry. Commander mode would be especially difficult since native AIs own entire player slots.

**TCP/Socket from Lua:** Not viable — the Lua sandbox exposes no networking libraries in either gadgets or widgets.
