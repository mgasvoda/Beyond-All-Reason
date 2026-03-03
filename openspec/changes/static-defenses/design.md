## Context

The LLM_AI currently has no static defense capability. All combat power comes from mobile units managed by J3. Constructors (J4) build only mexes, energy, nano turrets, and factories. The AI loses economy to raids because it has no turrets protecting expansions or base entries.

The existing architecture provides strong building blocks:
- **J2 threat grid** (1024-elmo cells) tracks enemy positions and metal value
- **J1 unified allocation** routes build requests by priority with budget awareness
- **J4 constructor management** already handles multi-role builders (expand vs base_support)
- **Unit def discovery** pattern (scan build options, classify by properties) is proven for factories and constructors
- **Build placement** uses `Spring.TestBuildOrder` + offset spirals (proven for nano turrets)

Static defense in BAR includes: light laser towers (LLT), heavy laser towers (HLT), anti-air towers, torpedo launchers, radar, and eventually T2 options like flak, long-range plasma, and shields.

## Goals / Non-Goals

**Goals:**
- Build appropriate static defenses to protect base and mex expansions from raids
- Choose defense type based on enemy composition (ground turrets vs AA vs mixed)
- Place defenses where they provide coverage against likely attack directions
- Scale defense spending with economy — don't over-invest in turrets at the cost of army
- Integrate cleanly with existing J-staff module communication patterns

**Non-Goals:**
- Fortress/turtle strategies — defense supplements army, not replaces it
- T2 defenses (shields, long-range plasma, flak) — future work
- Wall placement — complex pathing considerations, defer
- Mine placement — different mechanic entirely
- Optimal turret placement algorithms — good-enough heuristics over perfect solutions
- Defense repair — constructors already auto-repair nearby structures

## Decisions

### D1: Extend J4 rather than create new J5 module

**Decision**: Add defense logic to J4 (logistics) as a new constructor role/task type.

**Rationale**: J4 already manages constructors, discovers build options, and assigns tasks. Defense builds are constructor tasks — they fit naturally here. A new J5 module would need its own constructor tracking, duplicating J4's registry, or would need a complex handoff protocol. The nano turret precedent shows J4 can handle static building placement.

**Alternative considered**: Separate J5 Defense module. Rejected because it would split constructor management across two modules and require arbitration for which module "owns" a constructor at any given time.

### D2: Defense requests flow through J1 unified allocation

**Decision**: J4 exposes `GetDefenseNeed()` (or bundles into existing `GetProductionNeed()`), and J1 routes defense build tasks to idle constructors via the allocation system.

**Rationale**: This follows the established pattern — J2 requests scouts, J4 requests constructors, J3 requests combat units, all through J1. Defense requests at priority ~4 (below combat at 5-6, below constructors at 7) ensures army production isn't starved.

**Alternative considered**: J4 directly commanding constructors to build defenses without J1 involvement. Rejected because it bypasses budget awareness and could conflict with other pending tasks.

### D3: Threat-direction placement strategy

**Decision**: Place defenses between the base/mexes and the highest-threat direction from J2's threat grid. Use a simple approach:
1. **Base defenses**: Place turrets on the side of the base facing the enemy (use J2's estimated enemy direction)
2. **Mex cluster defenses**: Place a turret near isolated or forward mex clusters that are exposed

**Rationale**: Covering the likely attack vector is more important than full perimeter coverage. The AI should defend where attacks come from, not try to surround everything. This matches how competent human players think about turret placement.

**Implementation**: For each placement candidate, find the direction vector toward the nearest threat (or estimated enemy base), then offset the build position toward that direction from the protected asset.

### D4: Defense mix driven by J2 enemy composition

**Decision**: The defense type selection mirrors J3's counter system:
- Default: ground turrets (LLT equivalent) — the baseline defense
- If enemy has air units: mix in AA towers (similar to J3's 1-AA-per-4-army rule)
- Scale up to heavier turrets (HLT) only when economy supports it (income > threshold)

**Rationale**: Matching defense type to enemy composition prevents wasting metal on AA when the enemy has no air, or building only ground turrets against an air-heavy opponent.

### D5: Defense budget cap as percentage of income

**Decision**: Cap total defense spending at ~15-20% of metal income. Track cumulative metal invested in defenses and throttle requests when the cap is hit.

**Rationale**: Prevents the AI from turtling. Defense should be a supplement to army, not a replacement. The cap ensures the AI keeps investing primarily in mobile units and economy. The cap can be a tunable parameter.

### D6: Discovery via constructor build options scan

**Decision**: Discover available defense units by scanning constructor build options (same pattern as mex/energy/nano discovery in J4). Classify by:
- **Ground turret**: Has weapons, doesn't fly, `speed == 0`, targets ground units
- **AA tower**: Has weapons targeting VTOL (same detection as J2's AA classification)
- **Radar/Jammer**: Has radar or jammer radius, no weapons

**Rationale**: Reuses the proven discovery pattern. Avoids hardcoding unit names, keeping the code faction-agnostic.

## Risks / Trade-offs

- **Over-defending**: AI builds too many turrets, starving army production → Mitigation: Defense budget cap (D5) and lower priority than combat in J1 allocation
- **Bad placement**: Turrets built where they don't cover attack paths → Mitigation: Threat-direction heuristic (D3) ensures placement faces likely attacks; iterate based on headless test results
- **Constructor contention**: Defense tasks compete with mex/energy tasks → Mitigation: Defense priority is lower than economy essentials; only triggers when eco is stable
- **Discovery misclassification**: Some buildings wrongly identified as defenses → Mitigation: Filter by `speed == 0`, has weapons, not a factory — same robust pattern as J2 classification
- **Timing**: Building defenses too early wastes eco; too late means raids already did damage → Mitigation: Gate defense builds on minimum economy threshold (e.g., income > 10 metal/s) and recent threat proximity
