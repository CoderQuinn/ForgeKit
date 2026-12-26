import EchoForge
import ForgeBase
import ForgeKit
import ForgeLogKit
import ForgeRuleCore
import Foundation
#if canImport(Network)
import Network
#endif
import Testing
#if canImport(TunForge)
import TunForge
#endif

@Suite("ForgeKit Umbrella Module Coexistence")
struct ForgeKitIntegrationTests {
    @Test("All platform-available Swift modules import and interoperate without symbol collisions")
    func allModulesCoexistAndInteroperate() throws {
        // 1. ForgeBase: non-zero-offset slice [1, 2, 3, 4], payloadBuffer, views, CIDR, DNS QNAME
        let payload = Data([1, 2, 3, 4])
        let backing = Data([99, 98, 1, 2, 3, 4, 97]).dropFirst()
        #expect(backing.startIndex != 0)
        let window: any FBPacketBuffer = try #require(
            FBDataPacketBuffer(backing).slice(from: 1, length: 4)
        )
        #expect(window.withUnsafeReadableBytes { Data($0) } == payload)
        let src = try #require(IPv4Address("192.0.2.1"))
        let dst = try #require(IPv4Address("198.51.100.2"))
        let udpPacket = try FBUDPIPPacketBuilder.buildUDPIPv4(
            srcIP: src,
            dstIP: dst,
            srcPort: 1234,
            dstPort: 443,
            payloadBuffer: window
        )
        let ipView = try #require(FBIPPacketView(buffer: FBDataPacketBuffer(udpPacket)))
        let udpView = try #require(FBUDPView(ip: ipView))
        #expect(udpPacket.count == 32)
        #expect(udpView.srcPort == 1234)
        #expect(udpView.dstPort == 443)
        #expect(udpView.payload.materialize() == payload)
        let cidr = try #require(FBIPv4Parse.parseCIDR("192.0.2.42/24"))
        #expect(
            FBIPv4CIDR.contains(
                address: src,
                networkBE: cidr.networkBE,
                prefixLength: cidr.prefixLength
            )
        )
        var writer = FBPacketBufferWriter()
        try writer.writeDNSName("example.test")
        #expect(
            writer.data
                == Data([7]) + Data("example".utf8) + Data([4]) + Data("test".utf8) + Data([0])
        )

        // 2. ForgeLogKit: structured fields & logger
        let fields = try #require(FLLogFields(component: "forgekit", phase: "integration"))
        let logger = FLLog(category: "ForgeKitIntegration")
        logger.log(.info, "token=synthetic-integration-canary", fields: fields)

        // 3. TunForge (Apple platforms): Swift surface without importing TunForgeCore
        #if canImport(TunForge)
        #expect(TFTCPConnectionTerminationReasonSwift.none.description == "none")
        #expect(TFTCPConnectionTerminationReasonSwift.close.description == "close")
        #expect(TFTCPConnectionTerminationReasonSwift.reset.description == "reset")
        #expect(TFTCPConnectionTerminationReasonSwift.abort.description == "abort")
        #expect(TFTCPConnectionTerminationReasonSwift.destroyed.description == "destroyed")
        #expect(String(describing: TFIPStackSwift.self) == "TFIPStack")
        #expect(String(describing: TunForgeLwIPRuntimeSwift.self) == "TunForgeLwIPRuntime")
        #endif

        // 4. EchoForge: DNS query build, fast sniff, slow parse, answer synthesis, EFLog
        let dnsQuery = DNSMessageBuilder.buildAQuery(domain: "example.test")
        let sniffed = try #require(DNSFastSniffer.sniffQuery(FBDataPacketBuffer(dnsQuery)))
        #expect(sniffed.qtype == .a && sniffed.qclass == .internet)
        let parsed = try MinimalDNSParser.parseQuery(FBDataPacketBuffer(dnsQuery))
        #expect(parsed.question.name == "example.test")
        let fakeIP = try #require(IPv4Address("198.18.0.2"))
        let dnsResponse = DNSMessageBuilder.buildAResponse(
            query: parsed,
            fakeIPv4: fakeIP,
            ttl: 60
        )
        let (answers, ttls) = MinimalDNSParser.extractAnswers(
            from: FBDataPacketBuffer(dnsResponse)
        )
        #expect(answers == [fakeIP])
        #expect(ttls == [60])

        // 5. ForgeRuleCore: bad field rules, missing MMDB, invalid app group, and rule evaluation
        let badFieldJSON = Data(
            #"{"routing":{"rules":[{"outboundTag":"direct","ip":["not-a-cidr"]}]}}"#.utf8
        )
        let decoded = try JSONDecoder().decode(RoutingConfigJSON.self, from: badFieldJSON)
        let compiled = FieldRoutingRuleFactory.compile(fields: decoded.routing?.rules ?? [])
        #expect(!compiled.isSuccessful && !compiled.diagnostics.isEmpty)

        #expect(throws: MMDBOpenError.self) {
            _ = try MMDBReader(url: URL(fileURLWithPath: "/nonexistent/forgekit-missing.mmdb"))
        }
        #expect(throws: ForgeRuleCoreBundleError.invalidAppGroupIdentifier("   ")) {
            _ = try ForgeRuleCoreBundle.makeRuleCore(appGroup: "   ", rules: [])
        }

        let fixturesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("ForgeRuleCoreTests/Fixtures")
        let mmdbURL = fixturesDir.appendingPathComponent("GeoIP2-Country-Test.mmdb")
        let geositeURL = fixturesDir.appendingPathComponent("Bundle/geosite-valid.json")
        let reader = try MMDBReader(url: mmdbURL)
        #expect(reader.countryCode(of: FBIPv4(a: 214, b: 78, c: 120, d: 1)) == .us)

        let geosite = try GeoSiteDB(jsonURL: geositeURL)
        let geoip = GeoIPDB(lookup: try MMDBCountryLookup(url: mmdbURL), preheatKeys: ["us"])
        let engine = RuleEngine(
            rules: [
                Rule(condition: .domainSuffix("example.test"), action: .proxy("out")),
                Rule(condition: .geoip("us"), action: .proxy("us-exit")),
            ],
            geosite: geosite,
            geoip: geoip
        )
        let core = RuleCore(engine: engine)
        #expect(
            core.route(
                RuleInput(
                    originalIP: FBIPv4(a: 1, b: 1, c: 1, d: 1),
                    resolvedIP: FBIPv4(a: 1, b: 1, c: 1, d: 1),
                    domain: "api.example.test",
                    port: 443,
                    proto: .tcp,
                    factsResolved: true
                )
            ) == .proxy("out")
        )
        #expect(
            core.route(
                RuleInput(
                    originalIP: FBIPv4(a: 214, b: 78, c: 120, d: 1),
                    resolvedIP: FBIPv4(a: 214, b: 78, c: 120, d: 1),
                    domain: "other.invalid",
                    port: 443,
                    proto: .tcp,
                    factsResolved: true
                )
            ) == .proxy("us-exit")
        )
    }
}
