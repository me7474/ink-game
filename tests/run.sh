#!/usr/bin/env bash
# Runs the PaintGrid tests with the standalone Luau CLI (https://github.com/luau-lang/luau/releases).
# Usage: tests/run.sh [path-to-luau-binary]
# The Roblox-style requires (script.Parent...) are rewritten to string requires
# in a temp copy, and tests/mocks.luau is prepended to every file.
set -euo pipefail
LUAU="${1:-luau}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
mkdir -p "$BUILD/Config"

prep() { # src dest
	{ cat "$ROOT/tests/mocks.luau"; cat "$1"; } \
		| sed -e '/^local Config = script.Parent:WaitForChild("Config")$/d' \
		      -e 's/require(Config:WaitForChild("\([A-Za-z]*\)"))/require(".\/Config\/\1")/' \
		> "$2"
}
prep "$ROOT/src/shared/PaintGrid.lua" "$BUILD/PaintGrid.luau"
prep "$ROOT/src/shared/Config/Teams.lua" "$BUILD/Config/Teams.luau"
prep "$ROOT/src/shared/Config/Paint.lua" "$BUILD/Config/Paint.luau"
prep "$ROOT/tests/PaintGrid.spec.luau" "$BUILD/spec.luau"
cp "$ROOT/src/client/Paint/InkShader.lua" "$BUILD/InkShader.luau"
cp "$ROOT/src/client/Paint/InkMesher.lua" "$BUILD/InkMesher.luau"
{ [ "${INK_MESH_DUMP:-}" = 1 ] && echo "INK_MESH_DUMP = true"; cat "$ROOT/tests/InkMesher.spec.luau"; } > "$BUILD/mesher.luau"
{ [ "${INK_PREVIEW:-}" = 1 ] && echo "INK_PREVIEW = true"; cat "$ROOT/tests/InkShader.spec.luau"; } > "$BUILD/ink.luau"

"$LUAU" "$BUILD/spec.luau"
"$LUAU" "$BUILD/ink.luau"
"$LUAU" "$BUILD/mesher.luau"
