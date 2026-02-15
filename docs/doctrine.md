# LLM_AI Doctrine — Current Behavior

This document describes what the bot actually does today. It serves as a living reference for iterating on design: compare intended behavior against observed behavior in headless runs, identify gaps, and plan changes.

Last verified against code on branch `claudewitz` (2026-02-15, counter system).

## Architecture

The bot uses a J-staff modular architecture inspired by US military joint staff organization. Four modules run independently on staggered update intervals, communicating through shared state on the core AI object.

| Module | Role | Update interval |
|--------|------|-----------------|
| J4 Logistics | Economy: commander builds mexes, energy, factories; manages constructors and nano turrets | Every 15 frames (~0.5s), offset 3 |
| J2 Intelligence | Scouting and enemy tracking via threat grid | Every 30 frames (~1s), offset 0 |
| J1 Production | Factory build queues via polling-based triage | Every 15 frames (~0.5s), offset 7 |
| J3 Operations | Single army management with ATTACKING/DEFENDING states | Every 30 frames (~1s), offset 15 |

Modules load in order: J4 -> J2 -> J1 -> J3. All modules share the core AI's unit registry and can call each other directly (e.g., J1 polls J2/J4 for production needs, J3 reads targets from J2).

## Opening Sequence (J4 Logistics)

J4 drives the commander through a fixed build-phase state machine:

```
init -> mex -> energy -> factory -> expand
```

1. **init**: Waits for commander detection and build option discovery.
2. **mex**: Commander builds 3 metal extractors at the nearest buildable metal spots.
3. **energy**: Commander builds 1 solar collector near its current position.
4. **factory**: Commander builds the first factory from its build options (typically a kbot lab).
5. **expand**: Continuous loop — prioritizes energy if stalling (income < 1.1x expense), otherwise builds more mexes, otherwise builds more energy. Commander uses front-biased mex selection to push toward map center.

**Build option discovery**: On commander detection, J4 scans the commander's build options and picks:
- Mex: first unit with `extractsMetal > 0`
- Energy: cheapest unit that produces energy (via `energyMake > 0` or negative `energyUpkeep`)
- Factory: first unit with `isFactory = true`

**Commander front push**: During the expand phase, mex spot selection is biased toward the map center using a dot-product scoring function. This causes the commander to naturally walk toward the front along the mex line, securing metal command in the middle of the map. Opening mex phase still uses nearest-distance for fast initial eco.

**Commander idle check**: J4 only issues new build orders when the commander has zero queued commands. If a build order fails (no valid position), the commander idles until the next update tick.

### Known limitations
- Fixed 3-mex count before transitioning — doesn't adapt to available spots or metal pressure.
- Single energy building before factory — may stall on energy-hungry maps.
- No wind generator awareness (wind may be better than solar on some maps).
- Factory placement uses simple fixed offsets, can fail on rough terrain.
- Commander has no self-defense behavior if attacked while building.

## Constructor Management (J4 Logistics)

J4 manages constructors produced by the factory. Constructors are requested via the polling triage system and assigned role-based tasks automatically.

**Constructor requests via triage**: J4 exposes `GetProductionNeed()` which J1 polls each factory idle cycle. Returns `{category="constructor", priority=7}` when more constructors are needed. The first constructor is requested proactively once the factory is operational. Subsequent constructors scale with metal income (~1 per 5 metal/s, max 3). J1's `pendingBuilds` counter prevents duplicate requests while a constructor is in production.

**Constructor roles**: The first constructor completed is assigned the `base_support` role; all subsequent constructors are assigned `expand`. Roles determine task priority:

**Base support** (first constructor — stays near base):
1. **Nano turret when floating**: Build nano only when metal storage >50%, energy storage >30%, energy income >1.3x expense, and metal income supports the nano count. This prevents the energy deficits that nanos cause via factory assist drain.
2. **Energy (default)**: If not floating enough for nanos, build energy infrastructure. This is the base support constructor's primary job.

