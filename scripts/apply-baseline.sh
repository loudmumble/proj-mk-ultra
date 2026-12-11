#!/usr/bin/env bash
# apply-baseline.sh - compatibility wrapper (v1 entry point)
# Pool reservation is now: mkultra pool apply
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../bin/mkultra" pool apply
