import Testing
@testable import Core

@Test func stepsArriveBeforeTheReplyIsComplete() {
    var s = StepStream()
    #expect(s.feed(#"{"steps":[{"do":"click","id"#).isEmpty)
    let first = s.feed(#"":7},{"do":"ty"#)
    #expect(first.count == 1 && first[0].kind == "click" && first[0].id == 7)
    let second = s.feed(#"pe","text":"a } \" { b"}]}"#)
    #expect(second.count == 1 && second[0].text == #"a } " { b"#)
}

@Test func oneCharacterAtATime() {
    var s = StepStream(), out: [Step] = []
    for c in #"{"steps":[{"do":"key","text":"cmd+l"},{"do":"wait","amount":"2"},{"do":"click","x":10.5,"y":4}]}"# { out += s.feed(String(c)) }
    #expect(out.map(\.kind) == ["key", "wait", "click"])
    #expect(out[1].amount == 2 && out[2].x == 10.5)
}

@Test func brokenStepsAreIgnored() {
    var s = StepStream()
    #expect(s.feed(#"{"steps":[{"id":3},{"do":"click","id":"12","count":99}]}"#).map(\.count) == [3])
    #expect(Step(["do": "click", "id": "12"])?.id == 12)
}

@Test func keyNames() {
    #expect(Input.keyCode(for: "return") != nil && Input.keyCode(for: "+")?.1 == true)
    #expect(Input.keyCode(for: "nonsense") == nil)
}

@Test func installedAppsAreFound() { #expect(Computer.installed["Calculator"] != nil && Computer.installed["Finder"] != nil) }