**Expand** (subsequent constructors — goes outward):
1. **Build mexes**: Front-biased selection pushes toward map center.
2. **Fix energy stall**: If energy income < 1.1x expense, build energy.
3. **Nano turret on float**: Same floating thresholds as base support.
4. **Energy on metal float**: If metal storage >70%, build energy to absorb excess.

**Nano turret support**: On first constructor completion, J4 discovers the nano turret def from the constructor's build options (static builder: `isBuilder and speed==0 and not isFactory`). When a constructor is idle and floating resources, it attempts to build a nano turret within 400 elmos of the factory using 12 offset positions. Completed nano turrets are auto-guarded to the nearest factory so they actively assist production.

**Energy placement**: Energy buildings are anchored near the factory/base position rather than the builder's current location, preventing scattered energy placement when expand constructors build energy far from base.

**Constructor lifecycle**: Detected via the `constructors` registry category on UnitBuilt. Dead constructors are pruned from tracking. If a constructor dies while building a nano turret, the `nanoTurretOrdered` flag resets so the next idle constructor can retry.

### Known limitations
- Constructors share the commander's build options (mex/energy defs) — works for T1 but would need per-unit discovery for T2.
- No reclaim behavior — constructors never reclaim wrecks or features.
- No repair behavior — constructors don't repair damaged units or structures.
- No concept of dangerous locations — constructors may walk into enemy territory to build a mex.
- Nano turret placement tries fixed offsets — may fail on rough terrain near factory.

## Scouting & Intelligence (J2 Intelligence)

**Enemy base estimation**: On first update after game start, J2 mirrors the bot's start position across the map center to estimate where the enemy spawned. This estimate refines when 2+ enemy buildings are spotted (averages their positions).

**Scout waypoints**: A fixed set of 6 waypoints — the estimated enemy base, then the four map quadrant centers, then map center. Scouts cycle through these in order.

**Scout management**:
- Exposes `GetProductionNeed()` returning `{category="scout", priority=8}` when scout count + pending < 2.
- Claims the cheapest mobile unit from J1's scout category. If no purpose-built scout exists, claims any mobile unit as the first scout.
- Re-issues move orders to idle scouts each update tick.
- Prunes dead scouts; J1 polls for replacements on next factory idle.

**Enemy tracking**: Every unit that enters LOS (excluding own team and critters) is recorded with position, name, building flag, metal cost, armed flag, archetype, and timestamp. Stale sightings (>2 minutes old) are pruned. Building sightings trigger enemy base re-estimation.

**Archetype classification**: J2 classifies every enemy unit into an archetype using a heuristic function (`ClassifyUnit(defId)`). Results are cached per defId. Classification rules (first match wins):
1. Commanders → excluded (not counted in composition)
2. `canFly` → **air** (bombers, fighters, gunships)
3. `customParams.unitgroup == "aa"` or all non-bogus weapons target only VTOL → **aa**
4. speed > 100, cost < 40 → **scout**
5. Max ground weapon range > 400 → **skirm**
6. speed > 70, cost < 100 → **raider**
7. cost > 200 → **assault**
8. Fallback → **riot**

Buildings and unarmed units return nil (not tracked in composition).

**Enemy composition**: Aggregated across all tracked enemies (total, not per-location). Structure: `{[archetype] = {count, metal}}`. Updated on every LOS event, death, stale prune, and periodic correction rebuild. Exposed via `GetEnemyComposition()` for J3's counter logic and J1's factory analysis.

**Threat grid**: The map is divided into 1024-elmo cells. Only **armed** enemy units (those with weapons — combat units, static defenses) contribute their metal cost to the grid. Unarmed buildings (mexes, energy, factories) are tracked for position intel but don't inflate threat values. The grid updates incrementally on each LOS event and runs a full correction rebuild every 10 seconds.

