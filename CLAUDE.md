# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Beyond All Reason (BAR) is an open-source RTS game mod built on the Recoil engine (a Spring RTS fork). This repository contains the game logic, UI, assets, and configuration — everything except the engine itself. All game code is Lua 5.1.

## AI Policy

**AI-assisted code must be disclosed in PRs.** See `AI_POLICY.md` for full details. Key points:
- State which AI tools were used and the extent of assistance
- All AI code must be human-verified and tested with attached artifacts (screenshots/recordings)
- Undisclosed AI usage results in PR closure; repeated misuse leads to bans
- AI-generated media (art, images, audio) is prohibited

## Commands

### Linting
```bash
luacheck luaui luarules
```
Configured via `.luacheckrc`. Uses Lua 5.1 with Spring engine globals (Spring, VFS, gl, GL, UnitDefs, etc.).

### Testing
```bash
# From repo root - runs headless integration tests via Docker
docker compose -f tools/headless_testing/docker-compose.yml up
```
Tests run on every PR via GitHub Actions. Test files are in `common/testing/` and `luaui/Tests/`.

### Headless AI Skirmish
```bash
# From repo root — runs LLM_AI vs SimpleAI headlessly, no GUI needed
cd tools/headless_ai_test
./run_headless.sh startscript_ai_skirmish.txt 60   # 60s timeout
./run_headless.sh startscript_ai_skirmish.txt 300  # 5min run
./run_headless.sh startscript_ai_skirmish.txt 0    # run until game ends (com death)
```
Uses the local `spring-headless` binary (in `engine/`) to run a full game simulation without graphics. Outputs are collected into `tools/headless_ai_test/runs/<timestamp>/`:
- `llmai_events.log` — Extracted `[LLMAI]` JSON events for AI behavior analysis
- `console.log` — Full engine stdout
- `infolog.txt` — Engine log
- `errors.log` — Filtered errors/warnings
- `replay.sdfz` — Game replay (if game ended cleanly)

Edit the start script (`startscript_ai_skirmish.txt`) to change map, AI matchup, or mod options. Available Lua AIs are defined in `luaai.lua`.

**Dev loop:** edit AI code → `./run_headless.sh` → read `llmai_events.log` → iterate.

### Running the game for manual testing
Requires a BAR installation with `devmode.txt` in the data directory. This repo must be cloned into `data/games/BAR.sdd`. Select "Beyond All Reason Dev" in Settings > Developer > Singleplayer.

## Architecture

### Lua Execution Contexts

The engine provides four isolated Lua environments. **Code in one context cannot directly call code in another.**

| Context | Directory | Purpose | Synced? |
|---------|-----------|---------|---------|
| **LuaRules** | `luarules/` | Server-side game logic | Yes (all clients) |
| **LuaUI** | `luaui/` | Client-side UI and rendering | No (local only) |
| **LuaGaia** | (via luarules) | Neutral AI features | Yes |
| **LuaIntro** | `luaintro/` | Menu/intro screens | No |

Communication between LuaRules and LuaUI happens via `SendToUnsynced`/`RecvFromSynced` and `Spring.SendLuaUIMsg`.

### Entry Points

- `init.lua` — Global initialization, loads shared utilities into all contexts
- `luarules/main.lua` → `luarules/gadgets.lua` — Gadget manager (call-in router)
- `luaui/main.lua` → `luaui/barwidgets.lua` — Widget manager (call-in router)

When dev mode is active (`Spring.IsDevLuaEnabled()`), files load from disk (`VFS.RAW_FIRST`) instead of archives (`VFS.ZIP_ONLY`).

### Gadgets (Server-side: `luarules/gadgets/`)

Gadgets are server-side plugins that implement game mechanics. Each file follows this pattern:

```lua
local gadget = gadget ---@type Gadget

function gadget:GetInfo()
    return { name = "...", desc = "...", layer = 0, enabled = true }
end

if gadgetHandler:IsSyncedCode() then
    -- Synced code: runs deterministically on all clients
else
    -- Unsynced code: runs only on the local client
end
```

**Naming conventions:** `cmd_` (commands), `api_` (APIs for other gadgets), `unit_` (unit behavior), `game_` (game rules), `gfx_` (graphics).

**Shared state between gadgets:** The `GG` (Global Gadget) table. Gadgets expose functions/data via `GG.someFunction = myFunction`.

### Widgets (Client-side: `luaui/Widgets/`)

Widgets are client-side UI plugins. Same pattern as gadgets but with `widget` instead of `gadget`:

```lua
local widget = widget ---@type Widget

function widget:GetInfo()
    return { name = "...", desc = "...", layer = 0, enabled = true }
end
```

**Shared state between widgets:** The `WG` (Widget Global) table. Example: `WG.FlowUI` provides shared UI drawing functions.

**RML Widgets** (`luaui/RmlWidgets/`): Modern UI components using the RML markup framework.

### Shared Code (`common/`)

Utility functions loaded globally via `init.lua`:
- `numberfunctions.lua`, `stringFunctions.lua`, `tablefunctions.lua` — Base Lua extensions
- `springFunctions.lua` — Spring API utilities (available as `Spring.Utilities`)
- `springOverrides.lua` — Engine function patches
- `constants.lua` — Game constants
- `platformFunctions.lua` — OS-specific helpers

### Modules (`modules/`)

Cross-context shared modules:
- `i18n/` — Internationalization (available as `Spring.I18N`)
- `customcommands.lua` — Custom command definitions (available as `Game.CustomCommands`)
- `lava.lua` — Lava mechanics (available as `Spring.Lava`)
- `graphics/` — Shared graphics utilities

### Game Data (`gamedata/`)

Engine-parsed definition files:
- `unitdefs.lua` / `weapondefs.lua` / `featuredefs.lua` — Core game object definitions
- `modrules.lua` — Global game rules
- `movedefs.lua` — Unit movement type definitions
- `armordefs.lua` — Damage type definitions
- `*_post.lua` — Post-processing hooks that modify definitions after initial parse

### Configuration (`luarules/configs/`, `luaui/configs/`)

Runtime configuration for gadgets and widgets. Includes AI definitions, spawn tables, collision volumes, UI sound effects, etc.

### Game Options

- `modoptions.lua` — All game option definitions (large file, ~90KB)
- `EngineOptions.lua` — Engine-level option templates
- Access at runtime via `Spring.GetModOptions()`

## Code Style

- **Indentation:** Tabs (4-space width) per `.editorconfig`
- **Charset:** UTF-8
- **Lua version:** 5.1 (configured in `.luacheckrc` and `.luarc.json`)
- **Spring API localization:** Performance-critical code localizes Spring API calls: `local spGetUnitDefID = Spring.GetUnitDefID`
- **LSP:** `.luarc.json` configures Lua language server with `recoil-lua-library` for type annotations

## PR Guidelines

- One feature or bug per PR; small PRs preferred
- PRs merged via squash-and-merge
- Descriptive PR titles (not vague like "quality of life patch")
- Attach test artifacts (screenshots/recordings) demonstrating the change works
