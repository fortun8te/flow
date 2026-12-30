#!/bin/bash
# Public build helper: no app launch, no replacement of the user's installation.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 "$ROOT/scripts/public-build.py" "$@"
