#!/usr/bin/env python3
"""Check targets/strata against Strata's real code at the pinned commit.

Usage: python3 test-pinned-run-script.py /path/to/Strata
The directory is a checkout of the pinned commit (git fetch it, then
git checkout FETCH_HEAD). It needs Python 3.10+, no model, GPU, network or
Python packages: setup.py imports only the standard library and its own
modules.

Checked:
- the commit is PIN, and PIN matches STRATA_DEFAULT_COMMIT in
  install-target.sh and provision-lxc.sh;
- setup.py --help offers every option the installer passes or requires, every
  family families.sh lists (and no other), their sizes and KV cache formats;
- families.sh lists each family with its engine, sizes and RAM estimates
  (FAMILIES with MODELS, OWN_PATH_FAMILIES, HY4_FAMILIES, INKLING_FAMILIES,
  LING32_FAMILIES, QWEN4_FAMILIES), the defaults setup itself uses, and the
  KV cache formats each family's install path passes to its engine;
- setup offers every family on Linux and sends each to its own install path;
- upstream's real run-script generator writes the launcher the unit runs, and
  every install path prints "start script: run-<model>.sh" before --no-start
  returns;
- /health answers status and loaded the way install-target.sh reads it;
- the environment variables and messages the target relies on are still there.
"""

import ast
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from types import SimpleNamespace

PIN = "69332f62ec804194c8c32070e49c8bf4610a96a8"
HERE = Path(__file__).resolve().parent

# families.sh engine -> setup.py table and install path.
ENGINES = {
    "flash": ("FAMILIES", None),
    "q36": ("OWN_PATH_FAMILIES", "install_own_path"),
    "hy4": ("HY4_FAMILIES", "install_hy4_flash"),
    "inkling": ("INKLING_FAMILIES", "install_inkling2"),
    "ling32": ("LING32_FAMILIES", "install_ling32_air"),
    "qwen4": ("QWEN4_FAMILIES", "install_qwen4"),
    "nemochonk": ("NEMOCHONK_FAMILIES", "install_nemochonk"),
}
# The defaults this target has always used for the Qwen3.8-Flash-Next families.
FLASH_DEFAULTS = {"qwen": "IQ2_XS", "swift": "IQ2_XS", "coder": "IQ1_M", "unsloth": "UD-IQ4_XS"}

passed = 0


def ok(message):
    global passed
    passed += 1
    print(f"PASS {message}")


def git(repo, *args):
    return subprocess.check_output(
        ["git", "-c", f"safe.directory={repo}", "-C", str(repo), *args], text=True).strip()


def bash(script):
    return subprocess.check_output(["bash", "-c", script], text=True, cwd=HERE)


def catalog():
    """families.sh's rows: {family: (engine, default, {model: ram_gb}, [kv])}."""
    rows = {}
    for line in bash("source ./families.sh && strata_catalog").splitlines():
        family, engine, default, _title, sizes, kv, _drafters = line.split("|")
        models = {}
        for size in sizes.split():
            name, ram = size.split(":")
            models[name] = int(ram)
        assert family not in rows, f"families.sh lists {family} twice"
        assert engine in ENGINES, f"{family}: unknown engine {engine}"
        rows[family] = (engine, default, models, kv.split())
    return rows


