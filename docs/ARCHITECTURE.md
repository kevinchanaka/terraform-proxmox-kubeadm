# Architecture and Logical Flow

This document maps the main moving parts of the repo: how an image is built, how
Terraform creates VMs and data disks, and what `node-bootstrap.sh` does on first boot.
See `docs/DESIGN.md` for the bootstrap credential design trade-offs and
`docs/ISSUES.md` for known gaps.

## 1. High-level lifecycle

```mermaid
flowchart TD
  subgraph BUILD["1. Packer image build"]
    B1["Base cloud image template<br/>create-vm-template.sh (e.g. VMID 900)"]
    B2["packer build<br/>template/template.pkr.hcl"]
    B3["build.sh<br/>install containerd, kubeadm/kubelet/kubectl,<br/>CNI plugins, CSI prerequisites"]
    B4["config/kubeadm-config.yaml<br/>ClusterConfiguration + Kubelet + KubeProxy"]
    B5["Golden template (e.g. VMID 910)<br/>node-bootstrap.service enabled, not started<br/>base /root/node-bootstrap/kubeadm-config.yaml"]
    B1 --> B2
    B2 --> B3
    B3 --> B5
    B4 --> B2
  end

  subgraph TF["2. Terraform provisioning"]
    T1["config/terraform.tfvars + .env<br/>TF_VAR_bootstrap_token / TF_VAR_certificate_key"]
    T2["module.control_plane_data<br/>data VM, never started<br/>owns one disk per CP node"]
    T3["module.control_plane_primary<br/>VM role=primary-control"]
    T4["module.control_plane for_each<br/>VMs role=control"]
    T5["module.worker for_each<br/>VMs role=worker"]
    T1 --> T2
    T1 --> T3
    T1 --> T4
    T1 --> T5
    T2 -->|"scsi disks via path_in_datastore"| T3
    T2 -->|"scsi disks via path_in_datastore"| T4
    B5 -->|"full clone"| T3
    B5 -->|"full clone"| T4
    B5 -->|"full clone"| T5
    T3 -->|"depends_on"| T4
    T3 -->|"depends_on"| T5
    T4 -->|"depends_on"| T5
  end

  subgraph GUEST["3. Guest first boot"]
    G1["node-bootstrap.service<br/>systemd oneshot"]
    G2["node-bootstrap.sh<br/>read SMBIOS, mount state disk,<br/>generate kubeadm configs"]
    G3["kubeadm init / join --config parsed"]
    G4["install + start qemu-guest-agent last"]
    G1 --> G2
    G2 --> G3
    G3 --> G4
  end

  T3 --> G1
  T4 --> G1
  T5 --> G1
  G4 --> READY["Terraform marks VM ready when guest agent responds<br/>get-kubeconfig.sh reads admin.conf via qm guest exec"]
```

## 2. Terraform ownership and the data VM

The data VM is a disk container only: it is never started, and each control-plane VM
attaches one of its disks via `path_in_datastore`. This keeps etcd/PKI storage alive
when a control-plane VM is destroyed and recreated.

```mermaid
flowchart LR
  TV["config/terraform.tfvars"]
  ENV[".env: TF_VAR_bootstrap_token,<br/>TF_VAR_certificate_key"]
  MAIN["infra/main.tf"]
  DV["module.control_plane_data<br/>VM 110, started=false, on_boot=false"]
  D0["disks[0]"]
  DN["disks[i]"]
  PRI["module.control_plane_primary<br/>primary-control VM"]
  SEC["module.control_plane[cp-n]<br/>secondary control-plane VMs"]
  WRK["module.worker[worker-n]<br/>worker VMs"]
  SMBIOS["SMBIOS product_name + product_family<br/>role, endpoint, mode, token, ttl, cert-key"]

  TV --> MAIN
  ENV --> MAIN
  MAIN --> DV
  DV --> D0
  DV --> DN
  MAIN --> PRI
  MAIN --> SEC
  MAIN --> WRK
  D0 -->|"path_in_datastore (scsi1)"| PRI
  DN -->|"path_in_datastore (scsi1)"| SEC
  PRI -->|"depends_on"| SEC
  PRI -->|"depends_on"| WRK
  SEC -->|"depends_on"| WRK
  MAIN --> SMBIOS
  SMBIOS --> PRI
  SMBIOS --> SEC
  SMBIOS --> WRK
```

