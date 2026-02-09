# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. The primary focus is **LLM AI development** for Beyond All Reason.

## Project Overview

Beyond All Reason (BAR) is an open-source RTS game built on the **Recoil Engine** (a Spring Engine fork). This repository contains the game mod — all Lua game logic, unit definitions, UI widgets, and assets. All code targets **Lua 5.1**. The engine loads this directory (`.sdd` package) at runtime.

## Development Setup

1. Install BAR from https://www.beyondallreason.info/download
2. Create `devmode.txt` in the BAR install data directory
3. Clone this repo into `data/games/BAR.sdd` (with `--recurse-submodules`)
4. In-game: Settings > Developer > Singleplayer > select "Beyond All Reason Dev"
5. Launch a skirmish with "LLM_AI" as an AI opponent to test

## LLM AI System

### Key Files

| File | Purpose |
|------|---------|
| `luarules/gadgets/ai/LLM_AI/ai.lua` | Main AI class — state collection, logging, order execution, event handlers |
| `luarules/gadgets/ai/LLM_AI/boot.lua` | Bootstrap entry point loaded by AILoader |
| `luaai.lua` | AI registration (engine discovers available AIs from this file) |
| `LLM_AI_PLAN.md` | Full implementation plan with architecture, phases, and design decisions |
| `luarules/configs/BARb/ARCHITECTURE.md` | BARb AI architecture notes (reference for understanding the existing strong AI) |

### Architecture

The LLM AI runs as an **unsynced gadget** via `AILoader.lua`. It extends `ShardAI` for lifecycle compatibility. Orders flow through the `@Shard[STGO]` protocol:

```
LLM_AI (unsynced) → Spring.SendLuaRulesMsg(@Shard[STGO]...) → AILoader (synced) → Spring.GiveOrderToUnit()
```

Future phases add a **widget relay** (`io.open()` only works in LuaUI) for bidirectional file-based IPC with an external Python bridge that calls the LLM API. See `LLM_AI_PLAN.md` for the full architecture diagram.

### Current State (Phase 0)

Minimal validation AI that:
- Logs game state as JSON via `Spring.Echo()` with `[LLMAI]` tag
- Detects commander and faction automatically
- Builds one mex on the nearest available metal spot
- Logs all events (unit created/built/died, enemy spotted, etc.)
- Periodic state snapshots every 300 frames (10s)

### Order Protocol (STGO)

```
@Shard[STGO]&id:UNITID&cmd:CMDID&parameters:x,y,z&options:0&method:1-1[STGO]Shard@
```
- Build command: `cmd` = negative UnitDefID, `parameters` = `x,y,z,facing`
- method `1-1` = single unit + single command, `1-2` = unit array + single cmd, `2-1` = single unit + cmd array

### Synced vs Unsynced

- **Synced code**: Deterministic game logic. Orders execute here. No VFS.RAW, no io.open.
- **Unsynced code**: AI decisions, UI. Has VFS.RAW access. AI runs here via AILoader.
- **Widgets (LuaUI)**: Client-side. Has `io.open()` for file I/O. Needed for external bridge communication.

## Game Log Analysis

### Log Location

Engine log: `../../infolog.txt` (relative to BAR.sdd, typically `data/infolog.txt`)

**Caution**: `infolog.txt` is overwritten on each engine start. Extract logs after each game.

### Extracting AI Logs

```bash
tools/extract_llmai_logs.sh                    # Extract [LLMAI] lines to data/llmai_logs/
tools/extract_llmai_logs.sh /path/to/infolog   # Custom infolog path
```

Saves timestamped files to `data/llmai_logs/llmai_YYYYMMDD_HHMMSS.log`. These contain only `[LLMAI]`-tagged JSON lines, one per event.

### Log Format

Each line: `[t=HH:MM:SS.us][f=FRAME] [LLMAI]{JSON}`

Event types: `init`, `game_start`, `commander_detected`, `commander_idle`, `order_issued`, `unit_created`, `unit_built`, `unit_dead`, `enemy_spotted`, `mex_complete`, `state_snapshot`, `game_end`, `error`

### Analyzing Logs

To review a game, read the latest log from `data/llmai_logs/` or grep `infolog.txt` directly:
```bash
grep '\[LLMAI\]' ../../infolog.txt
```

## Performance Patterns

- Game runs at **30 FPS**. `AI:Update()` called every frame — throttle with `frame % N`.
- Cache Spring API as locals: `local spX = Spring.X` (2x faster than global lookup).
- Reuse tables to avoid GC pressure. Memory limit: 200MB + 50MB per AI.
- Use `Spring.GetTeamUnits(teamId)` not `GetAllUnits()`.
- Stagger expensive work: `%15` = 0.5s (idle checks), `%300` = 10s (state snapshots).

## Faction Reference

| Faction | Commander | Mex | Adv Mex |
|---------|-----------|-----|---------|
| Armada | armcom | armmex | armmoho |
| Cortex | corcom | cormex | cormoho |
| Legion | legcom | legmex | — |

Detect correct mex type via commander's `UnitDefs[defId].buildOptions` + `extractsMetal > 0`.

## Key Engine APIs

| API | Use |
|-----|-----|
| `Spring.GetTeamUnits(teamId)` | Get all unit IDs for a team |
| `Spring.GetUnitDefID(unitId)` | Get unit definition ID |
| `Spring.GetUnitPosition(unitId)` | Get x,y,z position |
| `Spring.GetUnitHealth(unitId)` | Get current/max health |
| `Spring.GetUnitCommands(unitId, count)` | Get command queue |
| `Spring.GetTeamResources(teamId, "metal"/"energy")` | Get resource state |
| `Spring.TestBuildOrder(defId, x,y,z, facing)` | Check if build position is valid |
| `Spring.Pos2BuildPos(defId, x,y,z)` | Snap position to build grid |
| `Spring.SendLuaRulesMsg(msg)` | Send message from unsynced to synced |
| `Spring.Echo(text)` | Log to infolog.txt / stdout |

## Reference AIs

| AI | Type | Location | Notes |
|----|------|----------|-------|
| **BARb** | Circuit AI (C++) | `luarules/configs/BARb/` | Strongest AI, data-driven JSON/AngelScript config |
| **STAI** | Lua + Shard | `luarules/gadgets/ai/STAI/` | Medium difficulty, good code reference |
| **SimpleAI** | Lua gadget | `luarules/gadgets/ai_simpleai.lua` | Simplest example |
| **Shard** | Lua framework | `luarules/gadgets/ai/shard_runtime/` | Base framework STAI/LLM_AI extend |

## Gotchas

- Engine does **not** fire `UnitIdle` for units that never had a command. Poll command queue instead.
- `SyncOrder` in ShardUnit is deprecated (just warns). Use `SendLuaRulesMsg` with STGO directly.
- `pairs()` iteration order is non-deterministic — don't rely on it for faction detection.
- Files loaded via `VFS.Include()` / `shard_include()`, not standard `require`.

## Code Style

- **Lua 5.1** — tab indentation
- Follow existing patterns in nearby code
- Luacheck config (`.luacheckrc`) is intentionally permissive