PROBE = r"""
import importlib.util, json, sys
from types import SimpleNamespace
root = sys.argv[1]
sys.argv = ["setup.py"]
sys.path.insert(0, root)
spec = importlib.util.spec_from_file_location("st_setup", root + "/setup.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
out = {"tables": {}, "offered": {}}
flash = {}
for name in m.FAMILIES:
    flash[name] = {k: v.get("ram_gb") for k, v in m.MODELS.items() if name in v.get("families", ("qwen", "swift"))}
out["tables"]["FAMILIES"] = flash
for table in ("OWN_PATH_FAMILIES", "HY4_FAMILIES", "INKLING_FAMILIES", "LING32_FAMILIES", "QWEN4_FAMILIES", "NEMOCHONK_FAMILIES"):
    out["tables"][table] = {name: {k: (v.get("ram_gb") if isinstance(v, dict) else v) for k, v in fam["models"].items()}
                            for name, fam in getattr(m, table).items()}
a = SimpleNamespace(models_dir=None, gguf_dir=None)
for fn in ("hy4_offered", "inkling_offered", "ling32_offered", "qwen4_offered", "nemochonk_offered"):
    out["offered"][fn] = bool(getattr(m, fn)(a))
import qwen4_family, ling32_family, hy4_gguf, nemochonk_family
out["nemochonk"] = {"default": nemochonk_family.DEFAULT_BUILD, "kv": list(nemochonk_family.KV_FORMATS)}
out["qwen4_default"] = qwen4_family.DEFAULT_BUILD
out["qwen4_kv"] = {k: list(v) for k, v in qwen4_family.KV_CHOICES.items()}
from strata_control import own_path_fit
out["q36_kv"] = [v for v in ("fp32", "fp16", "fp8", "fp4") if own_path_fit.kv_format(v) == v]
out["ling32_build"] = ling32_family.BUILD
out["hy4_kv"] = list(hy4_gguf.KV_CHOICES)
import hy4_family, inkling_family
from strata_control import drafting
out["drafting"] = {"supported": list(drafting.SUPPORTED_FAMILIES), "named_only": list(drafting.NAMED_ONLY_FAMILIES),
                   "modes": list(drafting.MODES), "hy4": list(hy4_family.DRAFTERS), "inkling": list(inkling_family.DRAFTERS),
                   "ling32_mtp": list(ling32_family.MTP_MODES), "qwen4_mtp": list(qwen4_family.MTP_MODES)}
print(json.dumps(out))
"""


def upstream_tables(repo):
    terminal = repo / "terminal"
    with tempfile.TemporaryDirectory(prefix="strata-probe-") as cwd:
        env = dict(os.environ, PYTHONPATH=os.pathsep.join([str(terminal), str(terminal / "strata_control")]))
        out = subprocess.check_output([sys.executable, "-c", PROBE, str(terminal)], text=True, cwd=cwd, env=env)
    return json.loads(out)


def help_text(repo):
    with tempfile.TemporaryDirectory(prefix="strata-help-") as cwd:
        return subprocess.check_output([sys.executable, str(repo / "terminal" / "setup.py"), "--help"],
                                       text=True, cwd=cwd, stderr=subprocess.STDOUT)


def help_choices(text, flag):
    m = re.search(r"(?:^|[\s\[,])" + re.escape(flag) + r"\s+\{([^}]*)\}", text)
    return m.group(1).split(",") if m else None


def function_source(source, tree, name):
    node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == name)
    return ast.get_source_segment(source, node)


def check_pin_everywhere():
    for name in ("install-target.sh", "provision-lxc.sh"):
        text = (HERE / name).read_text(encoding="utf-8")
        pins = re.findall(r"^STRATA_DEFAULT_COMMIT=([0-9a-f]{40})$", text, re.M)
        assert pins == [PIN], f"{name}: STRATA_DEFAULT_COMMIT {pins} is not {PIN}"
    ok("install-target.sh and provision-lxc.sh pin the commit this check runs at")


