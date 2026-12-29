import Testing
@testable import ReiNeoKit

@Test func matchAccessoryByVerifiedIdentityAndDeclaredProtocols() {
    let item = AccessoryDescriptor(name: "RayNeo iO-1234", serial: "MFI012", protocols: ["a", "b"])
    #expect(item.select(name: "RayNeo iO-1234", serial: nil, supported: ["b","a"]) == "b")
    #expect(item.select(name: "RayNeo iO-4321", serial: "other", supported: ["a"]) == nil)
    #expect(item.select(name: "RayNeo iO-1234", serial: nil, supported: ["c"]) == nil)
    #expect(item.select(name: "Something else", serial: "MFI012", supported: ["a"]) == "a")
    let unknown = AccessoryDescriptor(name: "Another accessory", serial: "", protocols: ["a"])
    #expect(unknown.select(name: "RayNeo iO-1234", serial: "", supported: ["a"]) == nil)
}
