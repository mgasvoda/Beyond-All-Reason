## Why

The LLM_AI has no static defense capability. It cannot build turrets, walls, or shields, leaving its base and expansions vulnerable to raids. Human players routinely build defensive structures to protect mexes and chokepoints — the AI needs this to compete effectively and avoid losing economy to small raider groups.

## What Changes

- **Defense unit discovery**: Scan constructor/commander build options to identify turrets (LLT, HLT, etc.), anti-air towers, and torpedo launchers by analyzing weapon range, cost, and target categories.
- **Placement determination**: Choose where to build defenses based on J2 threat data, base proximity, mex cluster protection, and chokepoint coverage. Avoid redundant placement by tracking existing defense coverage.
- **Builder allocation**: Route defense build requests through J1's unified allocation system. Assign idle constructors to defense tasks with appropriate priority (below combat production, above excess energy).
- **Defense mix selection**: Decide what type of defense to build based on enemy composition from J2 — anti-ground turrets vs AA towers vs mixed — and scale defense spending with economy size.
- **Integration with existing modules**: J2 provides threat context, J3 signals when base is under pressure, J4 constructors execute builds, J1 arbitrates priority.

## Capabilities

### New Capabilities
- `defense-placement`: Determines where static defenses should be built based on threat analysis, base layout, and coverage gaps
- `defense-production`: Manages what defenses to build, builder allocation, and priority integration with J1's unified allocation system

### Modified Capabilities

_(none — no existing specs to modify)_

## Impact

- **J4 (logistics)**: Constructors gain defense build tasks alongside mex/energy duties
- **J1 (production)**: New `defense_building` request type in unified allocation, priority tier ~4
- **J2 (intelligence)**: Consumed for threat direction and enemy composition; may need a "base threat" query API
- **J3 (operations)**: May signal defense urgency when under attack
- **modules.lua**: New defense unit category in registry; defense unit def discovery
- **Logging**: New `[LLMAI]` events for defense decisions (placement, build start, coverage)
