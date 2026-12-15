//
//  ReviewPromptURL.swift
//  ReviewPrompt
//
//  App Store "write a review" deep link builder for Settings rows.
//

public import Foundation

/// Builds App Store links that open the "Write a Review" page, for a
/// user-initiated "Rate App" action (StoreKit's prompt is rate-limited and
/// may not appear).
public enum ReviewPromptURL {
    /// Returns `https://apps.apple.com/app/id<appID>?action=write-review`.
    ///
    /// Surrounding whitespace and an optional leading `id` (any case) are
    /// removed; the rest must be ASCII digits.
    ///
    /// - Parameter appID: Numeric App Store Connect Apple ID, such as
    ///   `"1234567890"` or `"id1234567890"`.
    /// - Returns: The write-review URL, or `nil` when `appID` is not a numeric ID.
    public static func writeReviewURL(appID: String) -> URL? {
        var identifier = Substring(appID.trimmingCharacters(in: .whitespacesAndNewlines))
        if identifier.lowercased().hasPrefix("id") {
            identifier = identifier.dropFirst(2)
        }
        guard !identifier.isEmpty,
            identifier.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        else {
            return nil
        }
        return URL(string: "https://apps.apple.com/app/id\(identifier)?action=write-review")
    }
}
