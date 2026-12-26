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

# Target -> public header directory and required files relative to the target.
NATIVE = {
    "ForgeBaseC": ("include", "include/forge_base.c include/forge_base.h"),
    "ForgeLogKitC": (".", "FLLogC.c FLRedaction.c FLLogC.h"),
    "ForgeLogKitOC": (".", "FLLogOC.m FLLogOC.h"),
    "libmaxminddb": ("include", "src/data-pool.c src/maxminddb.c src/data-pool.h "
                     "src/maxminddb-compat-util.h include/maxminddb.h include/maxminddb_config.h"),
    "GeoMMDBBridge": ("include", "GeoMMDBBridge.c include/GeoMMDBBridge.h"),
    "Lwip": ("custom/include", "custom/sys_arch.c custom/tf_lwip_log.c custom/include/lwipopts.h "
             "custom/include/sys_arch.h custom/include/tf_lwip_log.h custom/lwipopts_ios.h "
             "custom/lwipopts_macos.h src/api/tcpip.c src/core/init.c src/core/ip.c "
             "src/core/mem.c src/core/timeouts.c src/core/tcp.c src/core/tcp_in.c "
             "src/core/tcp_out.c src/core/udp.c src/core/pbuf.c src/core/netif.c "
             "src/core/ipv4/ip4.c src/core/ipv6/ip6.c src/include/lwip/init.h "
             "src/include/lwip/opt.h src/include/lwip/netif.h src/include/lwip/tcp.h "
             "src/include/lwip/udp.h src/include/lwip/pbuf.h"),
    "TunForgeCore": ("include", "TFIPStack.m TunForgeLwIPRuntime.m include/TFIPStack.h "
                     "include/TunForgeCore.h include/TunForgeLwIPRuntime.h"),
}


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


def check_native(root, name, target):
    base = Path("Sources")
    if name in {"libmaxminddb", "GeoMMDBBridge"}:
        base /= "ForgeRuleCore/GeoMMDB"
    base /= name
    headers, required = NATIVE[name]
    sources, excludes = None, []
    if target is not None:
        if (target.get("path", f"Sources/{name}") != str(base)
                or target.get("publicHeadersPath", "include") != headers):
            raise ValueError(f"wrong source or header directory: {name}")
        sources = target.get("sources")
        excludes = target["exclude"]
        for entry in excludes + (sources or []):
            if Path(entry).is_absolute() or ".." in Path(entry).parts:
                raise ValueError(f"invalid source selection: {name}")

    for item in required.split():
        relative = Path(item)
        path = root / base / relative
        if path.resolve() != path or not path.is_file():
            raise ValueError(f"missing or linked file: {base / relative}")
        content = path.read_bytes().strip()
        if not content or content.startswith(b"version https://git-lfs.github.com/spec/"):
            raise ValueError(f"empty or unresolved file: {base / relative}")
        if any(relative.is_relative_to(e) for e in excludes):
            raise ValueError(f"excluded file: {base / relative}")
        if relative.suffix != ".h" and sources is not None:
            if not any(relative.is_relative_to(s) for s in sources):
                raise ValueError(f"omitted source: {base / relative}")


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
    for name in NATIVE:
        check_native(root, name, targets.get(name))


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
