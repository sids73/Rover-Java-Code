#!/usr/bin/env bash
#
# k8s-restore-control-plane.sh: rebuild the control-plane node (persis) on a
# fresh Ubuntu machine from a backup folder, keeping the cluster's identity, so
# iris and alexis reconnect by themselves with no rejoin.
#
# Usage:
#   scripts/k8s-restore-control-plane.sh <backup-dir> [--dry-run] [--yes]
#
#   <backup-dir>  a folder such as ~/k8s-backups/etcd-snapshot-20261212-085342
#                 containing: etcd-snapshot.db, etc-kubernetes.tgz,
#                 kubeadm-cluster-config.yaml, kubelet-config.yaml,
#                 containerd-config.toml and SHA256SUMS
#   --dry-run     run every read-only check, then print each change it would
#                 make instead of making it
#   --yes         don't ask for confirmation
#
# The new machine must already have:
#   * Ubuntu with network access to the internet (apt, pkgs.k8s.io, registry.k8s.io)
#   * hostname "persis" and IP 10.8.20.179 (the workers and the API server
#     certificate both use that address)
#   * SSH key login for you and passwordless sudo
#
# What it does, always in this order:
#   1. Pre-flight checks (stops before changing anything if one fails): backup
#      checksums and contents, matching versions, SSH + sudo, hostname and IP,
#      and that the target is NOT a running control plane (it refuses to touch
#      a machine with static pod manifests, etcd data or something on :6443).
#   2. Host setup: swap off, kernel modules, sysctls, containerd with the
#      backed-up config, and kubeadm/kubelet/kubectl at the backup's exact
#      Kubernetes version (held).
#   3. Copy the backup to /var/backups/restored-<backup-name> (root only).
#   4. Restore /etc/kubernetes/pki (cluster CA, etcd CA, front-proxy CA, SA key).
#   5. Restore etcd data from the snapshot with etcdutl (run from the same etcd
#      image the cluster used), bumping the revision so watches start clean.
#   6. kubeadm init with the backed-up cluster and kubelet config, reusing the
#      restored certs and etcd data. CoreDNS and kube-proxy are not re-created:
#      they already exist in the restored state.
#   7. Wait for the API, all nodes and all pods, then report.
#
# If it fails partway: on the NEW machine only, run
#   sudo kubeadm reset -f && sudo rm -rf /var/lib/etcd /etc/kubernetes/pki
# and then run the script again.
#
# Not restored (not in the backup): files in local-path volumes that lived on
# persis's disk. The script lists those volumes at the end.
#
# Every run is logged to ~/.k8s-upgrade-logs/.

set -Eeuo pipefail

### ---- Cluster configuration ----------------------------------------------

NODE_NAME="persis"
NODE_IP="10.8.20.179"
HOST="persis.ishi.wired.home"
WORKERS="iris alexis"
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10"
CRI_SOCKET="unix:///run/containerd/containerd.sock"
API_TIMEOUT=600       # seconds to wait for the API server after kubeadm init
HEALTH_TIMEOUT=900    # seconds to wait for nodes and pods afterwards

REQUIRED_FILES="etcd-snapshot.db etc-kubernetes.tgz kubeadm-cluster-config.yaml kubelet-config.yaml containerd-config.toml SHA256SUMS"
REQUIRED_PKI="ca.crt ca.key sa.key sa.pub front-proxy-ca.crt front-proxy-ca.key etcd/ca.crt etcd/ca.key"

### ---- Arguments -----------------------------------------------------------

usage() { sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; }

BACKUP=""; DRY_RUN=0; ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --yes)     ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    -*)        echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    *)         [ -z "$BACKUP" ] || { usage >&2; exit 2; }; BACKUP="$arg" ;;
  esac
done
[ -n "$BACKUP" ] || { usage >&2; exit 2; }
[ -d "$BACKUP" ] || { echo "No such folder: $BACKUP" >&2; exit 2; }
BACKUP="$(cd "$BACKUP" && pwd)"
BACKUP_NAME="$(basename "$BACKUP")"
STAGE="/var/backups/restored-$BACKUP_NAME"     # on the new machine

