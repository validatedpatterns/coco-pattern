#!/usr/bin/env bash
# Offline test for materialise.sh (fake oc + trustee-bootstrap, no cluster).
# What it must prove now that every run is a new generation: the sealed bytes
# reach the cluster byte-identically, the Init-Data the resource policy binds is
# the Init-Data the ConfigMap carries, a rejected or oversized publication fails
# loudly and touches nothing, and two runs produce two different bundles.
set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$REPO/scripts/trustee-bootstrap-poc/materialise.sh
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tb-test.XXXXXX"); trap 'rm -rf "$TMP"' EXIT; fail=0
ok() { printf 'ok    %s\n' "$*"; }; bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
mkdir -p "$TMP/bin" "$TMP/tb-src/deploy/examples/trustee-config" "$TMP/state" "$TMP/store"
printf 'session_storage_type = "Memory"\n' >"$TMP/tb-src/deploy/examples/trustee-config/kbs.toml"
printf '%s\n' '{"rtmr_1":["aa11"],"rtmr_2":["bb22"],"mr_td":["cc33"],"xfam":["dd44"],"tdvfkernel":["ee55"],"tdvfkernelparams":["ff66"]}' >"$TMP/refvals.json"
cat >"$TMP/collateral.json" <<'EOF'
{"platforms": [], "collaterals": {"version": 4, "pck_certs": [], "pckcacrl": {"processorCrl": "ab"},
 "tcbinfos": [{"fmspc": "B0C06F000000", "tdx_tcbinfo_early": {}}, {"fmspc": "00906F000000", "t": {}}],
 "qeidentity_early": {"e": {}}, "tdqeidentity_early": {"e": {}}, "rootcacrl": "ab", "rootcacrl_cdp": "http://x",
 "certificates": {"TCB-Info-Issuer-Chain": "%0A"}}}
EOF
# Fake CLI in the real artifact format. `seal` mixes in a nonce, like age's
# fresh file key, so a second run must produce a different digest.
cat >"$TMP/bin/trustee-bootstrap" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$FAKE_TB_LOG"
args=$* cmd=$1 out=; while [ $# -gt 0 ]; do case "$1" in --out-dir|--output) out=$2;; esac; shift; done
case "$cmd" in
  ceremony) printf '%s\n' '{"version":1,"key_id":"00","threshold":2,"recipient":"age1t","shares":[' '{"index":1,"holder":"alice","commitment":"sha256:a1"},' '{"index":2,"holder":"bob","commitment":"sha256:b2"}]}' >"$out/ceremony.json"
    printf '{"version":1,"key_id":"00","index":1}\n' >"$out/alice.share"
    printf '{"version":1,"key_id":"00","index":2}\n' >"$out/bob.share";;
  seal) tree=${args##* }; [ -f "$tree/kbs.toml" ] || { echo "fake cli: no tree at $tree" >&2; exit 2; }
    { printf 'sealed %s:' "$RANDOM$RANDOM"; find "$tree" -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum; } >"$out"
    [ -z "${FAKE_SEAL_BYTES:-}" ] || python3 -c 'import sys; sys.stdout.write("x"*int(sys.argv[1]))' "$FAKE_SEAL_BYTES" >>"$out";;
  *) echo "fake cli: unexpected command $cmd" >&2; exit 2;;
esac
EOF
# Fake oc: models server-side apply only (the real script must not rely on the
# 256 KiB last-applied annotation), and stores only what a successful apply sent.
cat >"$TMP/bin/oc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "oc $*" >>"$FAKE_OC_LOG"
ns=; while [ $# -gt 0 ]; do case "$1" in -n) ns=$2; shift;; *) break;; esac; shift; done
case "$*" in
  whoami) echo system:admin;;
  "get namespace "*) [ -f "$FAKE_STORE/ns.${*##* }" ];;
  "create namespace "*) : >"$FAKE_STORE/ns.${*##* }"; echo created;;
  *"get secret tdx-collateral"*) base64 -w0 "$FAKE_COLLATERAL";;
  *"get configmap trustee-sealed-bundle -o jsonpath="*) base64 -w0 "$FAKE_STORE/bundle.age" 2>/dev/null || exit 1;;
  "apply --server-side -f -") cat >"$FAKE_STORE/in.json"
    python3 - "$FAKE_STORE" "${FAKE_REJECT_APPLY:-}" "$FAKE_OC_LOG" <<'PY'
