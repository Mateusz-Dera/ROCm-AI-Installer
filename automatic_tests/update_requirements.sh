#!/bin/bash
# Refresh requirements/<name>.txt for one application:
#   1. runs its test with REQUIREMENTS_FRESH=1, so the installer installs the application's
#      own requirements at the newest versions that resolve instead of our pinned list
#   2. freezes that venv into requirements/<name>.txt, without the per-GPU and ROCm SDK
#      wheels (the installer adds those for the architectures chosen at container creation)
# Run the normal test afterwards to check the application with the new list.
# Usage: update_requirements.sh <test name> <folder in /AI> [requirements name] [exclude regex]
#   exclude regex: packages the installer brings in by other means and the list must not pin
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$TESTS_DIR/.." && pwd)"

[ $# -ge 2 ] || { echo "Usage: $0 <test name> <folder in /AI> [requirements name] [exclude regex]" >&2; exit 1; }
TEST=$1
FOLDER=$2
NAME=${3:-$(basename "$FOLDER")}
EXCLUDE=${4:-}
REQ="$SCRIPT_DIR/requirements/$NAME.txt"

[ -f "$REQ" ] || { echo "No $REQ" >&2; exit 1; }

REQUIREMENTS_FRESH=1 bash "$TESTS_DIR/run.sh" "$TEST" || {
    echo "The test failed on the fresh install - $REQ left unchanged" >&2
    exit 1
}

FROZEN=$(podman exec rocm bash -c "cd '/AI/$FOLDER' && source .venv/bin/activate && uv pip freeze --exclude-editable" \
    | tr -d '\r' \
    | grep -viE '^(amd-[a-z0-9]+-device-|rocm-sdk-|rocm-bootstrap==|rocm==)' \
    | { if [ -n "$EXCLUDE" ]; then grep -viE "^($EXCLUDE)( @ |==)"; else cat; fi; }) || true
[ -n "$FROZEN" ] || { echo "Empty freeze for /AI/$FOLDER - $REQ left unchanged" >&2; exit 1; }

printf '%s\n' "$FROZEN" > "$REQ"
echo "Updated $REQ ($(wc -l < "$REQ") packages)"
