#!/usr/bin/env bash
# save-config.sh - compatibility wrapper (v1 entry point)
# Now: mkultra config set KEY VALUE | get KEY | show
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
case "${1:-}" in set) exec bash "${here}/../bin/mkultra" config set "$2" "${3-}" ;; get) exec bash "${here}/../bin/mkultra" config get "$2" ;; *) exec bash "${here}/../bin/mkultra" config show ;; esac
