//
//  AppGroupDefaultsTests.swift
//  KeyValueStorageTests
//
//  Tests for `AppGroupDefaults`, App Group `UserDefaultsKeyValueStore`
//  construction, `seedMissingValues(from:keys:)`, and raw JSON wire format
//  compatibility.
//

import Foundation
import KeyValueStorage
import Testing
#if canImport(os)
import os
#endif

// MARK: - Fixtures

private struct WidgetPayload: Codable, Equatable, Sendable {
    let isUnlocked: Bool
    let label: String
    let count: Int
    let expiresAt: Date?
}

extension KVKey where Value == WidgetPayload {
    fileprivate static let widgetPayload = KVKey<WidgetPayload>("widget.payload")
}

extension KVKey where Value == String {
    fileprivate static let themeName = KVKey<String>("prefs.themeName")
    fileprivate static let sortMode = KVKey<String>("prefs.sortMode")
}

extension KVKey where Value == Int {
    fileprivate static let refreshInterval = KVKey<Int>("prefs.refreshInterval")
}

private func makeIsolatedSuite() throws -> (defaults: UserDefaults, name: String, cleanup: () -> Void) {
    let name = "heirloomcore.tests.appgroup.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    return (defaults, name, { defaults.removePersistentDomain(forName: name) })
}

// MARK: - Suite Name Formatting

@Suite("AppGroupDefaults")
struct AppGroupDefaultsTests {
    struct SuiteNameCase: Sendable, CustomTestStringConvertible {
        let label: String
        let groupIdentifier: String
        let teamIdentifier: String
        let format: AppGroupDefaults.SuiteFormat
        let expected: String

        var testDescription: String { label }
    }

    @Test(
        "Formats suite names across macOS team-prefixed and iOS bare conventions",
        arguments: [
            SuiteNameCase(
                label: "macOS team-prefixed bare Team ID",
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed,
                expected: "TEAMID1234.group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed with trailing dot prefix",
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "TEAMID1234.",
                format: .teamPrefixed,
                expected: "TEAMID1234.group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed trims whitespace",
                groupIdentifier: "  group.com.example.app \n",
                teamIdentifier: " TEAMID1234. ",
                format: .teamPrefixed,
                expected: "TEAMID1234.group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed avoids double prefixing",
                groupIdentifier: "TEAMID1234.group.com.example.app",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed,
                expected: "TEAMID1234.group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed requires dot boundary when checking existing prefix",
                groupIdentifier: "TEAMID12345.group.com.example.app",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed,
                expected: "TEAMID1234.TEAMID12345.group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed with blank team ID omits leading dot",
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "   ",
                format: .teamPrefixed,
                expected: "group.com.example.app"
            ),
            SuiteNameCase(
                label: "macOS team-prefixed with dot-only team ID omits leading dot",
                groupIdentifier: "group.com.example.app",
                teamIdentifier: ".",
                format: .teamPrefixed,
                expected: "group.com.example.app"
            ),
            SuiteNameCase(
                label: "iOS bare ignores Team ID",
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "TEAMID1234",
                format: .bare,
                expected: "group.com.example.app"
            ),
            SuiteNameCase(
                label: "iOS bare trims whitespace",
                groupIdentifier: "  group.com.example.app  ",
                teamIdentifier: "TEAMID1234",
                format: .bare,
                expected: "group.com.example.app"
            ),
            SuiteNameCase(
                label: "Blank group identifier returns empty string for teamPrefixed",
                groupIdentifier: "   ",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed,
                expected: ""
            ),
            SuiteNameCase(
                label: "Blank group identifier returns empty string for bare",
                groupIdentifier: "",
                teamIdentifier: "TEAMID1234",
                format: .bare,
                expected: ""
            ),
        ]
    )
    func suiteNameFormatting(_ testCase: SuiteNameCase) {
        let result = AppGroupDefaults.suiteName(
            groupIdentifier: testCase.groupIdentifier,
            teamIdentifier: testCase.teamIdentifier,
            format: testCase.format
        )
        #expect(result == testCase.expected)
    }

