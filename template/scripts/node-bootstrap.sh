#!/usr/bin/env bash
set -euo pipefail

PERSIST_DISK="/dev/sdb"
MOUNT_POINT="/var/lib/k8s-state"
KUBEADM_CONFIG="/root/kubeadm-config.yaml"
KUBEADM_NODE_CONFIG="/root/kubeadm-node-config.yaml"
KUBEADM_PARSED_CONFIG="/root/kubeadm-config-parsed.yaml"
KUBEADM_MARKER="/root/node-kubeadm.done"
KUBECONFIG_ADMIN="/etc/kubernetes/admin.conf"
CONTROL_PLANE_TIMEOUT="${CONTROL_PLANE_TIMEOUT:-600}" # seconds

# Exported so yq's strenv() can read them
export CONTROL_PLANE_ENDPOINT BOOTSTRAP_TOKEN KUBEADM_ENDPOINT TOKEN_TTL CERTIFICATE_KEY CONTROL_PLANE_API

log() { echo "[node-bootstrap] $1"; }
err_exit() { echo "[node-bootstrap] ERROR: $1"; exit 1; }

kubectl_admin() {
  kubectl --kubeconfig="$KUBECONFIG_ADMIN" --request-timeout=5s "$@"
}

# Wait until the control plane API is reachable.
#   public — unauthenticated /readyz via curl (joining nodes have no admin.conf)
#   local  — kubectl with admin.conf (control-plane nodes after init/join)
wait_control_plane() {
  local mode="$1"
  local deadline=$((SECONDS + CONTROL_PLANE_TIMEOUT))
  if [[ "$mode" != "public" && "$mode" != "local" ]]; then
    err_exit "Invalid wait_control_plane mode '$mode' (expected: public or local)"
  fi
  log "Waiting for control plane to be reachable (timeout: ${CONTROL_PLANE_TIMEOUT}s)"
  until {
    if [[ "$mode" == "public" ]]; then
      curl -fsSk --connect-timeout 5 --max-time 15 \
        "https://${CONTROL_PLANE_ENDPOINT}:6443/readyz" >/dev/null
    else
      kubectl_admin get --raw=/readyz >/dev/null 2>&1
    fi
  }; do
    if (( SECONDS >= deadline )); then
      err_exit "Control plane not reachable after ${CONTROL_PLANE_TIMEOUT}s"
    fi
    sleep 5
  done
  log "Control plane is reachable"
}

ensure_fstab_entry() {
  local match="$1" entry="$2"
  if ! grep -qF "$match" /etc/fstab; then
    echo "$entry" >> /etc/fstab
  fi
}

ensure_mount() {
  findmnt -n "$1" >/dev/null || mount "$1"
}

# Control-plane nodes keep etcd and PKI on the data disk owned by the data VM
# (/dev/sdb) and bind-mount them into the standard paths. Safe to re-run.
setup_persistent_disk() {
  log "Control-plane node detected"

  if [[ ! -b "$PERSIST_DISK" ]]; then
    err_exit "Persistent disk $PERSIST_DISK not found (expected on control-plane nodes)"
  fi
  log "Persistent disk $PERSIST_DISK detected"

  local sigs fs_type disk_uuid
  # Only format a disk with no signatures at all. Never use mkfs -F: a probe
  # error must not be mistaken for "empty disk" (that would wipe etcd/PKI data).
  if ! sigs=$(wipefs -n "$PERSIST_DISK" 2>/dev/null); then
    err_exit "Failed to probe $PERSIST_DISK for existing signatures"
  fi
  if [[ -n "$sigs" ]]; then
    fs_type=$(blkid -o value -s TYPE "$PERSIST_DISK" 2>/dev/null || echo "non-ext4")
    log "$PERSIST_DISK already has a signature ($fs_type), skipping mkfs"
  else
    log "No filesystem signature on $PERSIST_DISK — formatting as ext4"
    mkfs.ext4 "$PERSIST_DISK"
  fi

  log "Creating mount points"
  mkdir -p "$MOUNT_POINT"
  if ! disk_uuid=$(blkid -o value -s UUID "$PERSIST_DISK" 2>/dev/null); then
    err_exit "Persistent disk $PERSIST_DISK has no ext4 UUID (existing signature is not a mountable ext4 filesystem)"
  fi
  ensure_fstab_entry "$disk_uuid" "UUID=$disk_uuid $MOUNT_POINT ext4 defaults 0 2"
  systemctl daemon-reload
  ensure_mount "$MOUNT_POINT"

  # Create subdirectories ON the disk (must happen after mount).
  mkdir -p "$MOUNT_POINT/etcd" "$MOUNT_POINT/pki"

  # requires-mounts-for makes systemd order each bind mount after (and require)
  # the state disk mount at boot, instead of relying on fstab order / mount -a.
  ensure_fstab_entry "/etc/kubernetes/pki" \
    "$MOUNT_POINT/pki /etc/kubernetes/pki none bind,x-systemd.requires-mounts-for=$MOUNT_POINT 0 0"
  ensure_fstab_entry "/var/lib/etcd" \
    "$MOUNT_POINT/etcd /var/lib/etcd none bind,x-systemd.requires-mounts-for=$MOUNT_POINT 0 0"
  systemctl daemon-reload
  ensure_mount /etc/kubernetes/pki
  ensure_mount /var/lib/etcd
}

