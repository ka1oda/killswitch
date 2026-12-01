import Foundation

@main
enum WebsiteChecks {
    @MainActor static func main() async {
        let request = STUN.bindingRequest()
        precondition(request.count == 20 && request.prefix(8) == [0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42])
        let attribute: [UInt8] = [0, 32, 0, 8, 0, 1, 0, 0, 0x71, 0x59, 0x73, 0x21]
        func parse(_ attributes: [UInt8], id: [UInt8]? = nil) -> String? {
            let header: [UInt8] = [1, 1, 0, UInt8(attributes.count)]
            let bytes = header + (id ?? Array(request[4..<20])) + attributes
            return STUN.mappedIPv4(bytes, request: request)
        }
        precondition(parse(attribute) == "80.75.215.99")
        precondition(parse([0x80, 0x22, 0, 1, 65, 0, 0, 0] + attribute) == "80.75.215.99")
        precondition(parse(attribute, id: Array(repeating: 0, count: 16)) == nil)
        precondition(parse(Array(attribute.dropLast())) == nil)
        precondition(parse(attribute + [0, 1, 0, 8]) == nil)
        precondition(parse(attribute + attribute) == nil)
        var ipv6 = attribute
        ipv6[5] = 2
        precondition(parse(ipv6) == nil)

        var reply = "80.75.215.99"
        var calls = 0
        let address = WebsiteAddress { calls += 1; return reply }
        func measure() async -> String {
            await withCheckedContinuation { continuation in
                address.updated = { _, event in
                    if event == "request_started" { precondition(address.currentIP == nil) }
                    else { continuation.resume(returning: event) }
                }
                address.refresh()
                address.refresh()
            }
        }
        let success = await measure()
        precondition(address.currentIP == reply && success.contains("elapsed_ms=") && calls == 1)
        reply = "STUN timeout"
        let failure = await measure()
        precondition(address.currentIP == nil && failure.contains("unavailable") && calls == 2)
        print("PASS: STUN transaction, mapped IPv4, padding, invalid packets, duplicate refresh and stale IP clearing")
    }
}
