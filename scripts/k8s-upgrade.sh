#!/usr/bin/env bash
#
# k8s-upgrade.sh: upgrade the kubeadm cluster (persis, iris, alexis) to one
# Kubernetes version, the same way it was done by hand on 2026-12-12.
#
# Usage:
#   scripts/k8s-upgrade.sh <version> [--dry-run] [--yes] [--no-rebalance]
#
#   <version>       target version, e.g. 1.37.5 or 1.38.0 (a leading "v" is fine)
#   --dry-run       run every read-only check, then print each change it would
#                   make instead of making it
#   --yes           don't ask for confirmation
#   --no-rebalance  skip the rolling restarts that spread pods back out at the end
#
# What it does, always in this order:
#   1. Pre-flight checks (stops before changing anything if one fails):
#      kubectl access, node list matches the config below, all nodes Ready,
#      every pod healthy, a valid upgrade path (no downgrade, at most one minor
#      version), exactly one package build of the target version in the
#      pkgs.k8s.io repo, SSH + passwordless sudo on each node, and no
#      unmanaged pod that a drain would delete for good.
#   2. Control plane (persis): etcd snapshot + /etc/kubernetes backup,
#      kubeadm -> plan -> apply, refresh the admin cert in your local
#      kubeconfig, then drain -> kubelet/kubectl -> uncordon.
#   3. Workers, one at a time (iris, then alexis): kubeadm -> `kubeadm upgrade
#      node` -> drain -> kubelet/kubectl -> uncordon -> wait for all pods Ready.
#   4. Rolling-restart a fixed list of Deployments to spread pods out again.
#   5. Final report.
#
# Package versions are pinned exactly (e.g. kubeadm=1.37.5-1.1) and held again
# afterwards. A minor-version upgrade switches each node's apt source to the
# matching pkgs.k8s.io/core:/stable:/v1.XX repo (keeping a backup of the file).
#
# Re-running is safe: a node already on the target version is skipped, so after
# a failure you fix the cause and run the same command again.
#
# Every run is logged to ~/.k8s-upgrade-logs/.

set -Eeuo pipefail

### ---- Cluster configuration ----------------------------------------------

DOMAIN="ishi.wired.home"
CONTROL_PLANE="persis"
WORKERS="iris alexis"            # upgraded in this order, one at a time
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10"
DRAIN_TIMEOUT=300                # seconds allowed for each drain
NODE_TIMEOUT=300                 # seconds to wait for a node to be Ready on the new version
HEALTH_TIMEOUT=600               # seconds to wait for all pods Ready after each node
BACKUP_ROOT="/var/backups"       # on the control-plane node
KUBECONFIG_FILE="${KUBECONFIG:-$HOME/.kube/config}"

# Rolling-restarted at the end (all RollingUpdate, not on a traffic path).
# Not listed on purpose: ingress-nginx and the metallb controller (one replica,
# carry traffic), jupyter proxy (Recreate = outage), StatefulSets.
REBALANCE_DEPLOYMENTS="
k8s-jupyter/user-scheduler
kubernetes-dashboard/kubernetes-dashboard
kubernetes-dashboard/dashboard-metrics-scraper
kube-system/metrics-server
keycloak/keycloak-operator
local-path-storage/local-path-provisioner
"

# Label selector for the pods a node's drain evicts. Pods it doesn't match
# stay put through the kubelet restart.
drain_selector() {
  case "$1" in
    iris)   echo 'env!=prod' ;;              # skip bare pod default/clocky-service (no controller would recreate it)
    alexis) echo 'app!=postgres-standby' ;;  # handled by pinned_pods below
    *)      echo '' ;;
  esac
}

# "<namespace> <selector>" of pods tied to the node (local-path volume) whose
# PDB blocks eviction. They are deleted after the drain, which means a brief
# outage, and start again on the same node once it is uncordoned.
pinned_pods() {
  case "$1" in
    alexis) echo 'db-postgres-standby app=postgres-standby' ;;
    *)      echo '' ;;
  esac
}

### ---- Arguments -----------------------------------------------------------

