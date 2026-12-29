#!/bin/sh
# Registered as a firewall include script (type "script"). fw3 runs it on start/reload.
# Keep it fast: background the actual launcher so firewall startup is never delayed.
(sleep 3; sh /data/miwifi-panel/start.sh; sh /data/miwifi-panel/dnat-run.sh >/dev/null 2>&1) >/dev/null 2>&1 &
exit 0
