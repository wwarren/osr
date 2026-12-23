#!/usr/bin/env python3
"""Check this target against Magnitude's source at the tested release.

    python3 test-pinned-upstream.py CHECKOUT [magnitude-release.json]

CHECKOUT is github.com/magnitudedev/magnitude at source_commit of
magnitude-release.txt. With the release's own manifest it also checks the
pinned sizes and checksums. Reads files only; nothing upstream is run.
"""
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
failures = 0


def check(what, ok, detail=""):
    global failures
    print(("ok    " if ok else "FAIL  ") + what + ("" if ok or not detail else f": {detail}"))
    failures += not ok


def main():
    up = Path(sys.argv[1])

    def text(path):
        return (up / path).read_text(encoding="utf-8")

    pin = dict(line.split("=", 1) for line in (HERE / "magnitude-release.txt").read_text().splitlines()
               if "=" in line and not line.startswith("#"))
    installer = (HERE / "install-target.sh").read_text(encoding="utf-8")

    head = up / ".git/HEAD"
    if head.exists() and re.fullmatch(r"[0-9a-f]{40}\s*", head.read_text()):
        check("the checkout is the release's source commit", head.read_text().strip() == pin["source_commit"])
    check("the source is the pinned version", json.loads(text("packages/launcher/package.json"))["version"] == pin["version"])

    # model-select.sh against the catalog. Download sizes are not in the source.
    catalog = json.loads(text("inference/catalog/models.json"))
    ours = {}
    body = re.search(r"<<'CATALOG'\n(.*?)\nCATALOG\n", (HERE / "model-select.sh").read_text(), re.S).group(1)
    for row in body.splitlines():
        model, name, quants, _low, _high, score, licenses = row.split("|")
        ours[model] = (name, set(quants.split()), int(score), set(licenses.split()))
    theirs = {m["id"]: (m["displayName"],
                        {v["variantId"].removeprefix("gguf:") for s in m["sources"] for v in s["variants"]},
                        m["intelligence"]["percent"], {s["license"] for s in m["sources"]})
              for m in catalog["models"]}
    for model in sorted(ours.keys() | theirs.keys()):
        check(f"catalog: {model}", ours.get(model) == theirs.get(model), f"{ours.get(model)} != {theirs.get(model)}")

    # What the installer and the router rely on.
    server = text("packages/acn/src/server.ts")
    check("the OpenAI API is at /inference/v1", 'router.prefixed("/inference/v1").add(' in server)
    check("/health names the service publicly", 'service: "magnitude-acn", version: ACN_VERSION, state: { _tag: state._tag }' in server)
    check("the default port is 10100",
          any(re.search(r"DEFAULT_SERVICE_PORT\s*=\s*10_?100\b", p.read_text(encoding="utf-8"))
              for p in (up / "packages/acn-protocol/src").rglob("*.ts")))
    check("MAGNITUDE_ICN_PATH selects the engine", "process.env.MAGNITUDE_ICN_PATH" in text("packages/acn/src/icn/layer.ts"))
    check("a release runs from cli/<version>/",
          'path.basename(path.dirname(resourcesDirectory)) === "cli"' in text("packages/daemon-management/src/desktop-native/application-bootstrap.ts"))
    check("installation.json has schema 1",
          "IcnInstallationDeclaration))({ schemaVersion: 1, nativeBuild })" in text("packages/release/scripts/docker/prepare-context.ts"))
    reference = text("docs/reference/configuration-file.mdx")
    for key in ("autoDownloadUpdates", "pinnedVersion", "modelIdleTimeoutMinutes", "network.enabled", "network.port", "network.apiKey",
                "network.requireApiKey", "network.remoteApp", "network.allowedHosts", "onboarding"):
        check(f"config.json: {key}", f"| `{key}` |" in reference and key.split(".")[-1] in installer)
    states = text("packages/acn-protocol/src/schemas/model-state.ts")
    for tag in ("InstallFailed", "UpdateFailed", "Installed", "UpdateAvailable", "External", "Ready", "Failed", "Fits"):
        check(f"model state {tag}", f'"{tag}"' in states)
    check("model states Optimiz*", '"Optimizing"' in states and '"OptimizationPending"' in states)
    commands = text("cli/src/commands/inference.ts")
    for option in ("--drafter", "--context", "--json"):
        check(f"models pull {option}", option in commands)
    api = text("inference/service/api/src/lib.rs")
    model = re.search(r"pub struct OpenAiModel \{(.*?)\n\}", api, re.S).group(1)
    for field in ("id", "owned_by", "context_length", "architecture", "supported_parameters"):
        check(f"/v1/models: {field}", f"pub {field}:" in model)
    check("the libEGL Vulkan manifest is upstream's", '"library_path":"libEGL_nvidia.so.0"' in text("packaging/docker/Dockerfile")
          and '"library_path":"libEGL_nvidia.so.0"' in installer)

    if len(sys.argv) > 2:
        release = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
        found = {a["id"]: a for a in release["artifacts"]}
        check("manifest: version and commit", (release["version"], release["sourceCommit"]) == (pin["version"], pin["source_commit"]))
        for part, key in (("cli", "cli-only-linux-x64-gnu"), ("engine", "icn-base-linux-x64-gnu")):
            item = found[key]
            check(f"manifest: {part}", [item["filename"], str(item["bytes"]), item["sha256"]] == [pin[f"{part}_{k}"] for k in ("file", "bytes", "sha256")])
        check("manifest: native build", found["icn-base-linux-x64-gnu"]["nativeBuild"] == pin["native_build"])
    print(f"{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
