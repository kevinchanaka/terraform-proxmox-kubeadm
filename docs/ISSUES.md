# Issues and Known Gaps

Last reviewed: 2026-12-19. Items are ordered by impact. Findings are from code
inspection and homelab operation; items marked *unverified* need a test on a
disposable cluster.

## Requirement alignment (declarative, no node SSH)

`docs/DESIGN.md` now requires the normal lifecycle to be declarative and ideally
not depend on SSH access to cluster nodes. Most provisioning already meets this
(Terraform + SMBIOS + in-guest systemd/Packer), but these gaps violate or strain it:

| Issue | Why it strains the requirement |
|---|---|
| #1 | Data disk ownership is positional, so declarative node removal is unsafe/wrong. |
| #2 | The declarative re-init path is unsupported; the supported join path needs manual etcd cleanup/SSH today. |
| #3 | Identity-change cleanup (`etcdctl member remove`, clearing etcd data) requires manual node access. |
| #4 | Re-uploading certs / rotating cert key and token currently needs manual commands on the primary (SSH). |
| #6 | The HA endpoint/LB/VIP is an external manual prerequisite, not managed or validated by Terraform. |
| #9 | Recovering a partial join currently has no unattended cleanup path. |
| #21 | `get-kubeconfig.sh`/`pve-run.sh` SSH to the Proxmox host (not cluster nodes), so they are an operator-tool exception. |

The main work needed to satisfy the requirement is: safe declarative data-disk
ownership, automated in-guest cert re-upload/key rotation, and automated
control-plane reset/join recovery.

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

**Requirement note:** the current re-init path is unattended/declarative but
unsupported; the supported join-based replacement currently needs manual etcd
member cleanup (SSH/etcdctl), so it does not yet meet the declarative/no-node-SSH
requirement without additional in-guest automation.

## High

### 3. Secondary control-plane replacement with retained etcd/PKI needs verification (conditional risk)

Reviewed 2026-12-19 against kubeadm/etcd source: kubeadm's join etcd phase
tolerates an existing member with the same peer URL:

- `CreateStackedEtcdStaticPodManifestFile` calls `AddMemberAsLearner`; kubeadm's
  `addMember` lists members first and skips `MemberAdd` when the peer URL already
  exists.
- It then resolves the existing member ID by peer URL; `MemberPromote` treats an
  already-voting member as success.
- With the retained data disk, etcd starts with the same WAL/snapshot and member
  identity, so same-name/same-IP replacement should recover cleanly. Retaining the
  disk is beneficial: it avoids rebuilding the member from scratch / a full snapshot
  transfer, keeps the same member ID and peer URL, and lets etcd catch up via normal
  raft replication. This has not been integration-tested here.
- kubeadm does not strictly verify catch-up for a retained existing member: a brand
  new member is added as a learner, kubeadm waits for it to start and for etcd to
  accept promotion (etcd requires the learner to be synced enough), then
  `WaitForClusterAvailable` only checks that an etcd quorum is healthy. For an
  already-voting retained member, `MemberPromote` sees `!IsLearner` and returns
  immediately, so join can continue without waiting for the local etcd to start or
  finish catching up. Add an explicit local etcd health/member check after join if
  local health matters.

Remaining risks:

- If the node's IP/peer URL or name changes, or the old member was removed while
  the VM was down, kubeadm sees no matching peer URL and adds a new member with
  a new ID while the retained etcd data still holds the old identity. In that
  case remove the old member and clean the etcd data/member directory before
  rejoining.
- Corrupt/inconsistent retained etcd data, partial join state, or pre-existing
  PKI files can still fail; `--ignore-preflight-errors=all` can hide the cause.
  Test on a disposable cluster and verify `etcdctl member list`, etcd health,
  and Node registration before/after.

**Requirement note:** when identity changes or the old member must be removed,
the cleanup (`etcdctl member remove`, wiping etcd data) currently requires manual
node/etcd access; it needs an unattended in-guest recovery path for the no-node-SSH
requirement.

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
primary is replaced or the key is changed manually. Bootstrap-token rotation
(updating `.env`/Terraform variables and creating a new token) is similarly a
manual step.

