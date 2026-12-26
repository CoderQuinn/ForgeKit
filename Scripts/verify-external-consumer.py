#!/usr/bin/env python3
"""Verify an external SwiftPM consumer against an exact public GitHub ForgeKit SHA.

Runs in an isolated temporary directory with empty SwiftPM/Clang caches and
forbids any local path or non-HTTPS dependency substitution. Builds and runs
both Debug and Release consumers with `-Xswiftc -warnings-as-errors`, exercising
all five consolidated modules and auditing the checked-out manifest and pins.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import subprocess  # nosec B404 - fixed argv calls with shell=False only.
import sys
import tempfile
from pathlib import Path

DEFAULT_URL = "https://github.com/CoderQuinn/ForgeKit.git"
LEGACY_FORGE_URLS = {
    "https://github.com/CoderQuinn/ForgeBase.git",
    "https://github.com/CoderQuinn/ForgeBase",
    "https://github.com/CoderQuinn/ForgeLogKit.git",
    "https://github.com/CoderQuinn/ForgeLogKit",
    "https://github.com/CoderQuinn/TunForge.git",
    "https://github.com/CoderQuinn/TunForge",
    "https://github.com/CoderQuinn/EchoForge.git",
    "https://github.com/CoderQuinn/EchoForge",
    "https://github.com/CoderQuinn/ForgeRuleCore.git",
    "https://github.com/CoderQuinn/ForgeRuleCore",
}

AGGREGATE_PROBE_SWIFT = r'''import EchoForge
import ForgeBase
import ForgeKit
import ForgeLogKit
import ForgeRuleCore
import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(TunForge)
import TunForge
#endif

let mmdbPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let geositePath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""
precondition(!mmdbPath.isEmpty, "Expected path to GeoIP2-Country-Test.mmdb fixture")
precondition(!geositePath.isEmpty, "Expected path to geosite-valid.json fixture")

// 1. ForgeBase: non-zero-offset slice [1,2,3,4], payloadBuffer, views, CIDR, DNS QNAME
let payload = Data([1, 2, 3, 4])
let backing = Data([99, 98, 1, 2, 3, 4, 97]).dropFirst()
precondition(backing.startIndex != 0)
let window: any FBPacketBuffer = FBDataPacketBuffer(backing).slice(from: 1, length: 4)!
precondition(window.withUnsafeReadableBytes { Data($0) } == payload)
let srcIP = IPv4Address("192.0.2.1")!
let dstIP = IPv4Address("198.51.100.2")!
let packet = try FBUDPIPPacketBuilder.buildUDPIPv4(
    srcIP: srcIP,
    dstIP: dstIP,
    srcPort: 1234,
    dstPort: 443,
    payloadBuffer: window
)
let ip = FBIPPacketView(buffer: FBDataPacketBuffer(packet))!
let udp = FBUDPView(ip: ip)!
precondition(packet.count == 32 && udp.srcPort == 1234 && udp.dstPort == 443)
precondition(udp.payload.materialize() == payload)
let cidr = FBIPv4Parse.parseCIDR("192.0.2.42/24")!
precondition(FBIPv4CIDR.contains(address: srcIP, networkBE: cidr.networkBE, prefixLength: cidr.prefixLength))
var writer = FBPacketBufferWriter()
try writer.writeDNSName("example.test")
precondition(writer.data == Data([7]) + Data("example".utf8) + Data([4]) + Data("test".utf8) + Data([0]))

// 2. ForgeLogKit: structured fields & logger
let fields = FLLogFields(component: "consumer", phase: "verify", correlationID: "probe-1")!
let logger = FLLog(category: "ConsumerProbe")
logger.log(.info, "token=synthetic-consumer-canary", fields: fields)

// 3. TunForge (Apple platforms): Swift surface via ForgeKit aggregate product
#if canImport(TunForge)
precondition(TFTCPConnectionTerminationReasonSwift.none.description == "none")
precondition(TFTCPConnectionTerminationReasonSwift.close.description == "close")
precondition(TFTCPConnectionTerminationReasonSwift.reset.description == "reset")
precondition(TFTCPConnectionTerminationReasonSwift.abort.description == "abort")
precondition(TFTCPConnectionTerminationReasonSwift.destroyed.description == "destroyed")
precondition(String(describing: TFIPStackSwift.self) == "TFIPStack")
precondition(String(describing: TunForgeLwIPRuntimeSwift.self) == "TunForgeLwIPRuntime")
#endif

// 4. EchoForge: DNS build, fast sniff, slow parse, response synthesis, EFLog
let queryData = DNSMessageBuilder.buildAQuery(domain: "consumer.example.test")
let sniffed = DNSFastSniffer.sniffQuery(FBDataPacketBuffer(queryData))!
precondition(sniffed.qtype == .a && sniffed.qclass == .internet)
let parsedQuery = try MinimalDNSParser.parseQuery(FBDataPacketBuffer(queryData))
precondition(parsedQuery.question.name == "consumer.example.test")
let responseData = DNSMessageBuilder.buildAResponse(
    query: parsedQuery,
    fakeIPv4: IPv4Address("198.18.0.2")!,
    ttl: 60
)
let (answers, ttls) = MinimalDNSParser.extractAnswers(from: FBDataPacketBuffer(responseData))
precondition(answers == [IPv4Address("198.18.0.2")!] && ttls == [60])
EFLog.minimumLevel = .error

// 5. ForgeRuleCore: MMDB 214.78.120.1 -> US, missing MMDB error, bad rule diagnostic, bundle error, rule engine
let reader = try MMDBReader(url: URL(fileURLWithPath: mmdbPath))
precondition(reader.countryCode(of: FBIPv4(a: 214, b: 78, c: 120, d: 1)) == .us)
do {
    _ = try MMDBReader(url: URL(fileURLWithPath: "/nonexistent/forgekit-missing.mmdb"))
    fatalError("Expected MMDBOpenError for missing database")
} catch is MMDBOpenError {}
let badFieldJSON = Data(#"{"routing":{"rules":[{"outboundTag":"direct","ip":["not-a-cidr"]}]}}"#.utf8)
let decoded = try JSONDecoder().decode(RoutingConfigJSON.self, from: badFieldJSON)
let compiled = FieldRoutingRuleFactory.compile(fields: decoded.routing?.rules ?? [])
precondition(!compiled.isSuccessful && !compiled.diagnostics.isEmpty)
do {
    _ = try ForgeRuleCoreBundle.makeRuleCore(appGroup: "   ", rules: [])
    fatalError("Expected invalidAppGroupIdentifier")
} catch ForgeRuleCoreBundleError.invalidAppGroupIdentifier {}
let geosite = try GeoSiteDB(jsonURL: URL(fileURLWithPath: geositePath))
let geoip = GeoIPDB(lookup: try MMDBCountryLookup(url: URL(fileURLWithPath: mmdbPath)), preheatKeys: ["us"])
let core = RuleCore(
    engine: RuleEngine(
        rules: [Rule(condition: .geoip("us"), action: .proxy("us-exit"))],
        geosite: geosite,
        geoip: geoip
    )
)
precondition(
    core.route(
        RuleInput(
            originalIP: FBIPv4(a: 214, b: 78, c: 120, d: 1),
            resolvedIP: FBIPv4(a: 214, b: 78, c: 120, d: 1),
            domain: nil,
            port: 443,
            proto: .tcp,
            factsResolved: true
        )
    ) == .proxy("us-exit")
)

print("aggregate consumer passed")
'''

COMPAT_C_PROBE_SWIFT = r'''import EchoForge
import ForgeBase
import ForgeBaseC
import ForgeLogKit
import ForgeLogKitC
#if canImport(ForgeLogKitOC)
import ForgeLogKitOC
#endif
import ForgeRuleCore
import Foundation
#if canImport(TunForge)
import TunForge
import TunForgeCore
#endif

// Verify ForgeBaseC and ForgeLogKitC C entry points and synthetic secret redaction
let canary = "synthetic-c-consumer-secret-98765"
let input = "Authorization: Bearer \(canary)\ntoken=\(canary)"
let redacted: String = input.withCString { cInput in
    let required = FLLogCRedactMessage(cInput, nil, 0)
    precondition(required > 0)
    var buffer = [CChar](repeating: 0, count: required)
    let written = buffer.withUnsafeMutableBufferPointer {
        FLLogCRedactMessage(cInput, $0.baseAddress, $0.count)
    }
    precondition(written == required)
    return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}
precondition(!redacted.contains(canary), "Secret canary leaked in C redaction output")
precondition(redacted.contains("<redacted>"))

let handle = FLLogCCreate("com.forgekit.consumer", "CompatC")
precondition(handle != nil)
FLLogCLogH(handle, FL_LOG_LEVEL_INFO, FL_LOG_PRIVACY_PRIVATE, "token=\(canary)")
FLLogCDestroy(handle)

#if canImport(ForgeLogKitOC)
let ocHandle = FLLogOCCreate("com.forgekit.consumer", "CompatOC")
FLLogOCLogH(ocHandle, .info, .private, "token=\(canary)")
FLLogOCDestroy(ocHandle)
#endif

#if canImport(TunForge)
import Dispatch
let packetsQueue = DispatchQueue(label: "com.forgekit.consumer.packets")
let connectionsQueue = DispatchQueue(label: "com.forgekit.consumer.connections")
TFGlobalScheduler.shared().configure(
    withPacketsQueue: packetsQueue,
    connectionsQueue: connectionsQueue
)
let runtime = TunForgeLwIPRuntime.default()
runtime.performSync {
    runtime.start()
    precondition(runtime.isRunning)
    runtime.stop()
    precondition(!runtime.isRunning)
    runtime.start()
    precondition(runtime.isRunning)
    runtime.stop()
    precondition(!runtime.isRunning)
}
let stack = TFIPStack.default()
TFGlobalScheduler.shared().packetsPerformSync {
    stack.start()
    stack.stop()
    stack.start()
    stack.stop()
}
#endif

print("compat c/objc consumer passed")
'''


def check(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def run_cmd(argv: list[str], cwd: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, shell=False)


def make_consumer_manifest(url: str, revision: str, is_apple: bool) -> str:
    compat_deps = [
        '.product(name: "ForgeBase", package: "ForgeKit")',
        '.product(name: "ForgeBaseC", package: "ForgeKit")',
        '.product(name: "ForgeLogKit", package: "ForgeKit")',
        '.product(name: "ForgeLogKitC", package: "ForgeKit")',
        '.product(name: "EchoForge", package: "ForgeKit")',
        '.product(name: "ForgeRuleCore", package: "ForgeKit")',
    ]
    if is_apple:
        compat_deps.extend([
            '.product(name: "ForgeLogKitOC", package: "ForgeKit")',
            '.product(name: "TunForge", package: "ForgeKit")',
            '.product(name: "TunForgeCore", package: "ForgeKit")',
        ])
    compat_deps_str = ",\n                ".join(compat_deps)
    return f'''// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "ForgeKitExternalConsumer",
    platforms: [
        .macOS(.v13),
        .iOS(.v15),
    ],
    dependencies: [
        .package(url: "{url}", revision: "{revision}"),
    ],
    targets: [
        .executableTarget(
            name: "AggregateProbe",
            dependencies: [
                .product(name: "ForgeKit", package: "ForgeKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ]
        ),
        .executableTarget(
            name: "CompatCProbe",
            dependencies: [
                {compat_deps_str},
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
'''


def audit_resolved_and_checkout(
    root: Path,
    url: str,
    revision: str,
    is_apple: bool,
    spm_flags: list[str],
    env: dict[str, str],
) -> dict:
    resolved_path = root / "Package.resolved"
    check(resolved_path.is_file(), "Package.resolved was not generated")
    pins = json.loads(resolved_path.read_text())["pins"]
    check(len(pins) >= 1, "Package.resolved contains no pins")

    forgekit_pins = [p for p in pins if p.get("identity", "").lower() == "forgekit"]
    check(len(forgekit_pins) == 1, f"Expected exactly 1 ForgeKit pin, found {len(forgekit_pins)}")
    fk_pin = forgekit_pins[0]
    check(fk_pin["location"] == url, f"Substituted ForgeKit URL: {fk_pin['location']}")
    check(fk_pin["state"]["revision"] == revision, f"Resolved revision mismatch: {fk_pin['state']}")

    for pin in pins:
        loc = pin.get("location", "")
        check(loc.startswith("https://"), f"Non-HTTPS or local dependency pin detected: {loc}")
        check(loc not in LEGACY_FORGE_URLS, f"Legacy standalone Forge dependency detected: {loc}")

    checkout = root / ".build/checkouts/ForgeKit"
    check(checkout.is_dir(), f"Expected checkout directory at {checkout}")
    actual_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, text=True).strip()
    check(actual_sha == revision, f"Checkout HEAD {actual_sha} != expected {revision}")
    dirty = subprocess.check_output(["git", "status", "--porcelain"], cwd=checkout, text=True).strip()
    check(not dirty, f"Dirty ForgeKit checkout: {dirty}")

    nested_manifests = [
        str(p.relative_to(checkout))
        for p in checkout.rglob("Package.swift")
        if p != checkout / "Package.swift"
    ]
    check(not nested_manifests, f"Nested Package.swift files found: {nested_manifests}")

    dump_proc = run_cmd(["swift", "package", *spm_flags, "dump-package"], cwd=checkout, env=env)
    check(dump_proc.returncode == 0, f"dump-package failed:\n{dump_proc.stderr}")
    dump = json.loads(dump_proc.stdout)

    for dep in dump.get("dependencies", []):
        check("fileSystem" not in dep, f"Local fileSystem dependency in ForgeKit: {dep}")
        for sc in dep.get("sourceControl", []):
            for loc in sc.get("location", {}).get("remote", []):
                remote_url = loc.get("urlString", "")
                check(remote_url.startswith("https://"), f"Non-HTTPS remote dependency: {remote_url}")
                check(remote_url not in LEGACY_FORGE_URLS, f"Legacy standalone dependency: {remote_url}")

    product_names = [p["name"] for p in dump["products"]]
    target_names = [t["name"] for t in dump["targets"]]
    check(len(product_names) == len(set(product_names)), f"Duplicate products: {product_names}")
    check(len(target_names) == len(set(target_names)), f"Duplicate targets: {target_names}")

    expected_c_targets = {"ForgeBaseC", "ForgeLogKitC", "GeoMMDBBridge", "libmaxminddb"}
    if is_apple:
        expected_c_targets.update({"ForgeLogKitOC", "Lwip", "TunForgeCore"})
    missing_c = sorted(expected_c_targets - set(target_names))
    check(not missing_c, f"Missing C/ObjC targets: {missing_c}")
    if is_apple:
        check(target_names.count("Lwip") == 1, f"Expected single Lwip target, found {target_names.count('Lwip')}")

    for target in dump["targets"]:
        for setting in target.get("settings", []):
            kind = setting.get("kind", {})
            check("unsafeFlags" not in kind, f"Forbidden unsafeFlags in target {target['name']}")

    return {
        "checkout_revision": actual_sha,
        "clean_checkout": True,
        "pins": [{"identity": p["identity"], "location": p["location"], "revision": p["state"].get("revision")} for p in pins],
        "products": product_names,
        "targets": target_names,
        "nested_manifests": nested_manifests,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", required=True, help="Exact 40-char GitHub commit SHA of ForgeKit")
    parser.add_argument("--url", default=DEFAULT_URL, help=f"Public HTTPS GitHub URL (default: {DEFAULT_URL})")
    parser.add_argument("--output", type=Path, help="Optional path to write JSON verification report")
    args = parser.parse_args()

    if not re.fullmatch(r"[0-9a-f]{40}", args.revision):
        parser.error("--revision must be an exact 40-character lowercase hexadecimal SHA")
    if not args.url.startswith("https://github.com/"):
        parser.error("--url must be a public https://github.com/ repository URL (local substitution is forbidden)")

    is_apple = platform.system() == "Darwin"
    with tempfile.TemporaryDirectory(prefix="forgekit-external-consumer-") as tmp:
        tmp_path = Path(tmp)
        root = tmp_path / "consumer"
        cache_dir = tmp_path / "spm-cache"
        config_dir = tmp_path / "spm-config"
        security_dir = tmp_path / "spm-security"
        clang_cache = tmp_path / "clang-cache"
        for d in (root / "Sources/AggregateProbe", root / "Sources/CompatCProbe", cache_dir, config_dir, security_dir, clang_cache):
            d.mkdir(parents=True, exist_ok=True)

        (root / "Package.swift").write_text(make_consumer_manifest(args.url, args.revision, is_apple))
        (root / "Sources/AggregateProbe/main.swift").write_text(AGGREGATE_PROBE_SWIFT)
        (root / "Sources/CompatCProbe/main.swift").write_text(COMPAT_C_PROBE_SWIFT)

        env = os.environ.copy()
        env["CLANG_MODULE_CACHE_PATH"] = str(clang_cache)
        spm_flags = [
            "--cache-path", str(cache_dir),
            "--config-path", str(config_dir),
            "--security-path", str(security_dir),
            "--disable-dependency-cache",
        ]

        resolve = run_cmd(["swift", "package", *spm_flags, "resolve"], cwd=root, env=env)
        check(resolve.returncode == 0, f"swift package resolve failed:\n{resolve.stderr}")

        audit = audit_resolved_and_checkout(root, args.url, args.revision, is_apple, spm_flags, env)
        mmdb_fixture = root / ".build/checkouts/ForgeKit/Tests/ForgeRuleCoreTests/Fixtures/GeoIP2-Country-Test.mmdb"
        geosite_fixture = root / ".build/checkouts/ForgeKit/Tests/ForgeRuleCoreTests/Fixtures/Bundle/geosite-valid.json"
        check(mmdb_fixture.is_file(), f"Missing MMDB fixture in checkout: {mmdb_fixture}")
        check(geosite_fixture.is_file(), f"Missing geosite fixture in checkout: {geosite_fixture}")

        runs: dict[str, dict[str, str]] = {}
        for config in ("debug", "release"):
            runs[config] = {}
            for target, extra_args, expected_out in (
                ("AggregateProbe", [str(mmdb_fixture), str(geosite_fixture)], "aggregate consumer passed"),
                ("CompatCProbe", [], "compat c/objc consumer passed"),
            ):
                cmd = [
                    "swift", "run", *spm_flags,
                    "-c", config,
                    "-Xswiftc", "-warnings-as-errors",
                    target, *extra_args,
                ]
                proc = run_cmd(cmd, cwd=root, env=env)
                check(proc.returncode == 0, f"{target} ({config}) failed:\n{proc.stdout}\n{proc.stderr}")
                check(
                    proc.stdout.strip() == expected_out,
                    f"{target} ({config}) unexpected output: {proc.stdout!r}",
                )
                runs[config][target] = "passed"

        report = {
            "url": args.url,
            "revision": args.revision,
            "platform": platform.system(),
            "audit": audit,
            "runs": runs,
        }
        if args.output:
            args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
        print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
