import Foundation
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
    #expect(Input.keyCode(for: "return") != nil && Input.keyCode(for: "plus")?.code == Input.keyCode(for: "+")?.code)
    // Whatever the layout, the key found for a character must type that character.
    for c in ["z", "y", "+", "-", "/"] { #expect(Input.keyCode(for: c) != nil) }
    #expect(Input.keyCode(for: "Z")?.shift == true && Input.keyCode(for: "z")?.shift == false)
    #expect(Input.keyCode(for: "nonsense") == nil)
}

@Test func installedAppsAreFound() { #expect(Computer.installed["Calculator"] != nil && Computer.installed["Finder"] != nil) }

@Test func gridsReadLikeTheyLook() {
    let cells = (1...4).flatMap { r in (1...6).map { s in
        GridText.Cell(id: r * 10 + s, name: "Row: \(r) Seat: \(s) Stalls", extra: "", marks: s == 3 ? ["taken"] : ["free"], x: s * 20 + (s > 3 ? 30 : 0), y: r * 20) } }
    let l = GridText.lines(cells)!
    #expect(l.count == 5)
    #expect(l[2] == " y40 x20–150 Row: 2 Seat: … Stalls: 1[21]free 2[22]free 3[23]taken | 4[24]free 5[25]free 6[26]free")
    #expect(GridText.lines(Array(cells.prefix(5))) == nil)
}

@Test func circlesAreNoticedButRoutineIsNot() {
    var r: [String] = []
    #expect(Agent.circling(["Clicked [4] button \"Seat 52\"."], &r) == nil)
    var warned = false
    for i in 0..<5 { warned = Agent.circling(["Clicked [\(i)] button \"Seat \(i % 2 == 0 ? 53 : 52)\" {free} [focused]."], &r) != nil || warned }
    #expect(warned)
    var pages: [String] = []
    for i in 0..<12 { #expect(Agent.circling(["Pressed cmd+l.", "Typed \"/page/\(i)\".", "Pressed return."], &pages) == nil) }
}

@Test func goingBackToAListIsNotBeingStuck() {
    var n = Agent.News()
    for page in 0..<9 {
        #expect(n.add("open \(page)").repeated == false)
        let back = n.add("back to the list")
        #expect(!back.repeated && !back.stuck)
    }
    var m = Agent.News()
    #expect(m.add("click").repeated == false)
    #expect(m.add("click").repeated)
    _ = m.add("click")
    #expect(m.add("click").stuck)
}

@Test func notesStayShortAndPrivateToTheirSubject() {
    let n = Notes(folder: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString))
    n.write("Some App", "# x\n- The sidebar opens with cmd+s\n* The sidebar opens with cmd+s\n\nSecond")
    #expect(n.read("some app") == "- The sidebar opens with cmd+s\n- Second")
    n.add("../../etc", "nope")
    #expect(n.read("../../etc") == "- nope" && n.read("some app")?.contains("nope") == false)
    n.write("Some App", "")
    #expect(n.read("Some App") == nil)
}

@Test func partsOfAWindow() {
    let w = CGRect(x: 100, y: 50, width: 1000, height: 800)
    #expect(ScreenReader.place(CGRect(x: 100, y: 50, width: 200, height: 800), in: w, inside: w) == "left side")
    #expect(ScreenReader.place(CGRect(x: 100, y: 50, width: 1000, height: 60), in: w, inside: w) == "top bar")
    #expect(ScreenReader.place(w, in: w, inside: w) == nil)
    #expect(ScreenReader.place(CGRect(x: 400, y: 300, width: 90, height: 40), in: w, inside: w) == nil)
}

@Test func menuShortcuts() {
    #expect(MenuMap.shortcut(char: "S", modifiers: 1) == "cmd+shift+s")
    #expect(MenuMap.shortcut(char: "\u{F702}", modifiers: 2) == "cmd+alt+left")
    #expect(MenuMap.shortcut(char: "", modifiers: 0) == nil && MenuMap.shortcut(char: "F", modifiers: 24) == nil)
}

@Test func coloursHaveNames() {
    #expect(Pixels.name(201, 201, 201) == "light-grey" && Pixels.name(58, 123, 213) == "blue")
    #expect(Pixels.name(220, 50, 40) == "red" && Pixels.name(232, 164, 0) == "orange" && Pixels.name(40, 160, 70) == "green")
    #expect(Pixels.name(255, 255, 255) == "white" && Pixels.name(10, 10, 10) == "black")
}

@Test func pausesAreWeighed() {
    // Sounds finished and the words are complete: go. Either sign against it: give them time.
    #expect(Turn.wait(tone: 0.97, sense: 0.999) < 0.6)
    #expect(Turn.wait(tone: 0.97, sense: 0.02) >= 1)
    #expect(Turn.wait(tone: 0.03, sense: 0.01) >= 2.5)
    #expect(Turn.wait(tone: 0.03, sense: 0.999) >= 1)
    // Offline, nothing is certain, but it still ends.
    #expect((0.8...1.7).contains(Turn.wait(tone: 0.99, sense: nil)) && (0.8...1.7).contains(Turn.wait(tone: nil, sense: nil)))
    #expect(Turn.patience(tone: 0.99) < Turn.patience(tone: nil))
}

private func scratch() -> URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString) }
private func session(_ root: URL, _ name: String, _ events: [[String: Any]], film: Int = 0) throws -> URL {
    let f = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
    try Data(events.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").utf8).write(to: f.appendingPathComponent("log.jsonl"))
    if film > 0 { try Data(count: film).write(to: f.appendingPathComponent("screen.mp4")) }
    return f
}

@Test func badMomentsAreFound() throws {
    let s = Session(try session(scratch(), "a", [
        ["event": "speaking", "t": 1.0], ["event": "turn", "t": 3.0, "text": "Open the", "waited": 0.6], ["event": "resumed", "t": 3.8, "after": 0.8, "takenBack": true, "text": "Open the"],
        ["event": "speaking", "t": 3.8], ["event": "turn", "t": 9.0, "text": "Open the calendar and", "waited": 2.5], ["event": "step", "t": 9.4, "ok": false, "result": "No such thing"],
        ["event": "meanwhile", "t": 12.0, "text": "yeah", "meant": "ignore"], ["event": "meanwhile", "t": 13.0, "text": "stop", "meant": "stop"]]))
    #expect(s.moments.map(\.kind) == ["too soon", "slow", "failed step", "stopped"])
    #expect(s.story.contains("request taken back"))
    s.mark("misheard", at: 5)
    s.mark("nonsense", at: 5)
    #expect(s.moments.filter(\.marked).map(\.kind) == ["misheard"])
    s.mark("misheard", at: 5.2)
    #expect(s.marks.isEmpty)
}

@Test func oldFilmsMakeRoomAndTheVoiceStays() throws {
    let root = scratch()
    for n in ["1", "2", "3"] { _ = try session(root, n, [["event": "end", "t": 1.0]], film: 1000) }
    Recorder.makeRoom(in: root, budget: 1500)
    let has = { (n: String, f: String) in FileManager.default.fileExists(atPath: root.appendingPathComponent(n).appendingPathComponent(f).path) }
    #expect(!has("1", "screen.mp4") && !has("2", "screen.mp4") && has("3", "screen.mp4"))
    #expect(has("1", "log.jsonl") && has("2", "log.jsonl"))
    Recorder.makeRoom(in: root, budget: 0)
    #expect(Session.all(in: root).count == 1)
}
