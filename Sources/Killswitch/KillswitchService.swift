//
//  KillswitchService.swift
//  Killswitch
//
//  Closure-based service for fetching and caching killswitch config.
//

public import Foundation
internal import HeirloomSupport
import Synchronization
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif

private let killswitchServiceLogger = KitLogger(subsystem: "com.heirloomlogic.core", category: "killswitch")

/// A provider-agnostic service for fetching and caching the remote
/// killswitch configuration.
public struct KillswitchService: Sendable {
    /// Fetches the latest config from the remote endpoint.
    public let fetch: @Sendable () async throws -> KillswitchConfig
    /// Loads the last persisted config from local cache, or `nil`.
    public let loadCached: @Sendable () -> KillswitchConfig?
    /// Persists a config to local cache.
    public let saveCached: @Sendable (KillswitchConfig) -> Void
    /// How long a cached config is considered fresh.
    public let cacheLifetime: Duration
    /// The longest the controller waits on ``fetch``.
    public let fetchTimeout: Duration
    /// Where ``fetch`` goes, for failure logging. Set by ``live(endpoint:cacheLifetime:fetchTimeout:session:)``.
    var endpoint: URL?

    /// Creates a service with the given closures.
    public init(
        fetch: @escaping @Sendable () async throws -> KillswitchConfig,
        loadCached: @escaping @Sendable () -> KillswitchConfig?,
        saveCached: @escaping @Sendable (KillswitchConfig) -> Void,
        cacheLifetime: Duration = .seconds(3600),
        fetchTimeout: Duration = .seconds(10)
    ) {
        self.fetch = fetch
        self.loadCached = loadCached
        self.saveCached = saveCached
        self.cacheLifetime = cacheLifetime
        self.fetchTimeout = fetchTimeout
    }

    // MARK: - Live

    private static let maxResponseBytes = 65_536

    /// Production factory that fetches from a URL endpoint and caches to
    /// the system Caches directory.
    public static func live(
        endpoint: URL,
        cacheLifetime: Duration = .seconds(3600),
        fetchTimeout: Duration = .seconds(10),
        session: URLSession? = nil
    ) -> KillswitchService {
        precondition(
            Self.isAllowedEndpoint(endpoint),
            "KillswitchService endpoint must use HTTPS: \(FetchFailureLog.loggable(endpoint))"
        )
        BoundedResponse.warnIfLoopbackInRelease(endpoint, channel: "Killswitch")
        let cacheURL = Self.cacheFileURL()
        let origin = Self.endpointDigest(for: endpoint)
        let freshCache = InMemoryFreshCache()
        let resolvedSession = session ?? BoundedResponse.ephemeralSession
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        var service = KillswitchService(
            fetch: {
                let deadline = BoundedResponse.deadline(forTimeout: fetchTimeout.timeInterval)
                var request = URLRequest(url: endpoint)
                if let deadline {
                    request.timeoutInterval = deadline.timeInterval
                }
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let data = try await BoundedResponse.data(
                    for: request,
                    session: resolvedSession,
                    limit: Self.maxResponseBytes,
                    deadline: deadline
                )
                let config = try decoder.decode(KillswitchConfig.self, from: data)
                #if DEBUG
                let unknown = KillswitchConfig.unknownKeys(in: data)
                for key in unknown.prefix(5) {
                    let safeKey = KillswitchVerdict.sanitizeDiagnostic(key)
                    killswitchServiceLogger.warning(
                        """
                        Killswitch config key \(safeKey) is not one this build \
                        reads, so it has no effect. Check the spelling.
                        """
                    )
                }
                if unknown.count > 5 {
                    killswitchServiceLogger.warning(
                        "Found \(unknown.count - 5) additional unrecognized killswitch config key(s)."
                    )
                }
                #endif
                return config
            },
            loadCached: {
                let (inMemory, expectedGeneration) = freshCache.loadWithGeneration()
                if let inMemory {
                    return inMemory
                }
                guard let data = try? Data(contentsOf: cacheURL),
                    let cached = try? decoder.decode(CachedConfig.self, from: data),
                    cached.endpoint == origin
                else { return nil }
                return freshCache.populateFromDiskIfUnchanged(
                    cached.config,
                    expectedGeneration: expectedGeneration
                )
            },
            saveCached: { config in
                guard config.version == 1 else { return }
                freshCache.save(config) {
                    guard let data = try? encoder.encode(CachedConfig(endpoint: origin, config: config))
                    else { return }
                    try? FileManager.default.createDirectory(
                        at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: cacheURL, options: .atomic)
                }
            },
            cacheLifetime: cacheLifetime,
            fetchTimeout: fetchTimeout
        )
        service.endpoint = endpoint
        return service
    }

