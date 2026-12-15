//
//  StoreKitAppVersion.swift
//  StoreKitPaywall
//

#if canImport(StoreKit)
import Foundation

/// Strict numeric dot-separated version comparison for StoreKit grandfathering.
///
/// Compares positive integer components (`"1.9"` < `"1.10"` < `"2.0"`,
/// `"42"` < `"100"`), padding shorter inputs with trailing zeros (`"2.0"` ==
/// `"2.0.0"`). Rejects empty or non-numeric strings fail-closed so malformed
/// receipts never accidentally grant permanent access.
enum StoreKitAppVersion {
    static func isEarlier(_ version: String, than cutoff: String) -> Bool {
        guard let lhs = parse(version), let rhs = parse(cutoff) else { return false }
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b }
        }
        return false
    }

    static func isValid(_ raw: String) -> Bool {
        parse(raw) != nil
    }

    private static func parse(_ raw: String) -> [UInt64]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var numbers: [UInt64] = []
        numbers.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                let value = UInt64(part)
            else {
                return nil
            }
            numbers.append(value)
        }
        return numbers
    }
}
#endif
