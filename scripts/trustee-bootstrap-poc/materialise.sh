#!/usr/bin/env bash
# materialise.sh — the Infrastructure Operator's half of the POC, in one pass:
# key ceremony (once, then reused), PKI, offline TDX collateral, reference
# values, both Init-Data TOMLs, the CVM's resource policy, the sealed bundle and
# the ConfigMaps the charts do not render. Set FMSPC and SECRET_VALUE.
#
# Every run is a NEW generation: the bundle digest always moves, so re-run
# unlock.sh afterwards. No publish-only mode, no resume.
set -euo pipefail
umask 077 # everything written here is operator material

POC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$POC/../.." && pwd)
STATE=${STATE:-$HOME/trustee-bootstrap-poc}
TB=${TB:-$STATE/bin/trustee-bootstrap}
TB_SRC=${TB_SRC:-$STATE/trustee-bootstrap}
TREE=$STATE/tree CEREMONY=$STATE/ceremony
TRUSTEE_ROOT=/trustee/config
NS_TRUSTEE=trustee-bootstrap NS_WORK=hello-bootstrap
RESOURCE=default/hello/bootstrap
KBS_HOST=${KBS_HOST:-trustee-bootstrap-kbs.trustee-bootstrap.svc.cluster.local}
VALUES=${VALUES:-$REPO_ROOT/charts/coco-supported/trustee-bootstrap/values.yaml}
ROSTER=(alice bob) # fixed 2-of-2: unlock.sh releases the same two Shares
FMSPC=${FMSPC:?set FMSPC to this platform PCK FMSPC (12 hex digits, e.g. B0C06F000000)}
SECRET_VALUE=${SECRET_VALUE:?set SECRET_VALUE to the value the workload should receive}
REFVALUES_FILE=${REFVALUES_FILE:-$HOME/.coco-pattern/firmware-reference-values.json}
COLLATERAL_FILE=${COLLATERAL_FILE:-$HOME/.coco-pattern/dcap-offline/platform_collaterals.json}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for c in oc openssl python3 base64 sha256sum; do
    command -v "$c" >/dev/null || die "missing $c"
done
[ -x "$TB" ] || die "no trustee-bootstrap at $TB (see $POC/README.md)"
[ -f "$TB_SRC/deploy/examples/trustee-config/kbs.toml" ] || die "no trustee-bootstrap source at $TB_SRC"
[ -f "$REFVALUES_FILE" ] || die "no $REFVALUES_FILE (run: make collect-firmware-refvals)"
oc whoami >/dev/null || die "oc is not logged in"
# Connected only: a CoCo guest pulls its own images and has no registry
# credentials before a KBS exists (a confined guest cannot pull from a mirror).
[ "$(oc get imagedigestmirrorset,imagetagmirrorset -A -o name 2>/dev/null | wc -l)" = 0 ] ||
    die "this cluster has image mirrors; a confined guest cannot pull these images from one — connected clusters only"
mkdir -p "$TREE/storage/kbs" "$TREE/storage/repository" "$TREE/storage/reference_value" "$TREE/dcap" "$CEREMONY"

# One Key Ceremony per deployment; the shares never leave this machine. The
# chart pins the manifest digest (the helper checks it), so it is committed and
# reused: a new ceremony means new Shares and a new pin.
if [ ! -f "$CEREMONY/ceremony.json" ]; then
    log "key ceremony: 2 of ${ROSTER[*]}"
    "$TB" ceremony split --threshold 2 --holders "$(IFS=,; echo "${ROSTER[*]}")" --out-dir "$CEREMONY"
fi
for h in "${ROSTER[@]}"; do
    [ -s "$CEREMONY/$h.share" ] || die "$CEREMONY/$h.share is missing: move $CEREMONY aside and re-run"
done
MANIFEST_SHA=$(sha256sum "$CEREMONY/ceremony.json" | cut -d' ' -f1)
sed -i "s/^ceremonyManifestSha256: .*/ceremonyManifestSha256: \"$MANIFEST_SHA\"/" "$VALUES"
grep -q "^ceremonyManifestSha256: \"$MANIFEST_SHA\"$" "$VALUES" || die "could not pin the digest in $VALUES"

# The verifier reads collaterals from this file, so the guest needs no PCS
# egress. Only this platform's FMSPC and the TEE-wide entries are kept: the full
# collection covers every FMSPC Intel lists and would not fit the bundle.
DCAP=$TREE/dcap/platform_collaterals.json
if [ -f "$COLLATERAL_FILE" ]; then
    cp "$COLLATERAL_FILE" "$DCAP"
    log "collateral: from $COLLATERAL_FILE"
