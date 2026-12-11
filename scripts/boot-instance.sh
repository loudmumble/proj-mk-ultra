#!/usr/bin/env bash
# boot-instance.sh - compatibility wrapper (v1 entry point)
# Booting is part of: mkultra launch   (stop: mkultra stop --all)
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
case "${1:-}" in --destroy|--stop) exec bash "${here}/../bin/mkultra" stop --all --release ;; esac
exec bash "${here}/../bin/mkultra" launch agent
