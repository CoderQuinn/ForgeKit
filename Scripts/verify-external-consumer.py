#!/usr/bin/env python3
"""Verify an external SwiftPM consumer against an exact public GitHub ForgeKit SHA.

Runs in an isolated temporary directory with empty SwiftPM/Clang caches and
forbids any local path or non-HTTPS dependency substitution. Builds and runs
both Debug and Release consumers with `-Xswiftc -warnings-as-errors`, exercising
the platform's modules and auditing the checked-out manifest and consumer pins.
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

from verify_public_boundary import FORGEKIT, PUBLIC, check_manifest, check_pins

DEFAULT_URL = FORGEKIT["forgekit"]

AGGREGATE_PROBE_SWIFT = r'''import EchoForge
import ForgeBase
import ForgeKit
import ForgeLogKit
import ForgeRuleCore
import Foundation
#if os(macOS)
import Network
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
#if os(macOS)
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
} catch let error as MMDBOpenError {
    precondition(error.status != 0)
}
let badFieldJSON = Data(#"{"routing":{"rules":[{"outboundTag":"direct","ip":["not-a-cidr"]}]}}"#.utf8)
let decoded = try JSONDecoder().decode(RoutingConfigJSON.self, from: badFieldJSON)
let compiled = FieldRoutingRuleFactory.compile(fields: decoded.routing?.rules ?? [])
precondition(!compiled.isSuccessful && compiled.rules.isEmpty)
precondition(compiled.diagnostics == [FieldRoutingDiagnostic(fieldIndex: 0, reason: .unsupportedIPEntry)])
do {
    _ = try ForgeRuleCoreBundle.makeRuleCore(appGroup: "   ", rules: [])
    fatalError("Expected invalidAppGroupIdentifier")
} catch ForgeRuleCoreBundleError.invalidAppGroupIdentifier(let identifier) {
    precondition(identifier == "   ")
}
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
import ForgeRuleCore
import Foundation
import NIOCore
import NIOPosix
#if os(macOS)
import Dispatch
import ForgeLogKitOC
import TunForge
import TunForgeCore
#endif

// ForgeBaseC exposes a header only. Exercise the ForgeLogKitC entry points.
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

#if os(macOS)
let ocHandle = FLLogOCCreate("com.forgekit.consumer", "CompatOC")
FLLogOCLogH(ocHandle, FLLogOCLevel(rawValue: 1)!, FLLogOCPrivacy(rawValue: 0)!, "token=\(canary)")
FLLogOCDestroy(ocHandle)

func verifyTunForge() {
    // Configure once before either singleton is acquired. Only one owns the lifecycle at a time.
    let packets = DispatchQueue(label: "com.forgekit.consumer.packets")
    let scheduler = TFGlobalScheduler.shared()
    scheduler.configure(
        withPacketsQueue: packets,
        connectionsQueue: DispatchQueue(label: "com.forgekit.consumer.connections")
    )
    TunForgeLwIPRuntimeSwift.shared.performSync {
        dispatchPrecondition(condition: .onQueue(packets))
        let runtime = TunForgeLwIPRuntimeSwift.shared
        precondition(!runtime.isRunning)
        for _ in 0..<2 {
            runtime.start()
            precondition(runtime.isRunning)
            runtime.stop()
            precondition(!runtime.isRunning)
        }
        print("TunForge runtime cycles passed")
    }
    scheduler.packetsPerformSync {
        dispatchPrecondition(condition: .onQueue(packets))
        let stack = TFIPStackSwift.shared
        let runtime = TunForgeLwIPRuntimeSwift.shared
        precondition(!runtime.isRunning)
        for _ in 0..<2 {
            stack.start()
            precondition(runtime.isRunning)
            stack.stop()
            precondition(!runtime.isRunning)
        }
        print("TunForge stack cycles passed")
    }
}
verifyTunForge()
#endif

private enum DNSProbeFailure: Error {
    case deadline(String), invalidPort, wrongDatagram, unexpectedReply, completedBeforeStop
}

// Only the probe's calling thread waits. The condition protects every access
// to the results delivered by the NIO event loop, including late completions.
private final class DNSInbox<Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var results: [Result<Value, Error>] = []

    init(_ future: EventLoopFuture<Value>? = nil) {
        future?.whenComplete { self.put($0) }
    }

    func put(_ result: Result<Value, Error>) {
        condition.lock()
        results.append(result)
        condition.signal()
        condition.unlock()
    }

    var isEmpty: Bool {
        condition.lock()
        defer { condition.unlock() }
        return results.isEmpty
    }

    func next(_ operation: String) throws -> Value {
        let deadline = Date().addingTimeInterval(5)
        condition.lock()
        defer { condition.unlock() }
        while results.isEmpty {
            guard condition.wait(until: deadline) else { throw DNSProbeFailure.deadline(operation) }
        }
        return try results.removeFirst().get()
    }
}

private final class SilentDNSPeer: ChannelInboundHandler, Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    let packets = DNSInbox<Data>()

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        packets.put(.success(Data(unwrapInboundIn(data).data.readableBytesView)))
    }

    func expect(_ query: Data) throws {
        // The relay rewrites the transaction ID before forwarding.
        let packet = try packets.next("loopback UDP receive")
        guard packet.dropFirst(2) == query.dropFirst(2) else { throw DNSProbeFailure.wrongDatagram }
    }
}

private func probeDNSRelay(on loop: any EventLoop) throws {
    let peer = SilentDNSPeer()
    let bind = DatagramBootstrap(group: loop)
        .channelInitializer { $0.pipeline.addHandler(peer) }
        .bind(to: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
    let channel = try DNSInbox(bind).next("bind")
    defer { channel.close(promise: nil) }
    guard let number = channel.localAddress?.port, let port = UInt16(exactly: number), port > 0 else {
        throw DNSProbeFailure.invalidPort
    }
    let relay = DNSUpstreamUDPRelay(eventLoop: loop, upstream: Upstream(host: "127.0.0.1", port: port))
    do {
        try DNSInbox(loop.flatSubmit { relay.start() }).next("start")
        let first = DNSMessageBuilder.buildAQuery(domain: "timeout.test")
        let silent = DNSInbox(loop.flatSubmit { relay.query(first, timeout: .milliseconds(250)) })
        try peer.expect(first)
        do {
            _ = try silent.next("query timeout")
            throw DNSProbeFailure.unexpectedReply
        } catch DNSUpstreamError.timeout {}

        let second = DNSMessageBuilder.buildAQuery(domain: "stop.test")
        let pending = DNSInbox(loop.flatSubmit { relay.query(second, timeout: .seconds(30)) })
        try peer.expect(second)
        try DNSInbox(loop.submit {
            guard pending.isEmpty else { throw DNSProbeFailure.completedBeforeStop }
            relay.stop()
        }).next("stop")
        do {
            _ = try pending.next("pending query after stop")
            throw DNSProbeFailure.unexpectedReply
        } catch DNSUpstreamError.stopped {}
    } catch {
        loop.execute { relay.stop() }
        throw error
    }
}

private func verifyDNSRelay() throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let outcome = Result { try probeDNSRelay(on: group.next()) }
    let shutdown = DNSInbox<Void>()
    group.shutdownGracefully { error in
        if let error {
            shutdown.put(.failure(error))
        } else {
            shutdown.put(.success(()))
        }
    }
    try shutdown.next("shutdown")
    try outcome.get()
}

try verifyDNSRelay()
print("DNS relay timeout and stop passed")
print("compat c/objc consumer passed")
'''


def check(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def stage(message: str) -> None:
    print(f"[consumer] {message}", file=sys.stderr, flush=True)


def isolated_environment(cache: Path) -> dict[str, str]:
    # Ignore user/system URL rewrites, injected Git config, mirrors and local SwiftCI paths.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "SWIFTPM_"))
           and k not in {"SWIFTCI_USE_LOCAL_DEPS", "SWIFT_BUILD_PATH"}}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0",
               CLANG_MODULE_CACHE_PATH=str(cache), SWIFTPM_MODULECACHE_OVERRIDE=str(cache))
    return env


def run_cmd(argv: list[str], cwd: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, shell=False)
    check(proc.returncode == 0,
          f"{' '.join(argv[:2])} exited {proc.returncode}:\n{proc.stdout}\n{proc.stderr}")
    return proc


def make_consumer_manifest(revision: str, is_apple: bool) -> str:
    compat_deps = [
        '.product(name: "ForgeBase", package: "ForgeKit")',
        '.product(name: "ForgeBaseC", package: "ForgeKit")',
        '.product(name: "ForgeLogKit", package: "ForgeKit")',
        '.product(name: "ForgeLogKitC", package: "ForgeKit")',
        '.product(name: "EchoForge", package: "ForgeKit")',
        '.product(name: "ForgeRuleCore", package: "ForgeKit")',
        '.product(name: "NIOCore", package: "swift-nio")',
        '.product(name: "NIOPosix", package: "swift-nio")',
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
        .package(url: "{DEFAULT_URL}", revision: "{revision}"),
        .package(url: "{PUBLIC['swift-nio']}", from: "2.0.0"),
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


def verify_checkout(build: Path, pin: dict, env: dict[str, str]) -> Path:
    url = pin["location"]
    checkout = build / "checkouts" / Path(url).stem
    check(checkout.resolve() == checkout and (checkout / ".git").is_dir(),
          f"Missing or linked checkout: {checkout.name}")

    def git(repo: Path, *args: str) -> str:
        return run_cmd(["git", *args], cwd=repo, env=env).stdout.strip()

    # SwiftPM may clone via its own bare repository inside the fresh scratch directory.
    origin = git(checkout, "remote", "get-url", "origin")
    if origin != url:
        mirror = Path(origin.removeprefix("file://"))
        check(mirror.parent == build / "repositories" and mirror.resolve() == mirror,
              f"Unexpected checkout origin: {checkout.name}")
        check(git(mirror, "remote", "get-url", "origin") == url, f"Wrong upstream: {checkout.name}")
    check(git(checkout, "rev-parse", "HEAD") == pin["state"]["revision"],
          f"Checkout revision differs from pin: {checkout.name}")
    check(not git(checkout, "status", "--porcelain"), f"Dirty checkout: {checkout.name}")
    return checkout


def audit_resolved_and_checkout(
    root: Path, revision: str, spm_flags: list[str], env: dict[str, str],
) -> dict:
    resolved_path = root / "Package.resolved"
    check(resolved_path.is_file() and not resolved_path.is_symlink(), "Missing or linked consumer lockfile")
    pins = json.loads(resolved_path.read_text())["pins"]
    check_pins(pins, consumer=True)
    nio_version = next(p for p in pins if p["identity"] == "swift-nio")["state"]["version"]
    check(isinstance(nio_version, str) and re.fullmatch(r"2\.\d+\.\d+", nio_version) is not None,
          "Expected one shared swift-nio 2.x version")
    fk_pin = next(p for p in pins if p["identity"] == "forgekit")
    check(fk_pin["state"]["revision"] == revision, "ForgeKit pin differs from requested commit")
    checkouts = {p["identity"]: verify_checkout(root / ".build", p, env) for p in pins}
    checkout = checkouts["forgekit"]
    nested_manifests = [str(p.relative_to(checkout)) for p in checkout.rglob("Package.swift")
                        if p != checkout / "Package.swift"]
    check(not nested_manifests, f"Nested Package.swift files found: {nested_manifests}")

    stage("Check ForgeKit manifest, products and native sources")
    dump = json.loads(run_cmd(["swift", "package", *spm_flags, "dump-package"], checkout, env).stdout)
    check_manifest(checkout, dump)
    check(len(dump["dependencies"]) == 1, "Only swift-nio may be a direct ForgeKit dependency")
    product_names = [p["name"] for p in dump["products"]]
    check(len(product_names) == len({n.casefold() for n in product_names}), "Duplicate products")

    for target in dump["targets"]:
        for setting in target.get("settings", []):
            kind = setting.get("kind", {})
            check("unsafeFlags" not in kind, f"Forbidden unsafeFlags in target {target['name']}")

    return {
        "checkout_revision": fk_pin["state"]["revision"],
        "swift_nio_version": nio_version,
        "clean_checkout": True,
        "pins": [{"identity": p["identity"], "location": p["location"], "revision": p["state"].get("revision")} for p in pins],
        "products": product_names,
        "targets": [t["name"] for t in dump["targets"]],
        "nested_manifests": nested_manifests,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", required=True, help="Exact 40-char GitHub commit SHA of ForgeKit")
    parser.add_argument("--url", default=DEFAULT_URL, choices=[DEFAULT_URL], help="Official ForgeKit URL only")
    parser.add_argument("--output", type=Path, help="Optional path to write JSON verification report")
    args = parser.parse_args()

    if not re.fullmatch(r"[0-9a-f]{40}", args.revision):
        parser.error("--revision must be an exact 40-character lowercase hexadecimal SHA")
    if sys.platform not in {"darwin", "linux"}:
        parser.error("Run on macOS or Linux")

    is_apple = sys.platform == "darwin"
    with tempfile.TemporaryDirectory(prefix="forgekit-external-consumer-") as tmp:
        tmp_path = Path(tmp).resolve()
        root = tmp_path / "consumer"
        cache_dir = tmp_path / "spm-cache"
        config_dir = tmp_path / "spm-config"
        security_dir = tmp_path / "spm-security"
        clang_cache = tmp_path / "clang-cache"
        for d in (root / "Sources/AggregateProbe", root / "Sources/CompatCProbe", cache_dir, config_dir, security_dir, clang_cache):
            d.mkdir(parents=True, exist_ok=True)

        (root / "Package.swift").write_text(make_consumer_manifest(args.revision, is_apple))
        (root / "Sources/AggregateProbe/main.swift").write_text(AGGREGATE_PROBE_SWIFT)
        (root / "Sources/CompatCProbe/main.swift").write_text(COMPAT_C_PROBE_SWIFT)

        env = isolated_environment(clang_cache)
        spm_flags = [
            "--cache-path", str(cache_dir),
            "--config-path", str(config_dir),
            "--security-path", str(security_dir),
            "--manifest-cache", "none",
            "--disable-dependency-cache", "--disable-netrc",
        ]
        if is_apple:
            spm_flags.append("--disable-keychain")

        stage(f"Resolve {DEFAULT_URL} at {args.revision} with empty caches")
        run_cmd(["swift", "package", *spm_flags, "resolve"], root, env)
        spm_flags.append("--disable-automatic-resolution")
        stage("Verify consumer pins, checkout origins and revisions")
        audit = audit_resolved_and_checkout(root, args.revision, spm_flags, env)
        fixtures = root / ".build/checkouts/ForgeKit/Tests/ForgeRuleCoreTests/Fixtures"
        mmdb_fixture = fixtures / "GeoIP2-Country-Test.mmdb"
        geosite_fixture = fixtures / "Bundle/geosite-valid.json"
        check(mmdb_fixture.is_file(), f"Missing MMDB fixture in checkout: {mmdb_fixture}")
        check(geosite_fixture.is_file(), f"Missing geosite fixture in checkout: {geosite_fixture}")

        compat_output = "DNS relay timeout and stop passed\ncompat c/objc consumer passed"
        if is_apple:
            # Require both synchronous callbacks to have run, even in Release.
            compat_output = "TunForge runtime cycles passed\nTunForge stack cycles passed\n" + compat_output
        runs: dict[str, dict[str, str]] = {}
        for config in ("debug", "release"):
            runs[config] = {}
            for target, extra_args, expected_out in (
                ("AggregateProbe", [str(mmdb_fixture), str(geosite_fixture)], "aggregate consumer passed"),
                ("CompatCProbe", [], compat_output),
            ):
                stage(f"Build and run {target} ({config})")
                cmd = [
                    "swift", "run", *spm_flags,
                    "-c", config,
                    "-Xswiftc", "-warnings-as-errors",
                    target, *extra_args,
                ]
                proc = run_cmd(cmd, cwd=root, env=env)
                if not is_apple:
                    check("[INFO] <private>" in proc.stderr.splitlines() and "synthetic-" not in proc.stderr
                          and "correlation_id=probe-1" not in proc.stderr,
                          f"{target} ({config}) missing or exposed private log")
                check(
                    proc.stdout.strip() == expected_out,
                    f"{target} ({config}) unexpected output: {proc.stdout!r}",
                )
                runs[config][target] = "passed"

        stage("Both probes passed in Debug and Release")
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
    try:
        sys.exit(main())
    except (ValueError, KeyError, TypeError, OSError, RuntimeError) as error:
        sys.exit(f"External consumer verification failed: {error}")
