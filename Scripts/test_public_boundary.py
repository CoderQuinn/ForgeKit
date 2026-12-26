"""Run from the ForgeKit checkout root. Only the two tiny C probes are linked."""

import copy
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import verify_public_boundary as audit


ROOT = Path.cwd().resolve()
EXTRA = {"identity": "example-extra", "kind": "remoteSourceControl",
         "location": "https://example.invalid/example-extra.git"}
OFFICIAL = {"identity": "forgekit", "kind": "remoteSourceControl",
            "location": "https://github.com/CoderQuinn/ForgeKit.git"}


class BoundaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dump = audit.dump_package(ROOT)
        cls.pins = json.loads((ROOT / "Package.resolved").read_text())["pins"]

    def test_checkout_and_consumer(self):
        audit.check_manifest(ROOT, self.dump)
        audit.check_pins(self.pins)
        audit.check_pins(self.pins + [OFFICIAL], consumer=True)

    def test_transitive_dependency(self):
        for consumer in (False, True):
            pins = self.pins + ([OFFICIAL] if consumer else [])
            with self.subTest(consumer=consumer), self.assertRaisesRegex(ValueError, "example-extra"):
                audit.check_pins(pins + [EXTRA], consumer=consumer)

    def test_pin_substitution(self):
        first, *rest = self.pins
        for change in ({"location": EXTRA["location"]}, {"location": rest[0]["location"]},
                       {"location": "../local"}, {"kind": "localSourceControl"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                audit.check_pins([dict(first, **change)] + rest)
        for extra in ([], [dict(OFFICIAL, location=OFFICIAL["location"] + "/other")],
                      [OFFICIAL, OFFICIAL]):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                audit.check_pins(self.pins + extra, consumer=True)
        with self.assertRaises(ValueError):
            audit.check_pins(self.pins + [OFFICIAL])

    def test_direct_dependencies(self):
        direct = self.dump["dependencies"]
        local = {"fileSystem": [{"identity": "example-local", "path": "../local"}]}
        extra = {"sourceControl": [{"identity": EXTRA["identity"],
                                    "location": {"remote": [{"urlString": EXTRA["location"]}]}}]}
        for deps in ([], direct + [local], direct + [extra], direct + direct):
            with self.subTest(deps=deps), self.assertRaises(ValueError):
                audit.check_manifest(ROOT, dict(self.dump, dependencies=deps))
        for location in ({"local": ["../swift-nio"]},
                         {"remote": [{"urlString": "https://example.invalid/swift-nio.git"}]}):
            spoof = copy.deepcopy(self.dump)
            spoof["dependencies"][0]["sourceControl"][0]["location"] = location
            with self.subTest(location=location), self.assertRaises(ValueError):
                audit.check_manifest(ROOT, spoof)

    def test_duplicate_module(self):
        for name in ("ForgeBaseC", "forgebasec"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "duplicate"):
                audit.check_manifest(ROOT, dict(self.dump, targets=self.dump["targets"] + [{"name": name}]))

    def test_missing_target(self):
        targets = [t for t in self.dump["targets"] if t["name"] != "GeoMMDBBridge"]
        with self.assertRaisesRegex(ValueError, "GeoMMDBBridge"):
            audit.check_manifest(ROOT, dict(self.dump, targets=targets))

    def test_missing_vendor_file(self):
        # Model deletion at the filesystem boundary without touching a shared checkout.
        is_file = Path.is_file
        for relative in ("ForgeRuleCore/GeoMMDB/libmaxminddb/src/data-pool.c",
                         "ForgeRuleCore/GeoMMDB/libmaxminddb/src/maxminddb.c",
                         "ForgeRuleCore/GeoMMDB/GeoMMDBBridge/GeoMMDBBridge.c",
                         "ForgeBaseC/include/forge_base.c", "ForgeLogKitC/FLLogC.c",
                         "Lwip/src/core/tcp.c", "Lwip/custom/include/lwipopts.h",
                         "Lwip/src/core/inet_chksum.c", "Lwip/src/include/lwip/priv/tcp_priv.h",
                         "Lwip/src/netif/slipif.c", "ForgeLogKitC/module.modulemap",
                         "TunForgeCore/TFTCPConnection.m", "TunForgeCore/TFObjectRef.h",
                         "TunForgeCore/include/module.modulemap", "TunForgeCore/include/TunForgeCore.h"):
            missing = ROOT / "Sources" / relative
            with self.subTest(file=relative), patch.object(
                Path, "is_file", lambda p: p != missing and is_file(p)
            ), self.assertRaisesRegex(ValueError, missing.name):
                audit.check_manifest(ROOT, self.dump)

    def test_linux_checks_apple_inputs_even_without_apple_targets(self):
        targets = [t for t in self.dump["targets"] if t["name"] not in audit.APPLE_ONLY]
        linux = dict(self.dump, targets=targets)
        with tempfile.TemporaryDirectory() as tmp, patch.object(audit.sys, "platform", "linux"):
            root = Path(tmp).resolve()
            shutil.copytree(ROOT / "Sources", root / "Sources")
            audit.check_manifest(root, linux)
            for relative in ("Lwip/src/core/inet_chksum.c", "TunForgeCore/TFTCPConnection.m",
                             "ForgeLogKitOC/FLLogOC.m", "Lwip/src/apps/http/httpd.c"):
                path = root / "Sources" / relative
                renamed = path.with_name("renamed" + path.suffix)
                with self.subTest(file=relative):
                    path.rename(renamed)
                    try:
                        with self.assertRaisesRegex(ValueError, path.name):
                            audit.check_manifest(root, linux)
                    finally:
                        renamed.rename(path)

    def test_native_source_selection_cannot_hide_an_import(self):
        # Exercise the Apple selection rules on Linux as well.
        for name, headers, omitted, remaining in (
            ("Lwip", "custom/include", "src/core/inet_chksum.c", ["src/api", "custom"]),
            ("TunForgeCore", "include", "TFTCPConnection.m", ["TFIPStack.m", "TunForgeLwIPRuntime.m"]),
        ):
            target = {"path": "Sources/" + name, "publicHeadersPath": headers,
                      "exclude": ["src/netif/slipif.c", "src/apps/lwiperf", "src/apps/http"]
                      if name == "Lwip" else []}
            audit.check_native(ROOT, name, target)
            for change in ({"exclude": target["exclude"] + [omitted]},
                           {"exclude": target["exclude"] + [omitted.upper()]},
                           {"exclude": target["exclude"] + [str(Path(omitted).parent)]},
                           {"sources": remaining}, {"sources": []},
                           {"resources": [{"path": omitted, "rule": {"copy": {}}}]}):
                with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                    audit.check_native(ROOT, name, dict(target, **change))

    def test_inventory_rejects_unlisted_and_substituted_native_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            shutil.copytree(ROOT / "Sources", root / "Sources")
            path = root / "Sources/TunForgeCore/TFTCPConnection.m"
            extra = path.with_name("Unexpected.m")
            extra.write_text("void extra(void) {}\n")
            with self.assertRaisesRegex(ValueError, "Unexpected.m"):
                audit.check_manifest(root, self.dump)
            extra.unlink()
            for data in (b" \n", b"version https://git-lfs.github.com/spec/v1\n"):
                path.write_bytes(data)
                with self.subTest(data=data), self.assertRaisesRegex(ValueError, path.name):
                    audit.check_manifest(root, self.dump)
            path.unlink()
            path.symlink_to("TFIPStack.m")
            with self.assertRaisesRegex(ValueError, path.name):
                audit.check_manifest(root, self.dump)

    def test_target_must_include_sources(self):
        for change in ({"sources": ["src/maxminddb.c"]}, {"exclude": ["src"]},
                       {"path": "Sources/other"}, {"publicHeadersPath": "other"}):
            dump = copy.deepcopy(self.dump)
            next(t for t in dump["targets"] if t["name"] == "libmaxminddb").update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                audit.check_manifest(ROOT, dump)


class LinkTests(unittest.TestCase):
    def test_duplicate_strong_symbol(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a.c").write_text("int probe(void){return 0;} int main(void){return probe();}\n")
            (root / "b.c").write_text("int other(void){return 1;}\n")
            cmd = ["clang", "a.c", "b.c", "-o", "link-test"]
            subprocess.run(cmd, cwd=root, check=True)
            result = subprocess.run(cmd + ["-Dother=probe"], cwd=root, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertRegex(result.stderr, r"duplicate symbol|multiple definition")
            self.assertRegex(result.stderr, r"\b_?probe\b")


if __name__ == "__main__":
    unittest.main()
