#!/bin/sh
# Start the relay daemon with all inherited descriptors closed.
# dnat.lua is normally invoked under `flock dnat.lockfile` and via io.popen();
# without closing fds the daemon would keep the lock and the pipe open forever.
DIR=/data/miwifi-panel
TMP=/tmp/miwifi-panel
mkdir -p "$TMP"

# close inherited fds 3..31 so the daemon doesn't hold locks or pipes
i=3
while [ $i -le 31 ]; do
    eval "exec ${i}>&-" 2>/dev/null
    i=$((i + 1))
done
exec </dev/null >/dev/null 2>&1

# already running?
if [ -f "$TMP/relay.pid" ]; then
    pid=$(cat "$TMP/relay.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && grep -q relay.lua "/proc/$pid/cmdline" 2>/dev/null; then
        exit 0
    fi
fi
if ps w 2>/dev/null | grep 'relay.lua' | grep -v grep | grep -q relay; then
    exit 0
fi

# start detaches (double fork) and writes the pid file
start-stop-daemon -S -b -m -p "$TMP/relay.pid" -x /usr/bin/lua -- "$DIR/relay.lua" </dev/null >/dev/null 2>&1
