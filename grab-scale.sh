#!/usr/bin/env bash
# oci-a1-scale: Oracle Always Free A1 grab loop (Tokyo).
#
# Strategy (user decision 2026-12-05, replaces the grab-small-scale-up
# plan from 2026-12-01): launch VM.Standard.A1.Flex 2 OCPU / 12 GB
# directly, every ~90s, until it succeeds. No resize steps.
#   Phase 1: keep trying to launch 2 OCPU / 12 GB.
#   Phase 2 (only if a 1/1 instance is adopted from a crash): resize it
#            to 2 OCPU / 12 GB.
#   Phase 3: install Xray + Hysteria2 (best effort) and write links.
#
# History: the 2C12G-only loop ran 5927 rounds with no success before
# 2026-12-01; the 1C1G-first loop ran 3392 rounds with no success before
# this switch back to direct 2/12.
#
# IMPORTANT: stop the old 2C12G-only loop (oci-a1-retry.service) BEFORE
# starting this one, or the two loops will race and create two instances.
# Only Always Free shapes are used; nothing is ever deleted; no paid
# resources are created. API calls are rate-limited (90s between launch
# attempts, 120s+ between resize attempts, 300s backoff on 429).
#
# State: stage.json (resume point), success.json (final), scale.log.
# success.json + links.txt are ALSO written to ~/oci-a1-retry/ so the
# existing 15-min delivery-watch picks them up and notifies the user.
# Email notification: if NOTIFY_EMAIL is set, notify-email.txt is written
# for the watchdog to send when links are ready.
set -u
export SUPPRESS_LABEL_WARNING=True
export OCI_CLI_MAX_RETRIES=0
OCI="$HOME/oci-venv/bin/oci"
DIR="$HOME/oci-a1-scale"
RETRY_DIR="$HOME/oci-a1-retry"
LOG="$DIR/scale.log"
STAGE="$DIR/stage.json"
SUCCESS="$DIR/success.json"
EMAIL_NOTE="$DIR/notify-email.txt"
PUBKEY="$HOME/.ssh/oracle_jp.pub"
SLEEP_SECS=90
RESIZE_SLEEP_SECS=120

# Config (override with environment variables; see README.md).
INSTANCE_NAME="${INSTANCE_NAME:-jp-oci-a1}"
VCN_NAME="${VCN_NAME:-}"
SUBNET_NAME="${SUBNET_NAME:-}"
NOTIFY_EMAIL="${NOTIFY_EMAIL:-}"
PROXY_CONNECT_PY="${PROXY_CONNECT_PY:-}"

exec 9>"$DIR/.scale.lock"
if ! flock -n 9; then
  echo "$(date '+%Y-%m-%d %H:%M:%S') Another scale loop is already running, exiting" | tee -a "$LOG"
  exit 0
fi

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }

[ -f "$HOME/.oci/config" ] || { log "ERROR: ~/.oci/config missing, cannot run"; exit 1; }
[ -f "$PUBKEY" ] || { log "ERROR: SSH pubkey $PUBKEY missing"; exit 1; }

T=$(grep -E '^tenancy=' "$HOME/.oci/config" | head -1 | cut -d= -f2 | tr -d ' ')
[ -n "$T" ] || { log "ERROR: tenancy not found in config"; exit 1; }

AD=$("$OCI" iam availability-domain list --compartment-id "$T" --query 'data[0].name' --raw-output 2>>"$LOG")
[ -n "$AD" ] || { log "ERROR: cannot list availability domains"; exit 1; }
log "AD: $AD"

IMAGE=$("$OCI" compute image list --compartment-id "$T" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --sort-by TIMECREATED --sort-order DESC --all 2>>"$LOG" | python3 -c "import sys,json; d=json.load(sys.stdin).get('data',[]); c=[i for i in d if 'aarch64' in i.get('display-name','') and 'Minimal' not in i.get('display-name','')]; print(c[0]['id'] if c else '')")
[ -n "$IMAGE" ] || { log "ERROR: cannot find Ubuntu 24.04 aarch64 image"; exit 1; }
log "IMAGE: $IMAGE"

