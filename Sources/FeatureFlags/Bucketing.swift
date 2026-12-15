//
//  Bucketing.swift
//  FeatureFlags
//

import Foundation

/// Pure functions for stable feature-flag bucketing.
///
/// A bucket is the 64-bit FNV-1a hash of length-prefixed UTF-8 bytes passed
/// through MurmurHash3's 64-bit `fmix64` finalizer and taken modulo 10,000.
public enum Bucketing {
    private static let bucketCount = 10_000
    private static let bucketsPerPercent = bucketCount / 100

    /// Returns a bucket in `[0, 10_000)` for the given identity and flag key.
    public static func bucket(id: String, flagKey: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3

        func absorb(_ string: String) {
            let utf8 = string.utf8
            withUnsafeBytes(of: UInt64(utf8.count).littleEndian) { lengthBytes in
                for byte in lengthBytes {
                    hash ^= UInt64(byte)
                    hash = hash &* prime
                }
            }
            for byte in utf8 {
                hash ^= UInt64(byte)
                hash = hash &* prime
            }
        }

        absorb(id)
        absorb(flagKey)
        return Int(fmix64(hash) % UInt64(bucketCount))
    }

    /// Whether `bucket` falls inside a `rollout` percentage (0–100).
    public static func isInRollout(bucket: Int, rollout: Int) -> Bool {
        guard bucket >= 0 else { return false }
        return bucket < min(max(rollout, 0), 100) * bucketsPerPercent
    }

    /// Maps a bucket onto a weighted variant index, or `nil` if `bucket` is
    /// outside `0..<10_000`, `weights` is empty, or all weights are zero or negative.
    public static func variantIndex(bucket: Int, weights: [Int]) -> Int? {
        variantIndex(bucket: bucket, variantWeights: weights)
    }

    static func variantIndex(bucket: Int, variantWeights weights: some Sequence<Int>) -> Int? {
        guard (0..<bucketCount).contains(bucket) else { return nil }
        var cumulative = 0
        var count = 0
        var lastPositiveIndex: Int?
        for weight in weights {
            let clamped = max(weight, 0)
            if clamped > 0 {
                lastPositiveIndex = count
            }
            let (nextCumulative, addOverflow) = cumulative.addingReportingOverflow(clamped)
            if addOverflow {
                return lastPositiveIndex
            }
            let (threshold, mulOverflow) = nextCumulative.multipliedReportingOverflow(by: bucketsPerPercent)
            if mulOverflow || bucket < threshold {
                return count
            }
            cumulative = nextCumulative
            count += 1
        }
        return lastPositiveIndex
    }

    private static func fmix64(_ value: UInt64) -> UInt64 {
        var hash = value
        hash ^= hash >> 33
        hash = hash &* 0xff51_afd7_ed55_8ccd
        hash ^= hash >> 33
        hash = hash &* 0xc4ce_b9fe_1a85_ec53
        hash ^= hash >> 33
        return hash
    }
}