TS="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="$HOME/.k8s-upgrade-logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/restore-$TS$([ "$DRY_RUN" = 1 ] && echo -dry-run).log"
exec > >(tee -a "$LOG") 2>&1

### ---- Helpers -------------------------------------------------------------

STEP="pre-flight checks"
CHANGED=0     # set once the new machine has been modified
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
step() { STEP="$*"; printf '\n==== %s ====\n' "$*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

run() { if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }

# Read-only remote command (always runs, even in dry-run).
rsh() {
  # shellcheck disable=SC2086
  ssh $SSH_OPTS "$HOST" "$1"
}

# Remote script (stdin) that changes something, run as root.
remote() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] on $HOST as root:"; sed 's/^/    | /'
  else
    CHANGED=1
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$HOST" 'sudo bash -Eeuo pipefail -s'
  fi
}

# upload <local-file> <remote-path>: copy a file to the new machine, root-only.
upload() {
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] copy $1 -> $HOST:$2 (mode 600)"; return; fi
  CHANGED=1
  # shellcheck disable=SC2086
  ssh $SSH_OPTS "$HOST" "sudo bash -c 'umask 077; cat > \"$2\"'" <"$1"
}

on_exit() {
  local rc=$?
  [ "$rc" -eq 0 ] && return
  echo
  echo "!!!! FAILED (exit $rc) during: $STEP"
  if [ "$CHANGED" = 1 ]; then
    echo "The new machine was partly set up. To start over, on the NEW machine ($HOST) only, run:"
    echo "    sudo kubeadm reset -f && sudo rm -rf /var/lib/etcd /etc/kubernetes/pki"
    echo "then run this script again."
  else
    echo "Nothing on $HOST was changed."
  fi
  echo "Log: $LOG"
}
trap on_exit EXIT

# Exact Debian version of package $1 for K8S_VER, from the repo index.
pkg_version() {
  python3 - "$1" "$K8S_VER" "$PKG_INDEX" <<'PY'
import sys
pkg, target, path = sys.argv[1:4]
found, cur = set(), {}
for line in open(path, encoding="utf-8").read().split("\n") + [""]:
    if not line.strip():
        if cur.get("Package") == pkg and cur.get("Version", "").split("-")[0] == target:
            found.add(cur["Version"])
        cur = {}
    elif ":" in line and not line.startswith((" ", "\t")):
        k, v = line.split(":", 1)
        cur[k] = v.strip()
if len(found) != 1:
    sys.exit("expected exactly one %s build of %s in the repo, found: %s" % (pkg, target, sorted(found) or "none"))
print(found.pop())
PY
}

unhealthy_pods() {
  kubectl get pods -A -o json | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    md, st = p["metadata"], p["status"]
    phase = st.get("phase")
    owner = (md.get("ownerReferences") or [{}])[0].get("kind")
    if phase == "Succeeded" or md.get("deletionTimestamp"):
        continue
    if phase == "Failed" and owner == "Job":
        continue
    cs = st.get("containerStatuses") or []
    if phase != "Running" or not cs or not all(c.get("ready") for c in cs):
        print("  %s/%s (%s)" % (md["namespace"], md["name"], phase))
'
}

### ---- Pre-flight ----------------------------------------------------------