VCN=$("$OCI" network vcn list --compartment-id "$T" --all 2>>"$LOG" | VCN_NAME="$VCN_NAME" python3 -c "import sys,json,os; d=json.load(sys.stdin).get('data',[]); c=[v for v in d if v.get('display-name')==os.environ['VCN_NAME']]; print(c[0]['id'] if c else '')")
SUBNET=$("$OCI" network subnet list --compartment-id "$T" --vcn-id "$VCN" --all 2>>"$LOG" | SUBNET_NAME="$SUBNET_NAME" python3 -c "import sys,json,os; d=json.load(sys.stdin).get('data',[]); c=[s for s in d if s.get('display-name')==os.environ['SUBNET_NAME']]; print(c[0]['id'] if c else '')")
[ -n "$VCN" ] && [ -n "$SUBNET" ] || { log "ERROR: cannot find VCN/subnet"; exit 1; }
log "VCN: $VCN SUBNET: $SUBNET"

get_state() { "$OCI" compute instance get --instance-id "$1" --query 'data."lifecycle-state"' --raw-output 2>/dev/null; }

wait_state() { # wait_state <ocid> <target> [max_tries]
  local ocid="$1" target="$2" max="${3:-30}" state=""
  for _ in $(seq 1 "$max"); do
    state=$(get_state "$ocid")
    [ "$state" = "$target" ] && return 0
    sleep 10
  done
  log "WARN: instance $ocid did not reach $target (last state: $state)"
  return 1
}

get_ip() { "$OCI" compute instance list-vnics --instance-id "$1" --query 'data[0]."public-ip"' --raw-output 2>/dev/null; }

write_stage() { # write_stage <ocid> <ocpus> <mem> <phase>
  local ip; ip=$(get_ip "$1")
  printf '{"instance_id":"%s","ocpus":%s,"memory_gb":%s,"public_ip":"%s","phase":"%s"}\n' "$1" "$2" "$3" "$ip" "$4" > "$STAGE"
  log "Stage: $4 (${2} OCPU/${3} GB), public IP: $ip"
}

fatal() { log "FATAL: $* (sleeping 10 min before exit so systemd does not hot-loop)"; sleep 600; exit 1; }

try_launch() { # try_launch <ocpus> <mem> ; sets LAUNCH_OCID on success; returns 0 ok / 1 fatal / 2 retry
  local ocpus="$1" mem="$2" out rc ocid
  log "Trying launch ${ocpus} OCPU / ${mem} GB ..."
  out=$("$OCI" compute instance launch \
    --no-retry \
    --compartment-id "$T" \
    --availability-domain "$AD" \
    --display-name "$INSTANCE_NAME" \
    --shape VM.Standard.A1.Flex \
    --shape-config "{\"ocpus\":$ocpus,\"memoryInGBs\":$mem}" \
    --image-id "$IMAGE" \
    --subnet-id "$SUBNET" \
    --assign-public-ip true \
    --ssh-authorized-keys-file "$PUBKEY" \
    --boot-volume-size-in-gbs 50 2>&1)
  rc=$?
  echo "$out" >> "$LOG"
  if [ $rc -eq 0 ]; then
    ocid=$(echo "$out" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['id'])" 2>/dev/null)
    if [ -n "$ocid" ]; then LAUNCH_OCID="$ocid"; return 0; fi
    log "Launch returned success but no instance OCID parsed"
    return 2
  fi
  if echo "$out" | grep -qi "Out of capacity\|Out of host capacity"; then
    log "Out of capacity for ${ocpus}/${mem}"
    return 2
  fi
  if echo "$out" | grep -qi "TooManyRequests\|429"; then
    log "Rate limited (429), backing off 5 min"
    sleep 300
    return 2
  fi
  if echo "$out" | grep -qi "LimitExceeded\|NotAuthenticated\|Unauthorized\|InvalidParameter"; then
    fatal "launch error: $(echo "$out" | head -c 300)"
  fi
  log "Other launch error (will retry): $(echo "$out" | head -c 300)"
  return 2
}