usage() { sed -n '3,13p' "$0" | sed 's/^# \{0,1\}//'; }

TARGET=""; DRY_RUN=0; ASSUME_YES=0; REBALANCE=1
for arg in "$@"; do
  case "$arg" in
    --dry-run)      DRY_RUN=1 ;;
    --yes)          ASSUME_YES=1 ;;
    --no-rebalance) REBALANCE=0 ;;
    -h|--help)      usage; exit 0 ;;
    -*)             echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    *)              [ -z "$TARGET" ] || { usage >&2; exit 2; }; TARGET="${arg#v}" ;;
  esac
done
[ -n "$TARGET" ] || { usage >&2; exit 2; }
echo "$TARGET" | grep -Eq '^1\.[0-9]+\.[0-9]+$' || { echo "Version must look like 1.37.5, got '$TARGET'" >&2; exit 2; }
TARGET_MM="${TARGET%.*}"                 # e.g. 1.37
TARGET_MINOR="$(echo "$TARGET" | cut -d. -f2)"

TS="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="$HOME/.k8s-upgrade-logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/upgrade-$TARGET-$TS$([ "$DRY_RUN" = 1 ] && echo -dry-run).log"
exec > >(tee -a "$LOG") 2>&1

### ---- Helpers -------------------------------------------------------------

STEP="pre-flight checks"
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
step() { STEP="$*"; printf '\n==== %s ====\n' "$*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
fqdn() { echo "$1.$DOMAIN"; }

# Local command that changes something.
run() {
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi
}

# Read-only remote command (always runs, even in dry-run).
rsh() {
  # shellcheck disable=SC2086
  ssh $SSH_OPTS "$(fqdn "$1")" "$2"
}

# Remote script (stdin) that changes something, run as root.
remote() {
  local host="$1"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] on $host as root:"; sed 's/^/    | /'
  else
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$(fqdn "$host")" 'sudo bash -Eeuo pipefail -s'
  fi
}

on_exit() {
  local rc=$?
  [ "$rc" -eq 0 ] && return
  echo
  echo "!!!! FAILED (exit $rc) during: $STEP"
  local cordoned
  cordoned="$(kubectl get nodes -o jsonpath='{range .items[?(@.spec.unschedulable==true)]}{.metadata.name}{" "}{end}' 2>/dev/null || true)"
  [ -n "$cordoned" ] && echo "Cordoned nodes: $cordoned (kubectl uncordon <node> if you are not re-running)"
  echo "Fix the cause and run the same command again: nodes already on v$TARGET are skipped."
  echo "Log: $LOG"
}
trap on_exit EXIT

