# trustee-bootstrap POC

A second Trustee for the pattern, **inside a CoCo pod** — the Trustee CVM in
`trustee-bootstrap` (NodePort 30890 helper relay, KBS on 8080) — locked until
both operators (`alice`, `bob`) have appraised it, plus `hello-bootstrap`, whose
gate blocks its wave until the CVM answers. A proof of concept, not a
production unlock (see the PR that carries this branch for the design review);
the namespaces, ports, 8081 proxy and 2-of-2 roster are a **fixed contract**, not knobs.

Two scripts, no modes:

| Script | Role |
|---|---|
| `materialise.sh` | Infrastructure Operator: builds **one generation** — PKI, collateral, reference values, both Init-Data TOMLs, the CVM's resource policy — seals it into a bundle and publishes the ConfigMaps the charts do not render |
| `unlock.sh` | Security Operators: each holder builds their own Operator Policy and releases their Share; then waits for Trustee to serve |

Every `materialise.sh` run is a new generation (the bundle digest always moves:
a fresh key, and a new certificate). There is no publish-only mode and no
resume: a ceremony is not replayable, so a half-finished unlock starts from a
fresh CVM.

## Before the first run

One-time, on the operator machine (no Go on the host), from this deployment
branch. Every block inherits `STATE`; `$STATE/bin` must exist before the bind.

```sh
export STATE=${STATE:-$HOME/trustee-bootstrap-poc}
mkdir -p "$STATE/bin"
git clone https://github.com/butler54/trustee-bootstrap "$STATE/trustee-bootstrap" &&
  git -C "$STATE/trustee-bootstrap" checkout 849b1127e7859ab2a55a88a3320156cda5d7db75
podman run --rm -v "$STATE/trustee-bootstrap:/src:Z" -v "$STATE/bin:/out:Z" -w /src docker.io/library/golang:1.26.4-alpine \
  sh -c 'CGO_ENABLED=0 go build -trimpath -o /out/trustee-bootstrap ./cmd/trustee-bootstrap'
```

Then the two collections. `materialise.sh` prefers a local collateral file
(`$COLLATERAL_FILE`, default `~/.coco-pattern/dcap-offline/…`) over the
pattern's `tdx-collateral` Secret, so a fresh cluster works. `FMSPC` has no
default: it is this platform's PCK family, a `tcbinfos[].fmspc` key in the
collateral or the `FMSPC` field of any TDX quote.

```sh
export FMSPC=B0C06F000000                       # this platform's value
export SECRET_VALUE=<disposable canary>         # see "the served value" below
make collect-firmware-refvals                    # ~/.coco-pattern/firmware-reference-values.json
make collect-dcap-collateral                     # ~/.coco-pattern/dcap-offline/platform_collaterals.json
```

Connected bare-metal TDX only: a mirrored cluster has no copy of these images
and a confined guest cannot pull them, so `materialise.sh` refuses a cluster
with IDMS/ITMS before it starts.

**The served value must be a disposable canary, never a real secret**: the
workload serves it over an unauthenticated, cleartext HTTP Route. It is written
into the sealed bundle and never printed by these scripts.

## Run

`pattern.sh make install` deploys the chart; the CVM pod stays Pending until the
Unlock Ceremony, so run the install in one shell and the ceremony in another.

```sh
./scripts/trustee-bootstrap-poc/materialise.sh    # new generation + publish
oc -n trustee-bootstrap delete pod -l app=trustee-bootstrap-cvm   # the new pod reads the new bundle
./scripts/trustee-bootstrap-poc/unlock.sh         # 2-of-2, then wait for serving
oc -n hello-bootstrap rollout restart deploy/hello-bootstrap      # refetch what this generation serves
```

The first run also pins `ceremonyManifestSha256` in the chart's `values.yaml`
(the ceremony is created once and reused, so later runs leave it alone); commit
that digest if it changed.

## Lifecycle

| Action | What is needed |
|---|---|
| Re-test the unlock (reboot, demo, or after an upgrade with an unchanged TCB) | `oc delete pod` the CVM, then `unlock.sh` — the same bundle unlocks again |
| Any change to a payload (canary, certificate, Init-Data, reference values) | `materialise.sh`, delete the CVM pod, `unlock.sh` |
| Kata, OSC, firmware or OS stream changed | recollect reference values first: the measured values moved |
| Collateral or the 365-day certificates age out | `materialise.sh` (a refresh is a new generation) |

## Limits worth stating

The Init-Data digest binds the guest's *configuration* (AA/CDH settings and the
permissive Kata Agent policy — `CreateContainerRequest`/`PullImageRequest` are
allowed), not a container image, so a host can still substitute images for a
guest whose Init-Data was accepted; only the negative control (another Init-Data
is refused) was shown. Neither Init-Data sets `image_security_policy_uri`, so
neither guest consults the pattern's `pinned` image-security policy either — the
PoC opts out of image enforcement. "No egress" means **for collateral** only: the guest
still pulls its own images and the KBS image, which is why this is connected-only.
