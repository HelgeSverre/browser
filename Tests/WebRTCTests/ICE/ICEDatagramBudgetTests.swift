import Testing

@testable import WebRTC

@Suite("ICE datagram budget")
struct ICEDatagramBudgetTests {
    @Test func subtractsIPAndUDPHeadersFromAKernelIPv6PathMTU() throws {
        let budget = try ICEMeasuredDatagramBudget(pathMTU: 1_500, addressFamily: .ipv6)

        #expect(budget.maximumUDPPayload == 1_452)
        #expect(budget.initialVideoDatagramSize == 1_232)
        #expect(budget.source == .kernelPathMTU)
    }

    @Test func preservesTheAuthorityOfAConservativeEffectiveMTU() throws {
        let budget = try ICEMeasuredDatagramBudget(
            pathMTU: 576,
            addressFamily: .ipv4,
            source: .rfc8085EffectiveMTU
        )

        #expect(budget.maximumUDPPayload == 548)
        #expect(budget.initialVideoDatagramSize == 548)
        #expect(budget.source == .rfc8085EffectiveMTU)
    }

    @Test func rejectsAnMTUThatCannotContainIPAndUDPHeaders() {
        #expect(throws: ICEDatagramBudgetFailure.reportedMTUBelowHeaders(27)) {
            try ICEMeasuredDatagramBudget(pathMTU: 27, addressFamily: .ipv6)
        }
    }
}
