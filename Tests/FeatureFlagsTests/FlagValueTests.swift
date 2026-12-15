//
//  FlagValueTests.swift
//  FeatureFlagsTests
//

import Foundation
import Testing

@testable import FeatureFlags

@Suite("FlagValue")
struct FlagValueTests {
    @Test("decodes JSON bool")
    func decodesBool() throws {
        let data = "true".data(using: .utf8)!
        let value = try JSONDecoder().decode(FlagValue.self, from: data)
        #expect(value == .bool(true))
    }

    @Test("decodes JSON int")
    func decodesInt() throws {
        let data = "42".data(using: .utf8)!
        let value = try JSONDecoder().decode(FlagValue.self, from: data)
        #expect(value == .int(42))
    }

    @Test("decodes JSON double")
    func decodesDouble() throws {
        let data = "3.14".data(using: .utf8)!
        let value = try JSONDecoder().decode(FlagValue.self, from: data)
        #expect(value == .double(3.14))
    }

    @Test("decodes JSON string")
    func decodesString() throws {
        let data = "\"hello\"".data(using: .utf8)!
        let value = try JSONDecoder().decode(FlagValue.self, from: data)
        #expect(value == .string("hello"))
    }

    @Test("encodes round-trip")
    func encodeRoundTrip() throws {
        let cases: [FlagValue] = [.bool(true), .int(42), .double(3.14), .string("x")]
        for original in cases {
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(FlagValue.self, from: data)
            #expect(decoded == original)
        }
    }

    @Test("rejects non-finite doubles when decoding and encoding", arguments: ["NaN", "Infinity", "-Infinity"])
    func rejectsNonFiniteDoubles(_ token: String) {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        let data = Data("\"\(token)\"".utf8)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(FlagValue.self, from: data)
        }

        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        #expect(throws: EncodingError.self) {
            _ = try encoder.encode(FlagValue.double(.nan))
        }
        #expect(throws: EncodingError.self) {
            _ = try encoder.encode(FlagValue.double(.infinity))
        }
    }

    @Test("custom FlagScalar types encode, decode overrides, and evaluate safely")
    func customFlagScalarConformance() {
        struct Percentage: FlagScalar {
            let value: Int
            var flagValue: FlagValue { .int(value) }
            init(_ value: Int) { self.value = value }
            init?(flagValue: FlagValue) {
                guard case .int(let intValue) = flagValue, (0...100).contains(intValue) else {
                    return nil
                }
                self.value = intValue
            }
        }

        let flag = ValueFlag<Percentage>("rollout_cap", default: Percentage(10))
        let config = FeatureFlagsConfig(version: 1, flags: ["rollout_cap": .value(.int(50))])
        #expect(FlagEvaluator.value(of: flag, config: config) == Percentage(50))
        #expect(
            FlagEvaluator.value(
                of: flag,
                config: config,
                localOverrides: ["rollout_cap": .int(80)]
            ) == Percentage(80)
        )
    }

    @Test("FlagValue treats NaN as reflexive for Equatable/Hashable and Double(flagValue:) rejects non-finite")
    func flagValueNanEquivalenceAndFiniteDoubleGuard() {
        #expect(FlagValue.double(.nan) == FlagValue.double(.nan))
        #expect(FlagValue.double(-0.0) == FlagValue.double(0.0))
        #expect(Set([FlagValue.double(.nan), FlagValue.double(.nan)]).count == 1)
        #expect(Set([FlagValue.double(-0.0), FlagValue.double(0.0)]).count == 1)

        #expect(Double(flagValue: .double(.nan)) == nil)
        #expect(Double(flagValue: .double(.infinity)) == nil)
        #expect(Double(flagValue: .double(-.infinity)) == nil)
        #expect(Double(flagValue: .double(1.5)) == 1.5)
        #expect(Double(flagValue: .int(7)) == 7.0)

        let flag = ValueFlag<Double>("rate", default: 2.5)
        let config = FeatureFlagsConfig(version: 1, flags: ["rate": .value(.double(.nan))])
        #expect(FlagEvaluator.value(of: flag, config: config) == 2.5)
    }

    @Test("FlagValue literal conformances and typed accessors extract values safely")
    func flagValueLiteralsAndAccessors() {
        let boolVal: FlagValue = true
        let intVal: FlagValue = 42
        let doubleVal: FlagValue = 3.5
        let stringVal: FlagValue = "hello"

        #expect(boolVal == .bool(true))
        #expect(intVal == .int(42))
        #expect(doubleVal == .double(3.5))
        #expect(stringVal == .string("hello"))

        #expect(boolVal.boolValue == true)
        #expect(boolVal.intValue == nil)
        #expect(intVal.intValue == 42)
        #expect(intVal.doubleValue == 42.0)
        #expect(doubleVal.doubleValue == 3.5)
        #expect(doubleVal.intValue == nil)
        #expect(stringVal.stringValue == "hello")
        #expect(FlagValue.double(.nan).scalar(as: Double.self) == nil)
    }
}
