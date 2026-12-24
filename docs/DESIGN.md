# Bootstrap Credential & Discovery — Design and Trade-offs

How a Proxmox VM receives the credentials it needs to join the kubeadm cluster, and
how it discovers the control plane. This captures the options discussed, with their
trade-offs. More information can be found [here](https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-join/).

---

## 1. Problem and constraints

The cluster bootstrap (`node-bootstrap.service`) needs a kubeadm bootstrap token (and,
for control-plane joins, a certificate key) before the node can join. Today these are
fixed values delivered through SMBIOS.

Requirements for any solution:

- **Declarative.** Node definitions, roles, and bootstrap inputs are managed through
  Terraform; normal provisioning and lifecycle changes should converge from
  configuration without imperative per-node commands or manual runbooks.
- **No SSH access to nodes (ideally).** Bootstrap must run unattended inside the guest
  (cloud-init/systemd/Packer), using Proxmox API, SMBIOS, or cloud-init as delivery
  channels. SSH into cluster nodes should be an explicit break-glass escape hatch, not
  part of the normal workflow.

Constraints that shape every solution:

- **Proxmox has no instance-identity metadata service.** There is no equivalent of
  AWS IMDS / GCP metadata, so cloud-style IAM roles are not available.
- **The hypervisor is trusted.** Root on the Proxmox host can read guest memory, disks,
  cloud-init data and VM config. No scheme hides a secret from the host.
- **SMBIOS is guest-readable.** `/sys/class/dmi/id/*` is world-readable (mode 0444);
  any local user in the guest can read `product_name`/`product_family`.
- **Cloud-init data and snippets are host/API-visible** and may end up in Terraform
  state.
- **Terraform is not a scheduler.** It has no "run on every apply" hook, no auto-renew,
  and any rotating value embedded in a VM resource causes churn.

Realistic goals: declarative lifecycle with no hands-on node SSH, short-lived
credentials, least privilege, revocable, not exposed to unprivileged guest users, not in
logs or git — while accepting that the Proxmox host is inside the trust boundary.

---

## 2. Current implementation

- Terraform sets SMBIOS per VM:
  - `product_name` — `primary-control` | `control` | `worker`
  - `product_family` — `<control-plane-endpoint> <single|high-availability> <bootstrap-token> <token-ttl> <certificate-key>`
