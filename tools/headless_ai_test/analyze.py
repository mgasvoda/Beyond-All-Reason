#!/usr/bin/env python3
"""
BAR AI Post-Match Analyzer

Parses llmai_events.log from a headless test run, computes performance metrics
for each J-module, stores results in SQLite, and prints a formatted summary.

Usage:
    python3 analyze.py <run_dir>
    python3 analyze.py                          # analyze latest run
    python3 analyze.py --history                # show trend summary
    python3 analyze.py --history --last 10      # last 10 games
"""

import json
import os
import re
import sqlite3
import sys
from datetime import datetime
from pathlib import Path

SCRIPT_DIR = Path(__file__).parent
DB_PATH = SCRIPT_DIR / "bar_analytics.db"
RUNS_DIR = SCRIPT_DIR / "runs"
FRAMES_PER_SECOND = 30


# ---------------------------------------------------------------------------
# SQLite Schema
# ---------------------------------------------------------------------------

SCHEMA = """
CREATE TABLE IF NOT EXISTS games (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp TEXT NOT NULL,
    run_dir TEXT UNIQUE NOT NULL,
    map TEXT,
    duration_frames INTEGER,
    duration_seconds REAL,
    result TEXT,
    ai_team INTEGER,
    enemy_com_killed INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS perf_snapshots (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    game_id INTEGER NOT NULL REFERENCES games(id),
    frame INTEGER NOT NULL,

    -- J2 intel metrics
    enemy_units_tracked INTEGER,
    enemy_armed_tracked INTEGER,
    enemy_buildings_tracked INTEGER,
    enemy_metal_tracked REAL,
    scout_count INTEGER,
    scouts_lost_total INTEGER,
    total_enemy_kills INTEGER,
    total_enemy_metal_killed REAL,
    total_enemy_buildings_killed INTEGER,
    enemy_com_killed INTEGER,

    -- J3 combat metrics
    army_size INTEGER,
    army_metal REAL,
    army_state TEXT,
    total_metal_lost REAL,
    total_units_lost INTEGER,
    attacking_frames INTEGER,
    defending_frames INTEGER,

    -- J4 eco metrics
    metal_income REAL,
    energy_income REAL,
    metal_current REAL,
    metal_storage REAL,
    energy_current REAL,
    mex_count INTEGER,
    energy_count INTEGER,
    constructor_count INTEGER,
    nano_turret_count INTEGER,
    overflow_frames INTEGER,
    metal_stall_frames INTEGER,
    energy_stall_frames INTEGER,
    idle_builder_frames INTEGER
);

CREATE TABLE IF NOT EXISTS game_summary (
    game_id INTEGER PRIMARY KEY REFERENCES games(id),

    -- J2 summary
    peak_enemy_tracked INTEGER,
    avg_scout_count REAL,
    total_scouts_lost INTEGER,
    total_enemy_kills INTEGER,
    total_enemy_metal_killed REAL,
    total_enemy_buildings_killed INTEGER,
    enemy_com_killed INTEGER,

    -- J3 summary
    total_metal_killed REAL,
    total_metal_lost REAL,
    kill_ratio REAL,
    total_units_lost INTEGER,
    peak_army_size INTEGER,
    peak_army_metal REAL,
    time_attacking_pct REAL,
    time_defending_pct REAL,

    -- J4 summary
    final_metal_income REAL,
    final_energy_income REAL,
    final_mex_count INTEGER,
    final_energy_count INTEGER,
    final_constructor_count INTEGER,
    final_nano_count INTEGER,
    overflow_time_pct REAL,
    metal_stall_time_pct REAL,
    energy_stall_time_pct REAL,
    idle_builder_time_pct REAL,

    -- Production summary
    total_units_produced INTEGER,
    scouts_produced INTEGER,
    constructors_produced INTEGER,
    combat_produced INTEGER
);
"""


