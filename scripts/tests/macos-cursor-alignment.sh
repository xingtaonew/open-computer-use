#!/bin/bash
# Standalone macOS fixture. No OCU input backend is linked.
set -euo pipefail
cd "$(dirname "$0")/../.."
src=packages/OpenComputerUseKit/Sources/OpenComputerUseKit
build="$(mktemp -d "$TMPDIR/ocu-alignment.XXXXXXXX")"
trap 'rm -rf "$build"' EXIT
swiftc -O -parse-as-library -D OCU_CURSOR_ALIGNMENT_TEST \
    "$src"/{Errors,CursorTravel,CursorMotionModel,CursorWindowAnchor,SoftwareCursorGlyphRenderer,SoftwareCursorOverlay}.swift \
    scripts/tests/fixtures/MacOSCursorAlignmentFixture.swift -o "$build/alignment"
unset OPEN_COMPUTER_USE_VISUAL_CURSOR_OBSERVATION_FILE
export OPEN_COMPUTER_USE_VISUAL_CURSOR=1 OPEN_COMPUTER_USE_CURSOR_BURST_FLOOR=0.15
"$build/alignment" "$@"
