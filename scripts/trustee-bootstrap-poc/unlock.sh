#!/usr/bin/env bash
# unlock.sh — the Security Operators' half: each holder builds their own
# Operator Policy from the reviewed Init-Data and releases their Share through
# the Helper's relay. Prints nothing secret. STATE must hold the generation
# materialise.sh built: that is how the Shares and the bundle digest agree.
#
# A ceremony is not resumable — the Shares are spent for a boot — so a
# half-finished unlock starts from a fresh CVM.
set -euo pipefail
umask 077

POC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE=${STATE:-$HOME/trustee-bootstrap-poc}
TB=${TB:-$STATE/bin/trustee-bootstrap}
TREE=$STATE/tree CEREMONY=$STATE/ceremony
NS_TRUSTEE=trustee-bootstrap NS_WORK=hello-bootstrap
ROSTER=(alice bob) # fixed 2-of-2, matching the ceremony materialise.sh splits
RESOURCE=default/hello/bootstrap
CVM_WAIT=${CVM_WAIT:-900} STATUS_TIMEOUT=${STATUS_TIMEOUT:-30} APPROVE_TIMEOUT=${APPROVE_TIMEOUT:-180}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -x "$TB" ] || die "no trustee-bootstrap at $TB (see $POC/README.md)"
oc -n "$NS_TRUSTEE" get deployment trustee-bootstrap-cvm >/dev/null 2>&1 ||
    die "no Trustee CVM in $NS_TRUSTEE: install the pattern first (README, Run)"
[ -s "$STATE/bundle.age" ] || die "no $STATE/bundle.age: run $POC/materialise.sh first"
for f in cvm-init.toml reference-values.json; do
    [ -s "$STATE/$f" ] || die "no $STATE/$f: run $POC/materialise.sh first"
done
for h in "${ROSTER[@]}"; do
    [ -s "$CEREMONY/$h.share" ] || die "no $CEREMONY/$h.share: run $POC/materialise.sh first"
done
BUNDLE_SHA=$(sha256sum "$STATE/bundle.age" | cut -d' ' -f1)

# The Share is in memory while a verifier runs; keep the CLI's run directory on
# tmpfs so it never touches disk.
case $(df --output=fstype "${XDG_RUNTIME_DIR:-/nonexistent}" 2>/dev/null | tail -1) in
tmpfs) ;;
*)
    XDG_RUNTIME_DIR=/dev/shm/trustee-bootstrap-xdg
    mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR" && export XDG_RUNTIME_DIR
    ;;
esac

# A helping pod that is already serving has spent its Shares: refuse, rather
# than silently no-op or confuse the operator with a relay that never answers.
if oc -n "$NS_TRUSTEE" wait --for=condition=Available deploy/trustee-bootstrap-cvm --timeout=5s >/dev/null 2>&1; then
    die "the CVM is already serving: the ceremony cannot be replayed; recreate it first: oc -n $NS_TRUSTEE delete pod -l app=trustee-bootstrap-cvm"
fi

NODE_IP=$(oc get node -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' |
    tr ' ' '\n' | grep -E '^[0-9.]+$' | head -1)
NODEPORT=""
until [ -n "$NODEPORT" ]; do
    NODEPORT=$(oc -n "$NS_TRUSTEE" get service trustee-bootstrap-helper -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || true)
    [ -n "$NODEPORT" ] || sleep 5
done
EP=${ENDPOINT:-http://$NODE_IP:$NODEPORT}
log "endpoint $EP, bundle $BUNDLE_SHA"

# `status` fails while the helper is not listening, so this is the readiness wait.
deadline=$((SECONDS + CVM_WAIT))
until timeout "$STATUS_TIMEOUT" "$TB" status --endpoint "$EP" >/dev/null 2>&1; do
    [ $SECONDS -lt "$deadline" ] ||
        die "the helper did not answer within ${CVM_WAIT}s: oc logs -n $NS_TRUSTEE -l app=trustee-bootstrap-cvm -c bootstrap-helper"
    sleep 5
done

release() {
    local op=$1 attempt
    "$TB" policy build \
        --init-data "$STATE/cvm-init.toml" \
        --reference-values "$STATE/reference-values.json" \
        --accept-tee tdx --allow-untested-profiles \
        --bundle-sha256 "$BUNDLE_SHA" \
        --manifest "$CEREMONY/ceremony.json" \
        --share-file "$CEREMONY/$op.share" \
        --out-dir "$STATE/policy/$op"
    for attempt in 1 2; do
        timeout "$APPROVE_TIMEOUT" "$TB" approve --endpoint "$EP" \
            --policy "$STATE/policy/$op" --share-file "$CEREMONY/$op.share" && return 0
        # The guest's CDH makes one attempt with a stale token, and an
        # acceptance can land while the response is lost, so one retry then the
        # serving state decides.
        [ "$attempt" = 1 ] || break
        log "operator $op: retrying"
        sleep 5
    done
    if oc -n "$NS_TRUSTEE" wait --for=condition=Available deploy/trustee-bootstrap-cvm --timeout=120s >/dev/null 2>&1; then
        log "operator $op: Trustee is serving, so the Share was accepted despite the error"
        return 0
    fi
    die "operator $op: the helper refused the Share twice and Trustee is not serving"
}

for op in "${ROSTER[@]}"; do
    log "operator $op: build policy, release share"
    release "$op"
done

# All Shares in means the helper unseals, publishes Trustee's tree and exits;
# its endpoint disappearing is the success path. The readiness probe is a real
# HTTPS /healthz, so Available means serving.
timeout "$STATUS_TIMEOUT" "$TB" status --endpoint "$EP" >/dev/null 2>&1 ||
    log "the helper published Trustee's tree and exited"
oc -n "$NS_TRUSTEE" wait --for=condition=Available deploy/trustee-bootstrap-cvm --timeout="${CVM_WAIT}s" ||
    die "the CVM is not serving after the unlock: oc logs -n $NS_TRUSTEE -l app=trustee-bootstrap-cvm"
log "Trustee is serving this generation's bundle and certificate"

# Best effort: the workload caches the secret at start, so a pod older than the
# unlock still serves the previous value. Say so instead of reporting success.
want=$(cat "$TREE/storage/repository/${RESOURCE//\//\\x2F}" 2>/dev/null || true)
route=$(oc -n "$NS_WORK" get route hello-bootstrap -o jsonpath='{.spec.host}' 2>/dev/null || true)
if [ -n "$want" ] && [ -n "$route" ]; then
    got=$(curl -fsS -m 10 "http://$route/secret.txt" 2>/dev/null || true)
    if [ "$got" = "$want" ]; then
        log "hello-bootstrap serves this generation ($(printf %s "$got" | wc -c) bytes)"
    else
        log "hello-bootstrap is not serving this generation yet: oc -n $NS_WORK scale deploy hello-bootstrap --replicas=0 && oc -n $NS_WORK scale deploy hello-bootstrap --replicas=1"
    fi
fi
