// SPDX-License-Identifier: MPL-2.0
// LocalNetworkAccessTests: which system event decides local network access, and which hosts need it.
import HSModel
import Testing

/// Tests which event decides local network access.
@Suite("LocalNetworkAccess")
struct LocalNetworkAccessTests {
    /// Decides from a list of events.
    ///
    /// - Returns: The access and how many times the system was asked.
    private func decide(_ events: [LocalNetworkEvent]) async -> (access: LocalNetworkAccess, asked: Int) {
        let (stream, continuation) = AsyncStream<LocalNetworkEvent>.makeStream()
        events.forEach { continuation.yield($0) }
        continuation.finish()
        var asked = 0
        let access = await LocalNetworkAccess.decided(by: stream) { asked += 1 }
        return (access, asked)
    }

    /// Checks a denial or failure reported while the question is open is not shown, whatever the answer is.
    @Test func openQuestionDecidesNothing() async {
        let early: [LocalNetworkEvent] = [.inactive, .denied, .failed, .denied, .active]
        let allowed = await decide(early + [.connected])
        #expect(allowed.access == .allowed)
        #expect(allowed.asked == 2)
        #expect(await decide(early + [.denied]).access == .denied)
        #expect(await decide(early + [.failed]).access == .unreachable)
    }

    /// Checks the first denial after the question closed decides, without waiting for another.
    @Test func denialDecidesAtOnce() async {
        let result = await decide([.inactive, .active, .denied, .connected])
        #expect(result.access == .denied)
    }

    /// Checks Allow decides as soon as the connection opens, even before the app is active again.
    @Test func allowDecidesAtOnce() async {
        let result = await decide([.inactive, .connected, .active, .denied])
        #expect(result.access == .allowed)
        #expect(result.asked == 1)
    }

    /// Checks access denied earlier, which shows no question, is reported from the first answer.
    @Test func earlierDenialDecidesAtOnce() async {
        let result = await decide([.denied])
        #expect(result.access == .denied)
        #expect(result.asked == 1)
    }

    /// Checks a device that lost its network goes on to the request, which reports that.
    @Test func lostNetworkStopsWaiting() async {
        #expect(await decide([.inactive, .offline]).access == .allowed)
    }
}

/// Tests which hosts are on a directly connected network.
@Suite("LocalNetworks")
struct LocalNetworksTests {
    /// A home network with IPv4 and IPv6.
    private let home = [
        LocalNetworks.Subnet(address: [192, 168, 1, 20], mask: [255, 255, 255, 0]),
        LocalNetworks.Subnet(
            address: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 9],
            mask: Array(repeating: 255, count: 8) + Array(repeating: 0, count: 8)
        ),
    ]

    /// Checks IPv4 addresses on and off the device's network.
    @Test func ipv4() {
        #expect(LocalNetworks.isLocal([192, 168, 1, 6], on: home))
        #expect(!LocalNetworks.isLocal([192, 168, 2, 6], on: home))
        #expect(!LocalNetworks.isLocal([10, 0, 0, 6], on: home))
        #expect(!LocalNetworks.isLocal([93, 184, 215, 14], on: home))
    }

    /// Checks IPv6 addresses on the device's network, off it and link-local ones.
    @Test func ipv6() {
        let tail = [UInt8](repeating: 7, count: 8)
        #expect(LocalNetworks.isLocal([0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 1] + tail, on: home))
        #expect(!LocalNetworks.isLocal([0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 2] + tail, on: home))
        #expect(LocalNetworks.isLocal([0xfe, 0x80, 0, 0, 0, 0, 0, 0] + tail, on: []))
    }

    /// Checks a Bonjour name needs local network access and the device itself does not.
    @Test func hosts() async {
        #expect(await LocalNetworks.contain(host: "Music.local"))
        #expect(await !LocalNetworks.contain(host: "127.0.0.1"))
        #expect(await !LocalNetworks.contain(host: "localhost"))
    }
}