import base64, json, sys
store, reject, log = sys.argv[1:4]
doc = json.load(open(f"{store}/in.json"))
with open(log, "a") as out:
    for cm in doc.get("items") or [doc]:
        name, ns = cm["metadata"]["name"], cm["metadata"]["namespace"]
        if name == reject:
            sys.exit(f"Error from server: the test rejected {name}")
        for k, v in (cm.get("binaryData") or {}).items():
            open(f"{store}/{k}", "wb").write(base64.b64decode(v))
        for k, v in (cm.get("data") or {}).items():
            open(f"{store}/{name}.{k}", "w").write(v)
        out.write(f"stored {ns}/{name}\n")
PY
    ;;
  *) echo "fake oc: unexpected: $*" >&2; exit 2;;
esac
EOF
chmod +x "$TMP/bin/trustee-bootstrap" "$TMP/bin/oc"
export PATH="$TMP/bin:$PATH" HOME="$TMP" FAKE_OC_LOG="$TMP/oc.log" FAKE_TB_LOG="$TMP/tb.log"
export FAKE_STORE="$TMP/store" FAKE_COLLATERAL="$TMP/collateral.json"
export REFVALUES_FILE="$TMP/refvals.json" COLLATERAL_FILE="$TMP/collateral.json" VALUES="$TMP/values.yaml"
export STATE="$TMP/state" TB="$TMP/bin/trustee-bootstrap" TB_SRC="$TMP/tb-src" SECRET_VALUE=shh-1 FMSPC=B0C06F000000
: >"$FAKE_OC_LOG"; : >"$FAKE_TB_LOG"; cp "$REPO/charts/coco-supported/trustee-bootstrap/values.yaml" "$VALUES"
L="$TMP/last.log"
run_ok() { local n=$1; shift; if env "$@" "$SCRIPT" >"$L" 2>&1; then ok "$n"; else bad "$n"; tail -5 "$L"; fi; }
run_bad() { local n=$1; shift; if env "$@" "$SCRIPT" >"$L" 2>&1; then bad "$n"; else ok "$n"; fi; }
say() { if grep -q -- "$1" "$L"; then ok "$2"; else bad "$2"; fi; }
stored_bundle() { sha256sum "$FAKE_STORE/bundle.age" | cut -d' ' -f1; }

run_ok "materialise.sh exits 0"
if grep -q shh-1 "$L" "$FAKE_OC_LOG"; then bad "the secret value never printed or logged"; else ok "the secret value never printed or logged"; fi
say "collateral: from $TMP/collateral.json" "the collateral source is logged"
if python3 - "$TMP" <<'PY'
import base64, gzip, hashlib, json, os, sys, tomllib
t = sys.argv[1]
ck = lambda n, c: sys.exit(f"FAIL: {n}") if not c else None
raw = open(f"{t}/state/work-init.toml", "rb").read(); cvm = open(f"{t}/state/cvm-init.toml", "rb").read()
ck("both Init-Data TOMLs parse", tomllib.loads(raw.decode()) and tomllib.loads(cvm.decode()))
ck("no staging directory survives", not os.path.exists(f"{t}/state/.staging"))
ck("the workload Init-Data names one SAN and pins kbs_cert",
   "kbs_cert" in raw.decode() and raw.decode().count("subjectAltName") == 0)
ck("the CVM's Init-Data points at the helper proxy", b"127.0.0.1:8081" in cvm)
sealed = open(f"{t}/state/bundle.age", "rb").read()
ck("the cluster stores the sealed bytes", open(f"{t}/store/bundle.age", "rb").read() == sealed)
init = open(f"{t}/store/initdata.INITDATA", "rb").read()
ck("the published INITDATA decodes to the TOML the policy binds",
   gzip.decompress(base64.b64decode(init)) == raw)
ck("the Init-Data ConfigMap carries the pattern's contract",
   open(f"{t}/store/initdata.cdh.toml").read().count("kbs_cert") == 1
   and open(f"{t}/store/initdata.policy.rego").read().startswith("package agent_policy"))
ck("the cvm init-data ConfigMap is published too", os.path.getsize(f"{t}/store/trustee-bootstrap-cvm-initdata.INITDATA") > 0)
ck("the resource policy binds the TDX-padded digest",
   hashlib.sha256(raw).hexdigest() + "0" * 32 in open(f"{t}/state/tree/storage/kbs/resource-policy.rego").read())
