#!/usr/bin/env bash
# Wrapper for the systemd service (oci-a1-scale.service).
# Restart=always would relaunch grab-scale.sh even after a successful
# grab+scale (exit 0) and risk creating a SECOND instance, so: if
# success.json already exists, idle forever instead of launching again.
DIR="$HOME/oci-a1-scale"
if [ -f "$DIR/success.json" ]; then
  echo "$(date '+%Y-%m-%d %H:%M:%S') success.json exists, idling (no relaunch)"
  exec sleep infinity
fi
exec /bin/bash "$DIR/grab-scale.sh"