minor_of()      { echo "$1" | cut -d. -f2; }
ver_gt()        { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" = "$1" ]; }
node_kubelet()  { kubectl get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' | sed 's/^v//'; }
node_ready()    { kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' | grep -qx True; }
node_cordoned() { [ "$(kubectl get node "$1" -o jsonpath='{.spec.unschedulable}')" = "true" ]; }
apiserver_ver() { kubectl -n kube-system get pod "kube-apiserver-$CONTROL_PLANE" -o jsonpath='{.spec.containers[0].image}' | sed 's/.*:v//'; }

# Exact Debian version of package $1 for TARGET, read from the repo index.
# Exactly one build must exist, so every node installs the same bytes.
pkg_version() {
  python3 - "$1" "$TARGET" "$PKG_INDEX" <<'PY'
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

# Bare pods (no controller) on node $1 that its drain would delete for good.
unmanaged_drained_pods() {
  local n="$1" sel
  sel="$(drain_selector "$n")"
  if [ -n "$sel" ]; then
    kubectl get pods -A --field-selector "spec.nodeName=$n" -l "$sel" -o json
  else
    kubectl get pods -A --field-selector "spec.nodeName=$n" -o json
  fi | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("ownerReferences"):
        print("  %s/%s" % (p["metadata"]["namespace"], p["metadata"]["name"]))
'
}

wait_node() {
  local n="$1" i
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] wait for $n to be Ready on v$TARGET"; return; fi
  for i in $(seq 1 $((NODE_TIMEOUT / 5))); do
    if [ "$(node_kubelet "$n")" = "$TARGET" ] && node_ready "$n"; then
      log "$n is Ready on v$TARGET"; return
    fi
    sleep 5
  done
  die "$n was not Ready on v$TARGET after ${NODE_TIMEOUT}s"
}

wait_healthy() {
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] wait for every pod to be Running and Ready"; return; fi
  local end bad
  end=$(( $(date +%s) + HEALTH_TIMEOUT ))
  while :; do
    bad="$(unhealthy_pods)"
    if [ -z "$bad" ]; then log "All pods are Running and Ready"; return; fi
    if [ "$(date +%s)" -ge "$end" ]; then echo "$bad"; die "pods still not healthy after ${HEALTH_TIMEOUT}s"; fi
    sleep 10
  done
}

### ---- Upgrade steps -------------------------------------------------------

# Point apt at the target minor's repo, refresh it, and check apt can see the build.
ensure_repo() {
  remote "$1" <<EOF
f=/etc/apt/sources.list.d/kubernetes.list
if ! grep -q '/stable:/v${TARGET_MM}/deb/' "\$f"; then
  cp -a "\$f" "\$f.bak-$TS"
  sed -i -E 's#/stable:/v[0-9]+\.[0-9]+/deb/#/stable:/v${TARGET_MM}/deb/#' "\$f"
  echo "switched \$f to v${TARGET_MM} (old copy: \$f.bak-$TS)"
fi
apt-get update -q -o Dir::Etc::sourcelist="\$f" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 >/dev/null
apt-cache policy kubeadm | grep -qF ' ${KUBEADM_VER} ' || { echo "apt on \$(hostname) cannot see kubeadm ${KUBEADM_VER}" >&2; exit 1; }
EOF
}

# install_pkgs <host> <pkg=version>...: install exact versions, then hold them.
install_pkgs() {
  local h="$1"; shift
  remote "$h" <<EOF
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -q --allow-change-held-packages -o Dpkg::Options::=--force-confold $* >/dev/null
apt-mark hold kubeadm kubelet kubectl >/dev/null
dpkg-query -W -f='  \${Package} \${Version}\n' kubeadm kubelet kubectl
EOF
}

restart_kubelet() {
  remote "$1" <<'EOF'
systemctl daemon-reload
systemctl restart kubelet
sleep 5
systemctl is-active --quiet kubelet || { journalctl -u kubelet -n 40 --no-pager; exit 1; }
echo "  kubelet active"
EOF
}

drain_node() {
  local n="$1" sel pin ns psel
  sel="$(drain_selector "$n")"
  run kubectl cordon "$n"
  if [ -n "$sel" ]; then
    run kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s" --pod-selector="$sel"
  else
    run kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s"
  fi
  pin="$(pinned_pods "$n")"
  if [ -n "$pin" ]; then
    read -r ns psel <<<"$pin"
    log "Deleting node-pinned pods ($ns, $psel): brief outage until $n is back"
    run kubectl -n "$ns" delete pod -l "$psel" --field-selector "spec.nodeName=$n" --wait=true --timeout=180s
  fi
}

# Drain, upgrade kubelet + kubectl, restart, uncordon, wait for health.
upgrade_kubelet_on() {
  local n="$1"
  drain_node "$n"
  install_pkgs "$n" "kubelet=$KUBELET_VER" "kubectl=$KUBECTL_VER"
  restart_kubelet "$n"
  wait_node "$n"
  run kubectl uncordon "$n"
  wait_healthy
}

# Node already on the target version: just make sure an earlier failed run
# didn't leave it cordoned.
finish_skipped_node() {
  local n="$1"
  log "$n kubelet is already v$TARGET, skipping"
  if node_cordoned "$n"; then
    log "$n was left cordoned (probably by an earlier run), uncordoning"
    run kubectl uncordon "$n"
  fi
}

backup_control_plane() {
  local dir="$BACKUP_ROOT/k8s-upgrade-$TS" snap="/var/lib/etcd/snapshot-$TS.db"
  run kubectl -n kube-system exec "etcd-$CONTROL_PLANE" -- etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    snapshot save "$snap"
  remote "$CONTROL_PLANE" <<EOF
mkdir -p "$dir"
chmod 700 "$dir"
mv "$snap" "$dir/etcd-snapshot.db"
test -s "$dir/etcd-snapshot.db"
tar -C /etc -czf "$dir/etc-kubernetes.tgz" --exclude=kubernetes/tmp kubernetes
# Extra files so this folder also works with k8s-restore-control-plane.sh
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > "$dir/kubeadm-cluster-config.yaml"
kubectl -n kube-system get cm kubelet-config -o jsonpath='{.data.kubelet}' > "$dir/kubelet-config.yaml"
cp /etc/containerd/config.toml "$dir/containerd-config.toml"
cd "$dir"
chmod 600 ./*
sha256sum etcd-snapshot.db etc-kubernetes.tgz kubeadm-cluster-config.yaml kubelet-config.yaml containerd-config.toml > SHA256SUMS
du -sh "$dir"/*
EOF
  [ "$DRY_RUN" = 1 ] || BACKUP_DIR="$dir"
  log "Backup: $CONTROL_PLANE:$dir"
}

kubeadm_apply() {
  remote "$CONTROL_PLANE" <<EOF
out="\$(kubeadm upgrade plan "v$TARGET" 2>&1)" || { echo "\$out"; exit 1; }
echo "\$out" | sed -n '/^COMPONENT/,/^\$/p'
if echo "\$out" | awk '/MANUAL UPGRADE REQUIRED/ {t=1; next} t && \$NF=="yes" {f=1} END {exit !f}'; then
  echo "\$out" | tail -15
  echo "kubeadm says a component config needs a manual upgrade; stopping before apply." >&2
  exit 1
fi
kubeadm upgrade apply "v$TARGET" -y 2>&1 | tail -4
EOF
}

# Copy the renewed admin client cert/key into the local kubeconfig.
refresh_kubeconfig() {
  local user tmp cert key
  user="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.user}')"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] back up $KUBECONFIG_FILE, then copy the client cert/key of user '$user' from $CONTROL_PLANE:/etc/kubernetes/admin.conf"
    return
  fi
  tmp="$(mktemp)"; chmod 600 "$tmp"
  rsh "$CONTROL_PLANE" 'sudo cat /etc/kubernetes/admin.conf' >"$tmp"
  cert="$(kubectl --kubeconfig "$tmp" config view --raw -o jsonpath='{.users[0].user.client-certificate-data}')"
  key="$(kubectl --kubeconfig "$tmp" config view --raw -o jsonpath='{.users[0].user.client-key-data}')"
  rm -f "$tmp"
  [ -n "$cert" ] && [ -n "$key" ] || die "could not read the client cert/key from admin.conf"
  cp -p "$KUBECONFIG_FILE" "$KUBECONFIG_FILE.bak-$TS"
  kubectl config set "users.$user.client-certificate-data" "$cert" >/dev/null
  kubectl config set "users.$user.client-key-data" "$key" >/dev/null
  kubectl get --raw /readyz >/dev/null || die "the API server rejected the refreshed kubeconfig (old copy: $KUBECONFIG_FILE.bak-$TS)"
  log "Local kubeconfig refreshed (old copy: $KUBECONFIG_FILE.bak-$TS); admin cert now valid until $(echo "$cert" | base64 -d | openssl x509 -noout -enddate | cut -d= -f2)"
}

### ---- Pre-flight ----------------------------------------------------------

preflight() {
  step "Pre-flight checks"
  local t n bad actual expected cur v cert_data kc_minor
  for t in kubectl ssh curl python3 openssl; do
    command -v "$t" >/dev/null || die "missing tool: $t"
  done

  kubectl get --raw /readyz >/dev/null || die "kubectl cannot reach the cluster"
  log "kubectl context: $(kubectl config current-context)"

  expected="$(echo "$CONTROL_PLANE $WORKERS" | tr ' ' '\n' | sort | xargs)"
  actual="$(kubectl get nodes -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | sort | xargs)"
  [ "$actual" = "$expected" ] || die "cluster nodes ($actual) don't match the script's config ($expected)"
  for n in $actual; do node_ready "$n" || die "node $n is not Ready"; done
  log "Nodes: $actual (all Ready)"

  CUR_CP="$(apiserver_ver)"
  log "Control plane: v$CUR_CP; kubelets: $(for n in $actual; do printf '%s=v%s ' "$n" "$(node_kubelet "$n")"; done)"
  ver_gt "$CUR_CP" "$TARGET" && die "target v$TARGET is older than the control plane (v$CUR_CP); downgrades are not supported"
  [ $((TARGET_MINOR - $(minor_of "$CUR_CP"))) -le 1 ] || die "v$CUR_CP -> v$TARGET skips a minor version; upgrade one minor version at a time"
  for n in $actual; do
    v="$(node_kubelet "$n")"
    ver_gt "$v" "$TARGET" && die "$n kubelet v$v is newer than the target"
    [ $((TARGET_MINOR - $(minor_of "$v"))) -le 1 ] || die "$n kubelet v$v is more than one minor version behind v$TARGET"
  done

  ALL_DONE=1
  [ "$CUR_CP" = "$TARGET" ] || ALL_DONE=0
  for n in $actual; do [ "$(node_kubelet "$n")" = "$TARGET" ] || ALL_DONE=0; done
  if [ "$ALL_DONE" = 1 ]; then
    for n in $actual; do node_cordoned "$n" && ALL_DONE=0; done
  fi
  [ "$ALL_DONE" = 1 ] && { log "Everything is already on v$TARGET and schedulable. Nothing to do."; exit 0; }

  bad="$(unhealthy_pods)"
  [ -z "$bad" ] || { echo "$bad"; die "some pods are not healthy; fix them first so a failure can be told apart from what was already broken"; }
  log "All pods are Running and Ready"

  for n in $actual; do
    bad="$(unmanaged_drained_pods "$n")"
    [ -z "$bad" ] || { echo "$bad"; die "draining $n would delete these unmanaged pods for good; delete them or exclude them in drain_selector()"; }
  done
  log "No unmanaged pods in the way of a drain"

  PKG_INDEX="$(mktemp)"
  curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${TARGET_MM}/deb/Packages" -o "$PKG_INDEX" \
    || die "could not download the v${TARGET_MM} package index (does Kubernetes ${TARGET_MM} exist yet?)"
  KUBEADM_VER="$(pkg_version kubeadm)"
  KUBELET_VER="$(pkg_version kubelet)"
  KUBECTL_VER="$(pkg_version kubectl)"
  rm -f "$PKG_INDEX"
  log "Packages: kubeadm=$KUBEADM_VER kubelet=$KUBELET_VER kubectl=$KUBECTL_VER"

  for n in $actual; do
    cur="$(rsh "$n" 'sudo -n true && hostname' 2>&1)" || die "SSH or passwordless sudo failed on $(fqdn "$n"): $cur"
    [ "$(echo "$cur" | tr '[:upper:]' '[:lower:]')" = "$n" ] || die "$(fqdn "$n") reports hostname '$cur', expected '$n'"
    rsh "$n" 'test -f /etc/apt/sources.list.d/kubernetes.list' || die "$n has no /etc/apt/sources.list.d/kubernetes.list"
  done
  log "SSH + sudo OK on all nodes"

  cert_data="$(kubectl config view --raw --minify -o jsonpath='{.users[0].user.client-certificate-data}')"
  if [ -n "$cert_data" ] && ! echo "$cert_data" | base64 -d | openssl x509 -noout -checkend $((30 * 86400)) >/dev/null; then
    log "NOTE: your local admin cert expires within 30 days; it gets refreshed after the control-plane step"
  fi

  kc_minor="$(kubectl version --client -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["clientVersion"]["minor"].rstrip("+"))')"
  [ $((TARGET_MINOR - kc_minor)) -le 1 ] && [ $((kc_minor - TARGET_MINOR)) -le 1 ] \
    || log "WARNING: local kubectl is 1.$kc_minor; kubectl supports only one minor version of skew from v$TARGET. Upgrade it afterwards."
}

print_plan() {
  local n sel pin
  step "Plan"
  echo "  Target:   v$TARGET (packages $KUBEADM_VER)"
  echo "  Order:    $CONTROL_PLANE (control plane), then $WORKERS"
  echo "  Backup:   etcd snapshot + /etc/kubernetes -> $CONTROL_PLANE:$BACKUP_ROOT/k8s-upgrade-$TS"
  for n in $CONTROL_PLANE $WORKERS; do
    sel="$(drain_selector "$n")"; pin="$(pinned_pods "$n")"
    if [ -n "$sel" ]; then sel="only pods matching '$sel'"; else sel="all pods"; fi
    printf '  Drain %-7s %s%s\n' "$n:" "$sel" "${pin:+; then DELETE pinned pods ($pin): brief outage}"
  done
  [ "$REBALANCE" = 1 ] && echo "  Finally:  rolling-restart $(echo $REBALANCE_DEPLOYMENTS | wc -w | xargs) Deployments to rebalance pods"
  echo "  Log:      $LOG"
}

confirm() {
  [ "$DRY_RUN" = 1 ] && { echo; echo "DRY RUN: nothing below is executed."; return; }
  [ "$ASSUME_YES" = 1 ] && return
  local ans
  echo
  read -r -p "Type the target version ($TARGET) to start: " ans </dev/tty
  [ "$ans" = "$TARGET" ] || die "aborted by user"
}

### ---- Main ----------------------------------------------------------------

BACKUP_DIR=""
preflight
print_plan
confirm

step "Control plane: $CONTROL_PLANE"
if [ "$(apiserver_ver)" != "$TARGET" ]; then
  backup_control_plane
  ensure_repo "$CONTROL_PLANE"
  install_pkgs "$CONTROL_PLANE" "kubeadm=$KUBEADM_VER"
  kubeadm_apply
  refresh_kubeconfig
else
  log "Control-plane components are already v$TARGET, skipping kubeadm upgrade apply"
fi
if [ "$(node_kubelet "$CONTROL_PLANE")" != "$TARGET" ]; then
  ensure_repo "$CONTROL_PLANE"
  upgrade_kubelet_on "$CONTROL_PLANE"
else
  finish_skipped_node "$CONTROL_PLANE"
fi

for w in $WORKERS; do
  step "Worker: $w"
  if [ "$(node_kubelet "$w")" = "$TARGET" ]; then
    finish_skipped_node "$w"
    continue
  fi
  ensure_repo "$w"
  install_pkgs "$w" "kubeadm=$KUBEADM_VER"
  remote "$w" <<<'kubeadm upgrade node 2>&1 | tail -3'
  upgrade_kubelet_on "$w"
done

if [ "$REBALANCE" = 1 ]; then
  step "Rebalance"
  for t in $REBALANCE_DEPLOYMENTS; do
    ns="${t%%/*}"; d="${t#*/}"
    if ! kubectl -n "$ns" get deploy "$d" >/dev/null 2>&1; then log "skip $t (not found)"; continue; fi
    run kubectl -n "$ns" rollout restart "deploy/$d"
    run kubectl -n "$ns" rollout status "deploy/$d" --timeout=180s
  done
  wait_healthy
fi

step "Result"
kubectl get nodes -o wide
echo
log "API server: v$(apiserver_ver)"
echo "Pods per node:"
kubectl get pods -A -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c
[ -n "$BACKUP_DIR" ] && log "Backup kept at $CONTROL_PLANE:$BACKUP_DIR (delete it once you're happy)"
if [ "$DRY_RUN" = 1 ]; then log "Dry run finished: nothing was changed."; else log "Upgrade to v$TARGET finished."; fi
log "Log: $LOG"