**Target API for J3**: `GetBestAttackTarget()` finds the nearest enemy-occupied threat cell from the bot's start position. Returns `{x, y, z, threat}` where `threat` is the 3x3 area metal sum of armed enemies. Falls back to the estimated enemy base with `threat = 0` if no armed enemies are observed.

### Known limitations
- Mirror-based estimation assumes symmetric maps with 2 players.
- Waypoints are static and don't adapt to map geometry or discovered intel.
- No radar or jammer awareness.
- Mobile enemy positions go stale after leaving LOS (2-min prune handles eventual cleanup).
- Grid boundaries can split a single engagement (3x3 area check mitigates this).
- Single target selection — picks one nearest frontline cell, not multi-front coordination.
- Archetype heuristics may misclassify unusual units (e.g., T2 units with atypical stat profiles).

## Factory Production (J1 Production)

**Factory analysis**: When a factory completes, J1 scans its build options and identifies:
- **Scout**: cheapest mobile unit with speed > 2.0
- **Combat by archetype**: all armed mobile units classified by J2's archetype heuristic (raider, riot, skirm, assault, aa), keeping the cheapest per archetype
- **Constructor**: cheapest mobile builder with no weapons
- **Default combat**: the raider archetype (e.g., armpw for ARM, corak for COR)

**Polling-based triage**: Instead of a request queue, J1 polls each module every factory idle cycle:
1. Calls `J2:GetProductionNeed()` — returns scout need (priority 8) if scout count + pending < 2
2. Calls `J4:GetProductionNeed()` — returns constructor need (priority 7) if constructor count + pending < target
3. Calls `J3:GetProductionNeed()` — returns counter-based combat archetype (priority 5-6)
4. Builds the highest-priority response; defaults to raider if no module has a need

**Archetype resolution**: When J3 requests a specific archetype (e.g., "riot"), J1 looks up the factory's `combatUnits` table. If the requested archetype isn't available, it falls through a fallback chain: assault→riot, skirm→riot, raider→riot, aa→skirm. Final fallback is always the default combat unit (raider).

**Per-factory pending tracking**: Each factory has a `pending` flag set to `true` when a build order is issued. J1 tracks `unitToFactory` mappings (set in `UnitCreated`) so that when a unit completes (`UnitBuilt`), the correct factory's pending flag is cleared. This replaces the old approach of polling `Spring.GetUnitCommands` + cooldown timers, avoiding queue stacking since STGO build orders always append.

**Pending build counts**: J1 also maintains `pendingBuilds` counters for scout and constructor categories. Incremented when a build order is issued, decremented when the matching unit completes. This prevents over-production during the build cycle (the module sees `count + pending` and suppresses duplicate requests).

**Typical build order**: scout, scout, constructor, then counter-based combat (varies by enemy composition). Default is raider when no enemy intel available.

### Known limitations
- Only one unit per archetype per factory — no diversity within an archetype.
- No factory repeat mode — issues one build at a time, checking every 0.5s.
- Counter logic reacts to current enemy composition, no predictive planning.

## Combat Operations (J3 Operations)

J3 manages a **single army pool** with two states:

```
DEFENDING <-> ATTACKING
```

**Single army**: All fully-built mobile armed units are claimed into one army pool (units still under construction are skipped via `buildProgress >= 1` check, scouts claimed by J2 are skipped). No staging/attack separation — the entire army moves together.

**DEFENDING**: Army MOVEs to the midpoint between our base and the estimated enemy base. This keeps the army near the front without overextending.

