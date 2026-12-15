//
//  PureSHA256Tests.swift
//  HeirloomSupportTests
//

import Foundation
import Testing
@testable import HeirloomSupport
#if canImport(CryptoKit)
import CryptoKit
#endif

@Suite("PureSHA256")
struct PureSHA256Tests {
    @Test(
        "matches FIPS 180-4 / RFC 6234 test vectors",
        arguments: [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (
                "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
                "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
            ),
            (
                "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
                "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
            ),
        ]
    )
    func knownVectors(input: String, expectedHex: String) {
        #expect(PureSHA256.hexDigest(input) == expectedHex)
        #expect(PureSHA256.digest(Data(input.utf8)).count == 32)
    }

    @Test("matches multi-block 1_000_000 'a' vector")
    func oneMillionAs() {
        let data = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)
        #expect(PureSHA256.hexDigest(data) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    #if canImport(CryptoKit)
    @Test("matches CryptoKit SHA256 across sizes and block boundaries")
    func matchesCryptoKit() {
        let sizes = [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 1_024]
        for size in sizes {
            let bytes = (0..<size).map { UInt8(($0 * 37 + 13) & 0xff) }
            let data = Data(bytes)
            let expected = SHA256.hash(data: data).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
            #expect(PureSHA256.hexDigest(data) == expected)
            #expect(PureSHA256.digest(data) == Data(SHA256.hash(data: data)))
        }
    }
    #endif
}
