//
//  PortableIPv4Address.swift
//  ForgeBase
//
//  Non-Apple compatibility representation for IPv4Address when Network.framework
//  is unavailable (for example, on Linux).
//

import Foundation

/// Internal portable IPv4 address storage used to back `ForgeBase.IPv4Address`
/// on non-Apple platforms while remaining directly testable on Apple platforms.
internal struct FBPortableIPv4AddressStorage: Equatable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    let rawValue: Data

    init?(_ string: String) {
        guard let parsed = FBIPv4Parse.parseDottedDecimal(Substring(string)) else {
            return nil
        }
        self.rawValue = Data([
            UInt8((parsed.beValue >> 24) & 0xFF),
            UInt8((parsed.beValue >> 16) & 0xFF),
            UInt8((parsed.beValue >> 8) & 0xFF),
            UInt8(parsed.beValue & 0xFF),
        ])
    }

    init?(_ rawValue: Data) {
        guard rawValue.count == 4 else { return nil }
        self.rawValue = Data(rawValue)
    }

    var description: String {
        "\(rawValue[0]).\(rawValue[1]).\(rawValue[2]).\(rawValue[3])"
    }

    var debugDescription: String {
        description
    }
}

#if !canImport(Network)
/// Source-compatible IPv4 address type for non-Apple platforms where Apple's
/// `Network.IPv4Address` is unavailable.
public struct IPv4Address: Equatable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    private let storage: FBPortableIPv4AddressStorage

    public var rawValue: Data { storage.rawValue }

    public init?(_ string: String) {
        guard let storage = FBPortableIPv4AddressStorage(string) else {
            return nil
        }
        self.storage = storage
    }

    public init?(_ rawValue: Data) {
        guard let storage = FBPortableIPv4AddressStorage(rawValue) else {
            return nil
        }
        self.storage = storage
    }

    public var description: String { storage.description }
    public var debugDescription: String { storage.debugDescription }
}
#endif