## 3. `node-bootstrap.sh` runtime flow

Run as a root oneshot on every boot. A failed run is retried every 30 seconds.

```mermaid
flowchart TD
  S0(["systemd starts node-bootstrap.service"]) --> S1{"root and<br/>/root/node-bootstrap/node-bootstrap.done absent?"}
  S1 -- "no (done)" --> SEXIT(["exit 0"])
  S1 -- "yes" --> S2["read SMBIOS:<br/>product_name = role<br/>product_family = endpoint mode token ttl cert-key"]
  S2 --> S3{"valid role, token, ttl,<br/>cert-key format, mode?"}
  S3 -- "no" --> SERR(["err_exit -> systemd retries in 30s"])
  S3 -- "yes" --> S4{"role is primary-control<br/>or control?"}
  S4 -- "yes" --> S5["setup_persistent_disk()<br/>format /dev/sdb only if no signature<br/>mount /var/lib/k8s-state<br/>bind-mount /etc/kubernetes/pki and /var/lib/etcd"]
  S4 -- "no" --> S6
  S5 --> S6{"role=primary-control<br/>AND mode=high-availability?"}
  S6 -- "no" --> S7["primary-action=init<br/>single mode or non-primary"]
  S6 -- "yes" --> S8{"endpoint /readyz reachable?"}
  S8 -- "yes" --> S9["primary-action=join"]
  S8 -- "no" --> S10{"retained ca.crt or<br/>/var/lib/etcd/member?"}
  S10 -- "yes" --> S11["wait_control_plane public<br/>primary-action=join"]
  S10 -- "no" --> S12["primary-action=init<br/>new HA cluster"]
  S7 --> S13["generate /root/node-bootstrap/kubeadm-node-config.yaml"]
  S9 --> S13
  S11 --> S13
  S12 --> S13
  S13 --> S14["primary init: InitConfiguration<br/>else: JoinConfiguration + discovery.bootstrapToken<br/>controlPlane.certificateKey only when no local ca.crt"]
  S14 --> S15["copy /root/node-bootstrap/kubeadm-config.yaml -> /root/node-bootstrap/kubeadm-config-parsed.yaml<br/>set ClusterConfiguration.controlPlaneEndpoint<br/>append node config; chmod 0600"]
  S15 --> S16{"ROLE"}
  S16 -- "primary-control" --> P1{"kubeadm marker or<br/>cluster_initialized?"}
  P1 -- "yes" --> M1
  P1 -- "no" --> P2{"primary-action"}
  P2 -- "join" --> P3["kubeadm join --config parsed<br/>--ignore-preflight-errors=all"]
  P2 -- "init" --> P4["kubeadm init --config parsed<br/>HA: --upload-certs --skip-certificate-key-print"]
  P3 --> P5["HA: kubeadm init phase upload-certs<br/>refresh kubeadm-certs Secret"]
  P4 --> P5
  P5 --> M1
  S16 -- "control" --> C1{"kubeadm marker or<br/>/etc/kubernetes/kubelet.conf?"}
  C1 -- "yes" --> M1
  C1 -- "no" --> C2["wait_control_plane public<br/>kubeadm join --config parsed<br/>--ignore-preflight-errors=all"]
  C2 --> M1
  S16 -- "worker" --> W1{"kubeadm marker or<br/>/etc/kubernetes/kubelet.conf?"}
  W1 -- "yes" --> M1
  W1 -- "no" --> W2["wait_control_plane public<br/>kubeadm join --config parsed"]
  W2 --> M1
  M1["touch /root/node-bootstrap/node-kubeadm.done"] --> M2{"role != worker?"}
  M2 -- "yes" --> M3["wait_control_plane local<br/>kubectl admin.conf get --raw=/readyz"]
  M2 -- "no" --> M4
  M3 --> M4["apt install / enable / start qemu-guest-agent"]
  M4 --> M5["touch /root/node-bootstrap/node-bootstrap.done"]
```

