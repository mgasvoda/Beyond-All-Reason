# BARb AI Architecture

Working notes on the BARb (Barbarian) AI for Beyond All Reason.

## What BARb Actually Is

BARb is **not** a Lua AI inside the game mod. It is a **configuration profile for Circuit AI**, a C++ AI that runs as a native Recoil Engine AI (outside the Lua sandbox). Circuit AI uses **AngelScript** (`.as` files) for scripted behavior hooks and **JSON** files for data-driven configuration.

BARb configs live at: `luarules/configs/BARb/stable/`

Circuit AI's C++ source is in a separate repository — the code in this repo is purely config/scripting that Circuit AI loads at runtime. The core decision-making logic (threat maps, pathfinding, task assignment, group formation, build placement) lives in Circuit AI's C++ code, not here.

**Important**: BARb is NOT registered in `luaai.lua`. It is not a LuaAI. The AIs listed there (SimpleAI, STAI, Shard, etc.) are separate Lua-based AIs that run inside the game's Lua environment via `AILoader.lua`. BARb runs at the engine level.

## Directory Structure

```
BARb/stable/
├── config/                     # JSON config profiles (data-driven)
│   ├── behaviour.json          # Unit role assignments, attributes, limits
│   ├── block_map.json          # Building placement / terrain analysis rules
│   ├── build_chain.json        # Post-build triggers (e.g. "after building fusion, build a shield nearby")
│   ├── commander.json          # Commander behavior (hiding, morphing, assist rules)
│   ├── economy.json            # Energy building limits, eco ratios, buildpower targets
│   ├── factory.json            # Factory selection priorities, unit production probabilities per tier
│   ├── response.json           # Reactive unit composition (counter-building based on enemy composition)
│   ├── easy/                   # Easy difficulty overrides
│   ├── medium/                 # Medium difficulty overrides
│   ├── hard/                   # Hard difficulty overrides
│   └── hard_aggressive/        # Hard Aggressive difficulty overrides
└── script/                     # AngelScript behavioral hooks
    ├── common.as               # Faction registration, armor/category init
    ├── define.as               # Constants (SECOND, MINUTE, etc.)
    ├── unit.as                 # Role and attribute type definitions
    ├── task.as                 # Task/build/fight type enums and constructors
    ├── easy/                   # Easy difficulty scripts
    ├── medium/                 # Medium difficulty scripts
    ├── hard/                   # Hard difficulty scripts
    └── hard_aggressive/        # Hard Aggressive difficulty scripts
```

## What's Hardcoded vs Data-Driven

### Data-Driven (JSON configs — what we can change)

| Config | Controls | Key Knobs |
|--------|----------|-----------|
| `behaviour.json` | Every unit's **role** (raider, assault, riot, etc.), **attributes**, retreat thresholds, build limits, threat weights, power multipliers | ~1200 lines, defines how every unit is classified and used |
| `factory.json` | Which factories are chosen, their **importance scores**, and **probability tables** for what units to build at each income tier | Tier probabilities per map type (land/air/water) |
| `economy.json` | Energy building limits, `buildpower` ratio (mobile build capacity vs metal income), `ms_pull` (metal allocation between mobile constructors vs factories), `mex_max`, build delays, energy scaling `factor` over time | The core eco-vs-army tradeoff levers |
| `response.json` | **Counter-building rules**: what to build in response to enemy composition, ratio thresholds, importance weights, max army percentage caps | The reactive decision-making layer |
| `build_chain.json` | Post-build triggers (e.g. build a turret next to every fusion reactor), defence ordering, superweapon selection weights | Defensive structure placement |
| `commander.json` | Commander hide timing/threat thresholds, factory assist priority, faction assignment | Commander safety behavior |
| `block_map.json` | Building placement rules: spacing, blocker shapes, terrain analysis thresholds | Base layout |

### Hardcoded in Circuit AI C++ (what we can NOT change from this repo)

- Threat map computation and influence mapping
- Pathfinding and terrain analysis algorithms
- Task scheduling and assignment logic (which builder goes where)
- Group formation and army movement
- Attack target selection algorithms
- The `DefaultMakeTask`, `DefaultMakeDefence`, `DefaultGetFactoryToBuild` methods called from AngelScript
- Resource tracking and economy state machine
- Build position finding

### Scripted Hooks (AngelScript — thin behavioral layer)

The `.as` scripts are mostly **thin wrappers** that call Circuit AI's `Default*` methods. They provide hooks where custom logic *could* be inserted but currently do very little beyond:

- **Economy manager** (`manager/economy.as`): Sets `isMetalEmpty`, `isEnergyStalling`, `isEnergyFull` flags based on resource thresholds. Controls when factories get assist. This is identical across all difficulty levels.
- **Military manager** (`manager/military.as`): Delegates to `DefaultMakeTask`. Only custom logic: delays defense building until 5 minutes or 10 metal income or enemy threat detected.
- **Builder manager** (`manager/builder.as`): Designates first cheap constructor and first expensive constructor as "energizer" (BASE attribute = builds near base for energy).
- **Factory manager** (`manager/factory.as`): Defines factory switch timing (`MakeSwitchLimit`), opener build orders per factory type.
- **Commander** (`misc/commander.as`): Just defines commander unit name strings.

## How Eco/Offense Tradeoffs Work