    @Test("Default format matches current compilation platform")
    func currentPlatformDefaultFormat() {
        #if os(macOS)
        #expect(AppGroupDefaults.SuiteFormat.current == .teamPrefixed)
        #expect(
            AppGroupDefaults.suiteName(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "TEAMID1234"
            ) == "TEAMID1234.group.com.example.app"
        )
        #else
        #expect(AppGroupDefaults.SuiteFormat.current == .bare)
        #expect(
            AppGroupDefaults.suiteName(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "TEAMID1234"
            ) == "group.com.example.app"
        )
        #endif
    }

    @Test("Opens resolved UserDefaults suite for both teamPrefixed and bare formats")
    func opensFormattedUserDefaultsSuites() throws {
        let groupID = "heirloomcore.tests.group.\(UUID().uuidString)"
        let teamID = "TEAMID1234"

        let prefixedSuiteName = AppGroupDefaults.suiteName(
            groupIdentifier: groupID,
            teamIdentifier: teamID,
            format: .teamPrefixed
        )
        let prefixedDefaults = try #require(
            AppGroupDefaults.userDefaults(
                groupIdentifier: groupID,
                teamIdentifier: teamID,
                format: .teamPrefixed
            )
        )
        defer { prefixedDefaults.removePersistentDomain(forName: prefixedSuiteName) }

        prefixedDefaults.set(Data("prefixed".utf8), forKey: "probe")
        let reopenedPrefixed = try #require(UserDefaults(suiteName: prefixedSuiteName))
        #expect(reopenedPrefixed.data(forKey: "probe") == Data("prefixed".utf8))

        let bareSuiteName = AppGroupDefaults.suiteName(
            groupIdentifier: groupID,
            teamIdentifier: teamID,
            format: .bare
        )
        let bareDefaults = try #require(
            AppGroupDefaults.userDefaults(
                groupIdentifier: groupID,
                teamIdentifier: teamID,
                format: .bare
            )
        )
        defer { bareDefaults.removePersistentDomain(forName: bareSuiteName) }

        #expect(bareDefaults.data(forKey: "probe") == nil)
        bareDefaults.set(Data("bare".utf8), forKey: "probe")
        let reopenedBare = try #require(UserDefaults(suiteName: bareSuiteName))
        #expect(reopenedBare.data(forKey: "probe") == Data("bare".utf8))
    }

    @Test("Invalid inputs return nil without trapping for UserDefaults and UserDefaultsKeyValueStore")
    func invalidInputsReturnNilWithoutTrapping() {
        #expect(AppGroupDefaults.userDefaults(groupIdentifier: "", teamIdentifier: "TEAMID1234", format: .bare) == nil)
        #expect(
            AppGroupDefaults.userDefaults(
                groupIdentifier: "   ",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed
            ) == nil
        )
        #expect(
            AppGroupDefaults.userDefaults(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: "",
                format: .teamPrefixed
            ) == nil
        )
        #expect(
            AppGroupDefaults.userDefaults(
                groupIdentifier: "group.com.example.app",
                teamIdentifier: ".",
                format: .teamPrefixed
            ) == nil
        )
        #expect(
            AppGroupDefaults.userDefaults(
                groupIdentifier: "TEAMID1234.",
                teamIdentifier: "TEAMID1234",
                format: .teamPrefixed
            ) == nil
        )

        #expect(
            UserDefaultsKeyValueStore(
                appGroupIdentifier: "group.com.example.app",
                teamIdentifier: "",
                format: .teamPrefixed
            ) == nil
        )
        #if canImport(os)
        #expect(
            UserDefaultsKeyValueStore(
                appGroupIdentifier: "",
                teamIdentifier: "TEAMID1234",
                format: .bare,
                logger: Logger(subsystem: "com.heirloomlogic.tests", category: "appgroup")
            ) == nil
        )
        #endif
        #if canImport(Darwin)
        #expect(
            AppGroupDefaults.userDefaults(
                groupIdentifier: UserDefaults.globalDomain,
                teamIdentifier: "TEAMID1234",
                format: .bare
            ) == nil
        )
        #endif
    }

    @Test("UserDefaultsKeyValueStore failable App Group initializers round-trip values")
    func storeAppGroupInitializersRoundTrip() throws {
        let groupID = "heirloomcore.tests.kvstore.\(UUID().uuidString)"
        let teamID = "TEAMID1234"
        let suiteName = AppGroupDefaults.suiteName(groupIdentifier: groupID, teamIdentifier: teamID)
        let cleanupDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { cleanupDefaults.removePersistentDomain(forName: suiteName) }

        let store = try #require(
            UserDefaultsKeyValueStore(
                appGroupIdentifier: groupID,
                teamIdentifier: teamID
            )
        )
        store.setValue("solarized", for: .themeName)
        #expect(store.value(.themeName) == "solarized")

        #if canImport(os)
        let loggerStore = try #require(
            UserDefaultsKeyValueStore(
                appGroupIdentifier: groupID,
                teamIdentifier: teamID,
                logger: Logger(subsystem: "com.heirloomlogic.tests", category: "appgroup")
            )
        )
        #expect(loggerStore.value(.themeName) == "solarized")
        #endif
    }
}