def check_help(text, rows):
    required = ["--setup", "--no-start", "--yes", "--model", "--port", "--host", "--api-key", "--family",
                "--context", "--kv", "--parallel", "--vision", "--data-dir", "--no-browser"]
    for flag in required:
        assert re.search(r"(?:^|[\s\[,])" + re.escape(flag) + r"(?:[\s\]=,]|$)", text, re.M), \
            f"setup.py --help has no {flag}"
    families = help_choices(text, "--family")
    models = help_choices(text, "--model")
    kvs = help_choices(text, "--kv")
    visions = help_choices(text, "--vision")
    assert families and models and kvs and visions, "setup.py --help lists no choices for a menu option"
    unlisted = set(families) - set(rows)
    assert not unlisted, f"setup.py offers families families.sh does not list: {sorted(unlisted)}"
    for family, (_engine, default, sizes, kv) in rows.items():
        assert family in families, f"setup.py does not accept --family {family}"
        assert default in sizes, f"{family}: default {default} is not one of its sizes"
        for model in sizes:
            assert model in models, f"setup.py does not accept --model {model} ({family})"
        for fmt in kv:
            assert fmt == "auto" or fmt in kvs, f"setup.py does not accept --kv {fmt} ({family})"
    all_kv = bash("source ./families.sh && strata_all_kv").split()
    assert set(all_kv) - {"auto"} == set(kvs), f"strata_all_kv {all_kv} is not auto + --kv choices {kvs}"
    for vision in ("yes", "no", "gpu", "cpu"):
        assert vision in visions, f"setup.py does not accept --vision {vision}"
    ok(f"setup.py --help offers the installer's options, {len(rows)} families, their sizes and KV formats")


def check_catalog(up, rows):
    tables = up["tables"]
    expected = {family: (engine, table) for engine, (table, _) in ENGINES.items() for family in tables[table]}
    missing = set(expected) - set(rows)
    extra = set(rows) - set(expected)
    assert not missing, f"families.sh lacks upstream families: {sorted(missing)}"
    assert not extra, f"families.sh lists families upstream does not have: {sorted(extra)}"
    for family, (engine, default, sizes, _kv) in rows.items():
        want_engine, table = expected[family]
        assert engine == want_engine, f"{family}: engine {engine}, upstream {want_engine} ({table})"
        upstream = tables[table][family]
        assert list(sizes) == list(upstream), f"{family}: sizes {list(sizes)}, upstream {list(upstream)}"
        for model, ram in sizes.items():
            want = math.ceil(upstream[model])
            assert ram == want, f"{family} {model}: {ram} GB, upstream {upstream[model]}"
        if engine == "flash":
            assert default == FLASH_DEFAULTS.get(family, list(sizes)[0]), f"{family}: default {default}"
        elif engine == "qwen4":
            assert default == up["qwen4_default"], f"{family}: default {default}, setup's {up['qwen4_default']}"
        elif engine == "nemochonk":
            assert default == up["nemochonk"]["default"], f"{family}: default {default}"
        elif engine == "ling32":
            assert default == up["ling32_build"], f"{family}: default {default}, setup's {up['ling32_build']}"
        else:
            assert default == list(sizes)[0], f"{family}: default {default} is not the first size setup lists"
    ok("families.sh matches setup's families, engines, sizes, RAM estimates and defaults")