if [[ "$UID" -ne 0 ]]; then
  err_exit "Must be run as root"
fi

if [[ -f /root/node-bootstrap.done ]]; then
  log "Bootstrap already completed (marker present), exiting"
  exit 0
fi

# SMBIOS fields (set by Terraform via the Proxmox provider):
#   product_name  = node role: primary-control | control | worker
#   product_family = "<endpoint> <mode> <bootstrap-token> <token-ttl> <certificate-key>"
#     endpoint: IP or hostname (first control-plane IP in single mode)
#     mode:     high-availability | single
#     token:    kubeadm bootstrap token (abcdef.0123456789abcdef)
#     ttl:      minutes or hours, or 0 (never expires)
#     cert-key: hex-encoded 32-byte key for sharing control-plane certs (HA only)
ROLE=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
FAMILY=$(cat /sys/class/dmi/id/product_family 2>/dev/null)
read -r CONTROL_PLANE_ENDPOINT CLUSTER_MODE BOOTSTRAP_TOKEN TOKEN_TTL CERTIFICATE_KEY <<< "$FAMILY"
TOKEN_TTL="${TOKEN_TTL:-0}"
CERTIFICATE_KEY="${CERTIFICATE_KEY:-}"

case "$ROLE" in
  primary-control | control | worker) ;;
  *) err_exit "Unknown node role '$ROLE'" ;;
esac

if [[ -z "$BOOTSTRAP_TOKEN" ]]; then
  err_exit "Bootstrap token missing from SMBIOS product_family"
fi

if [[ "$TOKEN_TTL" != "0" ]] && ! [[ "$TOKEN_TTL" =~ ^[0-9]+[mh]$ ]]; then
  err_exit "Invalid bootstrap token TTL '$TOKEN_TTL' (expected e.g. 30m, 24h or 0)"
fi

if [[ -n "$CERTIFICATE_KEY" ]] && ! [[ "$CERTIFICATE_KEY" =~ ^[0-9a-f]{64}$ ]]; then
  err_exit "Invalid certificate key in SMBIOS product_family (expected 64 lowercase hex characters)"
fi

log "SMBIOS — role: $ROLE, endpoint: $CONTROL_PLANE_ENDPOINT, mode: $CLUSTER_MODE, token-ttl: $TOKEN_TTL"

if [[ "$ROLE" != "primary-control" && -z "$CONTROL_PLANE_ENDPOINT" ]]; then
  err_exit "Control plane endpoint missing from SMBIOS product_family"
fi

case "$CLUSTER_MODE" in
  high-availability)
    if [[ -z "$CONTROL_PLANE_ENDPOINT" ]]; then
      err_exit "Control plane endpoint required for high-availability mode"
    fi
    if [[ -z "$CERTIFICATE_KEY" ]]; then
      err_exit "Certificate key missing from SMBIOS product_family (required for high-availability)"
    fi
    log "HA mode — writing control plane endpoint to kubeadm config"
    KUBEADM_ENDPOINT="$CONTROL_PLANE_ENDPOINT"
    ;;
  single)
    log "Single mode — clearing controlPlaneEndpoint"
    KUBEADM_ENDPOINT=""
    ;;
  *)
    err_exit "Invalid cluster mode '$CLUSTER_MODE' (expected: high-availability or single)"
    ;;