// MARK: - Key Seeding and Wire Format Compatibility

@Suite("AppGroupMigration")
struct AppGroupMigrationTests {
    @Test("seedMissingValues copies missing keys once and is idempotent on repeat runs")
    func seedsMissingKeysIdempotently() throws {
        let source = try makeIsolatedSuite()
        defer { source.cleanup() }
        let destination = try makeIsolatedSuite()
        defer { destination.cleanup() }

        let sourceStore = UserDefaultsKeyValueStore(suite: source.defaults)
        sourceStore.setValue("midnight", for: .themeName)
        sourceStore.setValue("recent", for: .sortMode)
        sourceStore.setValue(30, for: .refreshInterval)

        let keys = [KVKey.themeName.name, KVKey.sortMode.name, KVKey.refreshInterval.name]
        let firstCopied = destination.defaults.seedMissingValues(from: source.defaults, keys: keys)
        #expect(firstCopied == keys)

        let destinationStore = UserDefaultsKeyValueStore(suite: destination.defaults)
        #expect(destinationStore.value(.themeName) == "midnight")
        #expect(destinationStore.value(.sortMode) == "recent")
        #expect(destinationStore.value(.refreshInterval) == 30)

        // Source remains untouched after migration.
        #expect(sourceStore.value(.themeName) == "midnight")
        #expect(sourceStore.value(.sortMode) == "recent")
        #expect(sourceStore.value(.refreshInterval) == 30)

        // Subsequent launch is a no-op.
        let secondCopied = destination.defaults.seedMissingValues(from: source.defaults, keys: keys)
        #expect(secondCopied.isEmpty)
    }

    @Test("Preserves authoritative destination values and copies only missing keys")
    func preservesAuthoritativeDestinationValues() throws {
        let source = try makeIsolatedSuite()
        defer { source.cleanup() }
        let destination = try makeIsolatedSuite()
        defer { destination.cleanup() }

        let sourceStore = UserDefaultsKeyValueStore(suite: source.defaults)
        let destinationStore = UserDefaultsKeyValueStore(suite: destination.defaults)

        sourceStore.setValue("legacy-light", for: .themeName)
        sourceStore.setValue("alphabetical", for: .sortMode)
        destinationStore.setValue("authoritative-dark", for: .themeName)
        // Also verify a non-Data destination object is never overwritten.
        destination.defaults.set(true, forKey: "raw.flag")
        source.defaults.set(Data([0x01, 0x02]), forKey: "raw.flag")

        let copied = destinationStore.seedMissingValues(
            from: source.defaults,
            keys: [KVKey.themeName.name, KVKey.sortMode.name, "raw.flag", "absent.key"]
        )

        #expect(copied == [KVKey.sortMode.name])
        #expect(destinationStore.value(.themeName) == "authoritative-dark")
        #expect(destinationStore.value(.sortMode) == "alphabetical")
        #expect(destination.defaults.object(forKey: "raw.flag") as? Bool == true)

        // Updating source later still never overwrites destination.
        sourceStore.setValue("mutated-legacy", for: .themeName)
        sourceStore.setValue("mutated-sort", for: .sortMode)
        let rerun = destinationStore.seedMissingValues(
            from: source.defaults,
            keys: [KVKey.themeName.name, KVKey.sortMode.name]
        )
        #expect(rerun.isEmpty)
        #expect(destinationStore.value(.themeName) == "authoritative-dark")
        #expect(destinationStore.value(.sortMode) == "alphabetical")
    }

    @Test("Returns empty array for empty key list, empty source, and self-seeding")
    func noOpWhenEmptyOrSelf() throws {
        let source = try makeIsolatedSuite()
        defer { source.cleanup() }
        let destination = try makeIsolatedSuite()
        defer { destination.cleanup() }

        let sourceStore = UserDefaultsKeyValueStore(suite: source.defaults)
        sourceStore.setValue("midnight", for: .themeName)

        #expect(destination.defaults.seedMissingValues(from: source.defaults, keys: []).isEmpty)
        #expect(destination.defaults.object(forKey: KVKey.themeName.name) == nil)

        #expect(
            destination.defaults.seedMissingValues(
                from: source.defaults,
                keys: ["missing.a", "missing.b"]
            ).isEmpty
        )
        #expect(destination.defaults.object(forKey: "missing.a") == nil)

