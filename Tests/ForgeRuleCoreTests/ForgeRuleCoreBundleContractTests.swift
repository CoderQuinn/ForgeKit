#if canImport(CryptoKit)
import CryptoKit
#endif
import ForgeBase
import Foundation
import Testing

@testable import ForgeRuleCore

// Contract IDs: C-BUNDLE-ASSEMBLY C-BUNDLE-LAYOUT C-BUNDLE-ERRORS

private func sha256Hex(_ data: Data) -> String {
    #if canImport(CryptoKit)
    return SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    #else
    return portableSHA256Hex(data)
    #endif
}

private func portableSHA256Hex(_ data: Data) -> String {
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    var h: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    var message = [UInt8](data)
    let bitLength = UInt64(message.count) * 8
    message.append(0x80)
    while message.count % 64 != 56 {
        message.append(0)
    }
    for shift in stride(from: 56, through: 0, by: -8) {
        message.append(UInt8(truncatingIfNeeded: bitLength >> shift))
    }

    @inline(__always)
    func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    var w = [UInt32](repeating: 0, count: 64)
    for chunkStart in stride(from: 0, to: message.count, by: 64) {
        for i in 0..<16 {
            let base = chunkStart + i * 4
            w[i] = (UInt32(message[base]) << 24)
                | (UInt32(message[base + 1]) << 16)
                | (UInt32(message[base + 2]) << 8)
                | UInt32(message[base + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h[0], b = h[1], c = h[2], d = h[3]
        var e = h[4], f = h[5], g = h[6], hh = h[7]
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ ((~e) & g)
            let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ maj
            hh = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
        h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }
    return h.map { word in
        let hex = String(word, radix: 16)
        return String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }.joined()
}

private enum BundleFixtureError: Error {
    case missing(String)
}

private func makeTemporaryBundleDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ForgeRuleCore-bundle-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func installBundleFixture(
    _ name: String,
    extension fileExtension: String,
    subdirectory: String = "Fixtures/Bundle",
    as destinationName: String,
    in directory: URL
) throws {
    guard
        let source = Bundle.module.url(
            forResource: name,
            withExtension: fileExtension,
            subdirectory: subdirectory
        )
    else {
        throw BundleFixtureError.missing(name)
    }
    try FileManager.default.copyItem(
        at: source,
        to: directory.appendingPathComponent(destinationName)
    )
}

@Test func forge_rules_geosite_fixture_matches_pinned_provenance() throws {
    guard
        let fixtureURL = Bundle.module.url(
            forResource: "geosite-valid",
            withExtension: "json",
            subdirectory: "Fixtures/Bundle"
        )
    else {
        throw BundleFixtureError.missing("geosite-valid")
    }

    let fixture = try Data(contentsOf: fixtureURL)
    let digest = sha256Hex(fixture)
    let expectedDigest = "0f224dfb0a0ef20db3033aeb588523c733518d6c82d06f8f393bc967e1d212e3"

    #expect(digest == expectedDigest)
    #expect(portableSHA256Hex(fixture) == expectedDigest)
}

private func bundleInput(domain: String?, ip: FBIPv4) -> RuleInput {
    RuleInput(
        originalIP: ip,
        resolvedIP: ip,
        domain: domain,
        port: 443,
        proto: .tcp,
        factsResolved: true
    )
}

private func expectBundleError(
    _ expected: ForgeRuleCoreBundleError,
    performing operation: () throws -> Void
) {
    do {
        try operation()
        Issue.record("Expected ForgeRuleCoreBundleError")
    } catch let error as ForgeRuleCoreBundleError {
        #expect(error == expected)
    } catch {
        Issue.record("Unexpected error type: \(error)")
    }
}

@Test func bundle_app_group_assembly_loads_real_geosite_and_geoip_fixtures() throws {
    let container = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: container) }
    let rulesDirectory = container.appendingPathComponent(
        ForgeRuleCoreBundle.rulesSubdirectory,
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: rulesDirectory, withIntermediateDirectories: true)

    try installBundleFixture(
        "geosite-valid",
        extension: "json",
        as: ForgeRuleCoreBundleResource.geosite.rawValue,
        in: rulesDirectory
    )
    try installBundleFixture(
        "GeoIP2-Country-Test",
        extension: "mmdb",
        subdirectory: "Fixtures",
        as: ForgeRuleCoreBundleResource.geoIP.rawValue,
        in: rulesDirectory
    )

    let appGroup = "group.com.coderquinn.forge-rule-core.tests"
    let revision = try #require(RuleRevision(rawValue: "bundle-rules-v1"))
    let core = try ForgeRuleCoreBundle.makeRuleCore(
        appGroup: appGroup,
        rules: [
            Rule(condition: .geosite("category-test"), action: .proxy("geosite")),
            Rule(condition: .geoip("us"), action: .proxy("geoip")),
        ],
        revision: revision,
        containerURLResolver: { identifier in
            identifier == appGroup ? container : nil
        }
    )

    #expect(
        core.route(bundleInput(domain: "www.example.test", ip: FBIPv4(a: 1, b: 1, c: 1, d: 1)))
            == .proxy("geosite")
    )
    #expect(core.revision == revision)
    #expect(
        core.route(bundleInput(domain: "unlisted.test", ip: FBIPv4(a: 214, b: 78, c: 120, d: 1)))
            == .proxy("geoip")
    )
}