def check_kv(source, tree, up, rows, help_kv):
    """Each family's KV formats are the ones its install path passes to its engine."""
    by_engine = {}
    for _family, (engine, _d, _s, kv) in rows.items():
        by_engine.setdefault(engine, set()).add(tuple(kv))
    for engine, kvs in by_engine.items():
        assert len(kvs) == 1, f"the {engine} families list different KV formats: {kvs}"
    kv = {engine: next(iter(v)) for engine, v in by_engine.items()}
    # Qwen3.8-Flash-Next: int8 by default, the 4-bit cache offered, k8v4 taken.
    assert kv["flash"] == ("int8", "k8v4", "q4_0"), kv["flash"]
    assert 'kv = (a.kv or "int8") if (ctx > 8192' in source, "the Flash-Next path no longer defaults to int8"
    for fmt in ("int8", "q4_0", "k8v4"):
        assert f'"{fmt}"' in source, f"setup no longer names the {fmt} cache"
    # q36: the widths its engine takes, as far as --kv can name them.
    own = function_source(source, tree, "install_own_path")
    assert "own_path_fit.kv_format(a.kv)" in own, "install_own_path's --kv widths changed"
    q36 = set(up["q36_kv"]) & set(help_kv)
    assert kv["q36"][0] == "auto" and set(kv["q36"][1:]) == q36, f"q36 {kv['q36']} != auto + {sorted(q36)}"
    # hy4: hy4_gguf.KV_CHOICES.
    assert kv["hy4"][0] == "auto" and set(kv["hy4"][1:]) == set(up["hy4_kv"]), f"hy4 {kv['hy4']} != {up['hy4_kv']}"
    # inkling: the formats install_inkling2 passes on.
    ink = function_source(source, tree, "install_inkling2")
    m = re.search(r'if kv_asked in \(([^)]*)\):', ink)
    assert m, "install_inkling2's --kv handling changed"
    formats = re.findall(r'"([a-z0-9_]+)"', m.group(1))
    assert kv["inkling"][0] == "auto" and set(kv["inkling"][1:]) == set(formats), \
        f"inkling {kv['inkling']} != auto + {formats}"
    # ling32: no --kv (setup warns that it does not use it).
    ling = function_source(source, tree, "install_ling32_air")
    assert "a.kv" in ling and "does not use them" in ling, "install_ling32_air no longer ignores --kv"
    assert kv["ling32"] == ("auto",), kv["ling32"]
    # qwen4: qwen4_family.KV_CHOICES, the same for both builds.
    q4 = {src: set(v) for src, v in up["qwen4_kv"].items()}
    assert len({frozenset(v) for v in q4.values()}) == 1, f"the Qwen4 builds take different formats: {q4}"
    assert kv["qwen4"][0] == "auto" and set(kv["qwen4"][1:]) == next(iter(q4.values())), \
        f"qwen4 {kv['qwen4']} != auto + {q4}"
    # nemochonk: nemochonk_family.KV_FORMATS.
    assert kv["nemochonk"][0] == "auto" and set(kv["nemochonk"][1:]) == set(up["nemochonk"]["kv"]), \
        f"nemochonk {kv['nemochonk']} != auto + {up['nemochonk']['kv']}"
    ok("each family's KV formats are the ones its install path passes to its engine")


def drafter_rows():
    """families.sh's drafter field: {family: [drafters]}."""
    return {line.split("|")[0]: line.split("|")[6].split()
            for line in bash("source ./families.sh && strata_catalog").splitlines()}


