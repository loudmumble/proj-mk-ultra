#!/usr/bin/env bash
# suspicious-boot.sh - compatibility wrapper (v1 entry point)
# Now: mkultra launch
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../bin/mkultra" launch agent "$@"
