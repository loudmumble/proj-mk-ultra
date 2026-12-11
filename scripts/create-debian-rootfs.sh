#!/usr/bin/env bash
# create-debian-rootfs.sh - compatibility wrapper (v1 entry point)
# Now: pre-install/install-child-kernel.sh --distro debian
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../pre-install/install-child-kernel.sh" --distro debian "$@"