def check_drafters(repo, source, tree, up, rows, text):
    """STRATA_DRAFTER: each family's drafters are the ones its install path and
    server honour, under the names setup's --mtp and --drafter take."""
    drafters, d = drafter_rows(), up["drafting"]
    mtp_flag, drafter_flag = help_choices(text, "--mtp"), help_choices(text, "--drafter")
    assert mtp_flag and {"on", "off"} <= set(mtp_flag), f"setup's --mtp choices changed: {mtp_flag}"
    assert drafter_flag and {"mtp", "dflash2", "dfly2", "off"} <= set(drafter_flag), \
        f"setup's --drafter choices changed: {drafter_flag}"
    all_drafters = bash("source ./families.sh && strata_all_drafters").split()
    for family, (engine, _d, sizes, _kv) in rows.items():
        mine = drafters[family]
        assert mine[0] == "auto" and set(mine) <= set(all_drafters), f"{family}: {mine}"
        mtp = bash(f"source ./families.sh && strata_mtp_choices {family}").split()
        assert mtp == ["auto", "on", "off"], f"{family}: STRATA_MTP {mtp}"
        if engine == "flash":
            want = {"auto", "mtp"} | ({"dflash2"} if family in d["supported"] + d["named_only"] else set())
            assert set(mine) == want, f"{family} {mine} != {sorted(want)} (drafting.py SUPPORTED/NAMED_ONLY_FAMILIES)"
        elif engine == "hy4":
            assert set(mine) == {"auto", "mtp"} | (set(d["hy4"]) - {"off"}), f"hy4 {mine} != auto, mtp + {d['hy4']}"
            mtp_sizes = [s for s in sizes if "_MTP_" in s]
            assert mtp_sizes and len(mtp_sizes) < len(sizes), f"hy4's MTP and SQ sizes changed: {sorted(sizes)}"
        elif engine == "inkling":
            assert set(mine) == {"auto"} | (set(d["inkling"]) - {"off"}), f"inkling {mine} != auto + {d['inkling']}"
            assert "off" in d["inkling"], "Inkling can no longer turn its drafter off (STRATA_MTP=off)"
        elif engine == "qwen4":
            assert mine == ["auto", "dflash2"], f"{family} {mine} != auto dflash2"
        else:
            assert mine == ["auto"], f"{family} has one drafter (STRATA_MTP switches it): {mine}"
    assert {"on", "off"} <= set(d["ling32_mtp"]) and {"on", "off"} <= set(d["qwen4_mtp"]), \
        f"ling32 {d['ling32_mtp']} / qwen4 {d['qwen4_mtp']} no longer take --mtp on and off"
    assert {"auto", "mtp", "dflash2", "off"} <= set(d["modes"]), f"the run config's drafting modes changed: {d['modes']}"
    # How each install path reads the flags (install-target.sh strata_drafter_args).
    gguf = function_source(source, tree, "install_hy4_flash_gguf")
    assert 'getattr(a, "mtp", None) == "off"' in gguf and 's.mtp, s.drafting = "on", "mtp"' in gguf, \
        "install_hy4_flash_gguf no longer takes --mtp on/off"
    sq = function_source(source, tree, "install_hy4_flash")
    assert '"drafting": hy4_family.DEFAULT_DRAFTER' in sq, "the hy4 SQ path no longer writes its drafter into the run config"
    ink = function_source(source, tree, "install_inkling2")
    assert 'drafter_asked != "off"' in ink, "install_inkling2 no longer reads --drafter off"
    assert 'a.mtp == "off"' in source and 'getattr(a, "drafter", None) == "dflash2"' in source, \
        "the flash path no longer reads --mtp off / --drafter dflash2"
    # Auto after a recorded --mtp off (strata_drafter_args): ling32's and
    # qwen4's setups clear "mtp": false themselves; the flash and q36 paths
    # carry it over (draft_layer.apply), so the target passes --mtp on there.
    for cleaner in ("ling32_off_cleaner", "qwen4_off_cleaner"):
        assert 'cfg.pop("mtp", None)' in function_source(source, tree, cleaner), f"{cleaner} no longer clears an old --mtp off"
    assert "off = draft_layer.apply(cfg)" in source, "setup no longer carries an earlier --mtp off into the run config"
    # The flash server reads the drafter from the run config, and setup keeps
    # that key across reruns (write_setup_config carries keys it does not write).
    assert "carry_over" in function_source(source, tree, "write_setup_config"), "setup no longer carries over run config keys"
    server = (repo / "terminal" / "strata_control" / "drafting.py").read_text(encoding="utf-8")
    assert 'normalize(cfg.get("drafting"))' in server, "the server no longer reads the run config's drafting"
    # Qwen4's DFlash2: the server applies a named "drafting", the fetch knows its
    # drafter, and its setup does not read --drafter (strata_drafter_args).
    assert 'QWEN4_REPO = "RadixArk/Qwen4-35B-A3B-Dflash2"' in server, "Strata has no DFlash2 drafter for Qwen4 any more"
    choice = server[server.index("def choice_of("):]
    choice = choice[:choice.index("\ndef ")]
    assert 'return "dflash2" if (ENGINE_SERVES_DFLASH2 and qwen4_arch_ok(' in choice, "a named DFlash2 no longer reaches Qwen4"
    needed_by = (repo / "terminal" / "strata_control" / "drafting_fetch.py").read_text(encoding="utf-8")
    assert "return ensure_qwen4(" in needed_by, "`strata drafting fetch` no longer fetches Qwen4's drafter"
    for path in ("install_qwen4", "install_qwen4_gguf"):
        assert '"drafter"' not in function_source(source, tree, path), f"{path} reads --drafter now: pass it (strata_drafter_args)"
    fetch = (repo / "terminal" / "strata_cli" / "drafting_cmd.py").read_text(encoding="utf-8")
    for needed in ('"fetch"', '"--config"', '"--mode"', '"--if-needed"'):
        assert needed in fetch, f"`strata drafting fetch` lost {needed}"
    assert (repo / "terminal" / "strata.py").is_file(), "terminal/strata.py (the strata command) moved"
    ok("each family's drafters match its install path, the run config's drafting and `strata drafting fetch`")