resize_to() { # resize_to <ocid> <ocpus> <mem> ; loops until the resize succeeds
  local ocid="$1" ocpus="$2" mem="$3" out rc state
  while :; do
    state=$(get_state "$ocid")
    if [ "$state" != "STOPPED" ]; then
      log "Stopping instance for resize to ${ocpus}/${mem} (state: $state)..."
      "$OCI" compute instance action --instance-id "$ocid" --action STOP 2>>"$LOG" || log "WARN: stop call failed (may already be stopping)"
      wait_state "$ocid" STOPPED 30 || { log "WARN: stop timed out, will retry resize"; sleep "$RESIZE_SLEEP_SECS"; continue; }
    fi
    log "Resizing to ${ocpus} OCPU / ${mem} GB ..."
    out=$("$OCI" compute instance update --instance-id "$ocid" --shape-config "{\"ocpus\":$ocpus,\"memoryInGBs\":$mem}" 2>&1)
    rc=$?
    echo "$out" >> "$LOG"
    if [ $rc -eq 0 ]; then
      log "Resize accepted, starting instance..."
      "$OCI" compute instance action --instance-id "$ocid" --action START 2>>"$LOG"
      wait_state "$ocid" RUNNING 30 && return 0
      log "WARN: start timed out, will check state and retry"
      sleep "$RESIZE_SLEEP_SECS"
      continue
    fi
    if echo "$out" | grep -qi "Out of capacity\|Out of host capacity"; then
      log "Out of capacity for resize to ${ocpus}/${mem}; starting instance back up and retrying later"
      "$OCI" compute instance action --instance-id "$ocid" --action START 2>>"$LOG"
      wait_state "$ocid" RUNNING 30 || log "WARN: start-back timed out"
      sleep "$RESIZE_SLEEP_SECS"
      continue
    fi
    if echo "$out" | grep -qi "TooManyRequests\|429"; then
      log "Rate limited (429) on resize, backing off 5 min"
      "$OCI" compute instance action --instance-id "$ocid" --action START 2>>"$LOG"
      sleep 300
      continue
    fi
    if echo "$out" | grep -qi "LimitExceeded\|NotAuthenticated\|Unauthorized\|InvalidParameter"; then
      fatal "resize error: $(echo "$out" | head -c 300)"
    fi
    log "Other resize error (will retry): $(echo "$out" | head -c 300)"
    "$OCI" compute instance action --instance-id "$ocid" --action START 2>>"$LOG"
    sleep "$RESIZE_SLEEP_SECS"
  done
}

# ---- resume / adopt ----
if [ -f "$SUCCESS" ]; then
  log "success.json exists, already done; exiting"
  exit 0
fi

OCID=""; PHASE="grab"
if [ -f "$STAGE" ]; then
  OCID=$(python3 -c "import json; print(json.load(open('$STAGE')).get('instance_id',''))" 2>/dev/null)
  PHASE=$(python3 -c "import json; print(json.load(open('$STAGE')).get('phase','grab'))" 2>/dev/null)
  if [ -n "$OCID" ]; then
    state=$(get_state "$OCID")
    if [ -z "$state" ] || [ "$state" = "TERMINATED" ]; then
      log "Staged instance $OCID is gone (state: ${state:-unknown}), restarting from grab"
      OCID=""; PHASE="grab"
    else
      log "Resuming: instance $OCID at phase $PHASE (state: $state)"
    fi
  fi
fi

if [ -z "$OCID" ]; then
  # Adopt an existing jp-oci-a1 if one is already there (crash between
  # launch and stage-write), instead of creating a duplicate.
  OCID=$("$OCI" compute instance list --compartment-id "$T" --display-name "$INSTANCE_NAME" --all 2>>"$LOG" | python3 -c "import sys,json; d=json.load(sys.stdin).get('data',[]); c=[i for i in d if i.get('lifecycle-state') in ('RUNNING','STOPPED','STARTING','STOPPING')]; print(c[0]['id'] if c else '')" 2>/dev/null)
  if [ -n "$OCID" ]; then
    log "Adopting existing instance $OCID"
    PHASE="resize12"
    write_stage "$OCID" 1 1 "adopted-1-1"
  fi
fi