else
    oc -n trustee-operator-system get secret tdx-collateral \
        -o jsonpath='{.data.platform_collaterals\.json}' 2>/dev/null | base64 -d >"$DCAP" ||
        die "no TDX collateral: set COLLATERAL_FILE, or run 'make collect-dcap-collateral', or have Secret tdx-collateral/trustee-operator-system from an installed pattern"
    log "collateral: from Secret tdx-collateral/trustee-operator-system"
fi
python3 - "$DCAP" "$FMSPC" <<'PY'
import json, sys
path, fmspc = sys.argv[1:3]
doc = json.load(open(path))
col = doc["collaterals"]
mine = [e for e in col["tcbinfos"] if e["fmspc"].upper() == fmspc.upper()]
if len(mine) != 1:
    sys.exit(f"FMSPC {fmspc}: {len(mine)} tcbinfo entries in the collateral")
keep = ("pckcacrl", "qeidentity", "qeidentity_early", "tdqeidentity",
        "tdqeidentity_early", "certificates", "rootcacrl", "rootcacrl_cdp")
out = {"platforms": doc.get("platforms", []),
       "collaterals": {"tcbinfos": mine, **{k: col[k] for k in keep if k in col}}}
json.dump(out, open(path, "w"), separators=(",", ":"))
PY
log "collateral: FMSPC $FMSPC only ($(stat -c %s "$DCAP") bytes)"

# Trustee's TLS certificate must name a host no public CA can certify (`seal`
# enforces this too): guests pin it as kbs_cert. A new one each run is deliberate.
cp "$TB_SRC/deploy/examples/trustee-config/kbs.toml" "$TREE/kbs.toml"
cat >>"$TREE/kbs.toml" <<EOF

