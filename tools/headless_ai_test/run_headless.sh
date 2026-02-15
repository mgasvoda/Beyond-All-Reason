#!/bin/bash
# run_headless.sh - Launch a headless AI skirmish and collect logs
#
# Usage:
#   ./run_headless.sh [startscript.txt] [timeout_seconds]
#
# Examples:
#   ./run_headless.sh                                    # defaults: ai skirmish, 300s timeout
#   ./run_headless.sh startscript_ai_skirmish.txt 600    # custom script, 10min timeout
#   ./run_headless.sh startscript_ai_skirmish.txt 0      # no timeout (run until game ends)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BAR_DATA_DIR="$(cd "$SCRIPT_DIR/../../../../" && pwd)"
BAR_SDD_DIR="$BAR_DATA_DIR/games/BAR.sdd"

# Find spring-headless binary
SPRING_HEADLESS="$(find "$BAR_DATA_DIR/engine" -name "spring-headless" -type f | head -1)"
if [ -z "$SPRING_HEADLESS" ]; then
    echo "ERROR: spring-headless not found in $BAR_DATA_DIR/engine/"
    exit 1
fi
echo "Engine: $SPRING_HEADLESS"

# Arguments
START_SCRIPT="${1:-$SCRIPT_DIR/startscript_ai_skirmish.txt}"
TIMEOUT="${2:-300}"

if [ ! -f "$START_SCRIPT" ]; then
    echo "ERROR: Start script not found: $START_SCRIPT"
    exit 1
fi

# Create timestamped output directory
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_DIR="$SCRIPT_DIR/runs/$TIMESTAMP"
mkdir -p "$OUTPUT_DIR"

echo "============================================"
echo "  BAR Headless AI Skirmish"
echo "============================================"
echo "Start script: $START_SCRIPT"
echo "Data dir:     $BAR_DATA_DIR"
echo "Output dir:   $OUTPUT_DIR"
echo "Timeout:      ${TIMEOUT}s (0 = no timeout)"
echo "============================================"

# Copy start script to output for reference
cp "$START_SCRIPT" "$OUTPUT_DIR/startscript.txt"

# Back up existing infolog if present
if [ -f "$BAR_DATA_DIR/infolog.txt" ]; then
    cp "$BAR_DATA_DIR/infolog.txt" "$BAR_DATA_DIR/infolog.txt.bak"
fi

# Run spring-headless
echo ""
echo "Launching spring-headless..."
echo ""

RUN_EXIT_CODE=0
if [ "$TIMEOUT" -gt 0 ] 2>/dev/null; then
    timeout --signal=SIGTERM "$TIMEOUT" "$SPRING_HEADLESS" \
        --write-dir "$BAR_DATA_DIR" \
        --isolation \
        "$START_SCRIPT" 2>&1 | tee "$OUTPUT_DIR/console.log" || RUN_EXIT_CODE=$?
else
    "$SPRING_HEADLESS" \
        --write-dir "$BAR_DATA_DIR" \
        --isolation \
        "$START_SCRIPT" 2>&1 | tee "$OUTPUT_DIR/console.log" || RUN_EXIT_CODE=$?
fi

echo ""
echo "Engine exited with code: $RUN_EXIT_CODE"

# Collect artifacts
echo ""
echo "Collecting logs..."

# Infolog
if [ -f "$BAR_DATA_DIR/infolog.txt" ]; then
    cp "$BAR_DATA_DIR/infolog.txt" "$OUTPUT_DIR/infolog.txt"
fi

# LLM AI logs (grab the most recent one)
LLMAI_LOG_DIR="$BAR_DATA_DIR/llmai_logs"
if [ -d "$LLMAI_LOG_DIR" ]; then
    LATEST_LOG="$(ls -t "$LLMAI_LOG_DIR"/llmai_*.log 2>/dev/null | head -1)"
    if [ -n "$LATEST_LOG" ]; then
        cp "$LATEST_LOG" "$OUTPUT_DIR/llmai.log"
    fi
fi

# Replay file (most recent .sdfz)
DEMO_DIR="$BAR_DATA_DIR/demos"
if [ -d "$DEMO_DIR" ]; then
    LATEST_DEMO="$(ls -t "$DEMO_DIR"/*.sdfz 2>/dev/null | head -1)"
    if [ -n "$LATEST_DEMO" ]; then
        cp "$LATEST_DEMO" "$OUTPUT_DIR/replay.sdfz"
        echo "Replay saved: $OUTPUT_DIR/replay.sdfz"
    fi
fi

# Extract LLMAI events from console output
echo ""
echo "Extracting LLMAI events..."
if [ -f "$OUTPUT_DIR/console.log" ]; then
    grep '\[LLMAI\]' "$OUTPUT_DIR/console.log" > "$OUTPUT_DIR/llmai_events.log" 2>/dev/null || true
    EVENT_COUNT=$(wc -l < "$OUTPUT_DIR/llmai_events.log" 2>/dev/null || echo 0)
    echo "  Found $EVENT_COUNT LLMAI events"
fi

# Extract errors/warnings from infolog
if [ -f "$OUTPUT_DIR/infolog.txt" ]; then
    grep -iE '(error|warning|failed|crash)' "$OUTPUT_DIR/infolog.txt" > "$OUTPUT_DIR/errors.log" 2>/dev/null || true
    ERROR_COUNT=$(wc -l < "$OUTPUT_DIR/errors.log" 2>/dev/null || echo 0)
    echo "  Found $ERROR_COUNT errors/warnings in infolog"
fi

# Summary
echo ""
echo "============================================"
echo "  Run Complete"
echo "============================================"
echo "Exit code:    $RUN_EXIT_CODE"
echo "Output:       $OUTPUT_DIR/"
echo ""
echo "Files:"
ls -la "$OUTPUT_DIR/"
echo "============================================"

# Quick stats from LLMAI events if available
if [ -f "$OUTPUT_DIR/llmai_events.log" ] && [ -s "$OUTPUT_DIR/llmai_events.log" ]; then
    echo ""
    echo "LLMAI Event Summary:"
    echo "---"
    # Count event types
    grep -oP '"event":"[^"]*"' "$OUTPUT_DIR/llmai_events.log" | sort | uniq -c | sort -rn | head -20
    echo "---"

    # Run post-match analysis
    echo ""
    echo "Running post-match analysis..."
    python3 "$SCRIPT_DIR/analyze.py" "$OUTPUT_DIR" 2>&1 || echo "  (analysis script failed)"
fi

exit $RUN_EXIT_CODE
