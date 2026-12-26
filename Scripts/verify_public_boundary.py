#!/usr/bin/env python3
"""Check a trusted local ForgeKit manifest, vendored sources and SwiftPM pins.

Run from the checkout root or supply --checkout. SwiftPM only evaluates the
manifest. Use --consumer-resolved to also check an existing external lockfile.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


PUBLIC = {name: f"https://github.com/apple/{name}.git" for name in
          ("swift-nio", "swift-system", "swift-atomics", "swift-collections")}
FORGEKIT = {"forgekit": "https://github.com/CoderQuinn/ForgeKit.git"}
APPLE_ONLY = {"ForgeLogKitOC", "Lwip", "TunForgeCore", "TunForge"}

# Target -> public header directory. The inventory belongs to this verifier,
# never to a potentially incomplete checkout supplied via --checkout.
NATIVE = {
    "ForgeBaseC": "include",
    "ForgeLogKitC": ".",
    "ForgeLogKitOC": ".",
    "libmaxminddb": "include",
    "GeoMMDBBridge": "include",
    "Lwip": "custom/include",
    "TunForgeCore": "include",
}
INVENTORY = Path(__file__).with_name("native-files.txt")
IMPLEMENTATIONS = {".c", ".m", ".mm", ".cc", ".cpp", ".cxx", ".s"}
NATIVE_SUFFIXES = IMPLEMENTATIONS | {".h", ".hpp", ".hh", ".hxx", ".modulemap"}
# Even these deliberately unbuilt upstream files must ship intact.
LWIP_EXCLUDES = {"src/netif/slipif.c", "src/apps/lwiperf", "src/apps/http"}


def dump_package(root):
    with tempfile.TemporaryDirectory() as tmp:
        cmd = ["swift", "package", "--disable-automatic-resolution", "--disable-netrc",
               "--manifest-cache", "none"]
        if sys.platform == "darwin":
            cmd.append("--disable-keychain")
        for key in ("scratch", "cache", "config", "security"):
            cmd.extend([f"--{key}-path", f"{tmp}/{key}"])
        env = dict(os.environ, CLANG_MODULE_CACHE_PATH=f"{tmp}/modules",
                   SWIFTPM_MODULECACHE_OVERRIDE=f"{tmp}/modules")
        return json.loads(subprocess.check_output(cmd + ["dump-package"], cwd=root, env=env))


def check_pins(pins, consumer=False):
    allowed = PUBLIC | FORGEKIT if consumer else PUBLIC
    seen = set()
    for pin in pins:
        name = pin["identity"]
        if (name not in allowed or name in seen or pin["kind"] != "remoteSourceControl"
                or pin["location"] != allowed[name]):
            raise ValueError(f"unexpected or duplicate pin: {name}")
        seen.add(name)
    if missing := allowed.keys() - seen:
        raise ValueError(f"missing pins: {sorted(missing)}")


def native_inventory(root):
    entries = INVENTORY.read_text(encoding="utf-8").splitlines()
    if not entries or entries != sorted(set(entries)):
        raise ValueError("expected a sorted, unique native file inventory")
    expected = set(entries)
    # Compare actual directory entries, including case on case-insensitive volumes.
    actual = {p.relative_to(root).as_posix() for p in (root / "Sources").rglob("*")
              if p.suffix.lower() in NATIVE_SUFFIXES}
    if missing := expected - actual:
        raise ValueError(f"missing native files: {sorted(missing)}")
    if extra := actual - expected:
        raise ValueError(f"unlisted native files: {sorted(extra)}")
    return {Path(entry) for entry in entries}


def check_native(root, name, target, inventory=None):
    base = Path("Sources")
    if name in {"libmaxminddb", "GeoMMDBBridge"}:
        base /= "ForgeRuleCore/GeoMMDB"
    base /= name
    if inventory is None:
        inventory = native_inventory(root)
    required = {p.relative_to(base) for p in inventory if p.is_relative_to(base)}
    if not required:
        raise ValueError(f"empty native inventory: {name}")
    sources = None
    excludes = LWIP_EXCLUDES if name == "Lwip" else set()
    if target is not None:
        if (target.get("path", f"Sources/{name}") != str(base)
                or target.get("publicHeadersPath", "include") != NATIVE[name]):
            raise ValueError(f"wrong source or header directory: {name}")
        if set(target["exclude"]) != excludes or target.get("resources"):
            raise ValueError(f"unexpected native exclusions or resources: {name}")
        sources = target.get("sources")
        for entry in sources or []:
            if Path(entry).is_absolute() or ".." in Path(entry).parts:
                raise ValueError(f"invalid source selection: {name}")

    for relative in sorted(required):
        path = root / base / relative
        if path.resolve() != path or not path.is_file():
            raise ValueError(f"missing or linked file: {base / relative}")
        content = path.read_bytes().strip()
        if not content or content.startswith(b"version https://git-lfs.github.com/spec/"):
            raise ValueError(f"empty or unresolved file: {base / relative}")
        if relative.suffix.lower() in IMPLEMENTATIONS and sources is not None:
            if any(relative.is_relative_to(e) for e in excludes):
                continue
            if not any(relative.is_relative_to(s) for s in sources):
                raise ValueError(f"omitted source: {base / relative}")
    return {base / p for p in required}


def check_manifest(root, dump):
    if dump["name"] != "ForgeKit":
        raise ValueError("expected ForgeKit manifest")
    direct = set()
    for dep in dump["dependencies"]:
        if set(dep) != {"sourceControl"} or len(dep["sourceControl"]) != 1:
            raise ValueError("expected a single remote source-control dependency")
        source = dep["sourceControl"][0]
        name = source["identity"]
        if (name not in PUBLIC or name in direct
                or source["location"] != {"remote": [{"urlString": PUBLIC[name]}]}):
            raise ValueError(f"unexpected or duplicate direct dependency: {name}")
        direct.add(name)
    if "swift-nio" not in direct:
        raise ValueError("missing direct dependency: swift-nio")

    targets = {t["name"]: t for t in dump["targets"]}
    if len({n.casefold() for n in targets}) != len(dump["targets"]):
        raise ValueError("duplicate target name")
    required = set(NATIVE) | {"ForgeKit", "ForgeBase", "ForgeLogKit", "EchoForge", "ForgeRuleCore", "TunForge"}
    if sys.platform != "darwin":
        required -= APPLE_ONLY
    for name in sorted(required):
        if targets.get(name, {}).get("type") != "regular":
            raise ValueError(f"missing regular target: {name}")
    inventory = native_inventory(root)
    checked = set()
    for name in NATIVE:
        checked.update(check_native(root, name, targets.get(name), inventory))
    if unowned := inventory - checked:
        raise ValueError(f"native files outside known targets: {sorted(map(str, unowned))}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, default=Path.cwd())
    parser.add_argument("--consumer-resolved", type=Path, help="External consumer Package.resolved")
    args = parser.parse_args()
    root = args.checkout.resolve()
    try:
        check_pins(json.loads((root / "Package.resolved").read_text())["pins"])
        if args.consumer_resolved:
            check_pins(json.loads(args.consumer_resolved.read_text())["pins"], consumer=True)
        check_manifest(root, dump_package(root))
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"ForgeKit boundary check failed: {error}")
    print("ForgeKit public boundary passed" + (" (including consumer pins)" if args.consumer_resolved else ""))


if __name__ == "__main__":
    main()
