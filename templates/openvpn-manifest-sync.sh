#!/usr/bin/env bash

set -euo pipefail

readonly MANIFEST_ENV=/etc/openvpn-scaleway/manifest.env
readonly S3_ENV=/etc/openvpn-scaleway/s3.env
readonly MGMT_SETTLE_SECONDS=2
readonly TAG=openvpn-manifest-sync
readonly CN_PATTERN='^[a-z0-9][a-z0-9._-]{2,62}$'
readonly DOWNLOAD_ATTEMPTS=3

mode=lenient
case "${1:-}" in
  --strict) mode=strict ;;
  --lenient | "") mode=lenient ;;
  *)
    printf '%s: usage: %s [--strict|--lenient]\n' "$TAG" "$0" >&2
    exit 2
    ;;
esac
readonly mode

log() { printf '%s: %s\n' "$TAG" "$*" >&2; }

die() {
  printf '%s: FAILED: %s\n' "$TAG" "$*" >&2
  exit 1
}

for path in "$MANIFEST_ENV" "$S3_ENV"; do
  if [[ ! -r $path ]]; then
    die "$path is missing or unreadable"
  fi
done

. "$MANIFEST_ENV"

: "${BUCKET_NAME:?BUCKET_NAME is not set in /etc/openvpn-scaleway/manifest.env}"
: "${MANIFEST_KEY:?MANIFEST_KEY is not set in /etc/openvpn-scaleway/manifest.env}"
: "${S3_ENDPOINT:?S3_ENDPOINT is not set in /etc/openvpn-scaleway/manifest.env}"
: "${CCD_ROOT:?CCD_ROOT is not set in /etc/openvpn-scaleway/manifest.env}"
: "${CCD_LINK:?CCD_LINK is not set in /etc/openvpn-scaleway/manifest.env}"
: "${MGMT_SOCKET:?MGMT_SOCKET is not set in /etc/openvpn-scaleway/manifest.env}"
: "${STATE_DIR:?STATE_DIR is not set in /etc/openvpn-scaleway/manifest.env}"

set -a
. "$S3_ENV"
set +a

: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is not set in /etc/openvpn-scaleway/s3.env}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is not set in /etc/openvpn-scaleway/s3.env}"
: "${AWS_DEFAULT_REGION:?AWS_DEFAULT_REGION is not set in /etc/openvpn-scaleway/s3.env}"

export AWS_EC2_METADATA_DISABLED=true
export AWS_PAGER=""

for binary in python3 flock; do
  if ! command -v "$binary" >/dev/null; then
    die "$binary is not installed"
  fi
done

mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"

if [[ ${MANIFEST_SYNC_LOCKED:-} != 1 ]]; then
  export MANIFEST_SYNC_LOCKED=1
  exec flock --exclusive --timeout 120 "$STATE_DIR/lock" "$0" "--$mode"
fi

workdir=$(mktemp --directory "$STATE_DIR/work.XXXXXXXX")

cleanup() {
  local status=$?
  rm -rf -- "$workdir"
  if ((status != 0)); then
    printf '%s: run failed with exit status %d; the previously synchronised authorization set is left in place\n' \
      "$TAG" "$status" >&2
  fi
}
trap cleanup EXIT

download="$workdir/clients.txt"
downloaded=0
for attempt in $(seq 1 "$DOWNLOAD_ATTEMPTS"); do
  if python3 - "$S3_ENDPOINT" "$BUCKET_NAME" "$MANIFEST_KEY" "$download" <<'PY'
import sys

import boto3
from botocore.config import Config

endpoint, bucket, key, destination = sys.argv[1:5]
boto3.client(
    "s3",
    endpoint_url=endpoint,
    config=Config(signature_version="s3v4", retries={"max_attempts": 1}),
).download_file(bucket, key, destination)
PY
  then
    downloaded=1
    break
  fi
  log "attempt $attempt of $DOWNLOAD_ATTEMPTS to download s3://$BUCKET_NAME/$MANIFEST_KEY failed"
  sleep 3
