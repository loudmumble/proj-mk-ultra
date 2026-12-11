#!/usr/bin/env bash
# check-multikernel.sh - compatibility wrapper (v1 entry point)
# Multikernel readiness is part of the environment scan: mkultra detect
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../bin/mkultra" detect
