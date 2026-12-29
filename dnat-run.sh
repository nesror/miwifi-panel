#!/bin/sh
# Serialized launcher for dnat.lua using flock (auto-released when the process exits).
# Usage: dnat-run.sh [--print]
DIR=/data/miwifi-panel
TMP=/tmp/miwifi-panel
mkdir -p "$TMP"
exec flock -w 20 "$TMP/dnat.lockfile" /usr/bin/lua "$DIR/dnat.lua" "$@"