done

if ((downloaded != 1)); then
  die "could not download s3://$BUCKET_NAME/$MANIFEST_KEY after $DOWNLOAD_ATTEMPTS attempts"
fi

common_names=()
line_number=0
while IFS= read -r raw || [[ -n $raw ]]; do
  line_number=$((line_number + 1))
  line=${raw%$'\r'}
  if [[ -z $line ]]; then
    continue
  fi
  if [[ ! $line =~ $CN_PATTERN ]]; then
    die "line $line_number of the manifest is not a safe common name: '$line'"
  fi
  for existing in ${common_names[@]+"${common_names[@]}"}; do
    if [[ $existing == "$line" ]]; then
      die "line $line_number of the manifest repeats the common name '$line'"
    fi
  done
  common_names+=("$line")
done <"$download"

staging="$CCD_ROOT/ccd.$(date -u +%Y%m%dT%H%M%SZ).$$"
mkdir -p "$staging"
chmod 0755 "$staging"
for common_name in ${common_names[@]+"${common_names[@]}"}; do
  : >"$staging/$common_name"
  chmod 0644 "$staging/$common_name"
done

pending="$CCD_ROOT/.ccd.pending.$$"
ln -sfn "$staging" "$pending"
mv -Tf "$pending" "$CCD_LINK"
log "authorized ${#common_names[@]} client common name(s) from s3://$BUCKET_NAME/$MANIFEST_KEY"

kept=0
while read -r stale; do
  if [[ $stale == "$(basename "$staging")" ]]; then
    continue
  fi
  kept=$((kept + 1))
  if ((kept > 2)); then
    rm -rf -- "${CCD_ROOT:?}/${stale:?}"
  fi
done < <(find "$CCD_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'ccd.*' -printf '%f\n' | sort -r)

if [[ -S $MGMT_SOCKET ]]; then
  if ! command -v socat >/dev/null; then
    die "socat is not installed, so revoked clients cannot be disconnected"
  fi

  mgmt_command() {
    { printf '%s\n' "$1"
      sleep "$MGMT_SETTLE_SECONDS"
      printf 'quit\n'
    } | socat -t "$MGMT_SETTLE_SECONDS" -T 15 - "UNIX-CONNECT:$MGMT_SOCKET" 2>/dev/null
  }

  if ! mgmt_status=$(mgmt_command 'status 2'); then
    log "management socket $MGMT_SOCKET refused a connection, so no session was checked for revocation"
    mgmt_status=""
  fi

  connected=$(printf '%s\n' "$mgmt_status" |
    awk -F, '$1 == "CLIENT_LIST" && $2 != "Common Name" { print $2 }' | sort -u)

  while read -r active; do
    if [[ -z $active ]]; then
      continue
    fi
    authorized=0
    for common_name in ${common_names[@]+"${common_names[@]}"}; do
      if [[ $common_name == "$active" ]]; then
        authorized=1
        break
      fi
    done
    if ((authorized == 0)); then
      log "disconnecting revoked client '$active'"
      if ! kill_result=$(mgmt_command "kill $active") ||
        ! printf '%s\n' "$kill_result" | grep -q '^SUCCESS'; then
        log "could not disconnect revoked client '$active' through $MGMT_SOCKET"
      fi
    fi
  done <<<"$connected"
else
  log "management socket $MGMT_SOCKET is absent, so no session was checked for revocation"
fi

if [[ $mode == strict ]]; then
  if [[ ! -L $CCD_LINK ]]; then
    die "$CCD_LINK is not the expected symlink after a strict synchronisation"
  fi
  if [[ ! -d $CCD_LINK/ ]]; then
    die "$CCD_LINK does not resolve to a directory after a strict synchronisation"
  fi
fi

log "synchronisation complete in $mode mode"