@Test func bundle_app_group_assembly_rejects_an_unresolved_container() {
    let appGroup = "group.com.coderquinn.missing"
    expectBundleError(.invalidAppGroupIdentifier(appGroup)) {
        _ = try ForgeRuleCoreBundle.makeRuleCore(
            appGroup: appGroup,
            rules: [],
            containerURLResolver: { _ in nil }
        )
    }
}

@Test func bundle_assembly_reports_missing_geosite() throws {
    let directory = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent(ForgeRuleCoreBundleResource.geosite.rawValue).path

    expectBundleError(.missingResource(resource: .geosite, path: path)) {
        _ = try ForgeRuleCoreBundle.makeRuleCore(resourceDirectory: directory, rules: [])
    }
}

@Test func bundle_assembly_rejects_a_resource_directory() throws {
    let directory = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let geositeURL = directory.appendingPathComponent(
        ForgeRuleCoreBundleResource.geosite.rawValue,
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: geositeURL, withIntermediateDirectories: true)

    expectBundleError(.missingResource(resource: .geosite, path: geositeURL.path)) {
        _ = try ForgeRuleCoreBundle.makeRuleCore(resourceDirectory: directory, rules: [])
    }
}

@Test func bundle_assembly_reports_missing_geoip() throws {
    let directory = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try installBundleFixture(
        "geosite-valid",
        extension: "json",
        as: ForgeRuleCoreBundleResource.geosite.rawValue,
        in: directory
    )
    let path = directory.appendingPathComponent(ForgeRuleCoreBundleResource.geoIP.rawValue).path

    expectBundleError(.missingResource(resource: .geoIP, path: path)) {
        _ = try ForgeRuleCoreBundle.makeRuleCore(resourceDirectory: directory, rules: [])
    }
}

@Test func bundle_assembly_reports_malformed_geosite() throws {
    let directory = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try installBundleFixture(
        "geosite-malformed",
        extension: "json",
        as: ForgeRuleCoreBundleResource.geosite.rawValue,
        in: directory
    )
    try installBundleFixture(
        "GeoIP2-Country-Test",
        extension: "mmdb",
        subdirectory: "Fixtures",
        as: ForgeRuleCoreBundleResource.geoIP.rawValue,
        in: directory
    )
    let path = directory.appendingPathComponent(ForgeRuleCoreBundleResource.geosite.rawValue).path

    expectBundleError(
        .invalidResource(
            resource: .geosite,
            path: path,
            failure: .unreadableOrMalformed
        )
    ) {
        _ = try ForgeRuleCoreBundle.makeRuleCore(resourceDirectory: directory, rules: [])
    }
}

@Test func bundle_assembly_reports_malformed_geoip() throws {
    let directory = try makeTemporaryBundleDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try installBundleFixture(
        "geosite-valid",
        extension: "json",
        as: ForgeRuleCoreBundleResource.geosite.rawValue,
        in: directory
    )
    try installBundleFixture(
        "geoip-malformed",
        extension: "mmdb",
        as: ForgeRuleCoreBundleResource.geoIP.rawValue,
        in: directory
    )
    let path = directory.appendingPathComponent(ForgeRuleCoreBundleResource.geoIP.rawValue).path

    do {
        _ = try ForgeRuleCoreBundle.makeRuleCore(resourceDirectory: directory, rules: [])
        Issue.record("Expected invalid geoip resource")
    } catch let error as ForgeRuleCoreBundleError {
        guard case .invalidResource(.geoIP, let actualPath, .mmdbOpenFailed(let status)) = error else {
            Issue.record("Unexpected bundle error: \(error)")
            return
        }
        #expect(actualPath == path)
        #expect(status != 0)
    } catch {
        Issue.record("Unexpected error type: \(error)")
    }
}