    private final class InMemoryFreshCache: Sendable {
        private let cached = Mutex<(config: KillswitchConfig?, generation: UInt64)>((nil, 0))
        private let diskWriteLock = Mutex<Void>(())

        func loadWithGeneration() -> (config: KillswitchConfig?, generation: UInt64) {
            cached.withLock { ($0.config, $0.generation) }
        }

        func populateFromDiskIfUnchanged(
            _ config: KillswitchConfig,
            expectedGeneration: UInt64
        ) -> KillswitchConfig {
            cached.withLock { state in
                if state.generation != expectedGeneration, let newer = state.config {
                    return newer
                }
                if state.generation == expectedGeneration {
                    state.config = config
                    state.generation &+= 1
                    return config
                }
                return state.config ?? config
            }
        }

        func save(_ config: KillswitchConfig, writeToDisk: () -> Void) {
            let targetGeneration = cached.withLock { state -> UInt64 in
                state.config = config
                state.generation &+= 1
                return state.generation
            }
            diskWriteLock.withLock { _ in
                guard cached.withLock({ $0.generation == targetGeneration }) else { return }
                writeToDisk()
            }
        }
    }

    private struct CachedConfig: Codable {
        let endpoint: String
        let config: KillswitchConfig
    }

    static func isAllowedEndpoint(_ endpoint: URL) -> Bool {
        BoundedResponse.isAllowedEndpoint(endpoint)
    }

    static func endpointDigest(for endpoint: URL) -> String {
        PureSHA256.hexDigest(endpoint.absoluteString)
    }

    static var cacheScope: String { sanitizedCacheScope(for: Bundle.main.bundleIdentifier) }

    static func sanitizedCacheScope(for bundleIdentifier: String?) -> String {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return "swidux-killswitch"
        }
        let sanitized = String(
            bundleIdentifier.unicodeScalars.map { scalar in
                let value = scalar.value
                let isAllowed =
                    (value >= 0x41 && value <= 0x5A)
                    || (value >= 0x61 && value <= 0x7A)
                    || (value >= 0x30 && value <= 0x39)
                    || value == 0x2E
                    || value == 0x5F
                    || value == 0x2D
                return isAllowed ? Character(scalar) : "_"
            }
        )
        guard !sanitized.isEmpty, sanitized != ".", sanitized != ".." else {
            return "swidux-killswitch"
        }
        return sanitized
    }

    static func cacheFileURL() -> URL {
        let cachesDirectory =
            FileManager.default.urls(
                for: .cachesDirectory, in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        // Preserved filename for backwards compatibility with existing installs.
        return
            cachesDirectory
            .appendingPathComponent(cacheScope, isDirectory: true)
            .appendingPathComponent("swidux-killswitch.json")
    }

    // MARK: - Mock

    /// Test factory with an in-memory cache.
    public static func mock(
        result: @escaping @Sendable () async throws -> KillswitchConfig = {
            KillswitchConfig()
        },
        cached: KillswitchConfig? = nil,
        cacheLifetime: Duration = .seconds(3600),
        fetchTimeout: Duration = .seconds(10)
    ) -> KillswitchService {
        let cache = MockCache(initial: cached)

        return KillswitchService(
            fetch: result,
            loadCached: { cache.load() },
            saveCached: { config in cache.save(config) },
            cacheLifetime: cacheLifetime,
            fetchTimeout: fetchTimeout
        )
    }

    private final class MockCache: Sendable {
        private let stored: Mutex<KillswitchConfig?>

        init(initial: KillswitchConfig?) {
            self.stored = Mutex(initial)
        }

        func load() -> KillswitchConfig? {
            stored.withLock { $0 }
        }

        func save(_ config: KillswitchConfig) {
            stored.withLock { $0 = config }
        }
    }
}
