#!/usr/bin/env bash

set -euo pipefail

readonly NETWORK_ENV=/etc/openvpn-scaleway/network.env
readonly NETPLAN_FILE=/etc/netplan/99-openvpn-private-nic.yaml
readonly TAG=openvpn-pn-route-guard

log() { printf '%s: %s\n' "$TAG" "$*" >&2; }

die() {
  printf '%s: FATAL: %s\n' "$TAG" "$*" >&2
  exit 1
}

if [[ ! -r $NETWORK_ENV ]]; then
  die "$NETWORK_ENV is missing or unreadable"
fi

. "$NETWORK_ENV"

: "${PUBLIC_IP:?PUBLIC_IP is not set in /etc/openvpn-scaleway/network.env}"
: "${PRIVATE_IP:?PRIVATE_IP is not set in /etc/openvpn-scaleway/network.env}"
: "${PRIVATE_PREFIX_LEN:?PRIVATE_PREFIX_LEN is not set in /etc/openvpn-scaleway/network.env}"
: "${NIC_WAIT_SECONDS:?NIC_WAIT_SECONDS is not set in /etc/openvpn-scaleway/network.env}"

if [[ ! $PRIVATE_PREFIX_LEN =~ ^[0-9]{1,2}$ ]]; then
  die "PRIVATE_PREFIX_LEN '$PRIVATE_PREFIX_LEN' is not a prefix length"
fi

if [[ ! $NIC_WAIT_SECONDS =~ ^[0-9]+$ ]]; then
  die "NIC_WAIT_SECONDS '$NIC_WAIT_SECONDS' is not a number of seconds"
fi

for binary in ip netplan awk; do
  if ! command -v "$binary" >/dev/null; then
    die "$binary is not installed"
  fi
done

deadline_at() { echo $(($(date +%s) + $1)); }

expired() { (($(date +%s) >= $1)); }

interface_with_address() {
  ip -o -4 addr show scope global |
    awk -v want="$1" '{ split($4, parts, "/"); if (parts[1] == want) { print $2; exit } }'
}

interface_has_address() {
  ip -o -4 addr show dev "$1" |
    awk -v want="$2/$3" '{ if ($4 == want) { found = 1 } } END { exit found ? 0 : 1 }'
}

physical_interfaces() {
  local path
  for path in /sys/class/net/*; do
    if [[ -e ${path}/device ]]; then
      basename "$path"
    fi
  done
}

default_route_interface() {
  ip -4 route show default |
    awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

has_default_route_on() {
  [[ -n $(ip -4 route show default dev "$1") ]]
}

public_interface=""
deadline=$(deadline_at "$NIC_WAIT_SECONDS")
while :; do
  public_interface=$(interface_with_address "$PUBLIC_IP")
  if [[ -n $public_interface ]]; then
    break
  fi
  if expired "$deadline"; then
    die "no interface carries the public address $PUBLIC_IP after ${NIC_WAIT_SECONDS}s"
  fi
  sleep 2
done
log "public interface is $public_interface carrying $PUBLIC_IP"

private_interface=""
deadline=$(deadline_at "$NIC_WAIT_SECONDS")
while :; do
  private_interface=$(interface_with_address "$PRIVATE_IP")
  if [[ -n $private_interface ]]; then
    break
  fi

  candidates=()
  while read -r candidate; do
    if [[ $candidate != "$public_interface" ]]; then
      candidates+=("$candidate")
    fi
  done < <(physical_interfaces)

  if ((${#candidates[@]} > 1)); then
    die "expected exactly one non-public physical interface, found: ${candidates[*]}"
  fi

  if ((${#candidates[@]} == 1)); then
    private_interface=${candidates[0]}
    break
  fi

  if expired "$deadline"; then
    die "the private NIC never appeared after ${NIC_WAIT_SECONDS}s"
  fi
  sleep 2
done
log "private interface is $private_interface, pinning it to ${PRIVATE_IP}/${PRIVATE_PREFIX_LEN}"

desired_netplan=$(
  cat <<EOF
network:
  version: 2
  ethernets:
    ${private_interface}:
      dhcp4: false
      dhcp6: false
      accept-ra: false
      addresses:
        - ${PRIVATE_IP}/${PRIVATE_PREFIX_LEN}
EOF
)

current_netplan=""
if [[ -f $NETPLAN_FILE ]]; then
  current_netplan=$(cat "$NETPLAN_FILE")
fi

if [[ $current_netplan != "$desired_netplan" ]]; then
  log "writing $NETPLAN_FILE and reapplying netplan"
  umask 077
  printf '%s\n' "$desired_netplan" >"${NETPLAN_FILE}.new"
  mv -f "${NETPLAN_FILE}.new" "$NETPLAN_FILE"
  if ! netplan apply; then
    die "netplan apply failed"
  fi
fi

deadline=$(deadline_at "$NIC_WAIT_SECONDS")
while [[ $(default_route_interface) != "$public_interface" ]]; do
  if expired "$deadline"; then
    die "the default route did not settle on $public_interface after ${NIC_WAIT_SECONDS}s"
  fi
  sleep 2
done

for _ in {1..8}; do
  if ! has_default_route_on "$private_interface"; then
    break
  fi
  if ! ip -4 route del default dev "$private_interface"; then
    die "could not remove a default route learned on $private_interface"
  fi
  log "removed a default route learned on $private_interface"
done

if has_default_route_on "$private_interface"; then
  die "$private_interface still holds a default route"
fi

if ! interface_has_address "$private_interface" "$PRIVATE_IP" "$PRIVATE_PREFIX_LEN"; then
  die "$private_interface does not carry ${PRIVATE_IP}/${PRIVATE_PREFIX_LEN}"
fi

if [[ $(default_route_interface) != "$public_interface" ]]; then
  die "the default route is not on $public_interface"
fi

log "default route pinned to $public_interface and $private_interface carries no routes of its own"