def check_dispatch(source, tree, up):
    for fn, offered in up["offered"].items():
        assert offered, f"setup.py's {fn} no longer offers its family"
    for table, installer in ENGINES.values():
        if installer is None:
            continue
        assert re.search(rf"if family in {table}:[^\n]*\n\s+return {installer}\(a, family,", source), \
            f"setup no longer sends {table} to {installer}"
        body = function_source(source, tree, installer)
        if installer == "install_qwen4":   # it hands each build to the path that writes the config
            for part in ("install_qwen4_main", "install_qwen4_gguf"):
                assert f"{part}(" in body, f"install_qwen4 no longer uses {part}"
            body = "".join(function_source(source, tree, part) for part in ("install_qwen4_main", "install_qwen4_gguf"))
        if installer == "install_nemochonk":   # it never starts the model itself
            assert body.rstrip().endswith("return 0") and "return start(" not in body, "install_nemochonk starts the model now: does it honour --no-start?"
            body += " a.no_start"
        for needed in ("a.no_start", "a.host", "a.api_key", "write_run_script("):
            assert needed in body or (needed == "write_run_script(" and "start script" in body), \
                f"{installer} no longer uses {needed}"
    ok("setup offers every family and sends each to its own install path, which honours --host, --api-key and --no-start")


def check_launcher(repo, source):
    tree = ast.parse(source)
    generator = next(node for node in tree.body
                     if isinstance(node, ast.FunctionDef) and node.name == "write_run_script")
    with tempfile.TemporaryDirectory(prefix="strata-launcher-") as temporary:
        root = Path(temporary)
        namespace = {"ROOT": root, "WIN": False, "home": lambda: root,
                     "sys": SimpleNamespace(executable="/opt/strata/terminal/.venv/bin/python")}
        exec(compile(ast.Module(body=[generator], type_ignores=[]), "pinned Strata setup.py", "exec"), namespace)
        for model, port in (("IQ2_XS", 8080), ("Q4_K_M_MTP_Q8_0", 11434), ("GSQ-RCO-IQ3_S", 8080)):
            cfg = root / f"strata-{model.lower()}.json"
            script = namespace["write_run_script"](model, cfg, port, False)
            assert script == root / f"run-{model.lower()}.sh", script
            if os.name != "nt":
                assert script.stat().st_mode & 0o111, "launcher is not executable"
            lines = script.read_text(encoding="utf-8").splitlines()
            assert lines[0] == "#!/bin/sh", lines[0]
            assert lines[1] == f'cd "{root}"', lines[1]
            assert lines[2] == (
                'exec "/opt/strata/terminal/.venv/bin/python" '
                f'"{root / "serve" / "server.py"}" "--engine" "strata" "--config" "{cfg}" "--port" "{port}"'
            ), lines[2]
            parts = bash(f"source <(sed -n '/^launcher_parts() {{/,/^}}/p' install-target.sh); launcher_parts {script}")
            assert parts.split() == ["/opt/strata/terminal/.venv/bin/python", str(root), str(cfg)], \
                f"install-target.sh's launcher_parts read {parts!r}"
            assert "--open" not in lines[2]
            assert re.fullmatch(r"run-[a-z0-9._-]+\.sh", script.name), \
                f"{script.name} does not match select_run_script's pattern"
    # Every install path names its launcher before --no-start returns.
    prints = [m.start() for m in re.finditer(r'ok\(f"start script: \{script\.name\}"\)', source)]
    assert len(prints) >= 6, f"setup prints 'start script: <name>' on {len(prints)} paths, fewer than its install paths"
    for at in prints:
        ends = [i for i in (source.find("if a.no_start:", at), source.find("return 0", at)) if i > at]
        end = min(ends) if ends else -1
        assert 0 < end - at < 4000, "a 'start script' line is not followed by the --no-start return"
        assert not re.search(r"\bstart\(", source[at:end]), "a setup path starts the model before --no-start returns"
    ok("the generated launcher runs serve/server.py with the config and port; every path names it before --no-start")