        #expect(
            source.defaults.seedMissingValues(
                from: source.defaults,
                keys: [KVKey.themeName.name]
            ).isEmpty
        )
        #expect(sourceStore.value(.themeName) == "midnight")
    }

    @Test("Deduplicates repeated keys, skips non-Data source entries, and copies empty Data once")
    func edgeCasePayloadsAndDuplicateKeys() throws {
        let source = try makeIsolatedSuite()
        defer { source.cleanup() }
        let destination = try makeIsolatedSuite()
        defer { destination.cleanup() }

        let sourceStore = UserDefaultsKeyValueStore(suite: source.defaults)
        sourceStore.setValue("midnight", for: .themeName)
        source.defaults.set("plain-string", forKey: "nonData.string")
        source.defaults.set(42, forKey: "nonData.int")
        source.defaults.set(Data(), forKey: "empty.data")

        let copied = destination.defaults.seedMissingValues(
            from: source.defaults,
            keys: [
                KVKey.themeName.name,
                KVKey.themeName.name,
                "nonData.string",
                "nonData.int",
                "empty.data",
                "empty.data",
            ]
        )

        #expect(copied == [KVKey.themeName.name, "empty.data"])
        #expect(destination.defaults.object(forKey: "nonData.string") == nil)
        #expect(destination.defaults.object(forKey: "nonData.int") == nil)
        #expect(destination.defaults.data(forKey: "empty.data") == Data())

        let secondRun = destination.defaults.seedMissingValues(
            from: source.defaults,
            keys: [KVKey.themeName.name, "empty.data"]
        )
        #expect(secondRun.isEmpty)
    }

    @Test("Preserves raw UserDefaults JSON wire format in both directions for extensions skipping KeyValueStorage")
    func rawUserDefaultsJSONWireFormatRoundTrip() throws {
        let source = try makeIsolatedSuite()
        defer { source.cleanup() }
        let destination = try makeIsolatedSuite()
        defer { destination.cleanup() }

        let sourceStore = UserDefaultsKeyValueStore(suite: source.defaults)
        let original = WidgetPayload(
            isUnlocked: false,
            label: "Reverse Trial",
            count: 7,
            expiresAt: Date(timeIntervalSince1970: 1_750_000_000)
        )

        // Write via UserDefaultsKeyValueStore, migrate into destination, and decode raw JSON Data directly.
        #expect(sourceStore.setValue(original, for: .widgetPayload))
        let copied = destination.defaults.seedMissingValues(
            from: source.defaults,
            keys: [KVKey.widgetPayload.name]
        )
        #expect(copied == [KVKey.widgetPayload.name])

        let rawData = try #require(destination.defaults.data(forKey: KVKey.widgetPayload.name))
        let decodedDirectly = try JSONDecoder().decode(WidgetPayload.self, from: rawData)
        #expect(decodedDirectly == original)

        let jsonObject = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        #expect(jsonObject["isUnlocked"] as? Bool == false)
        #expect(jsonObject["label"] as? String == "Reverse Trial")
        #expect(jsonObject["count"] as? Int == 7)
        #expect(jsonObject["expiresAt"] != nil)

        // Reverse direction: raw JSONEncoder write into source, migrate, and read via UserDefaultsKeyValueStore.
        let extensionPayload = WidgetPayload(
            isUnlocked: true,
            label: "Pro",
            count: 99,
            expiresAt: nil
        )
        let rawExtensionKey = KVKey<WidgetPayload>("widget.extensionWritten")
        let encodedDirectly = try JSONEncoder().encode(extensionPayload)
        source.defaults.set(encodedDirectly, forKey: rawExtensionKey.name)

        let destinationStore = UserDefaultsKeyValueStore(suite: destination.defaults)
        let reverseCopied = destinationStore.seedMissingValues(
            from: source.defaults,
            keys: [rawExtensionKey.name]
        )
        #expect(reverseCopied == [rawExtensionKey.name])
        #expect(destinationStore.value(rawExtensionKey) == extensionPayload)
    }
}
