#!/usr/bin/env bash
# Upgrade ONE Talos worker node, with Longhorn-aware gates. For major/minor upgrades that
# tuppr does not handle. Run it once per node; it stops after verification.
#
#   scripts/upgrade-worker.sh [-n] [-y] <version> <node-name> <node-ip>
#   scripts/upgrade-worker.sh v1.15.0 lab-node-1 192.168.6.101
#
#   -n   dry run: run the read-only preflight, print the mutating commands instead of running them
#   -y   do not ask for confirmation
#
# Environment (all optional):
#   SCHEMATIC       factory.talos.dev schematic id. Default: read from the node's running
#                   "schematic" extension.
#   INSTALLER_BASE  default factory.talos.dev/metal-installer
#   LONGHORN_NS     default longhorn
#   LABEL           node label set to <version> after the upgrade, default lab.taku.ie/talos-version
#
# Needs: talosctl, kubectl, jq. Compatible with bash 3.2 (macOS).
set -euo pipefail

DRY=0
YES=0
while getopts "ny" opt; do
  case "$opt" in
    n) DRY=1 ;;
    y) YES=1 ;;
    *) echo "usage: $0 [-n] [-y] <version> <node-name> <node-ip>" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

if [ "$#" -ne 3 ]; then
  echo "usage: $0 [-n] [-y] <version> <node-name> <node-ip>" >&2
  exit 2
fi
VER=$1
NODE=$2
IP=$3

INSTALLER_BASE=${INSTALLER_BASE:-factory.talos.dev/metal-installer}
LONGHORN_NS=${LONGHORN_NS:-longhorn}
LABEL=${LABEL:-lab.taku.ie/talos-version}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# Print the command in a dry run, run it otherwise.
run() {
  if [ "$DRY" -eq 1 ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

# Names of attached Longhorn volumes that are not healthy (degraded/unknown).
unhealthy_volumes() {
  kubectl -n "$LONGHORN_NS" get volumes.longhorn.io -o json |
    jq -r '.items[] | select(.status.state == "attached" and .status.robustness != "healthy") | .metadata.name'
}

wait_volumes_healthy() {
  local bad
  while :; do
    bad=$(unhealthy_volumes)
    [ -z "$bad" ] && return 0
    echo "waiting for Longhorn volumes to become healthy: $(echo "$bad" | tr '\n' ' ')"
    sleep 30
  done
}

echo "== preflight: $NODE ($IP) -> $VER"
talosctl -n "$IP" version 2>/dev/null | grep -E 'Tag|SHA' || true
kubectl get node "$NODE" >/dev/null || die "no such node: $NODE"

SCHEMATIC=${SCHEMATIC:-}
if [ -z "$SCHEMATIC" ]; then
  SCHEMATIC=$(talosctl -n "$IP" get extensions 2>/dev/null | awk '$6 == "schematic" { print $7 }' | head -n 1)
fi
[ -n "$SCHEMATIC" ] || die "could not determine the schematic id; set SCHEMATIC"
IMAGE="$INSTALLER_BASE/$SCHEMATIC:$VER"
echo "installer image: $IMAGE"

BAD=$(unhealthy_volumes)
if [ -n "$BAD" ]; then
  echo "Longhorn volumes are not healthy, stopping:" >&2
  echo "$BAD" >&2
  exit 1
fi

if [ "$YES" -ne 1 ] && [ "$DRY" -ne 1 ]; then
  printf 'Upgrade %s to %s? [y/N] ' "$NODE" "$VER"
  read -r answer
  [ "$answer" = y ] || exit 1
fi

echo "== drain"
run kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=10m ||
  die "drain failed (Longhorn PodDisruptionBudget?). Fix the cause, do not force. Node is cordoned: kubectl uncordon $NODE"

echo "== upgrade (waits for the reboot and the post-check)"
run talosctl -n "$IP" upgrade --image "$IMAGE" --timeout 20m ||
  die "upgrade failed. Roll back with: talosctl -n $IP rollback ; then kubectl uncordon $NODE"

echo "== label and uncordon"
run kubectl label node "$NODE" "$LABEL=$VER" --overwrite
run kubectl uncordon "$NODE"

echo "== verify"
if [ "$DRY" -eq 1 ]; then
  echo "[dry-run] would verify version, ext-iscsid, dmesg, then wait for Longhorn volumes"
  exit 0
fi
talosctl -n "$IP" version 2>/dev/null | grep -E 'Tag|SHA' || true
talosctl -n "$IP" service ext-iscsid | grep -E 'STATE|EVENTS' | head -n 3 || true
talosctl -n "$IP" dmesg | grep -iE 'nvme|brcm-pcie|link down|unknown symbol|libcrypto' | tail -n 15 || true
kubectl get node "$NODE" -o wide
wait_volumes_healthy
kubectl -n "$LONGHORN_NS" get nodes.longhorn.io "$NODE"
echo "DONE: $NODE is on $VER. Soak and check it before running the next node."
