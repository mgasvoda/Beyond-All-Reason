#!/bin/bash
# Extract [LLMAI] tagged lines from BAR's infolog.txt into a timestamped log file.
# Usage: ./extract_llmai_logs.sh [infolog_path] [output_dir]
#
# Defaults:
#   infolog_path = ../../../infolog.txt (relative to BAR.sdd/tools/)
#   output_dir   = ../../../llmai_logs/  (next to infolog.txt)
#
# Run after each game to save a copy of the LLM_AI log before infolog gets overwritten.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFOLOG="${1:-$SCRIPT_DIR/../../../infolog.txt}"
OUTPUT_DIR="${2:-$SCRIPT_DIR/../../../llmai_logs}"

if [ ! -f "$INFOLOG" ]; then
    echo "Error: infolog.txt not found at $INFOLOG"
    exit 1
fi

# Count matching lines
COUNT=$(grep -c '\[LLMAI\]' "$INFOLOG" 2>/dev/null || echo 0)
if [ "$COUNT" -eq 0 ]; then
    echo "No [LLMAI] lines found in $INFOLOG"
    exit 0
fi

# Create output dir
mkdir -p "$OUTPUT_DIR"

# Generate filename with timestamp
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
OUTFILE="$OUTPUT_DIR/llmai_${TIMESTAMP}.log"

# Extract lines
grep '\[LLMAI\]' "$INFOLOG" > "$OUTFILE"

echo "Extracted $COUNT [LLMAI] lines to $OUTFILE"