ck("the gate certificate is the one published", open(f"{t}/store/tls.crt", "rb").read() == open(f"{t}/state/tree/tls.crt", "rb").read())
for n, v in {"rtmr_1": ["aa11"], "mr_td": ["cc33"], "tdvfkernelparams": ["ff66"]}.items():
    e = json.load(open(f"{t}/state/tree/storage/reference_value/{n}"))
    ck(f"RVPS entry {n}", e["name"] == n and e["value"] == v and "expiration" in e)
c = json.load(open(f"{t}/state/tree/dcap/platform_collaterals.json"))["collaterals"]
ck("the collateral is trimmed to this FMSPC and the verifier's keys",
   [e["fmspc"] for e in c["tcbinfos"]] == ["B0C06F000000"]
   and {"pckcacrl", "qeidentity_early", "tdqeidentity_early", "certificates", "rootcacrl"} <= set(c)
   and not {"pck_certs", "version"} & set(c))
ck("kbs.toml points the verifier at the sealed collateral",
   'collateral_service = "file:///trustee/config/dcap/platform_collaterals.json"' in open(f"{t}/state/tree/kbs.toml").read())
PY
then ok "the sealed material is self-consistent"; else bad "the sealed material is self-consistent"; fi
if grep -qx "stored hello-bootstrap/trustee-bootstrap-kbs-cert" "$FAKE_OC_LOG" &&
   ! grep -qx "stored trustee-bootstrap/trustee-bootstrap-kbs-cert" "$FAKE_OC_LOG" &&
   ! grep -q "delete configmap" "$FAKE_OC_LOG"; then ok "the gate certificate is published only to the workload, without deleting"; else bad "the gate certificate publication"; fi
if grep -q "apply --server-side -f -" "$FAKE_OC_LOG" && ! grep -qE "apply -f -|--force-conflicts" "$FAKE_OC_LOG"; then
    ok "publication is server-side, so nothing lands in last-applied-configuration"; else bad "publication is not server-side"; fi

# One run, one generation: the digest must move, and the cluster must follow it.
b1=$(stored_bundle); w1=$(sha256sum "$STATE/work-init.toml" | cut -d' ' -f1)
run_ok "a second run succeeds"
b2=$(stored_bundle)
if [ "$b1" != "$b2" ] && [ "$(sha256sum "$STATE/bundle.age" | cut -d' ' -f1)" = "$b2" ]; then
    ok "a re-run is a new generation and the published bytes follow it"; else bad "a re-run reused the bundle or published stale bytes"; fi
if [ "$w1" != "$(sha256sum "$STATE/work-init.toml" | cut -d' ' -f1)" ]; then
    ok "the Init-Data moves with the new certificate"; else bad "the Init-Data was reused across generations"; fi

run_bad "FMSPC is required" FMSPC=; say "set FMSPC" "the failure names FMSPC"
run_bad "SECRET_VALUE is required" SECRET_VALUE=
run_bad "materialising without collateral fails loudly" COLLATERAL_FILE=/nonexistent FAKE_COLLATERAL=/nonexistent
if grep -q "collect-dcap-collateral" "$L" && grep -q "tdx-collateral" "$L"; then ok "the failure names both sources and the collection command"; else bad "the no-collateral failure is not actionable"; fi
b3=$(stored_bundle)
run_bad "an oversized bundle fails loudly" FAKE_SEAL_BYTES=700001; say 700000 "the failure names the ConfigMap limit"
if [ "$b3" = "$(stored_bundle)" ]; then ok "an oversized bundle publishes nothing"; else bad "an oversized bundle reached the cluster"; fi
run_bad "a publication the cluster rejects fails loudly" FAKE_REJECT_APPLY=trustee-sealed-bundle
if [ "$b3" = "$(stored_bundle)" ]; then ok "a rejected publication leaves the stored bundle intact"; else bad "a rejected publication touched the store"; fi
mkdir -p "$TMP/state-noshare"; cp -a "$STATE/ceremony" "$TMP/state-noshare/"; rm "$TMP/state-noshare/ceremony/bob.share"
run_bad "an incomplete ceremony fails loudly" STATE="$TMP/state-noshare"
say "move .* aside" "the failure says to move the ceremony aside"
if [ "$fail" -eq 0 ]; then echo "all materialise.sh tests passed"; else echo FAILED; exit 1; fi