preflight() {
  step "Pre-flight checks"
  local t f out cfg_ver

  for t in ssh kubectl curl python3 shasum tar; do
    command -v "$t" >/dev/null || die "missing tool: $t"
  done

  for f in $REQUIRED_FILES; do
    [ -s "$BACKUP/$f" ] || die "backup is missing $f"
  done
  (cd "$BACKUP" && shasum -a 256 -c SHA256SUMS >/dev/null) || die "backup checksums don't match SHA256SUMS; the backup is damaged"
  log "Backup $BACKUP: all files present, checksums OK"

  for f in $REQUIRED_PKI; do
    tar -tzf "$BACKUP/etc-kubernetes.tgz" "kubernetes/pki/$f" >/dev/null 2>&1 || die "etc-kubernetes.tgz has no pki/$f"
  done
  log "Cluster CA, etcd CA, front-proxy CA and service-account keys present"

  K8S_VER="$(tar -xzOf "$BACKUP/etc-kubernetes.tgz" kubernetes/manifests/kube-apiserver.yaml | sed -n 's#.*image: .*kube-apiserver:v\([0-9.]*\).*#\1#p')"
  ETCD_IMAGE="$(tar -xzOf "$BACKUP/etc-kubernetes.tgz" kubernetes/manifests/etcd.yaml | sed -n 's#.*image: \(.*etcd:.*\)#\1#p' | tr -d ' ')"
  [ -n "$K8S_VER" ] && [ -n "$ETCD_IMAGE" ] || die "could not read the Kubernetes or etcd version from the backed-up manifests"
  cfg_ver="$(sed -n 's/^kubernetesVersion: v//p' "$BACKUP/kubeadm-cluster-config.yaml")"
  [ "$cfg_ver" = "$K8S_VER" ] || die "kubeadm-cluster-config.yaml says v$cfg_ver but the manifests say v$K8S_VER"
  K8S_MM="${K8S_VER%.*}"
  log "Backup is Kubernetes v$K8S_VER, etcd image $ETCD_IMAGE"

  PKG_INDEX="$(mktemp)"
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MM}/deb/Packages" -o "$PKG_INDEX" \
    || die "could not download the v${K8S_MM} package index"
  KUBEADM_VER="$(pkg_version kubeadm)"
  KUBELET_VER="$(pkg_version kubelet)"
  KUBECTL_VER="$(pkg_version kubectl)"
  rm -f "$PKG_INDEX"
  log "Packages: kubeadm=$KUBEADM_VER kubelet=$KUBELET_VER kubectl=$KUBECTL_VER"

  out="$(rsh 'sudo -n true && hostname' 2>&1)" || die "SSH or passwordless sudo failed on $HOST: $out"
  [ "$(echo "$out" | tr '[:upper:]' '[:lower:]')" = "$NODE_NAME" ] || die "$HOST reports hostname '$out'; set it to '$NODE_NAME' first"
  rsh "ip -4 -o addr show | grep -qw '$NODE_IP'" || die "$HOST does not have IP $NODE_IP; the workers and the API certificate need that address"
  rsh 'command -v apt-get >/dev/null' || die "$HOST is not an apt-based (Ubuntu/Debian) system"
  log "$HOST: SSH + sudo OK, hostname $NODE_NAME, IP $NODE_IP"

  # Refuse to touch a machine that is (or was) running a control plane.
  out="$(rsh 'sudo bash -c "
    p=\"\"
    [ -n \"\$(ls -A /etc/kubernetes/manifests 2>/dev/null)\" ] && p=\"\$p /etc/kubernetes/manifests is not empty;\"
    [ -n \"\$(ls -A /var/lib/etcd 2>/dev/null)\" ]             && p=\"\$p /var/lib/etcd is not empty;\"
    ss -ltnH \"sport = :6443\" 2>/dev/null | grep -q . && p=\"\$p something is listening on :6443;\"
    ss -ltnH \"sport = :2379\" 2>/dev/null | grep -q . && p=\"\$p something is listening on :2379;\"
    echo \"\$p\""')"
  [ -z "$out" ] || die "$HOST does not look like a fresh machine:$out refusing to overwrite a control plane"
  log "$HOST is not running a control plane"
}

print_plan() {
  step "Plan"
  echo "  Target:    $HOST ($NODE_NAME, $NODE_IP)"
  echo "  Restore:   Kubernetes v$K8S_VER from $BACKUP"
  echo "  Snapshot:  $(cd "$BACKUP" && ls -l etcd-snapshot.db | awk '{print $5}') bytes, file dated $(stat -f '%Sm' "$BACKUP/etcd-snapshot.db" 2>/dev/null || stat -c '%y' "$BACKUP/etcd-snapshot.db")"
  echo "             Anything changed in the cluster after that moment is lost."
  echo "  Staged at: $HOST:$STAGE (root only; contains the cluster's private keys)"
  echo "  Log:       $LOG"
}

confirm() {
  [ "$DRY_RUN" = 1 ] && { echo; echo "DRY RUN: nothing below is executed."; return; }
  [ "$ASSUME_YES" = 1 ] && return
  local ans
  echo
  read -r -p "Type '$NODE_NAME' to rebuild the control plane on $HOST: " ans </dev/tty
  [ "$ans" = "$NODE_NAME" ] || die "aborted by user"
}

### ---- Restore steps -------------------------------------------------------

prepare_host() {
  step "Host setup: swap, kernel, containerd"
  remote <<'EOF'
swapoff -a
sed -i -E '/^[^#].*\sswap\s/ s/^/##/' /etc/fstab
printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
modprobe overlay
modprobe br_netfilter
cat > /etc/sysctl.d/k8s.conf <<'SYSCTL'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
SYSCTL
sysctl --system >/dev/null
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get install -y -q ca-certificates curl gpg containerd >/dev/null
mkdir -p /etc/containerd
EOF
  upload "$BACKUP/containerd-config.toml" /etc/containerd/config.toml
  remote <<'EOF'
chmod 644 /etc/containerd/config.toml
systemctl enable containerd >/dev/null 2>&1
systemctl restart containerd
systemctl is-active --quiet containerd
echo "  containerd $(dpkg-query -W -f='${Version}' containerd) running with the backed-up config"
EOF

  step "Host setup: Kubernetes v$K8S_VER packages"
  remote <<EOF
mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MM}/deb/Release.key" | gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MM}/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get install -y -q --allow-change-held-packages -o Dpkg::Options::=--force-confold kubeadm=${KUBEADM_VER} kubelet=${KUBELET_VER} kubectl=${KUBECTL_VER} >/dev/null
apt-mark hold kubeadm kubelet kubectl >/dev/null
systemctl enable kubelet >/dev/null 2>&1
dpkg-query -W -f='  \${Package} \${Version}\n' kubeadm kubelet kubectl
EOF
}

