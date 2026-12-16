#!/usr/bin/env bash
set -euo pipefail

log() { echo "[node-runtime] $1"; }
err_exit() { echo "[node-runtime] ERROR: $1"; exit 1; }

if [[ "$UID" -ne 0 ]]; then
  err_exit "Must be run as root"
fi

K8S_MINOR="${K8S_VERSION%.*}"
ARCH="amd64"
YQ_VERSION="v4.55.1"

log "Starting node setup"

log "Disabling swap"
sed -i '/^[^#].*\s\+swap\s\+sw\s\+/ s/^/# /' /etc/fstab

log "Loading kernel modules"
cat > /etc/modules-load.d/k8s.conf <<EOF
overlay
br_netfilter
EOF

log "Applying sysctl settings"
cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF

log "Updating OS packages"
apt update
apt dist-upgrade -y
apt autoremove -y

log "Installing base packages"
apt install -y \
  ca-certificates \
  curl \
  gpg \
  nfs-common \
  open-iscsi \
  lsscsi \
  sg3-utils \
  multipath-tools \
  scsitools

log "Write multipath config"
cat >/etc/multipath.conf <<EOF
defaults {
  user_friendly_names yes
  find_multipaths yes
}
EOF

log "Creating required directories"
mkdir -p /etc/kubernetes/pki/
mkdir -p /etc/containerd/
mkdir -p /opt/cni/bin/
mkdir -p /etc/apt/keyrings/
mkdir -p /var/lib/etcd/

log "Installing CNI plugins (v${CNI_VERSION})"
curl -fsSL "https://github.com/containernetworking/plugins/releases/download/v${CNI_VERSION}/cni-plugins-linux-${ARCH}-v${CNI_VERSION}.tgz" \
  | tar -C /opt/cni/bin -xz

log "Installing yq (${YQ_VERSION})"
curl -fsSL -o /usr/local/bin/yq \
  "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${ARCH}"
chmod 0755 /usr/local/bin/yq

log "Installing containerd"
apt install -y containerd

log "Configuring containerd"
mkdir -p /etc/containerd

cat > /etc/containerd/config.toml <<EOF
version = 3
[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options]
  SystemdCgroup = true
EOF

systemctl enable containerd

log "Installing Kubernetes packages"

# These commands change based on k8s version
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key" \
  | gpg --dearmor -o /etc/apt/keyrings/kubernetes.gpg

cat > /etc/apt/sources.list.d/kubernetes.list <<EOF
deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] \
https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /
EOF

apt update
apt install -y kubeadm=${K8S_VERSION}* kubelet=${K8S_VERSION}* kubectl=${K8S_VERSION}*
apt-mark hold kubelet kubeadm kubectl

log "Installing node bootstrap unit"
cat > /etc/systemd/system/node-bootstrap.service <<'EOF'
[Unit]
Description=Node bootstrap (kubeadm init/join)
# cloud-init sets the hostname. Ordering after cloud-final cycles (cloud-final is
# itself After multi-user.target), so use cloud-init's documented ordering.
After=network-online.target cloud-init.target multi-user.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/root/node-bootstrap.sh
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/node-bootstrap.service
systemctl daemon-reload
# enable only, do not start, requires data passed at runtime
systemctl enable node-bootstrap.service

# File-based kubeadm discovery. Placeholders are substituted by node-bootstrap
# at first boot (server/token from SMBIOS, CA from the cluster-info ConfigMap),
# so no cluster credential or CA is baked into the image.
log "Writing kubeadm discovery kubeconfig"
cat > /root/kubeadm-discovery.conf <<'EOF'
apiVersion: v1
kind: Config
clusters:
- cluster:
    certificate-authority-data: REPLACED_AT_RUNTIME
    server: REPLACED_AT_RUNTIME
  name: kubernetes
contexts:
- context:
    cluster: kubernetes
    user: tls-bootstrap-token-user
  name: tls-bootstrap-token-user@kubernetes
current-context: tls-bootstrap-token-user@kubernetes
users:
- name: tls-bootstrap-token-user
  user:
    token: REPLACED_AT_RUNTIME
EOF
chmod 0600 /root/kubeadm-discovery.conf

log "Enable services"
systemctl enable multipathd
systemctl enable open-iscsi
