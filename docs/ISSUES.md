# Issues and Known Gaps

Last reviewed: 2026-12-19. Items are ordered by impact. Findings are from code
inspection and homelab operation; items marked *unverified* need a test on a
disposable cluster.

## Critical

### 1. Control-plane data disks are mapped by list position, so removing a node can delete or reassign the wrong disk

- `infra/main.tf` builds `control_plane_data.disks` as a list in
  `control_plane_nodes` order and maps each node to `disk_index = i + 1`; the
  primary always uses `disks[0]`.
- `infra/modules/data_vm/main.tf` uses `for_each = var.disks` over that list, so
  `scsiN` is the numeric list index.
- Removing a non-last node shifts later nodes' indices:
  - `[cp1, cp2, cp3]` → remove `cp2`: `cp3` attaches `disks[1]` (the old `cp2`
    etcd/PKI disk), while the old `scsi2` disk is deleted/detached.
  - `[cp1, cp2]` → remove `cp1`: `cp2` becomes the new primary and attaches
    `disks[0]` (the old primary's disk); its own old disk is removed.
- Removing the last node removes the highest disk block. The bpg provider sends
  `delete=scsiN` on update; whether Proxmox also frees the underlying volume is
  not guaranteed (check `qm config <data-vm-id>` and `pvesm list local-lvm`).
- `prevent_destroy` does not protect against this (the data VM is updated, not
  destroyed), and `infra/modules/data_vm/main.tf` currently has no
  `lifecycle { prevent_destroy = true }` at all, despite the README saying it
  does.

**Fix:** key data disks by node name plus an explicit stable slot/interface, not
by list position; define whether removing a node deletes or retains its disk;
restore `prevent_destroy` if intended; add a plan/apply test for removing a
node.

### 2. Primary control-plane replacement re-runs `kubeadm init` on existing etcd/PKI in HA

`node-bootstrap.sh` runs `kubeadm init` again on a replacement primary because
the fresh root filesystem loses `admin.conf` and the markers, while the retained
data disk still contains `/var/lib/etcd` and `/etc/kubernetes/pki`.

- This is not an upstream-supported HA workflow; kubeadm documents `kubeadm join
  --control-plane` for additional control planes and `kubeadm reset`/etcd member
  removal for departing nodes.
- With other etcd members already in the cluster, re-running init relies on
  preflight errors being ignored (`--ignore-preflight-errors=all`), same-member
  identity reuse, and quorum during downtime.
- It works as a homelab convenience for a single CP node, but is untested/risky
  in HA.

**Alternative for key rotation without re-init:** `kubeadm init phase
upload-certs --upload-certs --certificate-key <key> --skip-certificate-key-print`
regenerates/overwrites `kubeadm-certs`, and a bootstrap token can be created with
a `bootstrap-token-*` Secret or `kubeadm token create`.

**Fix:** implement/document the supported HA transaction (remove old etcd member
and Node, upload certs, mint token, `kubeadm join --control-plane`), or restrict
the re-init path to single-CP clusters and document the limitation clearly.

### 3. Secondary control-plane replacement can conflict with stale etcd/PKI state

A replacement secondary keeps its own data disk (`/var/lib/etcd` and
`/etc/kubernetes/pki`), and its old etcd member remains in the cluster because
destroying a VM does not run `kubeadm reset`.

- It then runs `kubeadm join --control-plane --certificate-key ...`, which
  normally adds a new etcd member and writes a new member directory.
- Existing member data and pre-existing PKI files can cause member-ID/peer
  conflicts or leave a stale etcd member/Node object.
- `--ignore-preflight-errors=all` hides related preflight checks.

**Fix:** test this path on a disposable cluster; before rejoining, remove the old
etcd member (`etcdctl member remove`), clean the etcd member directory on the
retained disk (or intentionally reset the disk), and delete the stale Node
object; automate or document the procedure.

## High

### 4. `kubeadm-certs` expires after 2 hours, with no automated re-upload

`kubeadm init --upload-certs` creates the `kubeadm-certs` Secret with a fixed
2-hour TTL. The primary's `node-bootstrap.done` marker prevents re-running init,
so any secondary control-plane node added or replaced later fails unless an
operator manually runs:

```bash
kubeadm init phase upload-certs --upload-certs \
  --certificate-key <certificate-key> --skip-certificate-key-print
```

Related: the static `certificate_key` is reused for every upload unless the
primary is replaced or the key is changed manually.

**Fix:** add a Makefile/script helper for re-uploading certs before secondary
replacement, and consider a scheduled refresh or explicit pre-upgrade step; test
the "Secret expired" failure path.

### 5. Two control-plane nodes have no etcd fault tolerance

Stacked etcd requires a majority for quorum. With 2 control-plane nodes, losing
either node (including during a primary replacement) makes the API unavailable;
upstream kubeadm HA guidance recommends an odd number, normally 3+.

**Fix:** use 3 control-plane nodes for real HA (keep 2 only for testing), and
document the quorum behavior in the README.

### 6. Certificate key exposure

- `certificate_key` is delivered via SMBIOS `product_family` (world-readable
  inside the guest, visible in Proxmox VM config, stored in Terraform state).
- It is also passed as `--certificate-key` on the `kubeadm init`/`kubeadm join`
  command line, so it is visible in `ps` while kubeadm runs.
- While the `kubeadm-certs` Secret exists, the key decrypts control-plane PKI
  including CA private keys. Because the same static key is re-used on
  re-upload, a leaked key remains useful.
- `--skip-certificate-key-print` prevents journal output but does not address
  the exposures above.

**Fix:** pass the key through a root-only config file (`InitConfiguration`/
`JoinConfiguration`) rather than argv, consider short-lived or per-cluster keys,
and protect Terraform state (see item 16).

### 7. Control-plane readiness is checked through the LB, not the local node

- `wait_control_plane local` uses `admin.conf`, whose server is
  `controlPlaneEndpoint` (LB/VIP). In HA it succeeds if *any* healthy CP answers,
  even if the joining node's local apiserver/etcd is unhealthy. Terraform can
  therefore mark a node ready when it is not locally healthy.
- Conversely, `cluster_initialized`, `kubectl_admin`, `wait_control_plane
  public`, and `fetch_cluster_ca` all require the LB/VIP to route to the primary
  during initial bootstrap. If the LB health check only marks a backend ready
  after bootstrap, initial init/join can time out.
- Accepted for the current goal (a healthy CP reachable to fetch cert info), but
  it is a per-node HA gap.

**Fix:** for per-node HA readiness, check the node's local apiserver/etcd; at
minimum document the LB/VIP prerequisite and verify LB failover behavior.

### 8. `control_plane_endpoint` format is not validated

- `node-bootstrap.sh` hardcodes `https://${CONTROL_PLANE_ENDPOINT}:6443` for
  `/readyz`, `cluster-info`, and the discovery kubeconfig, while also passing the
  raw value as `controlPlaneEndpoint`.
- A value containing a scheme or port (`https://…`, `host:6443`) produces broken
  URLs/endpoints.

**Fix:** validate the variable in Terraform (DNS name/IP, optional port
supported deliberately) or normalize the endpoint before use in the script.

## Medium

### 9. Timeout coupling between bootstrap and Terraform

- `CONTROL_PLANE_TIMEOUT` defaults to 600s (10m), equal to the provider's
  `agent.timeout` (10m). If the CP is unreachable during a join, the script can
  spend the entire wait before starting `qemu-guest-agent`, so Terraform's
  create timeout expires first.
- With `timeout_clone`/`timeout_create`/`timeout_migrate` set to 15m, the
  provider's per-action defaults (`timeout_start_vm`, `timeout_reboot`, etc.)
  remain 30m; update operations do not have a single global 15m cap outside
  migration.

**Fix:** leave headroom between the script wait and Terraform's agent timeout,
and set/review the individual action timeouts if a hard 15m cap is required.

### 10. Failed joins leave partial state on retry

If `kubeadm join` fails after downloading certs or preparing etcd/control-plane
state, no marker or special cleanup runs. The service retries `kubeadm join`
against the partially populated data disk, which may fail repeatedly or behave
unexpectedly.

**Fix:** add cleanup/recovery logic (or a documented `kubeadm reset` procedure)
and test a mid-join failure.

### 11. Advertise address is left to kubeadm auto-detection

`kubeadm join --control-plane` and `kubeadm init` derive the node IP from the
default route. In multi-homed hosts or changed networks, apiserver/etcd peer
URLs can bind/advertise the wrong address. Terraform knows each node's
`ip_address` but does not pass it to the guest.

**Fix:** pass the node IP via SMBIOS/config and set
`localAPIEndpoint.advertiseAddress` / `--apiserver-advertise-address` explicitly.

### 12. `--ignore-preflight-errors=all` masks real failures

Present on `kubeadm init` and secondary control-plane join. It allows retries
over existing data but also hides legitimate preflight failures (ports, swap,
system checks). Once the HA workflow is stable, narrow it to the known required
errors or remove it.

### 13. Concurrent secondary control-plane joins

`module.control_plane` is a `for_each` with no internal ordering, so with more
than one secondary, Terraform can create them concurrently. Concurrent
`kubeadm join --control-plane` operations can race etcd member additions and
`kubeadm-certs` downloads.

**Fix:** serialize secondary joins (or document/use
`TF_CLI_ARGS_apply=-parallelism=1` in the relevant test/production workflow).

### 14. Unverified TLS when fetching cluster CA / readiness

`wait_control_plane public` and `fetch_cluster_ca` use `curl -k` to fetch
`/readyz` and the public `cluster-info` ConfigMap, so CA discovery has no trust
anchor (MITM could substitute a CA/server). The CA data is only checked for
non-empty. This is a documented homelab tradeoff, but should be revisited for
production; also validate the CA certificate contents before writing the
discovery file.

### 15. SMBIOS `product_family` length growth

`product_family` now carries endpoint + mode + token + TTL + 64-char certificate
key (roughly 150+ characters). Confirm the full value is readable in guests
(`cat /sys/class/dmi/id/product_family`) and avoid adding more fields without
checking SMBIOS/Proxmox limits; values are space-separated, so fields must not
contain spaces.

### 16. Secrets in Terraform state

`bootstrap_token`, `certificate_key`, and the SMBIOS `family` containing both
are stored in Terraform state (local backend in `infra/`). State is unencrypted
and should never be committed; protect it and consider a secured/encrypted remote
backend or external secret delivery.

## Low / operational

### 17. Reusing a Packer template ID does not trigger Terraform replacement

`clone.vm_id` is the replacement trigger, so rebuilding with the same
`vm_template_id` leaves VMs on the old image. The README documents using new IDs
(910 → 911); deleting the old template before rebuilding also requires a
separate cleanup step.

### 18. Persistent disk hardcoded to `/dev/sdb`

`node-bootstrap.sh` assumes the data disk is `/dev/sdb`. Disk ordering changes
or additional disks could select the wrong device (the wipefs guard prevents
formatting a disk with a signature, but would still error/mount wrongly). Use a
stable by-id/serial identifier if disk topology can change.

### 19. `qemu-guest-agent` installed at runtime

Every retry runs `apt install -y qemu-guest-agent`, requiring network access and
the dpkg lock. Preinstalling it in `build.sh` and only enabling/starting it at
the end of bootstrap would make retries faster and work offline.

### 20. Build scripts download binaries without checksum verification

`build.sh` downloads `yq` (GitHub release binary) and CNI plugins over TLS
without verifying checksums/signatures. Consider pinning and checking published
checksums.

### 21. No automated tests / lint in the repo

There is no shellcheck or CI enforcement, and HA/replacement behavior is only
tested manually. Add `shellcheck` for `scripts/*.sh` and
`template/scripts/*.sh`, plus at least plan/validate checks.

### 22. `get-kubeconfig.sh` cleanup and dependencies

The remote temporary file on the Proxmox host is removed only on the success
path; an `scp` failure leaves it behind. The script also requires `jq` locally.
Use a local `trap`/cleanup or stream directly where possible.

### 23. README/code drift

The README describes `lifecycle { prevent_destroy = true }` on the data VM, but
`infra/modules/data_vm/main.tf` currently has no such block (covered by item 1).
Keep implementation and documentation in sync when changing module behavior.
