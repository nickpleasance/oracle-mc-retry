#!/usr/bin/env bash
# GitHub Actions version of ~/mc_retry.sh: same launch attempts and same mc-vcn tags,
# but runs on GitHub's servers so it doesn't depend on Cloud Shell or your laptop.
set -u
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
C="$OCI_TENANCY"
END=$(( $(date +%s) + ${RUN_MINUTES:-285} * 60 ))
log(){ echo "$(date -u '+%F %T') $*"; }

VCN=$(oci network vcn list -c "$C" --display-name mc-vcn --lifecycle-state AVAILABLE --query 'data[0].id' --raw-output 2>/tmp/err)
if [ -z "$VCN" ] || [ "$VCN" = "null" ]; then
  # Show why, with any Oracle IDs blanked out so nothing identifying lands in the public log
  WHY=$(grep -o '"code": "[^"]*"\|"status": [0-9]*' /tmp/err | tr '\n' ' ')
  [ -n "$WHY" ] || WHY=$(grep -v '^\s*$' /tmp/err | tail -n 2 | sed -E 's/ocid1\.[A-Za-z0-9._-]+/<id>/g; s/[0-9a-f]{2}(:[0-9a-f]{2}){15}/<fingerprint>/g' | cut -c1-200)
  log "ERROR: could not read network mc-vcn. Oracle said: $WHY"; exit 1
fi
SUB=$(oci network subnet list -c "$C" --vcn-id "$VCN" --display-name mc-subnet --query 'data[0].id' --raw-output 2>/dev/null)
IMG=$(oci compute image list -c "$C" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape VM.Standard.A1.Flex --sort-by TIMECREATED --query 'data[0].id' --raw-output 2>/dev/null)
ADS=$(oci iam availability-domain list -c "$C" --query 'data[0:2].name' --raw-output 2>/dev/null | tr -d '[]", ' | grep .)
if [ -z "$SUB" ] || [ "$SUB" = "null" ] || [ -z "$IMG" ] || [ "$IMG" = "null" ] || [ -z "$ADS" ]; then
  log "ERROR: could not look up the subnet, image or availability domains"; exit 1
fi
log "Network ready."

# Carry the attempt count on from the last run
n=$(oci network vcn get --vcn-id "$VCN" --query 'data."freeform-tags".attempts' --raw-output 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac

beat(){ oci network vcn update --vcn-id "$VCN" --force --freeform-tags "{\"heartbeat\":\"$(date -u +%FT%TZ)\",\"attempts\":\"$n\",\"status\":\"$1\"}" >/dev/null 2>&1; }

while [ "$(date +%s)" -lt "$END" ]; do
  EXIST=$(oci compute instance list -c "$C" --display-name minecraft --query "data[?\"lifecycle-state\"!='TERMINATED'].id | [0]" --raw-output 2>/dev/null)
  if [ -n "$EXIST" ] && [ "$EXIST" != "null" ]; then log "SUCCESS - the minecraft instance exists"; beat SUCCESS; exit 0; fi
  n=$((n+1))
  for AD in $ADS; do
    for S in "2 12" "1 6"; do
      set -- $S
      if OUT=$(oci compute instance launch --no-retry -c "$C" --availability-domain "$AD" --shape VM.Standard.A1.Flex \
          --shape-config "{\"ocpus\":$1,\"memoryInGBs\":$2}" --image-id "$IMG" --subnet-id "$SUB" \
          --assign-public-ip true --display-name minecraft --ssh-authorized-keys-file "$HOME/mc_key.pub" 2>&1 >/dev/null); then
        log "SUCCESS - created with $1 OCPU / $2 GB"; beat SUCCESS; exit 0
      fi
      # Log only Oracle's error code (e.g. InternalError = out of capacity), never IDs
      log "AD-${AD##*-}, $1 OCPU: $(echo "$OUT" | grep -o '"code": "[^"]*"' | head -1 | cut -d'"' -f4)"
      sleep 30   # Oracle rejects launches sent too close together (TooManyRequests)
    done
  done
  log "Attempt $n: no capacity yet, retrying in 5 min"
  beat RUNNING
  sleep 300
done
log "Run time limit reached; the next scheduled run carries on."
