#!/usr/bin/env bash
# launch-cycle.sh - compatibility wrapper (v1 entry point)
# launch + first-spawn validation
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
bash "${here}/../bin/mkultra" launch agent && bash "${here}/first-spawn-validate.sh"
