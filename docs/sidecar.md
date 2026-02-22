# Sidecar System

The sidecar is a Python process that bridges in-game allied chat to the Claude API,
translating natural language commands into game orders for the AI teammate.

## Architecture

```
Player (allied chat)
    |
    v
LuaUI Widget (api_sidecar_bridge.lua)
    |  writes chat.json + state.json
    v
[sidecar_ipc/]  <-- file-based IPC
    |
    v
Python Sidecar (sidecar.py)
    |  calls Claude API w/ structured output
    |  writes commands.json
    v
[sidecar_ipc/]
    |
    v
LuaUI Widget reads commands.json
    |  sends STGO messages via SendLuaRulesMsg
    v
AILoader -> LLM_AI executes orders on units
```

Communication is entirely file-based through three JSON files in
`~/.local/state/Beyond All Reason/sidecar_ipc/`:

| File | Direction | Poll Rate | Purpose |
|------|-----------|-----------|---------|
| `chat.json` | Widget -> Sidecar | 0.5s | Allied chat messages with position context |
| `state.json` | Widget -> Sidecar | ~10s (300 frames) | AI team resources, unit list, map info |
| `commands.json` | Sidecar -> Widget | ~0.5s (15 frames) | Orders for the widget to execute |

Each chat message includes the player's camera position and any recent map marker,
so Claude can resolve "here" or "near me" to actual map coordinates.

## Supported Order Types

Seven command types can be inserted through the sidecar:

### build
Build structures at a map position. The widget finds the nearest available constructor
and spiral-searches for a valid build location.

- `unit_def` — internal unit name (e.g. `armllt`, `armhlt`, `armsolar`)
- `x`, `z` — target map coordinates
- `count` — number to build (each offset 64 elmos apart, each assigned to a different constructor)

### produce
Queue unit production at the first available factory.

- `unit_def` — unit to produce (e.g. `armpw`, `armflash`)
- `count` — number to queue

### move
Move all mobile non-builder units to a position. Sends `CMD.MOVE` (10) via STGO.

- `x`, `z` — destination

### attack
Attack-move all mobile combat units to a position. Sends `CMD.FIGHT` (16) via STGO.

- `x`, `z` — target position

### defend
Functionally identical to attack (sends `CMD.FIGHT` to position). Semantic distinction
for Claude's decision-making.

- `x`, `z` — position to defend

### guard
Order all mobile units to guard a specific unit. Sends `CMD.GUARD` (25) via STGO.
Falls back to the player's currently selected unit if no `target_unit` is provided.

- `target_unit` — unit ID to guard

### status
Chat-only response with no game action. Used when the player asks about the AI's
current state (economy, army composition, etc.).

## STGO Protocol

Orders cross from LuaUI to LuaRules using the STGO message format, which the
AILoader gadget parses and routes to the LLM_AI:

```
@Shard[STGO]&id:<unitId>&cmd:<cmdId>&parameters:<x,y,z>&options:0&method:1-1[STGO]Shard@
```

- Build commands use a negative defId as the cmd (e.g. `-567` for armllt)
- Position commands pass `x,y,z` as parameters
- Guard passes the target unit ID as the parameter
- Factory production passes `0,0,0` as parameters with negative defId

## Running the Sidecar

```bash
cd tools/sidecar
# Set API key in .env or environment
echo "ANTHROPIC_API_KEY=sk-..." > .env
python sidecar.py
```

Options:
- `--ipc-dir PATH` — override IPC directory (default: `~/.local/state/Beyond All Reason/sidecar_ipc/`)
- `--model MODEL` — Claude model (default: `claude-sonnet-4-6`)

The sidecar skips any messages that existed before it started, so it won't replay
old commands on restart.

## Unit Selection for Orders

The widget classifies AI team units into groups for targeting:

- **Constructors** — `isBuilder`, mobile, not a factory. Used for `build` commands.
- **Factories** — `isFactory`. Used for `produce` commands.
- **Mobile combat** — has speed, not a building/factory/builder. Used for `move`/`attack`/`defend`/`guard`.

For `build`, the nearest constructor to the target position is selected. Each
additional structure in a batch picks the next-nearest available constructor.

## Limitations

- All mobile combat units receive the same order (no sub-group control yet)
- `defend` and `attack` use the same engine command (`CMD.FIGHT`)
- Only one factory is used for `produce` (the first found)
- No patrol, reclaim, repair, or retreat orders
- No queue appending — each command replaces the unit's current order
