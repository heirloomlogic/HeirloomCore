//
//  RedeemCodeCancellationTests.swift
//  StoreKitPaywallTests
//
//  Verifies recursive StoreKit cancellation classification and OS 27+
//  verified transaction finishing policies.
//

#if canImport(StoreKit)
import Foundation
import KeyValueStorage
import PaywallCore
import StoreKit
import Testing

@testable import StoreKitPaywall

@Suite("RedeemCodeCancellationAndPolicy")
@MainActor
struct RedeemCodeCancellationTests {
    @Test("classifies CancellationError, StoreKit, SKError, Cocoa, and nested underlying cancellations")
    func detectsAllCancellationVariants() {
        let skCancelledNSError = NSError(
            domain: SKErrorDomain,
            code: SKError.paymentCancelled.rawValue
        )
        let cocoaCancelledNSError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSUserCancelledError
        )
        let nestedUnderSystemError = StoreKitError.systemError(
            NSError(
                domain: "com.example.wrapper",
                code: 1,
                userInfo: [NSUnderlyingErrorKey: skCancelledNSError]
            )
        )
        let nestedUnderNSUnderlying = NSError(
            domain: "com.example.outer",
            code: 2,
            userInfo: [
                NSUnderlyingErrorKey: StoreKitError.systemError(cocoaCancelledNSError)
            ]
        )
        let wrappedStoreKitUserCancelled = NSError(
            domain: "com.example.outer",
            code: 3,
            userInfo: [NSUnderlyingErrorKey: StoreKitError.userCancelled]
        )
        let wrappedMultipleUnderlying = NSError(
            domain: "com.example.multi",
            code: 4,
            userInfo: [
                NSMultipleUnderlyingErrorsKey: [
                    NSError(domain: "com.example.other", code: 99),
                    cocoaCancelledNSError,
                ]
            ]
        )

        let cancellationErrors: [any Error] = [
            CancellationError(),
            StoreKitError.userCancelled,
            StoreKitError.systemError(StoreKitError.userCancelled),
            StoreKitError.systemError(CancellationError()),
            StoreKitError.systemError(skCancelledNSError),
            StoreKitError.systemError(cocoaCancelledNSError),
            SKError(.paymentCancelled),
            skCancelledNSError,
            cocoaCancelledNSError,
            nestedUnderSystemError,
            nestedUnderNSUnderlying,
            wrappedStoreKitUserCancelled,
            wrappedMultipleUnderlying,
        ]

        for error in cancellationErrors {
            #expect(
                RedeemCodeCancellation.isCancellation(error) == true,
                "Expected cancellation for \(error)"
            )
        }
    }

    @Test("does not misclassify genuine StoreKit, network, or unrelated errors as cancellations")
    func rejectsNonCancellationErrors() {
        let nonCancellationErrors: [any Error] = [
            StoreKitError.unknown,
            StoreKitError.notAvailableInStorefront,
            StoreKitError.notEntitled,
            StoreKitError.networkError(URLError(.notConnectedToInternet)),
            StoreKitError.networkError(URLError(.cancelled)),
            StoreKitError.systemError(NSError(domain: "com.example", code: 42)),
            SKError(.unknown),
            SKError(.storeProductNotAvailable),
            NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError),
            RedeemCodeError.unsupportedPlatform,
        ]

        for error in nonCancellationErrors {
            #expect(
                RedeemCodeCancellation.isCancellation(error) == false,
                "Expected non-cancellation for \(error)"
            )
        }
    }

    @Test("caps recursion depth safely on deeply nested underlying error chains")
    func capsDeepUnderlyingChains() {
        var current: any Error = StoreKitError.userCancelled
        for index in 0..<25 {
            current = NSError(
                domain: "com.example.depth",
                code: index,
                userInfo: [NSUnderlyingErrorKey: current]
            )
        }
        #expect(RedeemCodeCancellation.isCancellation(current) == false)
    }

    @Test("RedemptionTransactionPolicy resolves precedence and fails closed when unconfigured")
    func transactionFinishPolicyResolution() {
        let envService = StoreKitPaywallService.mock(
            configuration: .lifetime(productID: "com.example.env")
        )
        let controllerService = StoreKitPaywallService.mock(
            configuration: .subscriptions(
                productIDs: ["com.example.monthly"],
                lifetimeProductIDs: ["com.example.lifetime"]
            )
        )
        let resilientService = ResilientPaywallService(
            base: controllerService,
            store: InMemoryKeyValueStore()
        )
        let directController = PaywallController(service: controllerService, openURL: { _ in })
        let resilientController = PaywallController(service: resilientService, openURL: { _ in })
        let mockController = PaywallController(service: MockPaywallService(), openURL: { _ in })

        // 1. Explicit predicate takes highest precedence.
        let predicatePolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: { $0 == "com.example.custom" },
            productIDs: ["com.example.explicit"],
            environmentService: envService,
            controller: directController
        )
        #expect(predicatePolicy.shouldFinish(productID: "com.example.custom") == true)
        #expect(predicatePolicy.shouldFinish(productID: "com.example.explicit") == false)
        #expect(predicatePolicy.shouldFinish(productID: "com.example.env") == false)

        // 2. Explicit productIDs overrides environment and controller service.
        let explicitSetPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: ["com.example.explicit"],
            environmentService: envService,
            controller: directController
        )
        #expect(explicitSetPolicy.shouldFinish(productID: "com.example.explicit") == true)
        #expect(explicitSetPolicy.shouldFinish(productID: "com.example.env") == false)

        // 3. Explicit empty productIDs refuses finishing anything.
        let emptySetPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: [],
            environmentService: envService,
            controller: directController
        )
        #expect(emptySetPolicy.shouldFinish(productID: "com.example.env") == false)

        // 4. Environment StoreKitPaywallService takes precedence over controller service.
        let envPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: nil,
            environmentService: envService,
            controller: directController
        )
        #expect(envPolicy.shouldFinish(productID: "com.example.env") == true)
        #expect(envPolicy.shouldFinish(productID: "com.example.monthly") == false)

        // 5. Direct StoreKitPaywallService on controller provides configured product IDs.
        let directControllerPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: nil,
            environmentService: nil,
            controller: directController
        )
        #expect(directControllerPolicy.shouldFinish(productID: "com.example.monthly") == true)
        #expect(directControllerPolicy.shouldFinish(productID: "com.example.lifetime") == true)
        #expect(directControllerPolicy.shouldFinish(productID: "com.example.unrelated") == false)

        // 6. ResilientPaywallService forwards underlying StoreKitPaywallService product IDs.
        let resilientPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: nil,
            environmentService: nil,
            controller: resilientController
        )
        #expect(resilientPolicy.shouldFinish(productID: "com.example.monthly") == true)
        #expect(resilientPolicy.shouldFinish(productID: "com.example.unrelated") == false)

        // 7. No policy or StoreKitPaywallService configured -> fail closed.
        let unconfiguredPolicy = RedemptionTransactionPolicy(
            shouldFinishTransaction: nil,
            productIDs: nil,
            environmentService: nil,
            controller: mockController
        )
        #expect(unconfiguredPolicy.shouldFinish(productID: "com.example.anything") == false)
    }
}
#endif