# ---- Phase 1: grab 2 OCPU / 12 GB directly ----
if [ "$PHASE" = "grab" ]; then
  n=0
  while :; do
    n=$((n+1)); log "--- grab round $n ---"
    LAUNCH_OCID=""
    try_launch 2 12
    rc=$?
    if [ $rc -eq 0 ]; then
      OCID="$LAUNCH_OCID"
      log "SUCCESS: grabbed 2/12 instance $OCID, waiting for RUNNING..."
      wait_state "$OCID" RUNNING 30 || log "WARN: RUNNING wait timed out, continuing anyway"
      write_stage "$OCID" 2 12 "grabbed-2-12"
      PHASE="install"
      break
    fi
    [ $rc -eq 1 ] && exit 1
    log "No capacity this round, sleeping ${SLEEP_SECS}s"
    sleep "$SLEEP_SECS"
  done
fi

# ---- Phase 2: resize an adopted 1/1 instance to 2 OCPU / 12 GB ----
if [ "$PHASE" = "resize12" ] || [ "$PHASE" = "adopted-1-1" ]; then
  log "--- Phase 2: resize to 2/12 ---"
  resize_to "$OCID" 2 12
  write_stage "$OCID" 2 12 "resized-2-12"
  PHASE="install"
fi

# ---- Phase 3: install + deliver ----
if [ "$PHASE" = "install" ] || [ "$PHASE" = "resized-2-12" ] || [ "$PHASE" = "grabbed-2-12" ]; then
  IP=$(get_ip "$OCID")
  log "--- Phase 3: final 2/12 instance $OCID, public IP: $IP ---"
  printf '{"instance_id":"%s","ocpus":2,"memory_gb":12,"public_ip":"%s"}\n' "$OCID" "$IP" > "$SUCCESS"
  cp "$SUCCESS" "$RETRY_DIR/success.json"
  # Optional: if SSH must go through an HTTP proxy, set PROXY_CONNECT_PY to
  # a ProxyCommand helper script. Wrappers are generated only then.
  INSTALL_PATH="$PATH"
  if [ -n "$PROXY_CONNECT_PY" ] && [ -f "$PROXY_CONNECT_PY" ]; then
    mkdir -p "$DIR/bin"
    cat > "$DIR/bin/ssh" <<SSHEOF
#!/bin/bash
exec /usr/bin/ssh -o ProxyCommand="python3 $PROXY_CONNECT_PY %h %p" "\$@"
SSHEOF
    cat > "$DIR/bin/scp" <<SSHEOF
#!/bin/bash
exec /usr/bin/scp -o ProxyCommand="python3 $PROXY_CONNECT_PY %h %p" "\$@"
SSHEOF
    chmod +x "$DIR/bin/ssh" "$DIR/bin/scp"
    INSTALL_PATH="$DIR/bin:$PATH"
  fi
  if [ -n "$IP" ] && [ "$IP" != "null" ] && [ -x "$RETRY_DIR/install.sh" ]; then
    log "Running install.sh (best effort) ..."
    PATH="$INSTALL_PATH" "$RETRY_DIR/install.sh" "$IP" "$OCID" 2>&1 | tee -a "$LOG" || log "WARN: install.sh failed (SSH from service often blocked); delivery-watch will report so install can be done from main session"
  else
    log "WARN: no public IP or install.sh missing, skipping install"
  fi
  if [ -f "$RETRY_DIR/links.txt" ]; then
    if [ -n "$NOTIFY_EMAIL" ]; then
      {
        echo "Subject: Oracle A1 2核12G 已抢到并扩容完成"
        echo "To: $NOTIFY_EMAIL"
        echo ""
        echo "Oracle Always Free A1 实例已就绪（2 OCPU / 12 GB，东京）。"
        echo "实例：$OCID"
        echo "公网 IP：$IP"
        echo ""
        cat "$RETRY_DIR/links.txt"
      } > "$EMAIL_NOTE"
      log "Email note written to $EMAIL_NOTE (watchdog sends it with links)"
    else
      log "NOTIFY_EMAIL not set, skipping email note"
    fi
  else
    log "WARN: links.txt not present, install did not complete; success.json is written, watchdog will report"
  fi
  log "Done. success.json written."
  exit 0
fi

log "ERROR: unknown phase $PHASE"
exit 1