esac

# Control-plane nodes need the persistent disk mounted before deciding whether
# this primary should initialize a new cluster or join an existing one.
if [[ "$ROLE" == "primary-control" || "$ROLE" == "control" ]]; then
  setup_persistent_disk
fi

# Decide how the primary-control node bootstraps:
#   - single mode: always kubeadm init (reuses retained etcd/PKI on replacements)
#   - HA + reachable control plane: join the existing cluster
#   - HA + retained state but unreachable endpoint: wait, never re-init over
#     existing cluster state
#   - HA + no retained state and unreachable endpoint: initialize a new cluster
PRIMARY_ACTION="init"
if [[ "$ROLE" == "primary-control" && "$CLUSTER_MODE" == "high-availability" ]]; then
  PRIMARY_HAS_LOCAL_STATE="false"
  if [[ -f /etc/kubernetes/pki/ca.crt || -d /var/lib/etcd/member ]]; then
    PRIMARY_HAS_LOCAL_STATE="true"
  fi
  if curl -fsSk --connect-timeout 5 --max-time 15 \
    "https://${CONTROL_PLANE_ENDPOINT}:6443/readyz" >/dev/null 2>&1; then
    log "Existing control plane reachable — primary will join the existing cluster"
    PRIMARY_ACTION="join"
  elif [[ "$PRIMARY_HAS_LOCAL_STATE" == "true" ]]; then
    log "Retained control-plane data found; waiting for control plane before joining"
    wait_control_plane public
    PRIMARY_ACTION="join"
  else
    log "Control plane endpoint unreachable and no retained data — primary will initialize a new cluster"
    PRIMARY_ACTION="init"
  fi
fi

# Generate the role-specific kubeadm config (InitConfiguration or
# JoinConfiguration) dynamically. Overwritten on every rerun.
if [[ "$ROLE" == "primary-control" && "$PRIMARY_ACTION" == "init" ]]; then
  yq -n '
    {"apiVersion": "kubeadm.k8s.io/v1beta4",
     "kind": "InitConfiguration",
     "bootstrapTokens": [{"token": strenv(BOOTSTRAP_TOKEN), "ttl": strenv(TOKEN_TTL)}]}
  ' > "$KUBEADM_NODE_CONFIG"
  if [[ "$CLUSTER_MODE" == "high-availability" ]]; then
    yq -i '.certificateKey = strenv(CERTIFICATE_KEY)' "$KUBEADM_NODE_CONFIG"
  fi
else
  CONTROL_PLANE_API="${CONTROL_PLANE_ENDPOINT}:6443"
  yq -n '
    {"apiVersion": "kubeadm.k8s.io/v1beta4",
     "kind": "JoinConfiguration",
     "discovery": {
       "bootstrapToken": {
         "token": strenv(BOOTSTRAP_TOKEN),
         "apiServerEndpoint": strenv(CONTROL_PLANE_API),
         "unsafeSkipCAVerification": true
       }
     }}
  ' > "$KUBEADM_NODE_CONFIG"
  if [[ "$ROLE" == "control" || "$ROLE" == "primary-control" ]]; then
    # A replacement node with retained PKI can join without downloading certs
    # (no certificate key, so no dependency on the 2h kubeadm-certs Secret).
    if [[ -f /etc/kubernetes/pki/ca.crt ]]; then
      yq -i '.controlPlane = {}' "$KUBEADM_NODE_CONFIG"
    else
      yq -i '.controlPlane.certificateKey = strenv(CERTIFICATE_KEY)' "$KUBEADM_NODE_CONFIG"
    fi
  fi
fi
chmod 0600 "$KUBEADM_NODE_CONFIG"