**ATTACKING**: Army FIGHTs toward the nearest enemy threat cell (from J2's `GetBestAttackTarget()`). New units that complete during an attack are claimed and receive the same FIGHT order on the next order refresh (every 3 seconds).

**Overmatch decision** (checked every 30 frames):
- Minimum 3 units required (`MIN_ATTACK_SIZE`).
- If J2 reports armed enemies at the target (`threat > 0`): requires army metal value >= 1.3x the target area's armed threat (`OVERMATCH_RATIO`).
- If no armed enemies observed (`threat = 0`): always attack.
- **Patience timer**: If defending for more than 2 minutes (`PATIENCE_FRAMES = 3600`), attack anyway regardless of overmatch. The committed attack flag stays set until the army drops below `MIN_ATTACK_SIZE`, preventing oscillation between states.

**Order refresh**: Orders are re-issued every 3 seconds (`ORDER_INTERVAL = 90 frames`) to keep the army cohesive and to give newly joined units their marching orders.

**Counter-based production**: J3 exposes `GetProductionNeed()` with two-tier logic:

1. **AA mixing (priority 6)**: When enemy air units are detected (composition has `air` archetype), J3 counts own AA units in the army and targets a ratio of 1 AA per 4 army units. If below target, requests `{category="aa", priority=6}`.
2. **Ground counter (priority 5)**: When AA is sufficient or no air threat, J3 finds the dominant enemy ground archetype (by total metal, ignoring scouts and air) and looks up the counter:

| Enemy archetype | Counter |
|----------------|---------|
| raider | riot |
| riot | skirm |
| skirm | raider |
| assault | skirm |
| aa | riot |
| air | aa |

Requires >200M total enemy ground combat metal before activating (prevents overreacting to a single scouted unit). When no recommendation is available, J1 defaults to raider production.

### Known limitations
- Single monolithic army — no flanking, raiding, or map control.
- No retreat micro — just holds at midpoint when not attacking.
- Fight command sends units toward the nearest threat cell, which is better than a blind target but still a single point.
- No kiting, focus fire, or unit-specific micro.
- No active defense — if the enemy attacks the bot's base, combat units only respond if they happen to be defending nearby.
- Overmatch comparison uses raw metal value, which can be misleading (cheap fast units may beat expensive slow ones).
- Enemy commander inflates threat significantly (~1250M) making overmatch hard to achieve with cheap units.
- Counter logic only considers the single dominant enemy archetype, not weighted distribution.

## Logging & Observability

All decisions are logged as JSON events to the Spring console with the `[LLMAI]` tag. Events include frame number and team ID for correlation.

### Decision Events

- `j4_build_options` — verify energy/mex/factory detection at game start
- `j4_build_mex`, `j4_build_energy`, `j4_build_factory` — build orders issued (includes `builder_id`)
- `j4_no_mex_spot`, `j4_no_energy_spot`, `j4_no_factory_spot` — build failures (important)
- `j4_constructor_ready` — constructor completed and tracked
- `j4_constructor_task` — constructor assigned a task (build_mex, build_energy, build_nano) with `role` (base_support or expand)
- `j4_constructor_lost` — constructor died
- `j4_nano_discovered` — nano turret def found from constructor build options
- `j4_build_nano` — nano turret build order issued
- `j4_nano_complete` — nano turret completed
- `j1_factory_analyzed` — combat units by archetype (raider, riot, skirm, assault, aa), scout, constructor
- `j1_factory_build` — factory build order with category (scout/constructor/raider/riot/skirm/assault/aa/combat)
- `j2_enemy_estimated` — initial enemy base guess
- `j3_counter_recommendation` — counter decision with tier (aa_mixing or ground_counter), dominant enemy archetype, recommended counter, metal values
- `j3_state_change` — ATTACKING/DEFENDING transitions with army size, metal, and threat
- `j3_orders_issued` — periodic order refresh with state, unit count, army metal, and target threat
- `j3_patience_expired` — patience timer forced an attack despite no overmatch
- `module_error` — any module that threw an exception during Update

### Performance Snapshots

Logged every 300 frames (10 seconds) alongside `state_snapshot`:

- `state_snapshot` — full resource and unit dump
- `perf_snapshot` — module performance counters:
  - **J2**: `enemy_units_tracked`, `enemy_armed_tracked`, `enemy_metal_tracked`, `enemy_composition` (archetype→{count,metal}), `scout_count`, `scouts_lost_total`, `total_enemy_kills`, `total_enemy_metal_killed`, `total_enemy_buildings_killed`, `enemy_com_killed`
  - **J3**: `army_size`, `army_metal`, `state`, `total_metal_lost`, `total_units_lost`, `attacking_frames`, `defending_frames`
  - **J4**: `metal_income`, `energy_income`, `mex_count`, `energy_count`, `constructor_count`, `nano_turret_count`, `overflow_frames`, `metal_stall_frames`, `energy_stall_frames`, `idle_builder_frames`

### Unit Death Tracking

The `unit_dead` event includes `unit_team`, `metal_cost`, `is_own`, and `attacker_team` for combat analysis. Fires for ALL units (own and enemy) via the Shard AILoader's `UnitDestroyed` callback.

## Post-Match Analysis

The analysis pipeline runs automatically after each headless test:

1. `run_headless.sh` extracts `[LLMAI]` events and calls `analyze.py`
2. `analyze.py` parses events, computes metrics, prints a report, and stores in SQLite
3. SQLite database (`bar_analytics.db`) aggregates games for trend analysis
4. `/review-game` Claude skill provides AI-assisted review with improvement suggestions

**Key metrics tracked**:

| Module | Metric | Objective |
|--------|--------|-----------|
| J2 | Enemy units tracked (peak) | Know all enemy forces |
| J2 | Kill ratio (metal killed / lost) | Efficient scouting |
| J3 | Kill ratio | Favorable trades |
| J3 | Time attacking % | Aggressive posture |
| J4 | Metal income (final) | Continuous scaling |
| J4 | Overflow % | Minimize wasted income |
| J4 | Stall % | Minimize production downtime |
| J4 | Idle builder % | Maximize build power utilization |

**Commands**:
```bash
python3 analyze.py                    # analyze latest run
python3 analyze.py <run_dir>          # analyze specific run
python3 analyze.py --history          # show trend summary
python3 analyze.py --history --last 10  # last 10 games
```

## Event Flow Summary

```
Game Start
  |
  v
J4: Commander detected -> discover build options
  |
  v
J4: Build 3 mexes -> build solar -> build kbot lab
  |                                       |
  v                                       v
J4: Expand loop (front-biased)     J1: Analyze factory (all archetypes)
  (more mexes/energy)                     |
  |                                 J1: Poll J2/J3/J4 for needs each idle cycle
  |                                       |
  |                                 +-----+-----+-----+-----+
  |                                 |           |     |     |
  v                                 v           v     v     v
J4: GetProductionNeed()        J2: Claim    J3: Claim  J4: Track   J3: Counter
  -> constructor needs         scouts       combat     constructors  logic
  (priority 7)                   |           |            |          |
                                 v           v            v          v
                            J2: Scout    J3: Single   J4: Roles   J3: GetProductionNeed()
                            waypoints    army pool    (support/     -> AA mixing (pri 6)
                               |           |          expand)       -> Ground counter (pri 5)
                               v           v
                          J2: Track    J3: Overmatch check
                          enemies        -> ATTACKING if metal advantage
                            |            -> DEFENDING at midpoint if not
                            v            -> Patience: attack after 2 min
                       J2: Classify +
                       composition
                            |
                            v
                       J2: Feed targets
                       and composition to J3
```

## Unit Registry Categories

The core AI classifies every friendly unit into one of seven categories:

| Category | Detection rule |
|----------|---------------|
| commanders | Name is `armcom`, `corcom`, or `legcom` |
| factories | `def.isFactory == true` |
| mexes | `def.extractsMetal > 0` |
| energy | Produces energy, not a mex/factory/mobile unit |
| constructors | `speed > 0` and `isBuilder == true` and not a commander |
| mobile | Has `speed > 0` and at least one weapon |
| other | Everything else (radar, walls, etc.) |
