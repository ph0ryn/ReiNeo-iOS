import Testing

@testable import ReiNeoKit

@Test func accessoryResolutionWaitsForIOSAuthenticationAndNeverPicksBetweenIdenticalNames() {
    let name = "RayNeo iO-1234"
    let one = AccessoryDescriptor(name: name, serial: "first", protocols: ["other", "low", "preferred"])
    let two = AccessoryDescriptor(name: name, serial: "second", protocols: ["low"])
    let authenticating = AccessoryDescriptor(name: name, serial: "second", protocols: [])
    let incompatible = AccessoryDescriptor(name: name, serial: "second", protocols: ["unsupported"])
    func resolve(_ available: [AccessoryDescriptor], _ serial: String? = nil) -> AccessoryDescriptor.Match {
        AccessoryDescriptor.resolve(available, name: name, serial: serial, supported: ["preferred", "low"])
    }
    #expect(resolve([]) == .absent)
    #expect(resolve([authenticating]) == .authenticating)
    #expect(resolve([incompatible]) == .unsupported)
    #expect(resolve([one, two]) == .ambiguous)
    #expect(resolve([one, authenticating], "second") == .authenticating)
    #expect(resolve([two, two], "second") == .ambiguous)
    #expect(resolve([one, two], "second") == .selected(1, "low"))
    #expect(resolve([one], "different-BLE-serial") == .selected(0, "preferred"))
}

@Test func matchAccessoryByVerifiedIdentityAndDeclaredProtocols() {
    let item = AccessoryDescriptor(name: "RayNeo iO-1234", serial: "MFI012", protocols: ["a", "b"])
    #expect(
        AccessoryDescriptor.resolve([item], name: "RayNeo iO-1234", serial: nil, supported: ["b", "a"])
            == .selected(0, "b"))
    #expect(
        AccessoryDescriptor.resolve([item], name: "RayNeo iO-4321", serial: "other", supported: ["a"]) == .absent)
    #expect(
        AccessoryDescriptor.resolve([item], name: "RayNeo iO-1234", serial: nil, supported: ["c"]) == .unsupported)
    #expect(
        AccessoryDescriptor.resolve([item], name: "Something else", serial: "MFI012", supported: ["a"])
            == .selected(0, "a"))
    let unknown = AccessoryDescriptor(name: "Another accessory", serial: "", protocols: ["a"])
    #expect(AccessoryDescriptor.resolve([unknown], name: "RayNeo iO-1234", serial: "", supported: ["a"]) == .absent)
}

@Test func unstableMFiStreamsBackOffUntilVerifiedOrStable() {
    var backoff = AccessoryBackoff()
    let start = ContinuousClock.now
    #expect(backoff.nextDelay() == .seconds(2))
    for seconds in [4, 8, 16, 30, 30] {
        backoff.opened(at: start)
        backoff.verified(at: start - .seconds(1))
        backoff.closed(at: start + .seconds(1))
        #expect(backoff.nextDelay() == .seconds(seconds))
    }
    backoff.opened(at: start)
    backoff.verified(at: start + .seconds(1))
    backoff.closed(at: start + .seconds(2))
    #expect(backoff.nextDelay() == .seconds(2))
    #expect(backoff.nextDelay() == .seconds(4))
    backoff.opened(at: start)
    backoff.closed(at: start + .seconds(30))
    #expect(backoff.nextDelay() == .seconds(2))
}