# Merge the baked base config with the generated node config into a fresh file
# used by kubeadm. The base file stays unmodified.
cp "$KUBEADM_CONFIG" "$KUBEADM_PARSED_CONFIG"
yq -i '
  with(select(.kind == "ClusterConfiguration");
    .controlPlaneEndpoint = strenv(KUBEADM_ENDPOINT))
' "$KUBEADM_PARSED_CONFIG"
{
  printf '\n---\n'
  cat "$KUBEADM_NODE_CONFIG"
} >> "$KUBEADM_PARSED_CONFIG"
chmod 0600 "$KUBEADM_PARSED_CONFIG"

case "$ROLE" in
  primary-control)
    # KUBEADM_MARKER is written after this block, so a later failure (e.g. the
    # agent install) retries without re-running kubeadm.
    if [[ -f "$KUBEADM_MARKER" ]]; then
      log "kubeadm already completed (marker present) — skipping init/join"
    else
      # kubeadm-config proves the API is reachable; CoreDNS and kube-proxy are
      # the last things init applies.
      if kubectl_admin -n kube-system get cm kubeadm-config >/dev/null 2>&1 &&
        kubectl_admin -n kube-system get deploy coredns >/dev/null 2>&1 &&
        kubectl_admin -n kube-system get ds kube-proxy >/dev/null 2>&1; then
        log "Cluster already initialized — skipping kubeadm init/join"
      elif [[ "$PRIMARY_ACTION" == "join" ]]; then
        log "Primary control-plane node — joining existing cluster (bootstrap token discovery)"
        kubeadm join --config "$KUBEADM_PARSED_CONFIG" --ignore-preflight-errors=all
      else
        log "Primary control-plane node — running kubeadm init"
        if [[ "$CLUSTER_MODE" == "high-availability" ]]; then
          kubeadm init --config "$KUBEADM_PARSED_CONFIG" --ignore-preflight-errors=all --skip-token-print \
            --upload-certs --skip-certificate-key-print
        else
          kubeadm init --config "$KUBEADM_PARSED_CONFIG" --ignore-preflight-errors=all --skip-token-print --skip-certificate-key-print
        fi
      fi

      # Refresh the certificate Secret after init/join so secondary control-plane
      # replacements have a fresh 2h window (and key rotations take effect).
      if [[ "$CLUSTER_MODE" == "high-availability" ]]; then
        log "Refreshing kubeadm-certs Secret"
        kubeadm init phase upload-certs --upload-certs --certificate-key "$CERTIFICATE_KEY" --skip-certificate-key-print
      fi
    fi
    ;;
  control)
    if [[ -f "$KUBEADM_MARKER" ]]; then
      log "kubeadm already completed (marker present) — skipping init/join"
    # kubelet.conf is written by kubeadm join at the end of a successful join.
    elif [[ -f /etc/kubernetes/kubelet.conf ]]; then
      log "Node already joined (kubelet.conf present) — skipping join"
    else
      wait_control_plane public
      log "Secondary control-plane node — joining cluster (bootstrap token discovery)"
      kubeadm join --config "$KUBEADM_PARSED_CONFIG" --ignore-preflight-errors=all
    fi
    ;;
  worker)
    if [[ -f "$KUBEADM_MARKER" ]]; then
      log "kubeadm already completed (marker present) — skipping join"
    elif [[ -f /etc/kubernetes/kubelet.conf ]]; then
      log "Node already joined (kubelet.conf present) — skipping join"
    else
      wait_control_plane public
      log "Worker node — joining cluster (bootstrap token discovery)"
      kubeadm join --config "$KUBEADM_PARSED_CONFIG"
    fi
    ;;
esac

# Only reached when init/join exited 0 (set -e aborts otherwise), or when the
# node was already marked/joined.
touch "$KUBEADM_MARKER"

# Gate the agent (and therefore Terraform's readiness signal) on a reachable
# control plane. On failure the retry skips init/join thanks to the marker.
if [[ "$ROLE" != "worker" ]]; then
  wait_control_plane local
fi

log "Installing qemu-guest-agent"
apt install -y qemu-guest-agent
systemctl enable qemu-guest-agent > /dev/null 2>&1
systemctl start qemu-guest-agent

log "Bootstrap complete"
touch /root/node-bootstrap.done