stage_backup() {
  step "Copy backup to $HOST:$STAGE"
  remote <<EOF
mkdir -p "$STAGE"
chmod 700 "$STAGE"
EOF
  local f
  for f in $REQUIRED_FILES; do upload "$BACKUP/$f" "$STAGE/$f"; done
  remote <<EOF
cd "$STAGE"
sha256sum -c SHA256SUMS
EOF
}

restore_pki() {
  step "Restore /etc/kubernetes/pki"
  remote <<EOF
mkdir -p /etc/kubernetes
tar -C /etc -xzf "$STAGE/etc-kubernetes.tgz" kubernetes/pki
chown -R root:root /etc/kubernetes/pki
find /etc/kubernetes/pki -name '*.key' -exec chmod 600 {} +
echo "  restored \$(find /etc/kubernetes/pki -type f | wc -l) files"
EOF
}

restore_etcd() {
  step "Restore etcd data from the snapshot"
  remote <<EOF
rmdir /var/lib/etcd 2>/dev/null || true
test ! -e /var/lib/etcd
ctr -n k8s.io images pull -q "$ETCD_IMAGE" >/dev/null
ctr -n k8s.io run --rm \
  --mount "type=bind,src=$STAGE,dst=/restore,options=rbind:ro" \
  --mount "type=bind,src=/var/lib,dst=/host-var-lib,options=rbind:rw" \
  "$ETCD_IMAGE" "etcd-restore-$TS" \
  etcdutl snapshot restore /restore/etcd-snapshot.db \
    --name "$NODE_NAME" \
    --initial-cluster "$NODE_NAME=https://$NODE_IP:2380" \
    --initial-advertise-peer-urls "https://$NODE_IP:2380" \
    --data-dir /host-var-lib/etcd \
    --bump-revision 1000000000 \
    --mark-compacted
chmod 700 /var/lib/etcd
echo "  etcd data restored to /var/lib/etcd (\$(du -sh /var/lib/etcd | cut -f1))"
EOF
}