**Fix:** add a Makefile/script helper for re-uploading certs before secondary
replacement, and consider a scheduled refresh or explicit pre-upgrade step; test
the "Secret expired" failure path. For the declarative/no-node-SSH requirement,
trigger the re-upload from inside the guest (primary-side service/systemd
timer/an agent) or use a join service rather than manual SSH commands.

### 5. Bootstrap token and certificate key exposure

- Both `bootstrap_token` and `certificate_key` are delivered via SMBIOS
  `product_family` (world-readable inside the guest, visible in Proxmox VM
  config, stored in Terraform state).
- The token and certificate key are passed through `/root/kubeadm-node-config.yaml`
  / `/root/kubeadm-config-parsed.yaml` (runtime-generated, mode `0600`, under
  `/root`), not as kubeadm command-line arguments. `--skip-token-print` /
  `--skip-certificate-key-print` prevent journal output — but none of this hides
  the values from SMBIOS/Proxmox/state.
- Severity differs:
  - While the `kubeadm-certs` Secret exists, the certificate key decrypts
    control-plane PKI including CA private keys. Because the same static key is
    re-used on re-upload, a leaked key remains useful.
  - The bootstrap token authorizes TLS bootstrap / worker joins (and, combined
    with the certificate key, control-plane joins) while it is valid; it cannot
    by itself decrypt control-plane CA keys. Its exposure window depends on the
    configured TTL (the sample uses `0`, which never expires).

**Fix:** pass the certificate key through a root-only config file
(`InitConfiguration`/`JoinConfiguration`) rather than argv, consider short-lived
or per-cluster keys and short token TTLs, and protect Terraform state (see item
15). Longer term, avoid SMBIOS for long-lived secrets.

### 6. Control-plane readiness is checked through the LB, not the local node

- `wait_control_plane local` uses `admin.conf`, whose server is
  `controlPlaneEndpoint` (LB/VIP). In HA it succeeds if *any* healthy CP answers,
  even if the joining node's local apiserver/etcd is unhealthy. Terraform can
  therefore mark a node ready when it is not locally healthy.
- Conversely, `cluster_initialized`, `kubectl_admin`, `wait_control_plane
  public`, and kubeadm's bootstrap-token discovery (`apiServerEndpoint`) all
  require the LB/VIP to route to the primary during initial bootstrap. If the LB
  health check only marks a backend ready after bootstrap, initial init/join can
  time out.
- The HA endpoint/LB/VIP itself is an external manual prerequisite — it is not
  created, configured, or health-validated by Terraform, which is a declarative
  gap even though it needs no node SSH.
- Accepted for the current goal (a healthy CP reachable to fetch cert info), but
  it is a per-node HA gap.

**Fix:** for per-node HA readiness, check the node's local apiserver/etcd; at
minimum document the LB/VIP prerequisite and verify LB failover behavior, and
consider managing/validating the VIP/LB declaratively.

### 7. `control_plane_endpoint` format is not validated

- `node-bootstrap.sh` hardcodes `https://${CONTROL_PLANE_ENDPOINT}:6443` for
  `/readyz` and `${CONTROL_PLANE_ENDPOINT}:6443` for the JoinConfiguration
  `apiServerEndpoint`, while also passing the raw value as `controlPlaneEndpoint`.
- A value containing a scheme or port (`https://…`, `host:6443`) produces broken
  URLs/endpoints.

**Fix:** validate the variable in Terraform (DNS name/IP, optional port
supported deliberately) or normalize the endpoint before use in the script.

## Medium

### 8. Timeout coupling between bootstrap and Terraform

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

### 9. Failed joins leave partial state on retry

If `kubeadm join` fails after downloading certs or preparing etcd/control-plane
state, no marker or special cleanup runs. The service retries `kubeadm join`
against the partially populated data disk, which may fail repeatedly or behave
unexpectedly.

**Fix:** add cleanup/recovery logic (or a documented `kubeadm reset` procedure)
and test a mid-join failure. A manual reset procedure would require SSH to the
node, conflicting with the no-node-SSH requirement; prefer unattended detection
and recovery in `node-bootstrap.sh`.

### 10. Advertise address is left to kubeadm auto-detection

