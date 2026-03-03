## 1. Defense Unit Discovery

- [ ] 1.1 Add defense unit category to modules.lua registry (ground_turrets, aa_turrets, radar tables)
- [ ] 1.2 Implement `DiscoverDefenseOptions()` in J4 that scans constructor/commander build options and classifies static armed buildings as ground turret or AA tower using weapon target categories (same pattern as existing nano/mex/energy discovery)
- [ ] 1.3 Filter out factories, mexes, energy, nano turrets from defense classification; filter bogus weapons

## 2. Defense Placement Logic

- [ ] 2.1 Add `EvaluateDefensePlacements()` to J4 that generates candidate positions: base-facing-enemy offset from factories, forward mex cluster centroids offset toward threat direction
- [ ] 2.2 Implement threat-direction vector calculation using J2 threat grid or estimated enemy base position
- [ ] 2.3 Implement build position validation with `TestBuildOrder` + spiral offset fallback (reuse nano turret pattern)
- [ ] 2.4 Add defense coverage tracking table (position + range per existing turret) and overlap rejection (skip if within 75% range of same-type turret)
- [ ] 2.5 Add raid-response priority boost: track recent friendly unit deaths near mexes/base (last 60s) and increase defense priority for those locations

## 3. Defense Production Integration

- [ ] 3.1 Add `GetDefenseNeed()` method to J4 that returns defense build requests at priority 4 with defId and position
- [ ] 3.2 Integrate `GetDefenseNeed()` into J1's polling loop alongside existing J2/J3/J4 production needs
- [ ] 3.3 Implement defense type selection: default ground turret, mix AA when J2 reports air (1 AA per 3 ground turrets), prefer cheapest turret when income < 15 m/s
- [ ] 3.4 Implement defense budget cap: track cumulative defense metal spent, suppress requests when above 15% of cumulative metal income
- [ ] 3.5 Implement economy gate: suppress defense requests when metal stalling, energy stalling, or income < 8 m/s

## 4. Builder Allocation

- [ ] 4.1 Route approved defense builds to nearest idle constructor via J4's existing task assignment system
- [ ] 4.2 Ensure defense tasks don't interrupt higher-priority constructor work (mex, energy stall fix) — defense only assigned to truly idle builders

## 5. Logging and Coverage Lifecycle

- [ ] 5.1 Add `defense_order` JSON log event (defName, position, builderUnitId, reason) using existing `[LLMAI]` pattern
- [ ] 5.2 Add `defense_eval` JSON log event (candidate count, top candidate, budget remaining)
- [ ] 5.3 Handle turret death: remove from coverage tracking in UnitDead callback, update defense registry
- [ ] 5.4 Add defense metrics to `GetPerformanceMetrics()`: turrets_built, turrets_lost, defense_metal_spent, defense_budget_pct

## 6. Testing and Tuning

- [ ] 6.1 Run headless AI skirmish (300s) and verify defense buildings appear in llmai_events.log
- [ ] 6.2 Verify placement faces enemy direction and covers forward mexes
- [ ] 6.3 Verify budget cap prevents over-turtling (defense metal < 15% of total income)
- [ ] 6.4 Verify economy gate prevents defense builds during stalls
- [ ] 6.5 Tune thresholds (budget cap %, income gate, placement offsets) based on headless run results