### `node-bootstrap.sh` phase functions

`main()` runs the phases in this fixed order. The script has a `main` guard
(`if [[ "${BASH_SOURCE[0]}" == "${0}" ]]`), so functions can be sourced for tests.

| Phase function | Responsibility |
|---|---|
| `main()` | Root check, skip if `node-bootstrap.done`, orchestrate phases, write `node-kubeadm.done` |
| `parse_smbios()` | Read `product_name`/`product_family`; validate role, token, TTL, certificate-key format, mode, endpoint; compute `KUBEADM_ENDPOINT` |
| `setup_persistent_disk()` | Control-plane only: safely format `/dev/sdb` if unsigned, mount `/var/lib/k8s-state`, bind-mount PKI and etcd, update fstab with `x-systemd.requires-mounts-for` |
| `decide_primary_action()` | Primary + HA only: join if endpoint reachable; wait-then-join if retained state exists; init only when no state and endpoint is unreachable (always init in single mode) |
| `render_kubeadm_configs()` | Generate `/root/node-bootstrap/kubeadm-node-config.yaml` (InitConfiguration or JoinConfiguration, including `controlPlane` and certificate-key rules) and merge with the baked base into `/root/node-bootstrap/kubeadm-config-parsed.yaml` |
| `run_kubeadm()` | Role `case` for primary (init/join + HA upload-certs refresh), secondary control-plane join, and worker join, guarded by markers/`kubelet.conf`/`cluster_initialized` |
| `finalize_node()` | Wait for local control-plane `/readyz` (non-workers), install/enable/start `qemu-guest-agent`, write `node-bootstrap.done` |

Shared helpers: `wait_control_plane()` (public or local `/readyz` polling),
`kubectl_admin()`, `ensure_fstab_entry()`, `ensure_mount()`, `log()`, `err_exit()`.

## 4. kubeadm config files

```mermaid
flowchart LR
  BASE["/root/node-bootstrap/kubeadm-config.yaml (baked, immutable)<br/>ClusterConfiguration + KubeletConfiguration + KubeProxyConfiguration"]
  NODE["/root/node-bootstrap/kubeadm-node-config.yaml (generated, 0600)<br/>InitConfiguration OR JoinConfiguration"]
  PARSED["/root/node-bootstrap/kubeadm-config-parsed.yaml (generated, 0600)<br/>base with controlPlaneEndpoint + appended node config"]
  INIT["kubeadm init --config parsed"]
  JOIN["kubeadm join --config parsed"]
  BASE --> PARSED
  NODE --> PARSED
  PARSED --> INIT
  PARSED --> JOIN
```

## 5. Node replacement / upgrade flow

```mermaid
flowchart TD
  U1["Build a new golden template with a new vm_template_id<br/>e.g. 910 -> 911"] --> U2["Update template IDs in config/terraform.tfvars"]
  U2 --> U3["terraform plan / apply"]
  U3 --> U4["Terraform destroys and recreates VMs<br/>primary before secondaries before workers"]
  U4 --> U5["persistent disks on the data VM survive"]
  U4 --> U6["fresh root FS: markers gone<br/>node-bootstrap runs again"]
  U6 --> U7{"role / mode / reachability"}
  U7 -- "single-mode primary" --> U8["kubeadm init<br/>reusing retained etcd/PKI"]
  U7 -- "HA primary, endpoint reachable" --> U9["kubeadm join existing cluster<br/>then refresh kubeadm-certs"]
  U7 -- "secondary control plane" --> U10["kubeadm join<br/>retained PKI: no cert key<br/>fresh disk: certificateKey"]
  U7 -- "worker" --> U11["kubeadm join<br/>bootstrap-token discovery"]
```

