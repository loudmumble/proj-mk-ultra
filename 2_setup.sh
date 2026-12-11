#!/usr/bin/env bash
# 2_setup.sh - compatibility wrapper (v1 entry point)
# Replaced by the interactive installer (it resumes after the reboot): sudo ./install
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/install" "$@"
