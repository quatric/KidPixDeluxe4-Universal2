#!/bin/sh
# Runs the translated app for SECS seconds (default 12) and screenshots its
# largest window into build/shot.png (build/winbig comes from tools/winbig.swift).
cd "$(dirname "$0")/.."
: ${PPC_HOME:=$PWD/build/home}; export PPC_HOME
mkdir -p "$PPC_HOME/Library/Preferences" "$PPC_HOME/Documents" "$PPC_HOME/tmp"
APP="Kid Pix Deluxe 4"
N=0; while pgrep -x "$APP" >/dev/null && [ $N -lt 20 ]; do sleep 1; N=$((N + 1)); done
[ build/winbig -nt tools/winbig.swift ] || swiftc -O -o build/winbig tools/winbig.swift
# PPC_HIDDEN=1: invisible windows on the user's screen instead of a display of its own
[ -n "$PPC_HIDDEN" ] || { PPC_VDISPLAY=${PPC_VDISPLAY-1}; export PPC_VDISPLAY; }
PPC_STAY_ACTIVE=${PPC_STAY_ACTIVE:-1} PPC_VERBOSE=${PPC_VERBOSE:-1} "build/$APP.app/Contents/MacOS/$APP" "$@" > build/run.log 2>&1 &
P=$!
sleep ${SECS:-12}
W=$(build/winbig $P)
[ "$W" != 0 ] && screencapture -x -o -l$W ${OUT:-build/shot.png} && echo "window $W"
kill $P 2>/dev/null; sleep 1; kill -9 $P 2>/dev/null
true