kubeadm_init() {
  step "kubeadm init (reusing restored certs and etcd data)"
  remote <<EOF
cfg="$STAGE/kubeadm-init.yaml"
{
  cat <<'INIT'
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: $NODE_IP
  bindPort: 6443
nodeRegistration:
  name: $NODE_NAME
  criSocket: $CRI_SOCKET
  taints:
  - key: node-role.kubernetes.io/control-plane
    effect: NoSchedule
INIT
  echo "---"
  cat "$STAGE/kubeadm-cluster-config.yaml"
  echo
  echo "---"
  cat "$STAGE/kubelet-config.yaml"
} > "\$cfg"
chmod 600 "\$cfg"
kubeadm config validate --config "\$cfg"
kubeadm config images pull --config "\$cfg" 2>&1 | tail -2
initlog="$STAGE/kubeadm-init.log"
if ! kubeadm init --config "\$cfg" \
    --skip-phases=addon/coredns,addon/kube-proxy \
    --ignore-preflight-errors=DirAvailable--var-lib-etcd >"\$initlog" 2>&1; then
  tail -40 "\$initlog"
  echo "kubeadm init failed; full output in $HOST:\$initlog" >&2
  exit 1
fi
grep -E 'Using existing|initialized successfully' "\$initlog" | sed 's/^/  /'
test -f /etc/kubernetes/admin.conf
KUBECONFIG=/etc/kubernetes/admin.conf kubectl get --raw /readyz >/dev/null
echo "  API server is up"
EOF
}

wait_cluster() {
  step "Wait for the cluster"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] wait for the API from this machine, then $NODE_NAME $WORKERS Ready, then all pods Running and Ready"
    return
  fi
  local end n bad
  end=$(( $(date +%s) + API_TIMEOUT ))
  until kubectl get --raw /readyz >/dev/null 2>&1; do
    [ "$(date +%s)" -ge "$end" ] && die "the API server is not reachable from this machine after ${API_TIMEOUT}s (is your kubeconfig pointing at $NODE_IP?)"
    sleep 5
  done
  log "API server reachable from this machine with your existing kubeconfig"

  end=$(( $(date +%s) + HEALTH_TIMEOUT ))
  for n in $NODE_NAME $WORKERS; do
    until kubectl get node "$n" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -qx True; do
      [ "$(date +%s)" -ge "$end" ] && die "node $n is not Ready after ${HEALTH_TIMEOUT}s"
      sleep 10
    done
    log "$n is Ready"
  done
  while :; do
    bad="$(unhealthy_pods)"
    if [ -z "$bad" ]; then log "All pods are Running and Ready"; break; fi
    if [ "$(date +%s)" -ge "$end" ]; then echo "$bad"; die "pods still not healthy after ${HEALTH_TIMEOUT}s"; fi
    sleep 15
  done
}

report() {
  step "Result"
  if [ "$DRY_RUN" = 1 ]; then log "Dry run finished: nothing was changed."; log "Log: $LOG"; return; fi
  kubectl get nodes -o wide
  echo
  echo "Local-path volumes that lived on $NODE_NAME's disk (objects restored, FILES NOT restored):"
  kubectl get pv -o json | python3 -c '
import json, sys
node = sys.argv[1]
rows = [p for p in json.load(sys.stdin)["items"] if node in json.dumps(p["spec"].get("nodeAffinity", {}))]
for p in rows:
    c = p["spec"].get("claimRef") or {}
    print("  %s/%s (%s)" % (c.get("namespace"), c.get("name"), p["metadata"]["name"]))
if not rows:
    print("  none")
' "$NODE_NAME"
  echo
  log "Control plane restored on $HOST from $BACKUP_NAME."
  log "The backup copy on $HOST is at $STAGE (root only). Take a fresh snapshot soon."
  log "Log: $LOG"
}

### ---- Main ----------------------------------------------------------------

preflight
print_plan
confirm
prepare_host
stage_backup
restore_pki
restore_etcd
kubeadm_init
wait_cluster
report
