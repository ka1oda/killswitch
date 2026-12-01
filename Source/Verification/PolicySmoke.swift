import Foundation

@main
enum PolicySmoke {
    static func main() {
        let cases = PolicyCase.all
        for item in cases {
            let result = PolicyCase.policy.evaluate(item.evidence, now: PolicyCase.now)
            precondition(result == item.expected, "Failed: " + item.name + " — " + String(describing: result))
        }
        print("Policy verification passed: \(cases.count) cases")
    }
}
