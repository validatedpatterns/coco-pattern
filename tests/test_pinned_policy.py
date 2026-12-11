"""Unit tests for scripts/gen-pinned-policy.py (pinned policy).

Fail-closed contract: non-empty reject `default`, digest-only (64-hex)
allow keys, by-tag/tag@digest refs refused, exclusions honored, mirror
twins rewritten like the `<chart>.image` helpers, airgap without
MIRROR_REGISTRY refuses to write, --splice touches only the marked
block (legacy files get the LAST securityPolicyConfig field), and a
regeneration warns about allow keys it removes.
"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "gen-pinned-policy.py"
TEMPLATE = ROOT / "values-secret.yaml.template"
MIRROR = "quay.example.com:443/mirror"  # placeholder, never a real registry
HTTPD = "registry.redhat.io/ubi9/httpd-24@sha256:" + "a" * 64
UBI = "registry.access.redhat.com/ubi9/ubi@sha256:" + "0" * 64

DENIED = "registry.access.redhat.com/ubi9/ubi@sha256:" + "9" * 64

_spec = importlib.util.spec_from_file_location("gen_pinned_policy", SCRIPT)
assert _spec is not None and _spec.loader is not None
gpp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gpp)


def run(charts=None, values=None, mirror=None, *args):
    """Generator subprocess with a controlled MIRROR_REGISTRY (None =
    unset). The repository's own defaults are never used: every test
    pins both the charts dir and the values file."""
    env = {k: v for k, v in os.environ.items() if k != "MIRROR_REGISTRY"}
    if mirror is not None:
        env["MIRROR_REGISTRY"] = mirror
    argv = [sys.executable, str(SCRIPT)]
    if charts is not None:
        argv += ["--charts-dir", str(charts)]
    if values is not None:
        argv += ["--values-global", str(values)]
    return subprocess.run(
        [*argv, *args], capture_output=True, text=True, env=env, check=False
    )


def gen(charts, values, mirror=None):
    result = run(charts, values, mirror)
    assert result.returncode == 0, result.stderr
    return result.stdout


@pytest.fixture()
def charts(tmp_path):
    """Minimal workload set, including both exclusion shapes: a
    digest-pinned demo chart (excluded by name — the digest is valid,
    so ONLY the chart-name exclusion keeps it out) and the hard-coded
    gpu-verifier hook reference (excluded by ref)."""

    def add(name, text):
        (tmp_path / name).mkdir()
        (tmp_path / name / "values.yaml").write_text(text)

    add("hello-openshift", f"image: {HTTPD}\n")
    add("kbs-access-curl", f"image: {HTTPD}\ninitImage: {UBI}\n")
    add("hello-denied", f"image: {DENIED}\n")
    add(
        "gpu-workload",
        "image: quay.io/openshift_sandboxed_containers/gpu-verifier:ubi9\n",
    )
    return tmp_path


@pytest.fixture()
def values(tmp_path):
    path = tmp_path / "values-global.yaml"
    path.write_text('global:\n  airgap: false\n  mirrorRegistry: ""\n')
    return path


def policy_keys(text):
    return list(json.loads(text)["transports"]["docker"])


def test_default_reject_present_and_keys_digest_only(charts, values):
    text = gen(charts, values)
    assert "'" not in text  # the vault loader single-quotes values
    policy = json.loads(text)  # stdout is pure JSON
    assert policy["default"] == [{"type": "reject"}]
    keys = policy_keys(text)
    assert keys and all(gpp.is_digest_only(k) for k in keys)
    assert keys == sorted([HTTPD, UBI])  # deduped across charts, stable


def test_by_tag_and_tag_digest_refused(charts, values, tmp_path):
    bad = tmp_path / "by-tag"
    bad.mkdir()
    (bad / "values.yaml").write_text("image: registry.example.com/repo:1.0\n")
    for ref in (
        "registry.example.com/repo:1.0",
        "registry.example.com/repo:tag@sha256:" + "b" * 64,
    ):
        (bad / "values.yaml").write_text(f"image: {ref}\n")
        result = run(charts, values)
        assert result.returncode != 0, ref
        assert "not digest-only" in result.stderr


def test_exclusions_honored(charts, values):
    result = run(charts, values)
    assert result.returncode == 0
    keys = policy_keys(result.stdout)
    # the demo ref is a VALID digest-only reference: only the chart-name
    # exclusion keeps it out of the allow-list
    assert DENIED not in keys
    assert "quay.io/openshift_sandboxed_containers/gpu-verifier:ubi9" not in keys
    assert "excluding hello-denied" in result.stderr


def test_mirror_twins_and_transform_parity(charts, values):
    keys = policy_keys(gen(charts, values, mirror=MIRROR))
    assert {
        f"{MIRROR}/ubi9/httpd-24@sha256:" + "a" * 64,
        f"{MIRROR}/ubi9/ubi@sha256:" + "0" * 64,
    } <= set(keys)
    # <chart>.image helper parity, including the edge shapes
    assert gpp.mirror_key(HTTPD, MIRROR) == f"{MIRROR}/ubi9/httpd-24@sha256:" + "a" * 64
    assert (
        gpp.mirror_key(f"{MIRROR}/x@sha256:" + "c" * 64, MIRROR)
        == f"{MIRROR}/x@sha256:" + "c" * 64
    )
    assert (
        gpp.mirror_key("ubi9/ubi@sha256:" + "d" * 64, MIRROR)
        == f"{MIRROR}/ubi9/ubi@sha256:" + "d" * 64
    )
    assert (
        gpp.mirror_key("localhost/foo@sha256:" + "e" * 64, MIRROR)
        == f"{MIRROR}/foo@sha256:" + "e" * 64
    )


def test_airgap_guard_refuses_without_mirror(charts, tmp_path):
    vg = tmp_path / "airgap-values.yaml"
    vg.write_text('global:\n  airgap: true\n  mirrorRegistry: ""\n')
    result = run(charts, vg)
    assert result.returncode != 0
    assert "MIRROR_REGISTRY" in result.stderr
    refused = run(charts, values=vg, mirror="MIRROR_REGISTRY_HOST:PORT/mirror")
    assert refused.returncode != 0
    assert "placeholder" in refused.stderr
    assert run(charts, values=vg, mirror=MIRROR).returncode == 0


def _template_copy(tmp_path):
    target = tmp_path / "values-secret.yaml"
    shutil.copy(TEMPLATE, target)
    return target


def _splice_run(charts, values, target, mirror=None):
    return run(charts, values, mirror, "--splice", target)


def _pinned_field(target):
    data = yaml.safe_load(target.read_text())
    entry = next(s for s in data["secrets"] if s["name"] == "securityPolicyConfig")
    return entry["fields"]


def test_splice_replaces_marked_block_idempotently(tmp_path, charts, values):
    target = _template_copy(tmp_path)
    first = _splice_run(charts, values, target)
    assert first.returncode == 0 and "(spliced)" in first.stdout
    content = target.read_text()
    again = _splice_run(charts, values, target)
    assert again.returncode == 0 and "(unchanged)" in again.stdout
    assert target.read_text() == content
    fields = _pinned_field(target)
    assert [f["name"] for f in fields][-1] == "pinned"
    assert list(json.loads(fields[-1]["value"])["transports"]["docker"]) == sorted(
        [HTTPD, UBI]
    )


def test_splice_refuses_malformed_markers(tmp_path, charts, values):
    target = _template_copy(tmp_path)
    unbalanced = target.read_text().replace(
        "AIRGAP-PINNED-POLICY-END", "AIRGAP-PINNED-POLICY-START"
    )
    target.write_text(unbalanced)
    assert _splice_run(charts, values, target).returncode != 0
    assert target.read_text() == unbalanced
    extra = (
        _template_copy(tmp_path)
        .read_text()
        .replace(
            "    # AIRGAP-PINNED-POLICY-END",
            "    - name: other\n    # AIRGAP-PINNED-POLICY-END",
        )
    )
    target.write_text(extra)
    assert _splice_run(charts, values, target).returncode != 0
    assert target.read_text() == extra


def test_splice_legacy_inserts_last_field(tmp_path, charts, values):
    target = _template_copy(tmp_path)
    lines = target.read_text().splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.strip().endswith("AIRGAP-PINNED-POLICY-START")
    )
    end = next(
        i
        for i, line in enumerate(lines)
        if line.strip().endswith("AIRGAP-PINNED-POLICY-END")
    )
    target.write_text("\n".join(lines[:start] + lines[end + 1 :]) + "\n")
    result = _splice_run(charts, values, target)
    assert result.returncode == 0
    assert [f["name"] for f in _pinned_field(target)] == [
        "insecure",
        "reject",
        "signed",
        "redhat-secure-sigstore",
        "redhat-secure-gpg",
        "pinned",
    ]  # last: never a full-put first field


def test_removed_keys_warning(tmp_path, charts, values):
    target = _template_copy(tmp_path)
    assert _splice_run(charts, values, target).returncode == 0
    (charts / "kbs-access-curl" / "values.yaml").write_text(
        f"image: {HTTPD}\n"
        "initImage: registry.access.redhat.com/ubi9/ubi@sha256:" + "f" * 64 + "\n"
    )
    result = _splice_run(charts, values, target)
    assert result.returncode == 0
    assert "removing previously-allowed key" in result.stderr
    assert UBI in result.stderr
