//
//  Duration+TimeInterval.swift
//  HeirloomSupport
//

package import Foundation

extension Duration {
    /// The duration expressed as a `TimeInterval` (seconds).
    package var timeInterval: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) * 1e-18
    }
}
