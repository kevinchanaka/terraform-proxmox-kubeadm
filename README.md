# terraform-proxmox-kubeadm

Proof-of-concept codebase to provision a Kubernetes homelab using the following tools:
- Packer to create Kubernetes node VM templates based on Ubuntu
- Terraform to provision infrastructure in Proxmox
- Kubeadm to initialise and manage Kubernetes cluster

Terraform declaratively defines the VMs, and Kubernetes version updates are facilitated via node replacement.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for flow diagrams of the build,
provisioning, and node-bootstrap lifecycle, plus a reading guide.

## Configuration

Non-secret configuration lives in `config/`:

- `terraform.tfvars` — Terraform variables
- `packer.pkrvars.hcl` — Packer variables
- `kubeadm-config.yaml` — kubeadm configuration rendered into the image

Terraform and Packer only auto-load variable files from their working directories,
so the `Makefile` passes them explicitly:

```bash
make plan     # terraform -chdir=infra plan -var-file=../config/terraform.tfvars
make apply
make build    # cd template && packer build -var-file=../config/packer.pkrvars.hcl ...
```

Secrets are not stored in `config/`; supply them through the environment via a `.env`
file (see `.env.template`): `TF_VAR_bootstrap_token`, plus `TF_VAR_certificate_key`
(`openssl rand -hex 32`) when using high availability (2+ control-plane nodes).

`bootstrap_token_ttl` in `config/terraform.tfvars` controls the TTL of the kubeadm init
bootstrap token: `<N>m` or `<N>h` (default `"2h"`), or `"0"` (never expires). It is passed
to the guest through SMBIOS and is only applied when `kubeadm init` runs, so changing
it after the cluster exists has no effect on the current token. To use a different TTL
on an existing cluster, either:

- **Mint a new token first (preferred).** No control-plane replacement is needed.
  Create a [bootstrap-token Secret](https://kubernetes.io/docs/reference/access-authn-authz/bootstrap-tokens/#bootstrap-token-secret-format) with the desired expiry. After creation, update the `.env` file.

  ```bash
  TOKEN_ID=$(openssl rand -hex 3)      # 6 lowercase alphanumeric chars
  TOKEN_SECRET=$(openssl rand -hex 8)  # 16 lowercase alphanumeric chars
  EXPIRATION=$(date -u -d '+24 hours' +%Y-%m-%dT%H:%M:%SZ)

  kubectl -n kube-system create secret generic "bootstrap-token-${TOKEN_ID}" \
    --type=bootstrap.kubernetes.io/token \
    --from-literal=token-id="${TOKEN_ID}" \
    --from-literal=token-secret="${TOKEN_SECRET}" \
    --from-literal=usage-bootstrap-authentication=true \
    --from-literal=usage-bootstrap-signing=true \
    --from-literal=auth-extra-groups=system:bootstrappers:kubeadm:default-node-token \
    --from-literal=expiration="${EXPIRATION}"

  echo "${TOKEN_ID}.${TOKEN_SECRET}"
  ```

- **Replace the primary control-plane node (single-CP / init path only).** A
  replacement VM re-runs `kubeadm init` with the new `bootstrap_token_ttl` and
  re-creates the token with the new expiry. In HA, a reachable replacement primary
  joins the existing cluster instead and does not create/replace the token, so mint a
  new token as above in that case:

  ```bash
  terraform -chdir=infra apply -var-file=../config/terraform.tfvars \
    -replace='module.control_plane_primary.proxmox_virtual_environment_vm.this'
  ```

  Or run `make replace-primary`.

  This can also be achieved with a VM template update to the control plane nodes.

### Quickstart

**1. Load credentials and the bootstrap token**

```bash
cp -n .env.template .env    # first time only; does not overwrite
set -a; source .env; set +a
export TF_VAR_bootstrap_token=abcdef.0123456789abcdef
export TF_VAR_certificate_key=$(openssl rand -hex 32)   # HA only; persist in .env
```

Packer and Terraform read Proxmox credentials from the environment (see
`.env.template`); `TF_VAR_bootstrap_token` must be a valid kubeadm token. The
`Makefile` loads `.env` automatically for every recipe and fails if `.env` is
missing, so sourcing it is only needed when running standalone scripts.

**2. Create the base OS template (once per Proxmox host)**

```bash
export PROXMOX_HOST=pve.lab.kevinf.xyz
./scripts/pve-run.sh scripts/create-vm-template.sh \
  https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img \
  900 ubuntu-2404-cloud
```

**3. Configure the build and cluster**

Edit `config/packer.pkrvars.hcl` (source template 900, the new template ID, and the
build VM's name/IP) and `config/terraform.tfvars` (Proxmox endpoint, node
definitions, and optionally `bootstrap_token_ttl`). Keep
`control_plane_template_id` / `worker_template_id` equal to the Packer
`vm_template_id`.

**4. Build the golden image**

```bash
make init        # Terraform provider + Packer plugins
make validate    # optional
make build
```

**5. Provision the cluster**

```bash
make plan
make apply
```

`make apply` waits for `node-bootstrap` to finish on each VM (the qemu-guest-agent is
started last), so it can take several minutes per node.

**6. Fetch the kubeconfig and install a CNI**

```bash
make kubeconfig VMID=100                 # writes ./100-kubeconfig.yaml
export KUBECONFIG=./100-kubeconfig.yaml

kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
kubectl get nodes                        # node becomes Ready
```

## Packer

The Packer project creates Kubernetes VM templates from an existing base OS VM template. The initial template must be created once via `create-vm-template.sh` on a Proxmox node, because the Packer Proxmox provisioner handles `proxmox_clone` better than `proxmox_iso`, which does not support QCOW2 images.

The Packer build:
- Renders `kubeadm-config.yaml` with the configured Kubernetes version
- Runs `build.sh` to install containerd, CNI plugins, `kubeadm`/`kubelet`/`kubectl` (held at the configured version) and the CSI prerequisites
- Installs and enables the `node-bootstrap` service without starting it, so every clone bootstraps itself on first boot (see below)

## Terraform

`infra/` provisions the VMs from the template:
- Control-plane and worker VMs are cloned from the Packer template with cloud-init
  networking and SSH access.
- SMBIOS fields carry the node role and cluster configuration into the guest, so no
  cloud-init snippets or Proxmox-side configuration are required.
- A dedicated, never-started data VM owns the control-plane persistent disks; each
  control-plane VM attaches one via `path_in_datastore`, so replacing a VM does not
  delete etcd/PKI data.

Apply with `make apply` (or `terraform -chdir=infra apply -var-file=../config/terraform.tfvars`);
the bootstrap token is supplied via `TF_VAR_bootstrap_token`.

### Persistent disks (data VM)

Control-plane state (etcd and PKI) must survive node replacement. Proxmox deletes
volumes owned by the VM being destroyed, so these disks cannot belong to the
control-plane VM.

`infra/modules/data_vm` creates a VM that is never started (`started = false`,
`on_boot = false`) and acts purely as a disk container:

- One disk per control-plane node, created as `scsi0`, `scsi1`, ... in node order.
- `lifecycle { prevent_destroy = true }` so Terraform cannot delete it.
- The module exposes the provider's computed `disk` objects.

Each control-plane VM attaches its disk as `scsi1` (so it appears as `/dev/sdb` in the
guest) via `path_in_datastore`, using the data VM's disk attributes. The clone's own
root disk remains `scsi0`. Node index 0 (the primary) gets data disk 0; secondary
nodes get `disk_index = i + 1`.

Things to avoid:
- Do not start the data VM; only one VM may use a disk at a time.
- Do not resize or move the data VM's disks (provider guidance). Treat their size as
  fixed after creation.
- Keep the data VM ID distinct from all node IDs (the `unique_vm_ids` check warns if
  it collides).

## node-bootstrap

`node-bootstrap.service` is a systemd oneshot baked into the template and enabled (but
not started) at build time. It runs on every boot and exits immediately once the node
has fully bootstrapped, so it is safe to reboot and safe to retry. A failed run is
retried every 30 seconds.

At startup it:

1. **Reads its role and cluster configuration from SMBIOS**, set per VM by Terraform:
   - `product_name` — `primary-control`, `control`, or `worker`
   - `product_family` — `<control-plane-endpoint> <single|high-availability> <bootstrap-token> <token-ttl> <certificate-key>` (ttl defaults to `2h`; certificate key is required for HA)

   `node-bootstrap` generates a role-specific `/root/node-bootstrap/kubeadm-node-config.yaml`
   (`InitConfiguration` for a new primary, `JoinConfiguration` for joins) and merges it
   with the baked `/root/node-bootstrap/kubeadm-config.yaml` into `/root/node-bootstrap/kubeadm-config-parsed.yaml`
   (also applying `controlPlaneEndpoint`). Both generated files are overwritten on each
   rerun and mode `0600`. A primary-control node in HA mode joins the existing cluster
   when `control_plane_endpoint` is reachable (or waits if it has retained data but the
   endpoint is temporarily unreachable); it only runs `kubeadm init` when the endpoint
   is unreachable and there is no retained data (or in single mode).
2. **Prepares persistent storage (control-plane only).** The node's second disk
   (`/dev/sdb`, owned by the data VM) is formatted only if it has no existing
   signature, mounted at `/var/lib/k8s-state`, and bind-mounted into
   `/etc/kubernetes/pki` and `/var/lib/etcd`. The bind mounts use
   `x-systemd.requires-mounts-for`, so systemd cannot mount them before the state
   disk is ready.
3. **Runs the kubeadm operation for its role:**
   - `primary-control` — `kubeadm init --config ...` for a new cluster/single mode (in HA also `--upload-certs`; `bootstrapTokens` and `certificateKey` live in `InitConfiguration`), or `kubeadm join --config ...` for an HA replacement. In HA it refreshes `kubeadm-certs` after init/join.
   - `control` — `kubeadm join --config ...` (`JoinConfiguration` with `discovery.bootstrapToken`; `controlPlane.certificateKey` when the disk is fresh, omitted when retained PKI is present)
   - `worker` — `kubeadm join --config ...` (`JoinConfiguration` with `discovery.bootstrapToken`)
4. **Waits for the control plane to be reachable** (control-plane nodes only) by
   polling the API server's `/readyz` endpoint with a bounded timeout.
5. **Installs and starts `qemu-guest-agent` last.** Terraform treats the agent as the
   VM-readiness signal, so a VM is only considered ready once bootstrap has finished.

**Idempotency.** Two markers on the root filesystem make reruns safe:
- `/root/node-bootstrap/node-kubeadm.done` — written immediately after a successful init/join, so a
  later failure (for example the agent install) retries without running kubeadm again.
- `/root/node-bootstrap/node-bootstrap.done` — written after the agent is up; later boots exit early.

The script also skips work based on root filesystem state (an existing `kubelet.conf`
or an already-initialized cluster) and never force-formats a disk that has a signature.

**Not handled here:** no CNI is installed, so the node stays `NotReady` until
Flannel/Cilium (or similar) is applied.

HA control-plane joins use a static `certificate_key`. The primary uploads certs on
init/join and refreshes `kubeadm-certs` afterward. A replacement control-plane node
with retained PKI joins using its local certificates (no certificate key / 2h Secret
dependency). A control-plane node with a fresh disk (initial secondary, a new node, or
lost data) still needs a valid `kubeadm-certs` Secret; because it expires after two
hours, refresh it on the primary before such a join:

```bash
kubeadm init phase upload-certs --upload-certs --certificate-key <certificate-key> --skip-certificate-key-print
```

## CNI

`node-bootstrap` intentionally does not install a CNI. Until one is applied, the node
stays `NotReady` and pods stay `Pending`.

The kubeadm config uses `podSubnet: 10.244.0.0/16`, which matches Flannel's default:

```bash
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
```

For anything beyond a first test, manage the CNI and other addons declaratively
(ArgoCD/Flux) rather than applying manifests by hand.

## Upgrades

Kubernetes versions are upgraded by replacing nodes with clones of a new template, one
node at a time. The template IDs are the upgrade triggers.

### Build a new template

Build Packer with a **new `vm_template_id`** for each release (for example 910 → 911).
If the ID is reused, Terraform sees the same `clone.vm_id` and will not replace
anything. Then point `control_plane_template_id` / `worker_template_id` in
`config/terraform.tfvars` at the new ID.

### Order of operations

1. Replace control-plane nodes first.
2. Once the control plane is healthy (`kubectl get --raw /readyz`), replace workers.
3. kubelets must not be newer than the API server; workers may be up to three minor
   versions older.

A global template-ID change replaces all nodes of that type in one apply. The module
dependency graph replaces the primary control-plane before the secondaries and
workers. `TF_CLI_ARGS_apply="-parallelism=1"` (see `.env.template`) serializes the
operations but adds no health checks between nodes.

### One node at a time

Use the per-node `template_id` override to stage replacements:

```hcl
worker_nodes = [
  { name = "k8s-worker-1", id = 101, ..., template_id = 911 },  # canary
  { name = "k8s-worker-2", id = 102, ... },                      # still on the old template
]
```

For HA control planes, upgrade the secondary control-plane nodes one at a time first,
then the primary, then flip the global defaults. Drain workers (cordon/`kubectl
drain`) before replacing them; Terraform does not drain.

### What happens during replacement

- The VM is destroyed and recreated (there is no `create_before_destroy`).
- The control-plane data disk belongs to the data VM, so it survives; the fresh VM
  reattaches it and `node-bootstrap` runs again (the markers live on the disposable
  root filesystem).
- On a single control-plane cluster, the replacement primary runs `kubeadm init`
  again, reusing the existing etcd/PKI on the data disk.
- In HA, a replacement primary joins the existing cluster when the endpoint is
  reachable (or waits for it when retained data exists), then refreshes
  `kubeadm-certs`. Replacement secondaries with retained PKI join using their local
  certificates without needing the 2h `kubeadm-certs` Secret; fresh-disk nodes still
  need a current Secret (refresh with `kubeadm init phase upload-certs` or by
  replacing the primary).

If you must reuse a template ID, force replacement explicitly:

```bash
terraform -chdir=infra apply -var-file=../config/terraform.tfvars \
  -replace='module.control_plane_primary.proxmox_virtual_environment_vm.this'
```

You can also run `make replace-primary`.

## Kubeadm

Cluster assembly is intentionally kept out of Terraform and Packer: the template
installs the prerequisites, and `node-bootstrap.service` performs init/join on first
boot.

### Security tradeoffs

The bootstrap token (and, in HA mode, the certificate key) is delivered through
SMBIOS. The token TTL is configurable via
`bootstrap_token_ttl` and defaults to `"2h"` (set `"0"` for no expiry). Joins use
bootstrap-token discovery embedded in `JoinConfiguration`
(`discovery.bootstrapToken` with `unsafeSkipCAVerification: true`), so kubeadm fetches
`cluster-info` over an unverified TLS connection with no CA pinning. The generated
`/root/node-bootstrap/kubeadm-node-config.yaml` and `/root/node-bootstrap/kubeadm-config-parsed.yaml` contain the
token/certificate key and are mode `0600` under `/root`. SMBIOS is readable by any
local user inside the guest and visible in the Proxmox VM config, so this is a
homelab convenience rather than a production credential model. Improvements to
consider:

- Set `bootstrap_token_ttl` to a short value and mint join tokens on demand with
  `kubeadm token create`
- Pin the cluster CA with `discovery.bootstrapToken.caCertHashes` instead of
  `unsafeSkipCAVerification`
- Keep the generated kubeadm config files mode `0600` and never log their contents
- Longer term, use a join service or Cluster API for short-lived per-node credentials

See https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-join/#discovering-what-cluster-ca-to-trust
