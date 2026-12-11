# Airgap Deployment Runbook

This runbook covers deploying the CoCo pattern to a disconnected (airgapped)
OpenShift cluster using a **Quay registry** as the sole mirror target.

For a **plain Docker registry** (registry:2) alternative, see
[Appendix A](#appendix-a-plain-docker-registry-alternative).
Lab-specific environment notes are confined to
[Appendix B](#appendix-b-lab-specific-notes-not-part-of-the-pattern).

The values files are validated against the chart schema by
`make validate-schema`; the `Verify json schema` CI workflow runs the
same checks on every push and pull request.

## Qualified scope

**OCP 4.22** (connected + disconnected) is fully qualified on bare-metal
Intel TDX: 15/15 applications Synced+Healthy, CoCo TDX attestation
Affirming.

**OCP 5.0** is qualified on a narrower scope — **bare-metal Intel TDX,
OCP 5.0.2, RHCOS 9 payload** (`osImageStream: rhel-9`), both
connectivity modes.

What was live-qualified, and what was not:

- The live runs are recorded as committed cluster state on the deploy
  branches `deploy/ocp5-airgap-20261125` (disconnected) and
  `deploy/ocp5-connected-20261125` (connected). Those branches merge the
  feature content up to `34a5e85` and `00fc5a7` respectively.
- No feature-branch commit after those was live-run — including the
  pre-refinement head `f4b9e5f` (backup ref
  `backup/pr174-pre-refinement-20261126-1247`) and the current head of
  `feat/ocp5-compatibility`. Those are verified by the mocked
  `oc`/`skopeo` suites in `tests/` only. The 4.22 connected render differs from `main` only in
  document order and the embedded helm-values ConfigMap (the namespaces
  moved to map form, maintainer review on PR #174), plus — in airgap mode
  — the renamed `valueFiles` entry
  (`values-baremetal-airgap-4-22.yaml`); the rendered Namespace and
  OperatorGroup object sets are semantically identical, so the 4.22 path
  carries no new risk; the 5.0 path of the current head is
  **not** hardware-qualified.
- A 5.0 deploy of the current head should therefore be treated as
  pending a live run: the code paths it exercises (trust-anchor write,
  mirror verification, 5.0 overlays) are covered by the mocks, not by
  a cluster.

Two hard requirements:

- The node OS stream must match the payload the mirror carries: the
  qualified 5.0.2 deploy runs the **RHCOS 9** payload; the RHEL 10
  payload is unqualified (see the payload stream pin under
  Prerequisites and B-1).
- The mirror and the pattern values must agree on the minor:
  `IMAGESET_CONFIG=airgap/imageset-config-5.0.yaml` (not the 4.22
  default) with `global.clusterVersion: "5.0"`.

**Unverified on 5.0:** the RHEL 10 payload (`osImageStream: rhel-10`),
AMD SEV-SNP, GPU profiles, and every other topology (Azure peer-pods,
hub/spoke, HCP). Setting `global.clusterVersion: "5.0"` alone is
therefore NOT sufficient for a qualified 5.0 deploy — the imageset,
the payload stream and (for pre-DCAP-v0.27.0 clusters) the Intel DCAP
migration notes below all apply.

### Chart-version deltas (trustee `0.11.0`/`0.12.0`, sandboxed-policies `0.4.0`)

`trustee` 0.11.0 defaults `kbs.snp.vcekKdsUrl` to the online AMD KDS, so the chains that enable SNP
with no VCEK secrets — the baremetal chain (via `overrides/values-snp-vcek.yaml`) and
`values-baremetal-hub.yaml` — now render a KDS source where 0.10.2 rendered `OfflineStore`. With VCEK
secrets generated, `OfflineStore` is tried first and KDS is a fallback, so a cache miss on a connected
cluster now fetches from AMD; on an airgap cluster that miss is a failed egress attempt. Offline-only
deployments must add the pin to the trustee app's `overrides:` list, preserving the entries already
there:

```yaml
        - name: kbs.snp.vcekKdsUrl
          value: ""
```

That list is replaced wholesale by the `amd-snp` profile overlay, so the pin has to live in whichever
overlay assembles the list for the topology, never in the generated `overrides/values-snp-vcek.yaml`.
The `baremetal-hub` chain does not load that generated file at all, so generation alone does not
provision VCEK material for a hub.

`trustee` 0.11.0 also gates `kbs.extraSecrets` on `global.clusterPlatform != "Azure"`, which is why
the pattern no longer carries an Azure `extraSecrets: []` override.

`trustee` 0.12.0 keeps the 0.11.0 behavior above and makes the attestation policy strict by
default: an OutOfDate TDX TCB no longer passes appraisal unless an operator explicitly sets
`kbs.attestationPolicy.tdx.minimumTcbDate` (hardware tier 3) or `allowedAdvisoryIds` (tier 4)
on the trustee app. A bare-metal TDX deployment with a stale TCB must renew its TCB or add the
override to the trustee app's `overrides:` list before deploying.

## Architecture

```text
┌──────────────┐     ┌───────────────────┐     ┌─────────────────┐
│  Upstream    │────▶│  Quay Mirror      │────▶│  OpenShift SNO  │
│  Registries  │     │  (org: mirror)    │     │  (SNO)          │
│  (internet)  │     │                   │     │                 │
└──────────────┘     └───────────────────┘     └─────────────────┘
                            │                        │
                            │   ┌────────────────┐   │
                            └──▶│  Git HTTP      │◀──┘
                                │  Server (:8080)│
                                └────────────────┘

```

All image content is mirrored to a single Quay org. The cluster pulls
exclusively from the mirror (default catalogs disabled, IDMS/ITMS
redirect all upstream registries). The pattern source code is served
via a local Git HTTP server.

## Duration

| Phase | Description | Duration |
|---|---|---|
| A | Mirror preparation | ~4h (one-time) |
| B | Cluster install | ~35 min |
| C | Pattern deploy | ~2h |
| D | Secrets + attestation | ~30 min |
| **Total** | From ISO boot to 15/15 healthy | **~2.5-3h** |

---

## Prerequisites

### Mirror Content

Populate the mirror from a connected host (the imageset defaults to
`airgap/imageset-config-4.22.yaml` — no `IMAGESET_CONFIG` override is
needed for a 4.22 mirror; a 5.0 mirror must point at the 5.0 imageset):

```bash
# 4.22 mirror
make airgap-mirror MIRROR_REGISTRY=quay.example.com:443/mirror

# 5.0 mirror (version-specific imageset — REQUIRED on 5.0)
make airgap-mirror MIRROR_REGISTRY=quay.example.com:443/mirror \
     IMAGESET_CONFIG=airgap/imageset-config-5.0.yaml
```

The Quay mirror must contain all images the pattern resolves. Verify with
`skopeo list-tags` against each repository (the REST API is unreliable for org
robots). Key content:

- OCP release payload (exact installer version, e.g. 4.22.17)
- Operator catalogs (redhat, certified, community — v4.22)
- VP Helm charts (clustergroup, trustee, acm, etc.)
- VP utility images (utility-container, imperative-container, pattern-install;
  the bootstrap's mirroring step verifies pattern-install is present in the
  mirror and fails fast if not)
- Workload images (ubi9/httpd-24 and the kbs-access-curl init ubi9/ubi,
  both digest-pinned; plus a superseded ubi9/ubi digest kept for the
  hello-denied demo, whose denial must come from the pinned policy)
- Intel DCAP operator + QGS images
- Kyverno images — `ghcr.io/kyverno/*` plus the hook images
  `registry.k8s.io/kubectl` and `ghcr.io/kyverno/readiness-checker`
  (the kyverno chart itself is vendored in-repo at `charts/vendor/kyverno`;
  no kyverno OCI chart artifact is mirrored)
- hashicorp/vault (the version the chart resolves, e.g. 2.1.2-ubi)

**OCP 5.0 platform channel:** 5.0.2 is published only in `candidate-5.0`
(`stable-5.0`/`fast-5.0` graphs are at 5.0.1), so
`imageset-config-5.0.yaml` pins the platform to `candidate-5.0` with
min=max=5.0.2. Re-point the channel to `stable-5.0` once 5.0.2 is
promoted. The 4.22-stream oc-mirror binary resolves 5.0 platform pins
without issue (verified by dry-run).

**Intel DCAP channel migration (moving an existing cluster to 5.0 only):**
the version overlay pins the DCAP subscription per minor — 4.22 keeps the
`alpha` channel (`intel-tdx-dcap-operator` v0.1.0, AllNamespaces
OperatorGroup, matching `imageset-config-4.22.yaml`, which mirrors `alpha`
only); 5.0 pins `stable` (v0.27.0, OwnNamespace-only — the only channel in
the 5.0 catalog, matching `imageset-config-5.0.yaml`). A fresh 4.22
disconnected install therefore works unchanged, and 4.22 installs are never
migrated by this pattern. When you MOVE a cluster to 5.0, Intel does not
support an in-place upgrade from v0.1.0 to v0.27.0: on the 4.22 install,
delete the old subscription, OperatorGroup, CSV and CRs before redeploying
with `global.clusterVersion: "5.0"`.

### Imageset Pin Check (K16)

Pattern values pin the VP charts with a mix of ranges and exact pins:

| Chart | Pin |
|---|---|
| clustergroup | `0.9.60` (exact) |
| acm | `0.1.*` |
| hashicorp-vault | `0.1.11` (exact) |
| trustee | `0.12.0` (exact) |
| sandboxed-containers | `0.2.*` |
| sandboxed-policies | `0.4.0` (exact) |
| openshift-external-secrets | `0.0.*` |

The range pins resolve to the **newest version within each range** at
deploy time — not the range floor — so the imageset must mirror that
newest in-range tag (the exact pins are mirrored as-is). Run a range-check
before every deploy:

```bash
# For each chart pin in values-*.yaml, verify the newest in-range tag
# is present in the mirror
skopeo list-tags docker://<mirror>/validatedpatterns/<chart> | \
  python3 -c "import json,sys; tags=json.load(sys.stdin)['Tags']; print(sorted(tags))"

```

### Credentials and Certificates

```bash
# Mirror registry credentials (robot account)
export MIRROR_REGISTRY=quay.example.com:443/mirror  # org path included (Quay)
export MIRROR_USER=<robot-username>
export MIRROR_PASS=<robot-token>

# CA certificate chain
cp <quay-ca.pem> ~/.coco-pattern/registry-ca-cert.pem
cat <quay-ca.pem> > ~/combined-ca-bundle.pem

# Intel PCS API key (for PCK provisioning, 32 bytes, no trailing newline)
printf '%s' "<api-key>" > ~/.coco-pattern/intel-pcs-api-key

# DCAP collateral (collected on a connected host, ~30 day freshness)
# ~/.coco-pattern/dcap-offline/platform_collaterals.json

```

**Who consumes those credentials.** Two different mechanisms, exported in
the same shell:

- `oc-mirror` (`make airgap-mirror`) and `oc image mirror` authenticate
  from their **own registry auth file** — `--authfile`, defaulting to
  `${XDG_RUNTIME_DIR}/containers/auth.json` and then
  `~/.docker/config.json`. They do **not** read `MIRROR_USER`/`MIRROR_PASS`,
  so the robot account must be logged in there for the mirroring steps.
- `scripts/airgap-post-install.sh` (C-1) verifies that
  `pattern-install` exists in the mirror with `skopeo list-tags`. When
  both `MIRROR_USER` and `MIRROR_PASS` are set it writes a temporary
  **0600** authfile containing
  `{"auths":{"<mirror-host:port>":{"auth":"<base64 user:pass>"}}}`,
  passes it as `--authfile` and deletes it afterwards (the password never
  reaches a command line). When they are unset it falls back to
  `SKOPEO_AUTHFILE`, then to `~/pull-secret.json`.

A stock pull secret normally holds the Red Hat/Vendor pull credentials,
not the private Quay robot account, so leaving `MIRROR_USER`/`MIRROR_PASS`
unset on a private mirror makes the verification fail with an auth error
that names the source it tried. Either export the pair (as above) or
`export SKOPEO_AUTHFILE=<authfile containing the robot account>`.

### Values-Secret (Convention Location)

The values-secret file **must** be at `~/values-secret-<pattern>.yaml`.
The Ansible secret loader (`find_vp_secrets`) searches home-directory
conventions and falls back to the repository template — it never reads a
repo-local generated file.

```bash
# Generate (writes to ~/values-secret-<pattern>.yaml).
# This also (re)generates the marked pinned default-deny image-policy
# block — idempotent, and the file is untouched when nothing changes.
# Run BEFORE the first 'make load-secrets' of a fresh cluster: trustee
# (v1.2.1) serves secret resources from its start-time mount and does
# not roll on Secret changes, so a missing pinned key fails every CoCo
# pod closed. Export MIRROR_REGISTRY (the mirror root, org path
# included, matching global.mirrorRegistry) so the block carries the
# mirror-rewritten allow keys the guest pulls actually request.
export MIRROR_REGISTRY=quay.example.com:443/mirror
make gen-secrets

# Uncomment airgap blocks (registry CA, bootstrap secrets)
scripts/enable-airgap-secrets.sh

# Edit the bootstrap_secrets block for your mirror:
#   url: <mirror-host>:443/<org>/validatedpatterns
#   username: <robot-username>
#   password path: ~/.coco-pattern/registry-password
#
# Edit the registryCaCert block:
#   pem path: ~/.coco-pattern/registry-ca-cert.pem

```

### Disconnected value delta (deploy branch)

The committed tree is a working **connected** install; every disconnected
delta is a **config-only change on the deploy branch**. The disconnected
deploy branch used in validation differs from the connected one by exactly
these values:

```yaml
global:
  airgap: true
  mirrorRegistry: <mirror-root-including-org>          # e.g. quay.example.com:443/mirror
  clusterVersion: "<minor>"                            # e.g. "5.0" — selects the version overlay
main:
  clusterGroupName: baremetal
  git:
    repoURL: http://<git-host>:8080/coco-pattern.git   # served by scripts/git-http-server.py
    revision: <deploy-branch>
  patternsOperator:
    source: cs-community-operator-index-v<minor-dashed>   # 4.22 → v4-22, 5.0 → v5-0
  gitops:
    operatorSource: cs-redhat-operator-index-v<minor-dashed>
  multiSourceConfig:
    helmRepoUrl: <mirror-root-including-org>/validatedpatterns
```

**OCP 5.0 — payload stream pin (required):** the qualified 5.0 deploy
runs the **RHCOS 9** payload. Your install tooling must select that
stream when it generates the install configuration (B-1). Left unset,
the OCP 5.0 installer defaults to RHEL 10 — an unqualified payload (the
CoCo/kata/edk2 artifacts differ per stream; see the qualified-scope
section). 4.22 needs no pin (RHCOS 9 is its only stream).

The mirrored catalog names are version-derived (see the sharedValueFiles
tpl in `values-baremetal.yaml`): the airgap overlay is
`overrides/values-baremetal-airgap-<minor-dashed>.yaml` for every minor
(`4.22` → `values-baremetal-airgap-4-22.yaml`, `5.0` →
`values-baremetal-airgap-5-0.yaml`). A new minor needs its overlay file and
its `airgap/imageset-config-<minor>.yaml`.

- `global.mirrorRegistry` must equal `$MIRROR_REGISTRY` (org path included).
  The pinned-policy generator enforces this at generation time: with
  `global.airgap: true` it refuses to write unless `MIRROR_REGISTRY` is
  exported, and derives the mirror allow keys from it.

#### Workload image rewrite (`<chart>.image` helpers)

CoCo guest VMs pull their images directly — there is no IDMS/ITMS inside the
CVM, so a `registry.redhat.io/ubi9/...` reference cannot be redirected at
pull time. In airgap mode the workload charts (hello-openshift,
kbs-access-curl, kbs-access-sealed) rewrite each image against
`global.mirrorRegistry` in their `<chart>.image` helper, using the oc-mirror
source-path convention — the registry hostname is stripped and the mirror
root prefixed:

```text
registry.redhat.io/ubi9/httpd-24@sha256:...
  → quay.example.com:443/mirror/ubi9/httpd-24@sha256:...
```

The mirror root must include the org path for Quay targets (it is the same
value oc-mirror was pointed at). Three guards:

- an image already under the mirror root is returned unchanged (otherwise it
  would be double-prefixed: `.../mirror/mirror/ubi9/...`);
- the host is only stripped when the first segment actually looks like one
  (contains `.` or `:`, or is `localhost`) — a hostless reference such as
  `library/httpd:2.4` keeps its org segment;
- rendering fails fast when airgap mode is on and the mirror is unset or a
  placeholder — a missing value would otherwise surface as
  ImagePullBackOff inside the CVMs minutes later.

The helper is duplicated verbatim in the three path-rendered charts (they
cannot share a library template); keep the copies identical when editing.

- Step 3e of `scripts/airgap-post-install.sh` fails fast — before the
  Pattern CR is applied — if `main.multiSourceConfig.helmRepoUrl`,
  `main.gitops.operatorSource` or `main.patternsOperator.source` is missing
  or still the connected default while `global.airgap: true`.

### Git Server

The pattern source is served via a local Git HTTP server:

```bash
# Bare repos under ~/public_html/git/
# Smart HTTP on :8080 (started by airgap-post-install.sh step 9)

```

---

## Phase B: Cluster Install

### B-1: Generate the ISO

Generate the agent-based installer ISO with your own tooling. Whatever
produces the install configuration, it must:

- pin the **RHCOS 9** OS image stream on OCP 5.0 — the payload stream
  pin above; this needs installer tooling that supports OS image stream
  selection (OCP 5.0-era). 4.22 needs no selection (RHCOS 9 is its only
  stream).
- embed the oc-mirror `working-dir/cluster-resources`
  (IDMS/ITMS/CatalogSources) in the install configuration, so the cluster
  is born pulling from the mirror;
- include the mirror CA chain as the additional trust bundle
  (`~/combined-ca-bundle.pem`).

Those requirements land in two files that must already exist in the
`--dir` directory before `create image` runs — `install-config.yaml` and
`agent-config.yaml` (agent-based installs have no interactive prompt):
`additionalTrustBundle` takes the CA chain, `imageContentSources` takes
the oc-mirror `cluster-resources` mirrors, and the OS image stream pin is
the 5.0 platform setting in `install-config.yaml`.

```bash
openshift-install agent create image --dir <install-dir>

```

`<install-dir>` is the same directory B-2 and B-3 use (`auth/kubeconfig`
lands there).

One lab's reference invocation (its own tooling, not part of the
pattern) is recorded in
[Appendix B](#appendix-b-lab-specific-notes-not-part-of-the-pattern).

### B-2: Boot and Install

```bash
# Mount the ISO via your BMC's virtual media, one-time boot
# Wait for install (~35 min):
openshift-install agent wait-for install-complete \
  --dir <install-dir>

```

**Reachability requirement (OCP 5.0, disconnected): the cluster must be
able to reach the mirror during install.** On 5.0 the Machine Config
Operator's `OSImageStream` discovery pulls from the registry while the
cluster is still bootstrapping — before `install-complete`. If
pod-network access to the mirror is missing during bootstrap, the
install stalls and never recovers: the pattern's post-install steps
(C-1) run only after `install-complete` and cannot rescue a bootstrap
that is already stuck — there is no post-hoc remedy for an install that
never completes.

Symptoms (the install will not recover on its own):

- `oc get clusteroperators machine-config` → `Degraded=True`
- MCO logs report `OSImageStream` inspection timeouts against the
  registry
- the machine-config daemon stays stuck in the bootstrap phase and
  `openshift-install agent wait-for install-complete` never returns

If you see these, the install is already lost: destroy it, provide
pod→mirror reachability during bootstrap (a proxy, a mirror routed into
the pod network — whatever your platform offers), and reinstall. How the
qualification lab satisfies this in its faked airgap (host routing) is
recorded in
[Appendix B](#appendix-b-lab-specific-notes-not-part-of-the-pattern).

### B-3: Verify

```bash
export KUBECONFIG=<install-dir>/auth/kubeconfig
oc get clusterversion       # version, Available=True
oc get clusteroperators     # all Available
oc get nodes                # Ready

```

---

## Phase C: Pattern Deploy

### C-1: Airgap Post-Install

```bash
cd ~/coco-pattern

export MIRROR_REGISTRY=quay.example.com:443/mirror  # org path included (Quay)

make airgap-preflight   # prerequisites + values checks only, no cluster writes

scripts/airgap-post-install.sh

```

The bootstrap contains only what any disconnected deployment needs. A
site that fakes its airgap at the pod boundary (off-cluster egress via
the node host network, OVN `routingViaHost`) or wants a fixed
multi-repo checkout served over the Git server can run
`scripts/airgap-post-install-lab.sh` instead — a thin lab wrapper that
applies those two environment specifics first and then execs the
generic script (see
[Appendix B](#appendix-b-lab-specific-notes-not-part-of-the-pattern)).
A genuinely airgapped cluster does not need it.

This applies:

- IDMS/ITMS/CatalogSources from the oc-mirror workspace
- `mirrorSourcePolicy: NeverContactSource` on all mirror rules
- Repoints any default-catalog subscriptions to the mirrored catalogs
- Configures the Git HTTP server
- Creates the patterns-operator-config ConfigMap

Post-deploy safety net: `make airgap-repoint-subs` re-runs the
default-catalog subscription repoint standalone — safe at any time (e.g.
after MCH deploys its runtime subscriptions); ArgoCD-owned subscriptions
are skipped via the tracking-id annotation.

**Verify**: catalog pods Running.

### C-2: Deploy the Pattern

> **Read C-2a first.** The Pattern CR must point at the airgap Git server
> before this command runs; getting it wrong is silent (the install exits 0
> while the CR keeps an unreachable URL).

```bash
export PATTERN_DISCONNECTED_HOME=<quay-host>:443/<org>/validatedpatterns

./pattern.sh make install

```

This:

- Creates the patterns-operator Subscription (from the mirrored catalog)
- Creates the Pattern CR (from values-global.yaml)
- Creates the ArgoCD instance (vp-gitops namespace)
- Loads bootstrap secrets (the ArgoCD OCI chart-pull credential)

**Verify**: `Bootstrap phase: 1 secret(s) created` in the output.
If it says 0, the values-secret is not at the convention location.

#### C-2a: Point the Pattern CR at the airgap Git server (`TARGET_ORIGIN`)

`pattern.sh` renders the Pattern CR's `spec.gitSpec.targetRepo` from the Git
remote the deploy clone tracks. A clone that tracks the upstream GitHub
remote therefore produces a CR the disconnected cluster can never clone:

```text
status.errorMessage: … cloning pattern repo … no route to host
```

**Do this before the first `make install`.** Export `TARGET_ORIGIN` with the
name of the remote that resolves to the HTTP Git server — the same URL used
in `main.git.repoURL` — so the CR is born correct:

```bash
# Remote names vary per clone: `origin` is the HTTP server on the deploy
# host, while `github` tracks upstream. Pick the one whose URL is the HTTP
# Git server, then export its NAME (not its URL).
git remote -v

export TARGET_ORIGIN=origin            # the remote that IS the HTTP Git server
export TARGET_BRANCH=<deploy-branch>
export PATTERN_DISCONNECTED_HOME=<quay-host>:443/<org>/validatedpatterns
./pattern.sh make install
```

Patching the CR after the fact is **not** a durable fix. Verified on a live
airgap cluster: a later plain `./pattern.sh make install` (no
`TARGET_ORIGIN`) re-rendered
`--set main.git.repoURL="https://github.com/…"`, overwrote the patched
`targetRepo`, and **still exited 0** — its health check only reads ArgoCD
applications, so the run reports success while silently breaking the CR for
the next reconcile.

If a CR already exists with the wrong URL, repair it and then re-run *with*
`TARGET_ORIGIN` exported, so the value survives:

```bash
GIT_HTTP_URL=http://<git-host>:8080/coco-pattern.git   # the HTTP Git server
PATTERN_NS=$(oc get pattern -A -o jsonpath='{.items[0].metadata.namespace}')
PATTERN_NAME=$(oc get pattern -A -o jsonpath='{.items[0].metadata.name}')
oc patch pattern "$PATTERN_NAME" -n "$PATTERN_NS" --type merge \
  -p "{\"spec\":{\"gitSpec\":{\"targetRepo\":\"$GIT_HTTP_URL\"}}}"

export TARGET_ORIGIN=<remote-name-for-that-URL>
./pattern.sh make install
```

`make airgap-deploy-pattern` is **not** a substitute: it skips the remote
derivation, but on a cluster that already has a Pattern CR it is refused by
the `only one Pattern resource is allowed` admission webhook, and it targets
a different namespace than `pattern.sh` installs into. Making the two flows
compose is tracked upstream (see the PR's follow-up issue).

**Verify** (run this after *every* re-run, not just the first):

```bash
oc get pattern "$PATTERN_NAME" -n "$PATTERN_NS" \
  -o jsonpath='{.spec.gitSpec.targetRepo}{"\n"}'
# Expected: the HTTP Git server URL — a github.com URL here means the next
# reconcile will fail, even if `make install` just reported success
```

### C-3: Point the cluster proxy at the mirror CA, then verify it

**Step 1 — make the install-time bundle the cluster trust anchor.** The
install-time `--additional-trust-bundle` (B-1) writes the mirror CA into
`openshift-config/user-ca-bundle`, but that alone does **not** make it the
cluster trust bundle: `proxy/cluster.spec.trustedCA.name` stays empty, so
every `config.openshift.io/inject-trusted-cabundle` ConfigMap — including
the `trusted-ca-bundle` the clustergroup chart renders in `vp-gitops` —
gets populated with the default system bundle only. Without this step the
repo-server's first chart fetch fails:

```text
helm registry login quay.example.com:443 … x509: certificate signed by unknown authority
```

This is **step 7 of `scripts/airgap-post-install.sh`**
(`configure_cluster_trusted_ca`, airgap-gated and idempotent — it
validates the bundle with openssl, preserves any different existing trust
anchor, writes conditionally on the resourceVersion, and verifies the
injection reconciled). Because the bootstrap runs before the pattern
deploys, the injected ConfigMaps are born with the mirror CA already in
them — the post-deploy repo-server restart below is only needed when the
patch is applied *after* a pattern deploy (e.g. recovery on an existing
cluster; re-running the full script is the preferred way — every step is
idempotent):

If you must patch by hand (a full script re-run is not wanted), apply the
SAME preservation logic — never an unconditional merge patch, which
silently drops a different anchor the cluster already trusts:

```bash
# 1) Read the CURRENT anchor — abort if it is set to anything other than
#    user-ca-bundle or empty:
oc get proxy cluster -o jsonpath='{.spec.trustedCA.name}{"\n"}'
#    "" or "user-ca-bundle" → safe to continue; anything else → merge the
#    mirror CA into THAT bundle instead, do not repoint.

# 2) Only then patch (still check the readout afterwards):
oc patch proxy cluster --type merge \
  -p '{"spec":{"trustedCA":{"name":"user-ca-bundle"}}}'
oc get proxy cluster -o jsonpath='{.spec.trustedCA.name}{"\n"}'   # → user-ca-bundle
```

**Step 2 — roll the repo-server** (recovery path only, when step 1 was
applied after the pattern deploy) so the `fetch-ca` init container
re-concatenates the now-injected bundle (with the kube root CA) into the
CA bundle the repo-server uses:

```bash
oc rollout restart deployment/vp-gitops-repo-server -n vp-gitops
oc rollout status  deployment/vp-gitops-repo-server -n vp-gitops --timeout=5m
```

Both steps are safe to repeat: the `proxy` patch is a no-op when the field
already holds that value, while the `rollout restart` deliberately triggers
another rollout each time (that is what makes the bundle get picked up).
The patch is scripted as step 7 of `scripts/airgap-post-install.sh`
(fail-closed: it preserves a different existing trust anchor and verifies
the bundle was reconciled before continuing).

Verify once the pattern is deployed and `vp-gitops` exists:

```bash
oc get configmap trusted-ca-bundle -n vp-gitops \
  -o jsonpath='{.metadata.labels.config\.openshift\.io/inject-trusted-cabundle}'
# Expected: true

# The fetch-ca init container concatenated the injected bundle into the
# ca-bundles emptyDir, mounted at /etc/pki/tls/certs in the repo-server.
# Counting BEGIN lines only proves the bundle is non-empty — to prove the
# MIRROR CA specifically is in it, grep for its subject:
MIRROR_CA_SUBJECT=$(openssl x509 -in ~/.coco-pattern/registry-ca-cert.pem -noout -subject | sed 's/^subject=//')
echo "Looking for: $MIRROR_CA_SUBJECT"
oc exec -n vp-gitops deploy/vp-gitops-repo-server -- \
  grep -c "$MIRROR_CA_SUBJECT" /etc/pki/tls/certs/ca-bundle.crt
# Expected: >= 1 (0 means the mirror CA never reached the trust bundle —
# check that step 1 was applied and that the --additional-trust-bundle used
# at ISO build contained the mirror CA)
```

Bootstrap secrets are loaded by the pattern deploy (C-2); `make
load-bootstrap` is the standalone fallback.

#### C-3a: Recover a first sync that failed before the CA was trusted

If the pattern was deployed before C-3 was applied, the root application
is parked in `ComparisonError` with an x509 error and nothing downstream
syncs. After applying both C-3 steps, re-run the install and confirm the
root application recovers:

```bash
# TARGET_ORIGIN must stay exported — a plain re-run re-renders the CR's
# targetRepo from the tracked remote (see C-2a)
export TARGET_ORIGIN=<remote-name-for-the-HTTP-Git-URL>
./pattern.sh make install     # expect exit 0 and "All assertions passed"

oc get application coco-pattern-baremetal -n vp-gitops \
  -o jsonpath='{.status.sync.status}/{.status.health.status}{"\n"}'
# Expected: Synced/Healthy (or Progressing while waves converge)
```

If the root app still reports `failed to login to registry … x509`, the
mirror CA is not in the repo-server bundle — re-check the C-3 grep before
concluding anything else. A healthy repo-server with an incomplete bundle
is the failure mode this section exists to prevent.

### C-4: Known Timing Issues

Issues seen in disconnected deployments, and their current status:

#### MCE Subscription — FIXED (declarative)

The MCH operator creates the `multicluster-engine` subscription at
runtime; it used to be born on `redhat-operators` (the default catalog,
disabled in airgap) and block in `Installing`. The `acm.mce_operator.source`
override now renders the MCH's `mce-subscription-spec` annotation, so the
subscription is **born on the mirrored catalog** — no patching needed.

`make airgap-repoint-subs` remains the safety net for any other
runtime-created subscription that references a default catalog:

```bash
make airgap-repoint-subs
```

#### ITMS Org-Prefix — FIXED (at apply time)

The manual ITMS mirrors must include the org prefix for Quay targets.
`airgap/itms-manual-mirrors.yaml` uses the `__MIRROR_REGISTRY__` token,
substituted from `$MIRROR_REGISTRY` (org path included) when bootstrap
step 3b applies it — the mirrors always match the registry actually in
use. Verify:

```bash
# All mirrors should include /<org>/ (when the mirror uses an org)
oc get itms itms-manual-mirrors -o json | \
  python3 -c "import json,sys; [print(m['source'],'->',m['mirrors']) for m in json.load(sys.stdin)['spec']['imageTagMirrors']]"
```

#### Initdata Staleness (CVM workloads in CreateContainerError) — REMAINS

The `cc_init_data` annotation is immutable at pod creation. Pods wedged
only because the trust chain was not provisioned yet (KBS not running,
reference values not loaded) **self-heal**: the kubelet keeps retrying
and the pod starts once attestation succeeds. Only stale initdata
*content* requires pod recreation:

```bash
# Prerequisite: KBS Running and attestation returning 200
oc delete pod -n hello-openshift --all
oc delete pod -n kbs-access --all
```

The **image policy** has its own, quieter staleness mode this recreation
does not fix: the KBS serves the `security-policy` Secret's keys from a
snapshot taken at pod start and does not roll on Secret changes, so an
added or revoked workload digest needs the KBS pod itself recreated (a
pod-level delete — the operator reverts a rollout restart). Generation,
ordering and rotation live in the readme section "Updating the pinned
policy (Day 2 / upgrades)".

---

## Phase D: Secrets and Attestation

### D-1: Load Vault Secrets

```bash
# Waits for vault-0, then loads all secrets from the values-secret file
./pattern.sh make load-secrets

```

### D-2: PCK Provisioning (parallel with D-1)

```bash
export INTEL_PCS_API_KEY=$(cat ~/.coco-pattern/intel-pcs-api-key)
make dcap-pck-provision

# Restart the QGS to pick up the provisioned PCK
oc delete pod -n intel-dcap-operator-system -l app=intel-tdx-dcap-qgs

```

### D-3: Firmware Reference Values

```bash
# Collect from the live node (re-run if the node was reinstalled)
make collect-firmware-refvals
./pattern.sh make load-secrets   # reload with fresh values

```

---

## Verification

```bash
# All applications Synced+Healthy
oc get applications.argoproj.io -A --no-headers | \
  awk '$3!="Synced" || $4!="Healthy"'
# Expected: no output

# Attestation returning 200
oc logs -n trustee-operator-system deployment/trustee-deployment \
  --tail=5 | grep "attest.*200"

# CVM workloads pulling from the mirror
oc get pods -n hello-openshift -o jsonpath='{.items[0].spec.containers[0].image}'

```

---

## Appendix A: Plain Docker Registry Alternative

A plain Docker registry (registry:2) can be used instead of Quay. Include
the org path in `$MIRROR_REGISTRY` if your registry uses one (Quay: yes; a
plain registry:2: no). The key differences:

| Aspect | Quay | Docker registry |
|---|---|---|
| Content path | `/<org>/<repo>` (org prefix) | `/<repo>` (flat) |
| MIRROR_REGISTRY | `<host>:443/<org>` | `<host>:8443` (no org) |
| Authentication | Robot account (token) | htpasswd (init user) |
| CA | Quay CA chain | Self-signed CA |
| Setup | Pre-existing Quay | podman run registry:2 |

### Docker Registry Setup

```bash
# One-time: generate CA, htpasswd, config, and start the container
# (podman run registry:2). Credential helpers in the Makefile:
#   make cache-registry-ca       # copy the registry CA into ~/.coco-pattern/
#   make gen-mirror-helm-secret  # save the registry password (for the
#                                # ArgoCD OCI chart-pull secret)

# The MIRROR_REGISTRY does NOT include an org prefix:
export MIRROR_REGISTRY=<host>:8443

# All other configuration is the same, minus the org prefix:
#   helmRepoUrl: <host>:8443/validatedpatterns
#   image overrides: <host>:8443/ubi9/...
#   PATTERN_DISCONNECTED_HOME: <host>:8443/validatedpatterns
#   ITMS mirrors: <host>:8443/<path> (no org)

```

The Docker registry stores all manifest types (including OCI image indices
and hybrid manifests that Quay may reject). However, it lacks Quay's
org-based isolation, robot accounts, and API — use Quay where available.

## Appendix B: Lab-Specific Notes (not part of the pattern)

The disconnected qualification runs behind this runbook were produced in
a lab that **fakes its airgap**: the "disconnected" cluster has no
direct internet route, but off-cluster pod traffic leaves via the node
host network (OVN `routingViaHost`). That is one lab's environment
choice, not pattern functionality — everything in this appendix applies
to that lab only, and the main body of this runbook is the generic
procedure.

### Lab tooling: `labctl` (apac-lab-scripts)

The lab generates its install configuration with `labctl` from
`apac-lab-scripts` — internal lab tooling, not part of the pattern and
not needed to follow this runbook. Its B-1 equivalent:

```bash
labctl generate \
  --node <node-name> \
  --xlsx <lab-xlsx> \
  --ocp-version <version> \
  --os-image-stream rhel-9 \
  --output-dir <output-dir> \
  --mirror-resources ~/oc-mirror-workspace/working-dir/cluster-resources \
  --additional-trust-bundle ~/combined-ca-bundle.pem \
  --http-serve-path ~/public_html

```

`--os-image-stream rhel-9` selects the qualified RHCOS 9 payload stream
(B-1). The labctl output directory is `<output-dir>/<version>_build`.

### Bootstrap egress in the faked airgap

Because that lab enforces disconnection at the pod boundary, the B-2
reachability requirement means OVN `routingViaHost` must be on **before**
`install-complete` — the install never finishes without it (verified on
a strict install-first ordering: `wait-for install-complete` fails with
machine-config Degraded while the MCO times out inspecting the
image-stream registry). The qualified run therefore applied the
`routingViaHost` change early, before the full post-install bootstrap.
The pattern as shipped does not automate the pre-install form:
`scripts/airgap-post-install-lab.sh` (the lab wrapper around C-1) applies
it in a named "Lab step" phase before delegating to the generic
bootstrap, and cannot rescue a stalled bootstrap either.

A genuinely airgapped site does not normally hit this at all — the
mirror is in-environment and reachable from the pod network from first
boot, so no host routing is needed.