- `node-bootstrap.sh` generates `/root/node-bootstrap/kubeadm-node-config.yaml` (`InitConfiguration`
  or `JoinConfiguration`), merges it with the baked `/root/node-bootstrap/kubeadm-config.yaml` into
  `/root/node-bootstrap/kubeadm-config-parsed.yaml`, prepares the persistent disk on control-plane
  nodes, runs `kubeadm init` / `join --config`, waits for `/readyz`, then installs and
  starts `qemu-guest-agent` (Terraform's readiness signal).
- Primary-control action is decided at boot: single mode or HA with no endpoint and no
  retained state runs `kubeadm init`; HA with a reachable endpoint joins the existing
  cluster; HA with retained state but an unreachable endpoint waits (never re-inits over
  existing cluster data).
- Control-plane nodes with retained PKI join without `certificateKey` (kubeadm skips
  cert download and uses the local PKI); fresh-disk control-plane joins use
  `controlPlane.certificateKey`. After init/join in HA, the primary runs
  `kubeadm init phase upload-certs` to refresh the `kubeadm-certs` Secret.
- Idempotency: `/root/node-bootstrap/node-kubeadm.done` (init/join done) and
  `/root/node-bootstrap/node-bootstrap.done` (fully done), plus rootfs-state guards.
- The bootstrap token TTL is configurable via `bootstrap_token_ttl` (default `2h`; the
  sample `config/terraform.tfvars` currently sets `"0"`).
- Joins use `discovery.bootstrapToken` in `JoinConfiguration` with
  `unsafeSkipCAVerification: true`; no separate discovery kubeconfig is used.

Issues:

- Token is world-readable inside the guest and visible in the VM config/API.
- Token expiry depends on configuration; the sample currently uses `ttl: 0` (never
  expires).
- No CA pinning on join: `discovery.bootstrapToken` uses
  `unsafeSkipCAVerification: true`, so kubeadm fetches `cluster-info` over an
  unverified TLS connection.
- Token and certificate key are stored in `/root/node-bootstrap/kubeadm-*-config*.yaml` (mode
  `0600`, under `/root`); the token is no longer on the command line.
- HA joins use a static `certificate_key` delivered via SMBIOS. Retained-PKI
  replacement nodes join using local certs (no Secret dependency); fresh-disk nodes
  require a valid `kubeadm-certs` Secret, which expires after 2 hours and is refreshed
  by the primary after init/join.
- Token cannot be refreshed without either a long TTL or re-running kubeadm.

---

## 3. Solution catalogue

### A. Harden token-based discovery (incremental)

Keep the current model, fix the weak parts:

- Set a real TTL (e.g. `1h`–`24h`) instead of `0`.
- Mint a token per join with `kubeadm token create --ttl … --print-join-command`.
- Pin the CA with `--discovery-token-ca-cert-hash` instead of unsafe skip.
- Pass the token via a `JoinConfiguration` file (`kubeadm join --config`), not `--token`.
- Delete the token (`kubeadm token delete`) after the node joins.
- For control-plane joins, upload certs on demand (`kubeadm init phase upload-certs`).

Trade-offs:

- Simplest; no new infrastructure.
- Still requires delivering the token to the VM (SMBIOS/cloud-init/API).
- Short TTL means the token must be minted close to the apply, so a manual/CI step or
  a scheduler is needed.
- HA cert key remains a manual step until automated.

### B. File / HTTPS-based discovery

kubeadm accepts a discovery **kubeconfig subset** via `--discovery-file <path|https-url>`:

- Local file or HTTPS URL (HTTPS only for URLs; TLS verified against the **host CA
  bundle**).
- Supports `token`, `tokenFile`, `exec` and `auth-provider`.
- The file is the trust anchor: it contains the cluster CA, API server and a
  credential. Only the credential is secret; the CA and server are public.
- Mutually exclusive with token-based discovery.
- Control-plane joins still need `--control-plane --certificate-key`.

Delivery channels:

#### B1. Cloud-init snippet (cicustom)

- Upload a `#cloud-config` snippet (`write_files`, mode `0600`) with the provider's
  `proxmox_virtual_environment_file` (`content_type = "snippets"`), reference it via
  `initialization.user_data_file_id`.
- Cloud-init writes the discovery kubeconfig; `node-bootstrap.sh` runs
  `kubeadm join --discovery-file …`.

Trade-offs:

- No extra server; Terraform manages the snippet over the API.
- Overriding user-data means Proxmox stops auto-generating user/SSH config — the
  snippet must include it.
- The secret lives in a Proxmox snippet/datastore and possibly Terraform state.
- Datastore must allow the `snippets` content type.

#### B2. HTTPS URL served by a small server

- Host per-node kubeconfigs on an HTTPS endpoint (nginx/Caddy on the host, LXC, NAS,
  or a static pod); use unguessable short-lived paths; bake the serving CA into the
  image or use a public/ACME cert.
- Pass only the URL to the VM (small enough for SMBIOS or cloud-init).

Trade-offs:

- No Proxmox-side configuration.
- URL is a bearer capability; must expire.
- Requires a server and TLS trust distribution.
- Natural precursor to a join service.

#### B3. `tokenFile` split

- The kubeconfig (CA + server + `tokenFile: /root/join-token`) is non-secret and can be
  delivered openly; only the token file is secret.
- Use an absolute path (`/root` is `0700`).
- The token file can be written via the Proxmox API (see E).

Trade-offs:

- Best separation of public vs secret material in the file-based model.
- Requires a second delivery channel for the token file and, if written post-boot, a
  running guest agent and a bootstrap that waits for the file.

### C. Join service (Go)

A small service that owns cluster credentials and mints join material on demand.

Components:

- **Join service**: runs on the control plane (static pod/DaemonSet with host
  networking) or a management host. Creates bootstrap-token Secrets (client-go or
  `kubeadm token create`) and certificate keys (`kubeadm init phase upload-certs`) when
  asked.
- **Bootstrap agent**: reads role/endpoint/enrollment token, calls the service, writes a
  `JoinConfiguration` (`0600`), runs `kubeadm join --config`, deletes it.
- **Enrollment token**: per-node, short TTL, ideally single-use, bound to
  hostname/role/IP. Stored hashed by the service; minted at provisioning time.

Flow:

```
provisioner → mint enrollment token → deliver to VM (SMBIOS/cloud-init)
VM → POST /v1/join {token, hostname, role} → service validates/consumes
   ← JoinConfiguration (bootstrap token, CA hash, endpoint, cert key for CP)
VM → kubeadm join --config → marker
```

Discovery channels for the service:

| Channel | How | Trade-offs |
|---|---|---|
| Provisioning-time injection | Terraform passes `join_url` via SMBIOS/cloud-init | Simplest, deterministic |
| DNS SRV / A | `_kubeadm-join._tcp.<domain>`; agent uses `net.LookupSRV` | Flexible/HA; needs DNS at boot |
| Control-plane endpoint | Serve the service at `<control-plane-endpoint>:8443` | No extra discovery; ties to CP availability |
| DHCP option / mDNS | Custom DHCP option or Avahi | Only with controlled DHCP; mDNS is spoofable |
| Host metadata proxy | Proxmox-host service maps MAC/IP → VM config | Most cloud-like; most work; spoofing risk |

Trade-offs:

- No long-lived cluster secrets in VM config; solves HA cert-key expiry.
- Removes the token from SMBIOS/cloud-init long-term (only a short-lived enrollment
  token remains).
- New service to build/operate; in-cluster service is unavailable when the cluster is
  down (the first control plane still bootstraps the old way).
- Token lifecycle decisions: consume on first use (strict) vs allow reuse within TTL
  (friendlier to retries).

### D. Terraform-driven approaches

The Proxmox API **cannot mint Kubernetes tokens**; it can only run commands in the guest
(`agent/exec`) or write files (`agent/file-write`). Terraform options:

#### D1. `external` data source that execs `kubeadm token create` on the primary

- `data "external"` with `depends_on = [module.control_plane_primary]` runs a script that
  calls the PVE API `agent/exec` and returns the token.
- Worker modules reference the result.

Trade-offs:

- Runs on every plan/refresh, not "on node creation"; fails if the primary is down.
- Token in Terraform state.
- Token is embedded in worker SMBIOS → rotation changes every worker's VM resource,
  causing in-place updates or replacements.

#### D2. `kubernetes_secret_v1` bootstrap-token Secret

- Declarative; create the `bootstrap.kubernetes.io/token` Secret in `kube-system` with
  `expiration`.

Trade-offs:

- Provider credentials don't exist during the first apply (chicken-and-egg); needs a
  separate state/workspace after bootstrap.
- No auto-renew; Terraform won't notice expiry.
- Rotation still changes any VM config that references the token.

#### D3. Per-node post-boot delivery via `agent/file-write` + `tokenFile`

- A `terraform_data`/`null_resource` per node, `depends_on` the VM, runs a script that
  uses `agent/file-write` (or `agent/exec` with `input-data`) to write
  `/root/join-token`.
- `node-bootstrap` waits for the file (or is started by Terraform after the write).

Trade-offs:

- Token never appears in the VM resource → no SMBIOS churn.
- Requires `qemu-guest-agent` at first boot (install/enable in the image), which breaks
  the current "agent-last = bootstrapped" readiness signal; Terraform may mark the VM
  ready before the join finishes.
- `triggers_replace` cannot reliably detect node replacement (VM IDs are stable;
  `timestamp()` runs on every apply).
- Imperative ordering and retries, like remote-exec.
- Token still appears in API requests (Proxmox task/audit logs).

#### D4. Mint outside Terraform (CI / runbook) and pass via `TF_VAR_`

- Mint with `kubeadm token create --ttl …`, pass as `TF_VAR_bootstrap_token` or a
  per-node variable.

Trade-offs:

- Simplest and most explicit; Terraform stays declarative.
- Manual/CI coordination; token in state (sensitive).
- Changing a global token variable updates every VM's SMBIOS; per-node tokens limit the
  blast radius.

#### D5. Custom Terraform provider/resource (`join_token`)

- A resource with create/delete semantics and a TTL, backed by `kubeadm token create`.

Trade-offs:

- Proper lifecycle (`create`, `destroy` = delete token), no churn for unrelated VMs.
- Significant implementation and maintenance effort.

### E. Secret delivery channels

| Channel | Secret readable by | Size limit | Notes |
|---|---|---|---|
| SMBIOS | Any guest user; host/API | Tiny | Not secret; acceptable only for short-lived, single-use tokens |
| Cloud-init user-data | Host/API; Terraform state | Moderate | Not guest-world-readable |
| Cloud-init snippet (cicustom) | Host/API; Terraform state | Moderate | Overrides auto-generated user-data |
| HTTPS URL | Server/URL holders | Any | TLS uses host CA bundle; URL is a capability |
| PVE `agent/file-write` | Host/API | ~60 KiB (POST limit) | Needs guest agent + `VM.GuestAgent.FileWrite` |
| PVE `agent/exec` + `input-data` | Host/API | ~64 KiB (API) | Needs `VM.GuestAgent.Unrestricted`; input avoids argv |
| `tokenFile` (local file) | Guest users with access to the path | Tiny | Keep under `/root` (0700) |
| Vault / secret manager | Vault + consumer | Any | Bootstrap problem: the AppRole SecretID must reach the VM first |
| Encrypted user-data (age/SOPS) + vTPM | Key holders | Any | Key sealing to a vTPM; advanced; still visible to the hypervisor |

### F. Bootstrap implementation: shell vs Go

Bash (current):

- Pros: minimal dependencies, readable on a serial console, nothing to compile,
  systemd oneshot gives retries/journald.
- Cons: no types, `set -e` subtleties, `sed` templating, growing guard complexity,
  tests require stubbing.

Go agent:

- Pros: typed config, embedded templates, config validation, structured/redacted logs,
  retries/backoff, unit-testable, no secret on the command line, good fit for a join
  service or mTLS fetching.
- Cons: build pipeline (cross-compile, upload in Packer), harder console debugging, more
  code; does not by itself solve trust/secret distribution.

Middle ground: keep bash, split into functions with a `main` guard for bats tests,
generate role-specific `InitConfiguration`/`JoinConfiguration` from validated values
instead of parsing YAML, add ShellCheck.

### G. Managed / external systems

- **Cluster API**: a management cluster (plus workload clusters) mints per-Machine
  bootstrap tokens and certificate keys; secrets are delivered via the infra provider's
  user-data. Adds a management cluster but solves credential lifecycle and HA rolling
  joins.
- **Talos + Omni**: machine config delivered over the Talos API (mTLS); nodes enroll
  with short-lived join tokens; Omni delivers per-machine config over an authenticated
  channel; SecureBoot/TPM-backed disk encryption. The key idea is separating the
  enrollment token from cluster secrets.
- **k3s**: a single cluster token (or `k3s token create --ttl` agent tokens). Simpler,
  fewer moving parts, but still a long-lived token in config unless agent tokens are
  used.

---

## 4. Comparison summary

| Approach | Security | Complexity | HA join support | Terraform churn | New infra |
|---|---|---|---|---|---|
| Current (SMBIOS token, ttl 0, insecure skip) | Low | None | No | None | None |
| A. Hardened token-based | Medium | Low (periodic rotation) | Partial (cert key manual) | Low | None |
| B1. Cloud-init snippet + discovery file | Medium | Medium | Partial | Low | Snippets |
| B2. HTTPS discovery (static server) | Medium | Medium | Partial | Low | HTTPS server + CA |
| B3. tokenFile via agent | Medium | Medium–High | Partial | Low | Agent-at-boot |
| C. Join service | High | High | Yes | None | Go service + agent |
| D1. `external` data source on primary | Low–Medium | Medium | No | High | None |
| D2. `kubernetes` provider Secret | Medium | Medium | No | High if referenced by VMs | Separate state |
| D3. Post-boot agent delivery | Medium | High | Partial | Low | Agent-at-boot |
| D4. CI-minted `TF_VAR` | Medium | Low | Partial | Medium (global var) | CI/runbook |
| D5. Custom provider resource | High | High | Yes | None | Provider |
| CAPI | High | High | Yes | None | Management cluster |
| Talos/Omni | High | Medium–High | Yes | None | New OS/management plane |

---

## 5. Recommendation

### 5.1 Chosen approach: a hardened long-lived token

For this repo (single control plane, trusted homelab, declarative Terraform, and
ideally no SSH access to nodes), the best balance is to keep the static bootstrap token
and treat it as a **long-lived join password**, not a per-node secret. It is the only
option that keeps Terraform purely declarative with no new infrastructure.

Changes to make:

1. **Pin the CA.** Replace `--discovery-token-unsafe-skip-ca-verification` with
   `--discovery-token-ca-cert-hash sha256:<spki-hash>`. The hash is public; extract it
   once after `kubeadm init` and store it in `config/terraform.tfvars`. The CA persists
   on the data disk across replacements, so this is a one-time value per cluster.
2. **Pass the token via a `JoinConfiguration` file**, not `--token`, so it is not in
   `ps`/`/proc`. `node-bootstrap` already reads it from SMBIOS; write a `0600` config
   and run `kubeadm join --config`.
3. **Give the token a finite TTL**, or document `ttl: "0"` as accepted risk. A long TTL
   (e.g. `8760h`) plus deliberate rotation — mint a new token with
   `kubeadm token create`, update the variable, apply — bounds exposure. Existing nodes
   are unaffected by rotation; only new joins care.
4. **Account for where the token lands:**
   - SMBIOS is world-readable to guest users (acceptable on a trusted homelab).
   - `smbios.family` puts it in Terraform state; state is gitignored here, but use an
     encrypted remote backend and restrict access for anything beyond a lab.
   - It is still scoped: a bootstrap token authorizes TLS bootstrap (CSR creation /
     `cluster-info` read), not arbitrary Secrets.
5. **Optional:** deliver it through cloud-init user-data instead of SMBIOS to hide it
   from unprivileged guest users. That requires `cicustom`/snippets and re-including
   user/SSH config in the snippet, so it is not worth it just for this.

### 5.2 Why not the alternatives (declarative analysis)

- **Terraform-minted short-lived tokens** (`external` data source, `kubernetes_secret_v1`,
  `terraform_data` + agent exec) look declarative but are not. Data sources run on every
  plan, tokens land in state, rotating tokens embedded in VM resources churn every node,
  and `triggers_replace` cannot distinguish "node was replaced" from "someone ran plan".
  More moving parts, less predictability.
- **Post-boot `agent/file-write` + `tokenFile`** decouples the secret from the VM
  resource, but needs the guest agent before bootstrap (breaking the agent-last
  readiness signal) and re-introduces imperative ordering with retries.
- **Join service / CAPI / Talos** is the correct long-term answer for short-lived
  credentials, HA joins, or multiple clusters. These preserve declarativeness better
  than any Terraform trick — Terraform only creates VMs and the VM fetches credentials
  at boot, so no rotating secret enters Terraform config — but they add a service or a
  management plane to operate.

### 5.3 What the static token does not solve

**HA control-plane joins.** A replacement control plane with retained PKI can join
using its local certificates, but a control-plane node with a fresh disk (a new CP
node, initial secondary, or lost data) still needs a valid `kubeadm-certs` Secret
(`kubeadm init phase upload-certs --upload-certs`, 2h TTL). The primary refreshes the
Secret after init/join, but adding a new CP more than 2 hours after the primary's last
init/join still needs a refresh step (or a join service). Token rotation and fresh-disk
joins also require a valid bootstrap token; the static token alone does not manage its
lifecycle.

### 5.4 Decision guide

| Priority | Choice |
|---|---|
| Simplicity, single CP, trusted homelab | **Hardened static token** (this recommendation) |
| Short-lived tokens without new infra | Manual `kubeadm token create` per join + `TF_VAR` (declarative at apply time, one extra step) |
| HA, multiple clusters, or secret hygiene | Join service (Go) or CAPI; Talos/Omni if managed |
| Zero imperative steps with short-lived credentials | Only runtime-fetch (join service/CAPI/Talos) achieves this |

### 5.5 Evolution path

- **Now:** hardened static token.
- **When HA arrives:** automate certificate-key upload (join service or documented mint
  step), regardless of the worker-token approach.
- **If secret hygiene becomes a requirement:** adopt HTTPS discovery served by a join
  service (or CAPI/Talos), so Terraform config contains no rotating credentials.

---

## 6. Decision: dynamic Init/Join configuration

**Decision (2026-12-19):** replace the separate file-based discovery kubeconfig with
runtime-generated kubeadm configuration documents. `node-bootstrap.sh` generates an
`InitConfiguration` (primary, new cluster) or `JoinConfiguration` (joins, including an
HA primary replacement) from SMBIOS, merges it with the immutable base config into a
single parsed file, and passes that file to `kubeadm init` / `kubeadm join` via
`--config`.

### Files

| File | Owner | Contents |
|---|---|---|
| `/root/node-bootstrap/kubeadm-config.yaml` | Packer (`config/kubeadm-config.yaml`) | Immutable base: `ClusterConfiguration`, `KubeletConfiguration`, `KubeProxyConfiguration`. `kubernetesVersion` rendered at image build. |
| `/root/node-bootstrap/kubeadm-node-config.yaml` | `node-bootstrap.sh` (every run, mode `0600`) | Only `InitConfiguration` or `JoinConfiguration`. |
| `/root/node-bootstrap/kubeadm-config-parsed.yaml` | `node-bootstrap.sh` (every run, mode `0600`) | Fresh copy of the base with `controlPlaneEndpoint` set, plus the generated node config document appended. Passed to kubeadm. |

Generated node config by role:

- **primary-control (init path)** — `InitConfiguration` with
  `bootstrapTokens: [{token, ttl}]`, plus `certificateKey` in HA mode.
- **primary-control (HA join path)** — `JoinConfiguration` with
  `discovery.bootstrapToken` and `controlPlane` (`{}` when retained PKI exists, or
  `certificateKey` when the disk is fresh).
- **control** — `JoinConfiguration` with
  `discovery.bootstrapToken: {token, apiServerEndpoint, unsafeSkipCAVerification: true}`
  and `controlPlane` (`{}` with retained PKI, else `certificateKey`).
- **worker** — the same `JoinConfiguration` without `controlPlane`.

Primary bootstrap decision:

| Mode | Endpoint | Retained state | Action |
|---|---|---|---|
| single | any | any | `kubeadm init` |
| high-availability | reachable | any | `kubeadm join` |
| high-availability | unreachable | yes (`ca.crt` or etcd member dir) | wait for endpoint, then `kubeadm join` |
| high-availability | unreachable | no | `kubeadm init` |

`kubeadm init` still receives `--upload-certs` (HA) and the `--skip-token-print` /
`--skip-certificate-key-print` flags; the token and certificate key are no longer in
argv. After init/join on an HA primary, `kubeadm init phase upload-certs --upload-certs
--certificate-key <key> --skip-certificate-key-print` refreshes the `kubeadm-certs`
Secret so secondary replacements/new joins have a fresh 2h window. `kubeadm join` is
invoked as `kubeadm join --config <parsed>` (with `--ignore-preflight-errors=all` for
control-plane joins).

### Rationale

- The base config stays immutable and tied to the image build; runtime values are
  isolated in generated files that are cleanly overwritten on every retry.
- Discovery lives where the kubeadm v1beta4 API puts it (`JoinConfiguration`), so the
  template no longer needs a placeholder discovery kubeconfig, a CA fetch from
  `cluster-info`, or `secret`-bearing logic split across two formats.
- Moving `certificateKey` into `InitConfiguration`/`JoinConfiguration` removes it
  from the process command line while keeping it in a root-only (`0600`) file.
- Using join for an HA replacement primary (when the existing cluster is reachable)
  avoids re-running `kubeadm init` over existing etcd/PKI; retained PKI also avoids
  a dependency on the expiring `kubeadm-certs` Secret for replacement nodes.
- `InitConfiguration`/`JoinConfiguration` also gives a natural place for future fields
  such as `localAPIEndpoint.advertiseAddress` and config-level preflight settings.

### Trade-offs and caveats

- `unsafeSkipCAVerification: true` has the same trust level as the previous `curl -k`
  CA fetch. Switch to `discovery.bootstrapToken.caCertHashes` when CA pinning is
  desired.
- `kubeadm join --config <parsed>` ignores the base
  `ClusterConfiguration`/`KubeletConfiguration`/`KubeProxyConfiguration` documents and
  logs a warning for each; if clean join logs are required, point joins at
  `kubeadm-node-config.yaml` or trim the parsed file for join roles.
- The generated files contain the bootstrap token and (in HA) the certificate key;
  both are `0600` under `/root` (`0700`). SMBIOS remains the delivery channel and
  therefore still exposes them to the guest and Proxmox config.
- The base file must contain only the base kinds; appending a second
  `InitConfiguration`/`JoinConfiguration` would trigger kubeadm's duplicate-kind error.
- `kubeadm init` still needs the `--upload-certs` CLI flag to trigger the upload phase
  even though the key is in `InitConfiguration`.
- An HA primary join requires a valid bootstrap token in the cluster; if the token TTL
  has expired, the replacement primary cannot join and has no local `admin.conf` to
  mint a new token (with `ttl: 0` this does not arise). A fresh-disk control-plane join
  also requires a non-expired `kubeadm-certs` Secret.
- With retained state and an unreachable endpoint, the primary waits/retries rather
  than re-initializing; in a 2-node etcd cluster this will not recover until quorum
  exists (3+ CP nodes recommended for HA).
- Single-CP replacement still uses `kubeadm init` on retained etcd/PKI (unsupported
  upstream, accepted homelab tradeoff).
- This gives up the future HTTPS-URL/`tokenFile` discovery options described in B3
  unless file-based discovery is reintroduced (e.g. as part of a join service).

---

## 7. Open issues

- **HA joins**: replacement nodes with retained PKI join locally without the 2h
  Secret, and the primary refreshes the Secret after init/join; however a fresh-disk
  CP node added more than 2 hours later still needs an explicit cert refresh (or a
  join service). Token expiry can also block join-based replacement.
- **Readiness**: the provider waits for qemu-guest-agent; moving the agent install
  earlier (needed for agent-based delivery) decouples "VM ready" from "bootstrap done".
- **Terraform state**: tokens passed as variables or created by the `kubernetes`
  provider are stored in state; use an encrypted backend and short TTLs.
- **Churn**: any rotating token embedded in a VM resource updates every VM that
  references it on rotation.
- **Image hygiene**: machine-id/SSH host keys are not cleaned in the golden image.

---

## 8. References

- kubeadm join (token and file/HTTPS discovery):
  https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-join/
- kubeadm v1beta4 configuration API (`InitConfiguration`, `JoinConfiguration`,
  `JoinControlPlane`, `FileDiscovery`):
  https://kubernetes.io/docs/reference/config-api/kubeadm-config.v1beta4/
- kubeconfig v1 API (`tokenFile`, `auth-provider`, CA data):
  https://kubernetes.io/docs/reference/config-api/kubeconfig.v1/
- Proxmox QEMU agent API (exec, file-read/file-write):
  https://pve.proxmox.com/pve-docs/api-viewer/#/nodes/{node}/qemu/{vmid}/agent/exec
- Proxmox `input-data` for guest exec:
  https://lists.proxmox.com/pipermail/pve-devel/2020-March/042156.html
- Proxmox agent file read/write patch series:
  https://lists.proxmox.com/pipermail/pve-devel/2018-June/032287.html
- Proxmox granular guest-agent privileges (2025):
  https://lore.proxmox.com/pve-devel/20250717133711.84715-4.f.ebner@proxmox.com/
- Cluster API book: https://cluster-api.sigs.k8s.io/
- Talos: https://www.talos.dev/ — Omni: https://omni.siderolabs.com/
