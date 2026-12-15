//
//  KitLogger.swift
//  HeirloomSupport
//
//  Cross-platform logging wrapper using `os.Logger` on Apple platforms.
//

#if canImport(os)
package import os
#endif

/// Cross-platform logger wrapper delegating to `os.Logger` on Darwin.
package struct KitLogger: Sendable {
    #if canImport(os)
    package let raw: Logger

    package init(subsystem: String, category: String) {
        self.raw = Logger(subsystem: subsystem, category: category)
    }

    package init(_ logger: Logger) {
        self.raw = logger
    }
    #else
    package let subsystem: String
    package let category: String

    package init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
    }
    #endif

    package func info(_ message: @autoclosure () -> String) {
        let text = message()
        #if canImport(os)
        raw.info("\(text, privacy: .public)")
        #else
        _ = text
        #endif
    }

    package func notice(_ message: @autoclosure () -> String) {
        let text = message()
        #if canImport(os)
        raw.notice("\(text, privacy: .public)")
        #else
        _ = text
        #endif
    }

    package func warning(_ message: @autoclosure () -> String) {
        let text = message()
        #if canImport(os)
        raw.warning("\(text, privacy: .public)")
        #else
        _ = text
        #endif
    }

    package func error(_ message: @autoclosure () -> String) {
        let text = message()
        #if canImport(os)
        raw.error("\(text, privacy: .public)")
        #else
        _ = text
        #endif
    }

    package func error(
        _ message: @autoclosure () -> String,
        privateDetail: @autoclosure () -> String
    ) {
        let text = message()
        let detail = privateDetail()
        #if canImport(os)
        raw.error("\(text, privacy: .public): \(detail)")
        #else
        _ = (text, detail)
        #endif
    }

    package func fault(_ message: @autoclosure () -> String) {
        let text = message()
        #if canImport(os)
        raw.fault("\(text, privacy: .public)")
        #else
        _ = text
        #endif
    }
}
