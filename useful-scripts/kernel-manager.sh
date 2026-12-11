#!/usr/bin/env bash
# kernel-manager.sh - compatibility wrapper (v1 entry point)
# Instance management: mkultra status | launch | stop | console
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../bin/mkultra" "${@:-status}"