def init_db():
    conn = sqlite3.connect(str(DB_PATH))
    conn.executescript(SCHEMA)
    conn.commit()
    return conn


# ---------------------------------------------------------------------------
# Log Parsing
# ---------------------------------------------------------------------------

def parse_log(log_path):
    """Parse llmai_events.log into a list of event dicts."""
    events = []
    with open(log_path, "r") as f:
        for line in f:
            match = re.search(r"\[LLMAI\](.+)$", line)
            if match:
                try:
                    event = json.loads(match.group(1))
                    events.append(event)
                except json.JSONDecodeError:
                    continue
    return events


def extract_perf_snapshots(events):
    """Extract perf_snapshot events into flat dicts."""
    snapshots = []
    for e in events:
        if e.get("event") != "perf_snapshot":
            continue
        frame = e.get("frame", 0)
        j2 = e.get("j2", {})
        j3 = e.get("j3", {})
        j4 = e.get("j4", {})
        snapshots.append({
            "frame": frame,
            # J2
            "enemy_units_tracked": j2.get("enemy_units_tracked", 0),
            "enemy_armed_tracked": j2.get("enemy_armed_tracked", 0),
            "enemy_buildings_tracked": j2.get("enemy_buildings_tracked", 0),
            "enemy_metal_tracked": j2.get("enemy_metal_tracked", 0),
            "scout_count": j2.get("scout_count", 0),
            "scouts_lost_total": j2.get("scouts_lost_total", 0),
            "total_enemy_kills": j2.get("total_enemy_kills", 0),
            "total_enemy_metal_killed": j2.get("total_enemy_metal_killed", 0),
            "total_enemy_buildings_killed": j2.get("total_enemy_buildings_killed", 0),
            "enemy_com_killed": 1 if j2.get("enemy_com_killed") else 0,
            # J3
            "army_size": j3.get("army_size", 0),
            "army_metal": j3.get("army_metal", 0),
            "army_state": j3.get("state", "DEFENDING"),
            "total_metal_lost": j3.get("total_metal_lost", 0),
            "total_units_lost": j3.get("total_units_lost", 0),
            "attacking_frames": j3.get("attacking_frames", 0),
            "defending_frames": j3.get("defending_frames", 0),
            # J4
            "metal_income": j4.get("metal_income", 0),
            "energy_income": j4.get("energy_income", 0),
            "metal_current": j4.get("metal_current", 0),
            "metal_storage": j4.get("metal_storage", 0),
            "energy_current": j4.get("energy_current", 0),
            "mex_count": j4.get("mex_count", 0),
            "energy_count": j4.get("energy_count", 0),
            "constructor_count": j4.get("constructor_count", 0),
            "nano_turret_count": j4.get("nano_turret_count", 0),
            "overflow_frames": j4.get("overflow_frames", 0),
            "metal_stall_frames": j4.get("metal_stall_frames", 0),
            "energy_stall_frames": j4.get("energy_stall_frames", 0),
            "idle_builder_frames": j4.get("idle_builder_frames", 0),
        })
    return snapshots


def compute_production_stats(events):
    """Count units produced by category from j1_factory_build events."""
    stats = {"scout": 0, "constructor": 0, "combat": 0, "total": 0}
    for e in events:
        if e.get("event") == "j1_factory_build":
            cat = e.get("category", "combat")
            stats[cat] = stats.get(cat, 0) + 1
            stats["total"] += 1
    return stats


def compute_game_info(events):
    """Extract game metadata from events."""
    info = {
        "ai_team": 0,
        "map": "unknown",
        "duration_frames": 0,
    }
    for e in events:
        if e.get("event") == "init":
            info["ai_team"] = int(e.get("team_id", 0))
        elif e.get("event") == "game_start":
            info["map"] = "unknown"  # map not in events currently
        elif e.get("event") == "game_end":
            info["duration_frames"] = int(e.get("final_frame", e.get("frame", 0)))

    # If no game_end, use the last event's frame
    if info["duration_frames"] == 0 and events:
        info["duration_frames"] = int(events[-1].get("frame", 0))

    info["duration_seconds"] = info["duration_frames"] / FRAMES_PER_SECOND
    return info