[attestation_service.verifier_config.dcap_verifier]
collateral_service = "file://$TRUSTEE_ROOT/dcap/platform_collaterals.json"
tcb_update_type = "early"
EOF
openssl ecparam -name prime256v1 -genkey -noout -out "$TREE/tls.key"
openssl req -new -key "$TREE/tls.key" -subj "/CN=$KBS_HOST" |
    openssl x509 -req -signkey "$TREE/tls.key" -days 365 -out "$TREE/tls.crt" -extfile \
        <(printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\n' "$KBS_HOST")
openssl ecparam -name prime256v1 -genkey -noout -out "$TREE/as-signer.key"
openssl req -x509 -new -key "$TREE/as-signer.key" -subj "/CN=Trustee AS signer" -days 365 -out "$TREE/as-signer.crt"
openssl genpkey -algorithm ed25519 | openssl pkey -pubout -out "$TREE/admin.pub"

# The Init-Data TOMLs come from the templates next to this script; the reference
# values go in the KBS RVPS layout. KBS's LocalFs layout encodes "/" in a
# resource path as \x2F.
WORK_INIT_SHA=$(python3 - "$TREE" "$STATE" "$KBS_HOST" "$REFVALUES_FILE" "$POC" <<'PY'
import hashlib, json, sys
tree, state, host, refvals, poc = sys.argv[1:6]
subs = {"POLICY": open(f"{poc}/agent-policy.rego").read(),
        "KBS_HOST": host, "CERT": open(f"{tree}/tls.crt").read()}
for name in ("cvm", "work"):
    body = open(f"{poc}/{name}-init.toml.tpl").read()
    for k, v in subs.items():
        body = body.replace("{{" + k + "}}", v)
    open(f"{state}/{name}-init.toml", "w").write(body)
values = json.load(open(refvals))
# The four claims the stock policy needs for hardware/configuration; the two
# event-log claims let its `executables` rule take the stronger tier.
needed = "rtmr_1 rtmr_2 mr_td xfam tdvfkernel tdvfkernelparams".split()
missing = [n for n in needed if not values.get(n)]
if missing:
    sys.exit(f"{refvals} has no reference value for {', '.join(missing)}")
for name in needed:
    json.dump({"version": "0.1.0", "name": name, "expiration": "2099-12-31T00:00:00Z",
               "value": values[name]}, open(f"{tree}/storage/reference_value/{name}", "w"),
              sort_keys=True)
json.dump({n: values[n] for n in needed}, open(f"{state}/reference-values.json", "w"),
          indent=2, sort_keys=True)
# The CVM's KBS resource policy — the piece trustee-bootstrap does not provide
# (its `policy build` writes the Operator Verifier's policy, not the CVM's):
# the secret goes only to a TEE the Attestation Service marked affirming whose
# Init-Data digest is exactly the workload's. TDX pads it to MRCONFIGID's 48.
work_sha = hashlib.sha256(open(f"{state}/work-init.toml", "rb").read()).hexdigest()
open(f"{tree}/storage/kbs/resource-policy.rego", "w").write('''package policy

import rego.v1

default allow := false

allow if {
\tcpu := input.submods.cpu0
\tcpu["ear.status"] == "affirming"
\tevidence := cpu["ear.veraison.annotated-evidence"]
\tevidence.init_data == "%s"
\tevidence.tdx.td_attributes.debug == false
}
''' % (work_sha + "0" * 32))
print(work_sha)
PY
)
# The resource itself; the shell writes it so the value never becomes an
# argument. The repository is rebuilt so a stale decision never gets sealed.
rm -rf "$TREE/storage/repository" "$TREE/storage/attestation_service_policy"
mkdir -p "$TREE/storage/repository"
printf '%s' "$SECRET_VALUE" >"$TREE/storage/repository/${RESOURCE//\//\\x2F}"
log "init-data: cvm + workload TOMLs in $STATE (workload sha256 $WORK_INIT_SHA), resource $RESOURCE"

# Seal to the ceremony manifest's recipient. `seal` runs the sealed-config
# checks first and writes nothing on failure: insecure kbs.toml, default
# resource policy, a publicly certifiable SAN, or a key/cert mismatch.
"$TB" seal --manifest "$CEREMONY/ceremony.json" --output "$STATE/.bundle.age.tmp" "$TREE"
[ -s "$STATE/.bundle.age.tmp" ] || die "seal produced no bundle"
BUNDLE_SHA=$(sha256sum "$STATE/.bundle.age.tmp" | cut -d' ' -f1)
mv -f "$STATE/.bundle.age.tmp" "$STATE/bundle.age"
log "sealed: sha256 $BUNDLE_SHA ($(stat -c %s "$STATE/bundle.age") bytes)"

# ConfigMaps, not Secrets: both ceremony artifacts are untrusted by design (the
# helper checks the manifest digest, the bundle is encrypted) and the
# certificate is public. Server-side apply, because the bundle is binary and a
# client-side apply would store it in the 256 KiB last-applied annotation.
size=$(stat -c %s "$STATE/bundle.age")
[ "$size" -le 700000 ] ||
    die "the sealed bundle is $size bytes, over the 700000-byte cap (base64 needs 4/3 of it, a ConfigMap holds 1048576); collect less collateral or re-seal"
for ns in "$NS_TRUSTEE" "$NS_WORK"; do
    oc get namespace "$ns" >/dev/null 2>&1 || oc create namespace "$ns" >/dev/null
done
oc apply --server-side -f - >/dev/null <<EOF
$(python3 - "$STATE" "$CEREMONY/ceremony.json" "$TREE/tls.crt" <<'PY'
import base64, gzip, json, sys, tomllib
state, manifest, cert = sys.argv[1:4]

def cm(name, ns, binary=None, data=None, labels=None):
    meta = {"name": name, "namespace": ns}
    if labels:
        meta["labels"] = labels
    out = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": meta}
    if binary:
        out["binaryData"] = binary
    if data:
        out["data"] = data
    return out

def b64(path):
    return base64.b64encode(open(path, "rb").read()).decode()

items = [
    cm("trustee-ceremony-manifest", "trustee-bootstrap", binary={"ceremony.json": b64(manifest)}),
    cm("trustee-sealed-bundle", "trustee-bootstrap", binary={"bundle.age": b64(f"{state}/bundle.age")}),
    # Only the workload's unlock gate mounts the certificate.
    cm("trustee-bootstrap-kbs-cert", "hello-bootstrap", binary={"tls.crt": b64(cert)}),
]
# INITDATA is the gzip+base64 form Kyverno injects as cc_init_data; the sibling
# keys and the label are the pattern's contract.
for ns, name, path in (("trustee-bootstrap", "trustee-bootstrap-cvm-initdata", "cvm-init.toml"),
                       ("hello-bootstrap", "initdata", "work-init.toml")):
    raw = open(f"{state}/{path}", "rb").read()
    data = tomllib.loads(raw.decode())["data"]
    items.append(cm(name, ns, labels={"coco.io/type": "initdata"},
                    data={"aa.toml": data["aa.toml"], "cdh.toml": data["cdh.toml"],
                          "policy.rego": data["policy.rego"], "version": "0.1.0",
                          "algorithm": "sha256",
                          "INITDATA": base64.b64encode(gzip.compress(raw, mtime=0)).decode()}))
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
)
EOF

# The cluster must store the bytes that were sealed, not something near them.
stored=$(oc -n "$NS_TRUSTEE" get configmap trustee-sealed-bundle -o jsonpath='{.binaryData.bundle\.age}' |
    base64 -d | sha256sum | cut -d' ' -f1)
[ "$stored" = "$BUNDLE_SHA" ] || die "the published bundle reads back as $stored, not $BUNDLE_SHA"

log "published"
log "  ceremony manifest sha256 $MANIFEST_SHA — pinned in the chart; commit it if it changed"
log "  sealed bundle sha256 $BUNDLE_SHA, workload init-data sha256 $WORK_INIT_SHA"
log "next: oc -n $NS_TRUSTEE delete pod -l app=trustee-bootstrap-cvm, then $POC/unlock.sh"
