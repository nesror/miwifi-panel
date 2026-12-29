#!/bin/sh
# MiWiFi Enhanced Panel - start uhttpd (idempotent). Also runs the IPv6 DNAT sync once.
# Safe to call from firewall include / cron / api.
DIR=/data/miwifi-panel
PORT=8088
BIND=192.168.31.1

# keep IPv6 DNAT rules following the LAN prefix (no-op when nothing changed)
[ -f "$DIR/dnat-run.sh" ] && sh "$DIR/dnat-run.sh" >/dev/null 2>&1

# already running?
if [ -f "$DIR/uhttpd.pid" ]; then
    pid=$(cat "$DIR/uhttpd.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && grep -q uhttpd "/proc/$pid/cmdline" 2>/dev/null; then
        exit 0
    fi
fi

# wait for LAN address (boot ordering)
i=0
while [ $i -lt 30 ]; do
    if ip -4 addr show br-lan 2>/dev/null | grep -q "$BIND/"; then
        break
    fi
    sleep 1
    i=$((i + 1))
done

if [ ! -f /usr/sbin/uhttpd ]; then
    exit 1
fi

start-stop-daemon -S -b -m -p "$DIR/uhttpd.pid" -x /usr/sbin/uhttpd -- \
    -f -p "$BIND:$PORT" -h "$DIR" -i .lua=/usr/bin/lua -t 60 -T 30 -N 20 >>/tmp/miwifi-panel/uhttpd.log 2>&1
