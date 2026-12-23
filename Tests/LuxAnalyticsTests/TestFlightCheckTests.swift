import Foundation
import StoreKit
import Testing

@testable import LuxAnalytics

@Suite("TestFlight check")
struct TestFlightCheckTests {
    @Test(
        "Only a sandbox build without a provisioning profile is TestFlight",
        arguments: [
            (AppStore.Environment.sandbox, false, true),
            (AppStore.Environment.sandbox, true, false),
            (AppStore.Environment.production, false, false),
            (AppStore.Environment.production, true, false),
            (AppStore.Environment.xcode, false, false),
            (AppStore.Environment.xcode, true, false),
            (AppStore.Environment(rawValue: "Future"), false, false),
        ]
    )
    func environments(environment: AppStore.Environment, hasProfile: Bool, expected: Bool) {
        #expect(
            TestFlightCheck.isTestFlight(environment: environment, hasProvisioningProfile: hasProfile) == expected
        )
    }

    @Test("StoreKit's answer is reported, and asked for once", arguments: [true, false])
    func answerIsKept(answer: Bool) async {
        let calls = Counter()
        let check = TestFlightCheck(limit: .seconds(60)) {
            await calls.increment()
            return answer
        }
        #expect(await check.isTestFlight() == answer)
        #expect(await check.isTestFlight() == answer)
        #expect(await calls.value == 1)
    }

    @Test("No answer from StoreKit is reported as not TestFlight")
    func noAnswer() async {
        let check = TestFlightCheck(limit: .seconds(60)) { nil }
        #expect(await check.isTestFlight() == false)
    }

    @Test("A slow answer doesn't hold events back, and is used once it arrives", .timeLimit(.minutes(1)))
    func slowAnswer() async {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let check = TestFlightCheck(limit: .milliseconds(20)) {
            for await _ in gate {}
            return true
        }
        #expect(await check.isTestFlight() == false)
        #expect(await check.isTestFlight() == false)

        open.finish()
        while await check.isTestFlight() == false {
            await Task.yield()
        }
    }
}

extension GlobalStateTests {
    @Suite("TestFlight in the event context")
    struct TestFlightContextTests {
        @Test("The check's answer is added to the cached context")
        func contextCarriesTheKey() async {
            var context = ResetsGlobalState.fixedContext
            context["is_testflight"] = nil
            await AppAnalyticsContext.shared.useFixedContext(context)
            #expect(await AppAnalyticsContext.shared.current()["is_testflight"] == "false")
        }
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}
