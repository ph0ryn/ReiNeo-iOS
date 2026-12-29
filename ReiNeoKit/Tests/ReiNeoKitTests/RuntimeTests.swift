import Testing
import ReiNeoKit

@Test func aNewSubscriptionImmediatelyKnowsTheCurrentConnection() async {
    let runtime = GlassesRuntime()
    var first = await runtime.updates().makeAsyncIterator()
    var second = await runtime.updates().makeAsyncIterator()
    #expect(await first.next()?.connection == .unpaired)
    #expect(await second.next()?.connection == .unpaired)
}