## Runtime state and markers

| Path / object | Where | Purpose |
|---|---|---|
| `product_name` / `product_family` (SMBIOS) | Proxmox VM config | Role + cluster bootstrap inputs read by the guest |
| `/root/node-bootstrap/kubeadm-config.yaml` | Root FS (baked) | Immutable base kubeadm configuration |
| `/root/node-bootstrap/kubeadm-node-config.yaml` | Root FS (generated, `0600`) | Runtime `InitConfiguration` or `JoinConfiguration` |
| `/root/node-bootstrap/kubeadm-config-parsed.yaml` | Root FS (generated, `0600`) | Merged config passed to kubeadm |
| `/root/node-bootstrap/node-kubeadm.done` | Root FS | init/join completed; retries skip kubeadm |
| `/root/node-bootstrap/node-bootstrap.done` | Root FS | Everything done; future boots exit immediately |
| `/var/lib/k8s-state` | Data-disk mount | Persistent state root (`pki/` and `etcd/`) |
| `/etc/kubernetes/pki`, `/var/lib/etcd` | Bind mounts | kubeadm expected paths backed by the data disk |
| `kubeadm-certs` Secret | `kube-system` | Encrypted control-plane PKI for fresh-disk CP joins (2h TTL) |
| `kubeadm-config` ConfigMap | `kube-system` | Cluster config used by kubeadm/upgrades |
| Data VM disks | Proxmox data VM | Survive node VM replacement |

## Advice for reading the codebase

The main reason it is hard to follow is that there are **three different
configuration layers**:

1. **Build-time (Packer):** `template/template.pkr.hcl` → `template/scripts/build.sh`
   → golden template, plus the base `config/kubeadm-config.yaml`.
2. **Provisioning-time (Terraform):** `infra/main.tf` → modules; inputs arrive in the
   guest through SMBIOS (`product_name`, `product_family`) and disks via
   `path_in_datastore`.
3. **Runtime (guest systemd):** `template/scripts/node-bootstrap.sh` reads SMBIOS,
   decides init vs join, generates kubeadm configs, runs kubeadm, installs the agent.

To keep it manageable:

- **Start at the entry points, not the largest file:** `Makefile` → `template/template.pkr.hcl`
  → `infra/main.tf` → `template/scripts/node-bootstrap.sh`.
- **Use the diagrams**, and keep this file updated when the decision logic changes.
  The flow in `node-bootstrap.sh` is mostly linear once drawn: validate → mount disk →
  choose action → generate configs → role branch → marker → agent.
- **Name the generated artifacts clearly.** `KUBEADM_CONFIG` (baked base) vs
  `KUBEADM_NODE_CONFIG` (runtime role config) vs `KUBEADM_PARSED_CONFIG` (what kubeadm
  consumes) is a lot of similar names — consider `KUBEADM_CONFIG_BASE` as a future
  rename.
- **Consider a `--dry-run`/debug mode** for `node-bootstrap.sh` that prints the
  resolved role, cluster mode, primary action, and generated YAML without touching
  disks or running kubeadm. That makes local/VM testing easier without a full provision.
- **The lifecycle is now split into named phases** (`parse_smbios` →
  `setup_persistent_disk` → `decide_primary_action` → `render_kubeadm_configs` →
  `run_kubeadm` → `finalize_node`) with a source-safe `main` guard. Keep changes in
  the matching phase rather than adding branching to `main()`.
- **Add lightweight local checks**: ShellCheck plus a small test that sources the
  script and feeds sample SMBIOS values into `parse_smbios`/`render_kubeadm_configs`
  to assert the generated `InitConfiguration`/`JoinConfiguration` YAML shapes.