def check_health(repo):
    server = (repo / "terminal" / "serve" / "server.py").read_text(encoding="utf-8")
    m = re.search(r'path in \("/health", "/api/health"\):\s*\n\s*self\._json\(200, \{(.*?)\}\)', server, re.S)
    assert m, "no /health handler found in serve/server.py"
    body = m.group(1)
    for part in ('"status": "ok"', '"loaded": svc.loaded()'):
        assert part in body, f"/health no longer answers {part}"
    ok("/health answers status ok and loaded")


def check_environment(repo, source):
    assert 'os.environ.get("STRATA_EXECV")' in source, "setup.py no longer reads STRATA_EXECV (strata.service sets it)"
    engine = subprocess.run(["grep", "-rlF", "STRATA_CACHE_MESSAGE_BOUNDARY", str(repo / "engine" / "src")],
                            capture_output=True, text=True).stdout
    assert engine.strip(), "the engine no longer reads STRATA_CACHE_MESSAGE_BOUNDARY (STRATA_MESSAGE_CACHE)"
    # install-target.sh retries setup after installing the toolkit when setup
    # says this; it matches the message's start, whose list of systems grows.
    target = (HERE / "install-target.sh").read_text(encoding="utf-8")
    m = re.search(r"grep -Fq '(the CUDA Toolkit can be installed automatically[^']*)' \"\$setup_log\"", target)
    assert m, "install-target.sh no longer looks for setup's CUDA toolkit message"
    assert m.group(1) in source, f"setup no longer says {m.group(1)!r} (install-target.sh retries setup on it)"
    assert (repo / "terminal" / "setup.py").is_file() and (repo / "setup.sh").is_file(), \
        "the terminal/ layout install-target.sh handles changed"
    ok("STRATA_EXECV, STRATA_CACHE_MESSAGE_BOUNDARY, the CUDA toolkit message and the terminal/ layout are still there")


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: test-pinned-run-script.py /path/to/Strata (a checkout of PIN)")
    repo = Path(sys.argv[1]).resolve()
    head = git(repo, "rev-parse", "HEAD")
    assert head == PIN, f"expected Strata {PIN}, got {head}"
    check_pin_everywhere()
    rows = catalog()
    text = help_text(repo)
    check_help(text, rows)
    source = (repo / "terminal" / "setup.py").read_text(encoding="utf-8")
    tree = ast.parse(source)
    up = upstream_tables(repo)
    check_catalog(up, rows)
    check_kv(source, tree, up, rows, help_choices(text, "--kv"))
    check_drafters(repo, source, tree, up, rows, text)
    check_dispatch(source, tree, up)
    check_launcher(repo, source)
    check_health(repo)
    check_environment(repo, source)
    print(f"PASS Strata {PIN}: {passed} checks")


if __name__ == "__main__":
    main()
