import XCTest
import KillSwitchCore

final class ProtectionPolicyTests: XCTestCase {
    func testPolicyDecisions() {
        for item in PolicyCase.all {
            XCTAssertEqual(PolicyCase.policy.evaluate(item.evidence, now: PolicyCase.now), item.expected, item.name)
        }
    }
}