def compute_summary(snapshots, production, game_info):
    """Compute game summary from the final perf snapshot and cumulative data."""
    if not snapshots:
        return {}

    final = snapshots[-1]
    duration_frames = game_info.get("duration_frames", 1)

    # Peak values across all snapshots
    peak_enemy_tracked = max(s["enemy_units_tracked"] for s in snapshots)
    peak_army_size = max(s["army_size"] for s in snapshots)
    peak_army_metal = max(s["army_metal"] for s in snapshots)
    avg_scout = sum(s["scout_count"] for s in snapshots) / len(snapshots) if snapshots else 0

    # Combat time percentages
    total_combat_frames = final["attacking_frames"] + final["defending_frames"]
    atk_pct = (final["attacking_frames"] / total_combat_frames * 100) if total_combat_frames > 0 else 0
    def_pct = (final["defending_frames"] / total_combat_frames * 100) if total_combat_frames > 0 else 0

    # Kill ratio
    metal_killed = final["total_enemy_metal_killed"]
    metal_lost = final["total_metal_lost"]
    kill_ratio = (metal_killed / metal_lost) if metal_lost > 0 else metal_killed

    # Eco efficiency percentages (frames where condition held / total frames)
    overflow_pct = (final["overflow_frames"] / duration_frames * 100) if duration_frames > 0 else 0
    m_stall_pct = (final["metal_stall_frames"] / duration_frames * 100) if duration_frames > 0 else 0
    e_stall_pct = (final["energy_stall_frames"] / duration_frames * 100) if duration_frames > 0 else 0
    # Idle builder % is per-constructor, normalize by (constructors * frames)
    # For simplicity, use raw frame count / duration
    idle_pct = (final["idle_builder_frames"] / duration_frames * 100) if duration_frames > 0 else 0

    # Determine result
    game_ended = any(True for e in [] if e.get("event") == "game_end")
    result = "timeout"  # default for headless runs
    if final.get("enemy_com_killed"):
        result = "win"

    return {
        # J2
        "peak_enemy_tracked": peak_enemy_tracked,
        "avg_scout_count": round(avg_scout, 1),
        "total_scouts_lost": final["scouts_lost_total"],
        "total_enemy_kills": final["total_enemy_kills"],
        "total_enemy_metal_killed": round(metal_killed, 0),
        "total_enemy_buildings_killed": final["total_enemy_buildings_killed"],
        "enemy_com_killed": final["enemy_com_killed"],
        # J3
        "total_metal_killed": round(metal_killed, 0),
        "total_metal_lost": round(metal_lost, 0),
        "kill_ratio": round(kill_ratio, 2),
        "total_units_lost": final["total_units_lost"],
        "peak_army_size": peak_army_size,
        "peak_army_metal": round(peak_army_metal, 0),
        "time_attacking_pct": round(atk_pct, 1),
        "time_defending_pct": round(def_pct, 1),
        # J4
        "final_metal_income": round(final["metal_income"], 1),
        "final_energy_income": round(final["energy_income"], 1),
        "final_mex_count": final["mex_count"],
        "final_energy_count": final["energy_count"],
        "final_constructor_count": final["constructor_count"],
        "final_nano_count": final["nano_turret_count"],
        "overflow_time_pct": round(overflow_pct, 1),
        "metal_stall_time_pct": round(m_stall_pct, 1),
        "energy_stall_time_pct": round(e_stall_pct, 1),
        "idle_builder_time_pct": round(idle_pct, 1),
        # Production
        "total_units_produced": production["total"],
        "scouts_produced": production["scout"],
        "constructors_produced": production["constructor"],
        "combat_produced": production["combat"],
        # Meta
        "result": result,
    }


