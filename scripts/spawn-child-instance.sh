#!/usr/bin/env bash
# spawn-child-instance.sh - compatibility wrapper (v1 entry point)
# Spawning is now one step (create + load + start): mkultra launch
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
case "${1:-}" in --preflight) exec bash "${here}/../bin/mkultra" detect ;; esac
exec bash "${here}/../bin/mkultra" launch agent
