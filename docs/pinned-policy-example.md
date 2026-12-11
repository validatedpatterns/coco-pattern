# Pinned image policy — generated example

This is the `pinned` default-deny image security policy as emitted by
`scripts/gen-secrets.sh` (via `scripts/gen-pinned-policy.py`) for the
shipped workload charts — connected on top, and with
`MIRROR_REGISTRY=quay.example.com:443/mirror` also exported, so each
allow key additionally carries its mirror-rewritten twin (the reference
a workload pod actually renders in that mode). The real allow-list
tracks `charts/coco-supported/*/values.yaml`: re-run `make gen-secrets`
after changing any workload image, and the block is re-spliced into the
marked region of the generated values-secret file. The deployment-time
procedure (including the Day-2 update ordering) lives in the readme
"Image security policy" section and `airgap/DEPLOY-RUNBOOK.md`.

```json
{
  "default": [{"type": "reject"}],
  "transports": {
    "docker": {
      "quay.example.com:443/mirror/ubi9/httpd-24@sha256:68a91ff691092f455fea682330c499588747231c16516cd4f35aff821e6847f2": [{"type": "insecureAcceptAnything"}],
      "quay.example.com:443/mirror/ubi9/ubi@sha256:22e90e7a665159eb25f5a58fd77d44422561a7978e737429d7ba979e14b00450": [{"type": "insecureAcceptAnything"}],
      "registry.access.redhat.com/ubi9/ubi@sha256:22e90e7a665159eb25f5a58fd77d44422561a7978e737429d7ba979e14b00450": [{"type": "insecureAcceptAnything"}],
      "registry.redhat.io/ubi9/httpd-24@sha256:68a91ff691092f455fea682330c499588747231c16516cd4f35aff821e6847f2": [{"type": "insecureAcceptAnything"}]
    }
  }
}
```