`kubeadm join --control-plane` and `kubeadm init` derive the node IP from the
default route. In multi-homed hosts or changed networks, apiserver/etcd peer
URLs can bind/advertise the wrong address. Terraform knows each node's
`ip_address` but does not pass it to the guest.

**Fix:** pass the node IP via SMBIOS/config and set
`localAPIEndpoint.advertiseAddress` / `--apiserver-advertise-address` explicitly.

### 11. `--ignore-preflight-errors=all` masks real failures

Present on `kubeadm init` and secondary control-plane join. It allows retries
over existing data but also hides legitimate preflight failures (ports, swap,
system checks). Once the HA workflow is stable, narrow it to the known required
errors or remove it.

### 12. Concurrent secondary control-plane joins

`module.control_plane` is a `for_each` with no internal ordering, so with more
than one secondary, Terraform can create them concurrently. Concurrent
`kubeadm join --control-plane` operations can race etcd member additions and
`kubeadm-certs` downloads.

**Fix:** serialize secondary joins (or document/use
`TF_CLI_ARGS_apply=-parallelism=1` in the relevant test/production workflow).

### 13. Unverified TLS for discovery and readiness

`wait_control_plane public` uses `curl -k` for `/readyz`, and `JoinConfiguration`
uses `discovery.bootstrapToken.unsafeSkipCAVerification: true`, so kubeadm's
`cluster-info` fetch has no trust anchor (MITM could substitute a CA/server). This
is a documented homelab tradeoff; replace the skip with
`discovery.bootstrapToken.caCertHashes` for production.

### 14. SMBIOS `product_family` length growth

`product_family` now carries endpoint + mode + token + TTL + 64-char certificate
key (roughly 150+ characters). Confirm the full value is readable in guests
(`cat /sys/class/dmi/id/product_family`) and avoid adding more fields without
checking SMBIOS/Proxmox limits; values are space-separated, so fields must not
contain spaces.

### 15. Secrets in Terraform state

`bootstrap_token`, `certificate_key`, and the SMBIOS `family` containing both
are stored in Terraform state (local backend in `infra/`). State is unencrypted
and should never be committed; protect it and consider a secured/encrypted remote
backend or external secret delivery.

## Low / operational

### 16. Reusing a Packer template ID does not trigger Terraform replacement

`clone.vm_id` is the replacement trigger, so rebuilding with the same
`vm_template_id` leaves VMs on the old image. The README documents using new IDs
(910 → 911); deleting the old template before rebuilding also requires a
separate cleanup step.

### 17. Persistent disk hardcoded to `/dev/sdb`

`node-bootstrap.sh` assumes the data disk is `/dev/sdb`. Disk ordering changes
or additional disks could select the wrong device (the wipefs guard prevents
formatting a disk with a signature, but would still error/mount wrongly). Use a
stable by-id/serial identifier if disk topology can change.

### 18. `qemu-guest-agent` installed at runtime

Every retry runs `apt install -y qemu-guest-agent`, requiring network access and
the dpkg lock. Preinstalling it in `build.sh` and only enabling/starting it at
the end of bootstrap would make retries faster and work offline.

### 19. Build scripts download binaries without checksum verification

`build.sh` downloads `yq` (GitHub release binary) and CNI plugins over TLS
without verifying checksums/signatures. Consider pinning and checking published
checksums.

### 20. No automated tests / lint in the repo

There is no shellcheck or CI enforcement, and HA/replacement behavior is only
tested manually. Add `shellcheck` for `scripts/*.sh` and
`template/scripts/*.sh`, plus at least plan/validate checks.

### 21. `get-kubeconfig.sh` cleanup and dependencies

The remote temporary file on the Proxmox host is removed only on the success
path; an `scp` failure leaves it behind. The script also requires `jq` locally.
Use a local `trap`/cleanup or stream directly where possible. It (and `pve-run.sh`
for one-time template creation) SSH to the Proxmox **host**, not to cluster
nodes; that is compatible with the no-node-SSH goal, but still an operator-tool
dependency worth noting if full API-only operation is desired.

### 22. README/code drift

The README describes `lifecycle { prevent_destroy = true }` on the data VM, but
`infra/modules/data_vm/main.tf` currently has no such block (covered by item 1).
Keep implementation and documentation in sync when changing module behavior.
