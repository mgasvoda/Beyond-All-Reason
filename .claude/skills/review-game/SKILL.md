---
name: review-game
description: Review the latest headless AI game run, analyze performance by J-module, compare against historical trends, and suggest improvements.
argument-hint: [run_dir_or_timestamp]
allowed-tools: Read, Bash, Glob, Grep
---

# BAR AI Game Review

Analyze a headless AI test run and provide actionable improvement suggestions.

## Context

The LLM_AI bot uses a J-staff architecture with four modules:
- **J1 Production**: Factory build queues (polling triage system)
- **J2 Intelligence**: Scouting, enemy tracking, threat grid
- **J3 Operations**: Single army management (ATTACKING/DEFENDING)
- **J4 Logistics**: Economy expansion, constructor management, nano turrets

Performance objectives (from `docs/ideas.md`):
- **J2**: Know location/composition of all enemy forces; minimize scouting cost
- **J3**: Destroy enemy efficiently (favorable kill ratios); kill enemy commander
- **J4**: Continuous eco scaling; minimize overflow, stalls, and idle build power

## Steps

### 1. Run the analysis script

```bash
cd tools/headless_ai_test

# If argument provided, use it; otherwise analyze latest run
python3 analyze.py $ARGUMENTS
```

If `$ARGUMENTS` is empty, the script auto-selects the latest run.

### 2. Read the analysis output

The script prints a full post-match report with metrics for each module.

### 3. Check historical trends

```bash
python3 analyze.py --history --last 10
```

### 4. Deep dive into the event log

Read the `llmai_events.log` from the run directory to investigate specific behaviors:
- Look for `module_error` events (bugs)
- Check `j3_state_change` transitions (army behavior)
- Check `j4_constructor_task` events (constructor utilization)
- Check `j1_factory_build` events (production mix)

### 5. Produce a review

For each module, evaluate against its objectives:

**J2 Intelligence Grade**:
- How many enemy units were tracked at peak?
- Were scouts produced and kept alive?
- Was the enemy base located?
- How many enemy kills were attributed (tracked units that died)?

**J3 Operations Grade**:
- What was the kill ratio (metal killed / metal lost)?
- Did the army attack or sit defending the whole game?
- What was the peak army size?
- Was the enemy commander killed?

**J4 Logistics Grade**:
- What was the final metal/energy income?
- How many mexes/energy buildings by end?
- What % of time was metal overflowing? (wasted income)
- What % of time was energy stalling? (hamstrung production)
- What % of time were constructors idle? (wasted build power)

**Production Grade**:
- Were scouts and constructors produced in appropriate numbers?
- Was the factory ever idle for extended periods?

### 6. Suggest specific improvements

Based on the grades, suggest 2-3 concrete code changes ranked by impact. Reference specific files and functions. Focus on the weakest module first.

Format suggestions as:
```
SUGGESTION: [Module] - [Short title]
File: [path]
Issue: [What the data shows]
Fix: [Specific code change]
Expected impact: [What should improve]
```

## Output Format

Structure the review as:

```
## Game Summary
[Duration, result, key events]

## Module Grades
| Module | Grade | Key Metric | Notes |
|--------|-------|------------|-------|
| J2     | B     | 5 kills   | ...   |
| J3     | C     | 0.8x KR   | ...   |
| J4     | A     | 12 M/s    | ...   |

## Detailed Analysis
[Per-module breakdown]

## Suggestions
[Ranked improvement list]

## Trends
[How this game compares to recent history]
```