# ---------------------------------------------------------------------------
# Database Storage
# ---------------------------------------------------------------------------

def store_game(conn, run_dir, game_info, snapshots, summary):
    """Insert game, snapshots, and summary into the database."""
    timestamp = Path(run_dir).name  # e.g., "20260214_102925"

    # Check if already stored
    existing = conn.execute(
        "SELECT id FROM games WHERE run_dir = ?", (str(run_dir),)
    ).fetchone()
    if existing:
        print(f"  Game already in database (id={existing[0]}), updating...")
        game_id = existing[0]
        conn.execute("DELETE FROM perf_snapshots WHERE game_id = ?", (game_id,))
        conn.execute("DELETE FROM game_summary WHERE game_id = ?", (game_id,))
        conn.execute(
            """UPDATE games SET duration_frames=?, duration_seconds=?,
               result=?, enemy_com_killed=? WHERE id=?""",
            (game_info["duration_frames"], game_info["duration_seconds"],
             summary.get("result", "timeout"), summary.get("enemy_com_killed", 0),
             game_id)
        )
    else:
        cursor = conn.execute(
            """INSERT INTO games (timestamp, run_dir, map, duration_frames,
               duration_seconds, result, ai_team, enemy_com_killed)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            (timestamp, str(run_dir), game_info.get("map", "unknown"),
             game_info["duration_frames"], game_info["duration_seconds"],
             summary.get("result", "timeout"), game_info["ai_team"],
             summary.get("enemy_com_killed", 0))
        )
        game_id = cursor.lastrowid

    # Insert perf snapshots
    for s in snapshots:
        conn.execute(
            """INSERT INTO perf_snapshots (game_id, frame,
               enemy_units_tracked, enemy_armed_tracked, enemy_buildings_tracked,
               enemy_metal_tracked, scout_count, scouts_lost_total,
               total_enemy_kills, total_enemy_metal_killed, total_enemy_buildings_killed,
               enemy_com_killed,
               army_size, army_metal, army_state, total_metal_lost, total_units_lost,
               attacking_frames, defending_frames,
               metal_income, energy_income, metal_current, metal_storage,
               energy_current, mex_count, energy_count, constructor_count,
               nano_turret_count, overflow_frames, metal_stall_frames,
               energy_stall_frames, idle_builder_frames)
               VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            (game_id, s["frame"],
             s["enemy_units_tracked"], s["enemy_armed_tracked"],
             s["enemy_buildings_tracked"], s["enemy_metal_tracked"],
             s["scout_count"], s["scouts_lost_total"],
             s["total_enemy_kills"], s["total_enemy_metal_killed"],
             s["total_enemy_buildings_killed"], s["enemy_com_killed"],
             s["army_size"], s["army_metal"], s["army_state"],
             s["total_metal_lost"], s["total_units_lost"],
             s["attacking_frames"], s["defending_frames"],
             s["metal_income"], s["energy_income"],
             s["metal_current"], s["metal_storage"], s["energy_current"],
             s["mex_count"], s["energy_count"], s["constructor_count"],
             s["nano_turret_count"], s["overflow_frames"],
             s["metal_stall_frames"], s["energy_stall_frames"],
             s["idle_builder_frames"])
        )

    # Insert summary
    conn.execute(
        """INSERT INTO game_summary (game_id,
           peak_enemy_tracked, avg_scout_count, total_scouts_lost,
           total_enemy_kills, total_enemy_metal_killed, total_enemy_buildings_killed,
           enemy_com_killed,
           total_metal_killed, total_metal_lost, kill_ratio, total_units_lost,
           peak_army_size, peak_army_metal,
           time_attacking_pct, time_defending_pct,
           final_metal_income, final_energy_income,
           final_mex_count, final_energy_count, final_constructor_count,
           final_nano_count,
           overflow_time_pct, metal_stall_time_pct, energy_stall_time_pct,
           idle_builder_time_pct,
           total_units_produced, scouts_produced, constructors_produced,
           combat_produced)
           VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
        (game_id,
         summary.get("peak_enemy_tracked", 0),
         summary.get("avg_scout_count", 0),
         summary.get("total_scouts_lost", 0),
         summary.get("total_enemy_kills", 0),
         summary.get("total_enemy_metal_killed", 0),
         summary.get("total_enemy_buildings_killed", 0),
         summary.get("enemy_com_killed", 0),
         summary.get("total_metal_killed", 0),
         summary.get("total_metal_lost", 0),
         summary.get("kill_ratio", 0),
         summary.get("total_units_lost", 0),
         summary.get("peak_army_size", 0),
         summary.get("peak_army_metal", 0),
         summary.get("time_attacking_pct", 0),
         summary.get("time_defending_pct", 0),
         summary.get("final_metal_income", 0),
         summary.get("final_energy_income", 0),
         summary.get("final_mex_count", 0),
         summary.get("final_energy_count", 0),
         summary.get("final_constructor_count", 0),
         summary.get("final_nano_count", 0),
         summary.get("overflow_time_pct", 0),
         summary.get("metal_stall_time_pct", 0),
         summary.get("energy_stall_time_pct", 0),
         summary.get("idle_builder_time_pct", 0),
         summary.get("total_units_produced", 0),
         summary.get("scouts_produced", 0),
         summary.get("constructors_produced", 0),
         summary.get("combat_produced", 0))
    )

    conn.commit()
    return game_id


# ---------------------------------------------------------------------------
# Display
# ---------------------------------------------------------------------------

def fmt_time(seconds):
    m, s = divmod(int(seconds), 60)
    return f"{m}:{s:02d}"


def print_summary(summary, game_info, run_dir):
    """Print formatted game summary to stdout."""
    dur = game_info["duration_seconds"]
    result = summary.get("result", "timeout")
    result_icon = {"win": "W", "loss": "L", "timeout": "T"}.get(result, "?")

    print()
    print("=" * 64)
    print(f"  BAR AI Post-Match Report  [{result_icon}]  {fmt_time(dur)}")
    print(f"  Run: {Path(run_dir).name}")
    print("=" * 64)

    # -- J2 Intelligence --
    print()
    print("  J2 INTELLIGENCE")
    print("  " + "-" * 40)
    print(f"  Enemy units tracked (peak):  {summary.get('peak_enemy_tracked', 0)}")
    print(f"  Enemy kills:                 {summary.get('total_enemy_kills', 0)}")
    print(f"  Enemy metal destroyed:       {summary.get('total_enemy_metal_killed', 0):.0f}M")
    print(f"  Enemy buildings destroyed:   {summary.get('total_enemy_buildings_killed', 0)}")
    print(f"  Enemy com killed:            {'Yes' if summary.get('enemy_com_killed') else 'No'}")
    print(f"  Scouts (avg alive):          {summary.get('avg_scout_count', 0):.1f}")
    print(f"  Scouts lost:                 {summary.get('total_scouts_lost', 0)}")

    # -- J3 Operations --
    print()
    print("  J3 OPERATIONS")
    print("  " + "-" * 40)
    kr = summary.get("kill_ratio", 0)
    print(f"  Kill ratio (metal):          {kr:.2f}x")
    print(f"  Metal killed / lost:         {summary.get('total_metal_killed', 0):.0f}M / {summary.get('total_metal_lost', 0):.0f}M")
    print(f"  Units lost:                  {summary.get('total_units_lost', 0)}")
    print(f"  Peak army:                   {summary.get('peak_army_size', 0)} units ({summary.get('peak_army_metal', 0):.0f}M)")
    print(f"  Time attacking:              {summary.get('time_attacking_pct', 0):.1f}%")
    print(f"  Time defending:              {summary.get('time_defending_pct', 0):.1f}%")

    # -- J4 Logistics --
    print()
    print("  J4 LOGISTICS")
    print("  " + "-" * 40)
    print(f"  Final metal income:          {summary.get('final_metal_income', 0):.1f} M/s")
    print(f"  Final energy income:         {summary.get('final_energy_income', 0):.1f} E/s")
    print(f"  Mexes / Energy / Cons:       {summary.get('final_mex_count', 0)} / {summary.get('final_energy_count', 0)} / {summary.get('final_constructor_count', 0)}")
    print(f"  Nano turrets:                {summary.get('final_nano_count', 0)}")
    print(f"  Metal overflow:              {summary.get('overflow_time_pct', 0):.1f}% of game")
    print(f"  Metal stall:                 {summary.get('metal_stall_time_pct', 0):.1f}% of game")
    print(f"  Energy stall:                {summary.get('energy_stall_time_pct', 0):.1f}% of game")
    print(f"  Idle builder time:           {summary.get('idle_builder_time_pct', 0):.1f}% of game")

    # -- Production --
    print()
    print("  PRODUCTION")
    print("  " + "-" * 40)
    print(f"  Total units:                 {summary.get('total_units_produced', 0)}")
    print(f"  Scouts / Cons / Combat:      {summary.get('scouts_produced', 0)} / {summary.get('constructors_produced', 0)} / {summary.get('combat_produced', 0)}")

    print()
    print("=" * 64)


def print_history(conn, last_n=5):
    """Print trend summary from recent games."""
    rows = conn.execute(
        """SELECT g.id, g.timestamp, g.duration_seconds, g.result,
                  s.kill_ratio, s.total_metal_killed, s.total_metal_lost,
                  s.final_metal_income, s.final_mex_count,
                  s.overflow_time_pct, s.energy_stall_time_pct,
                  s.peak_army_size, s.time_attacking_pct,
                  s.total_enemy_kills, s.enemy_com_killed,
                  s.total_units_produced
           FROM games g
           JOIN game_summary s ON s.game_id = g.id
           ORDER BY g.id DESC LIMIT ?""",
        (last_n,)
    ).fetchall()

    if not rows:
        print("No games in database yet.")
        return

    print()
    print("=" * 100)
    print("  BAR AI Game History (most recent first)")
    print("=" * 100)
    print()
    print(f"  {'Game':<16} {'Time':>5} {'Result':>6} {'KR':>5} {'Killed':>7} {'Lost':>7} "
          f"{'M/s':>5} {'Mex':>4} {'Over%':>5} {'EStl%':>5} {'Army':>5} {'Atk%':>5} {'Prod':>5}")
    print("  " + "-" * 96)

    for r in rows:
        ts = r[1] or "?"
        dur = fmt_time(r[2] or 0)
        result = (r[3] or "?").upper()[0]
        kr = r[4] or 0
        killed = r[5] or 0
        lost = r[6] or 0
        m_inc = r[7] or 0
        mexes = r[8] or 0
        overflow = r[9] or 0
        e_stall = r[10] or 0
        army = r[11] or 0
        atk_pct = r[12] or 0
        prod = r[15] or 0

        print(f"  {ts:<16} {dur:>5} {result:>6} {kr:>5.2f} {killed:>6.0f}M {lost:>6.0f}M "
              f"{m_inc:>5.1f} {mexes:>4} {overflow:>4.1f}% {e_stall:>4.1f}% {army:>5} {atk_pct:>4.1f}% {prod:>5}")

    print()

    # Averages
    if len(rows) > 1:
        avg_kr = sum(r[4] or 0 for r in rows) / len(rows)
        avg_inc = sum(r[7] or 0 for r in rows) / len(rows)
        avg_overflow = sum(r[9] or 0 for r in rows) / len(rows)
        print(f"  Averages: KR={avg_kr:.2f}  M/s={avg_inc:.1f}  Overflow={avg_overflow:.1f}%")

    print("=" * 100)


# ---------------------------------------------------------------------------
# Eco Timeline (for detailed analysis)
# ---------------------------------------------------------------------------

def print_eco_timeline(snapshots, game_info):
    """Print eco progression over time from perf snapshots."""
    if not snapshots:
        return

    print()
    print("  ECO TIMELINE (every 10s)")
    print("  " + "-" * 70)
    print(f"  {'Time':>5} {'M/s':>5} {'E/s':>6} {'Mex':>4} {'Ene':>4} {'Con':>4} "
          f"{'Army':>5} {'ArmyM':>6} {'State':>10} {'Kills':>5}")
    print("  " + "-" * 70)

    for s in snapshots:
        t = fmt_time(s["frame"] / FRAMES_PER_SECOND)
        print(f"  {t:>5} {s['metal_income']:>5.1f} {s['energy_income']:>6.1f} "
              f"{s['mex_count']:>4} {s['energy_count']:>4} {s['constructor_count']:>4} "
              f"{s['army_size']:>5} {s['army_metal']:>5.0f}M "
              f"{s['army_state']:>10} {s['total_enemy_kills']:>5}")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def find_latest_run():
    """Find the most recent run directory."""
    if not RUNS_DIR.exists():
        return None
    runs = sorted(RUNS_DIR.iterdir(), reverse=True)
    for r in runs:
        if r.is_dir() and (r / "llmai_events.log").exists():
            return r
    return None


def analyze_run(run_dir):
    """Full analysis pipeline for a single run."""
    run_dir = Path(run_dir)
    log_path = run_dir / "llmai_events.log"

    if not log_path.exists():
        print(f"ERROR: {log_path} not found")
        return False

    print(f"Analyzing: {run_dir}")
    print(f"Database:  {DB_PATH}")

    # Parse
    events = parse_log(log_path)
    print(f"  Parsed {len(events)} events")

    if not events:
        print("  No events found. Skipping.")
        return False

    # Extract metrics
    snapshots = extract_perf_snapshots(events)
    production = compute_production_stats(events)
    game_info = compute_game_info(events)

    print(f"  Perf snapshots: {len(snapshots)}")
    print(f"  Duration: {fmt_time(game_info['duration_seconds'])} ({game_info['duration_frames']} frames)")
    print(f"  Production: {production['total']} units")

    if not snapshots:
        print("  WARNING: No perf_snapshot events found. Run with updated Lua code.")
        # Still compute what we can from other events
        summary = {
            "result": "timeout",
            "total_units_produced": production["total"],
            "scouts_produced": production["scout"],
            "constructors_produced": production["constructor"],
            "combat_produced": production["combat"],
        }
    else:
        summary = compute_summary(snapshots, production, game_info)

    # Store in database
    conn = init_db()
    game_id = store_game(conn, str(run_dir), game_info, snapshots, summary)
    print(f"  Stored as game_id={game_id}")

    # Print report
    print_summary(summary, game_info, run_dir)

    if snapshots:
        print_eco_timeline(snapshots, game_info)

    conn.close()
    return True


def main():
    if "--history" in sys.argv:
        last_n = 5
        if "--last" in sys.argv:
            idx = sys.argv.index("--last")
            if idx + 1 < len(sys.argv):
                last_n = int(sys.argv[idx + 1])
        conn = init_db()
        print_history(conn, last_n)
        conn.close()
        return

    # Determine run directory
    if len(sys.argv) > 1 and not sys.argv[1].startswith("--"):
        run_dir = Path(sys.argv[1])
    else:
        run_dir = find_latest_run()
        if not run_dir:
            print("ERROR: No runs found. Run a headless test first.")
            sys.exit(1)

    if not analyze_run(run_dir):
        sys.exit(1)


if __name__ == "__main__":
    main()