The BARb AI doesn't have an explicit "eco vs offense" slider. Instead, the tradeoff emerges from several interacting systems:

### 1. Buildpower Ratio (`economy.json` → `buildpower`)
Controls how many mobile constructors the AI maintains relative to metal income.
- Easy: `0.6` (few builders, slow expansion)
- Hard: `1.5` (many builders, fast expansion)
- Hard Aggressive: `1.2`

### 2. Mobile-to-Static Metal Pull (`economy.json` → `ms_pull`)
Controls what fraction of metal is spent on mobile constructor tasks (expansion, eco buildings) vs factory tasks (army production).
- Easy: `[[0.9, 0.0], [0.9, 0.34]]` — 90% to mobile = very eco-heavy, almost no army
- Hard: `[[0.57, 0.0], [0.66, 0.34]]` — ~57-66% to mobile, rest to factories
- Hard Aggressive: same as hard

### 3. Energy Scaling Factor (`economy.json` → `energy.factor`)
Defines desired energy-to-metal ratio over time. Higher = more eco buildings.
- Easy: `[[1.0, 300], [10.0, 7200]]` — modest energy scaling
- Hard: `[[1.0, 300], [30.0, 7200]]` — aggressive energy expansion
- Hard Aggressive: `[[6.0, 1], [20, 300], [30, 420], [60.0, 3600]]` — very aggressive early energy

### 4. Factory Production Tiers (`factory.json`)
Each factory has `income_tier` thresholds and probability tables per tier. As metal income rises, the AI shifts from cheap units (raiders) to expensive ones (T2/T3). The tier system means the AI naturally transitions from early aggression to heavier army composition.

### 5. Response System (`response.json`)
Reactive layer on top of factory probabilities. When the AI detects enemy composition (e.g. lots of air), it adjusts build probabilities toward counters (anti-air). Key parameters:
- `ratio`: How much metal to invest relative to enemy's investment in that role
- `importance`: How strongly to shift probabilities
- `max_percent`: Cap on army composition percentage for a role
- `eps_step`: Team-size scaling factor

### 6. Opener Build Orders (`misc/commander.as` via factory manager)
Hardcoded per-factory opening sequences with weighted random selection. E.g., for `armlab`:
- 40% chance: raider-heavy opener (scout → raiders → builders → more raiders)
- 30% chance: builder-heavy opener (builder → scout → raider → builders × 3)
- 30% chance: standard opener (scout → builder → raiders → builders)

### 7. Mex Expansion Cap (`economy.json` → `mex_max`)
Controls how aggressively the AI expands for metal:
- Easy: `[0.30, true]` — stops at 30% of map's mexes (ally-capped)
- Hard: `2.0` — no practical limit (200%)
- Hard Aggressive: `[1.0, false]` — up to 100%, no ally sharing

## Difficulty Variants

Each difficulty (`easy/`, `medium/`, `hard/`, `hard_aggressive/`) overrides the base config files. The override system is layered — difficulty-specific files are merged on top of the base configs.

Key differences between difficulties:

| Parameter | Easy | Hard | Hard Aggressive |
|-----------|------|------|-----------------|
| Build delay | 3s → 1s | Disabled (-1) | Disabled (-1) |
| Buildpower ratio | 0.6 | 1.5 | 1.2 |
| Mex expansion cap | 30% | 200% | 100% |
| Simultaneous mex upgrades | 1 | 2 | 4 |
| Metal excess management | 0.1 | Disabled | Disabled |
| Energy factor (late) | 10× | 30× | 60× |
| Response complexity | Minimal (mostly AA) | Full counter-building | Detailed counter-building with tuned ratios |

The `easy_ai_readme.txt` documents the design goals: simulate beginner mistakes (slow expansion, bad unit choices, over-reliance on artillery and static defense, poor radar coverage).

## Role System

Units are classified into roles that drive both production decisions and combat behavior:

**Combat roles**: `raider`, `riot`, `assault`, `skirmish`, `artillery`, `anti_air`, `anti_sub`, `anti_heavy`, `bomber`, `heavy`, `super`

**Support roles**: `builder`, `builderT2`, `scout`, `support`, `transport`, `mine`

**Auto-assigned roles**: `builder`, `air`, `static`, `super`, `commander`

Each unit in `behaviour.json` gets a `role` array where `[0]` is the main role (for production decisions) and subsequent entries define how the AI treats it as an enemy threat. This dual classification means a unit can be built as a raider but counted as a heavy threat by enemies.

## Relationship to Other AIs in This Repo

| AI | Type | Location | Notes |
|----|------|----------|-------|
| **BARb** | Circuit AI config (C++ + AngelScript + JSON) | `luarules/configs/BARb/` | Strongest AI, data-driven via configs |
| **SimpleAI** | Lua gadget | `luarules/gadgets/ai_simpleai.lua` | Very simple, mostly random decisions, cheats on resources |
| **STAI** | Lua + Shard framework | `luarules/gadgets/ai/STAI/` | Medium difficulty, loaded via `AILoader.lua` |
| **Shard** | Lua + Shard framework | `luarules/gadgets/ai/shard_runtime/` | Base AI framework that STAI extends |
| **ScavengersAI** | Lua gadgets | `luarules/gadgets/scav_*.lua` | PvE wave defense mode |
| **RaptorsAI** | Lua gadgets | `luarules/gadgets/raptor_*.lua` | PvE alien defense mode |
