import Foundation
import Testing
@testable import Y24Kit

@MainActor private func model() -> (AppModel, () -> [SavedNotice], () -> [String]) {
    let m = AppModel(output: URL(filePath: "/nowhere/out"), captures: URL(filePath: "/nowhere/cap"))
    final class Box { var notices: [SavedNotice] = []; var sent: [String] = [] }
    let b = Box()
    m.notify = { b.notices.append($0) }; m.send = { b.sent.append($0["cmd"] as! String) }
    return (m, { b.notices }, { b.sent })
}
private func event(_ s: String) -> CoreEvent { decodeEvent(Data(s.utf8)) }
private func export(_ got: Int, _ all: Int?) -> CoreEvent {
    event(#"{"type":"export","report":{"output":"/nowhere/out/a.epub","title":"가","documents":\#(got),"expected_documents":\#(all.map(String.init) ?? "null"),"missing_spine":[]}}"#)
}

@Test func linesSurviveAnyChunking() {
    let text = Data("{\"a\":1}\n{\"나\":2}\nrest".utf8)
    for size in 1...text.count {
        var b = LineBuffer(), out: [Data] = []
        for i in stride(from: 0, to: text.count, by: size) { out += b.feed(text[i..<min(i + size, text.count)]) }
        #expect(out.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}", "{\"나\":2}"])
    }
}

@MainActor @Test func switchesKeepTheUsersChoiceWhileDisconnected() {
    let (m, _, sent) = model()
    m.setFeatures(pdf: false)
    m.apply(.features(pdf: false, epub: false))
    #expect(m.epub && !m.pdf && sent().isEmpty)
}

@MainActor @Test func lateAnswersDoNotFlipTheSwitches() {
    let (m, _, _) = model()
    m.connect()
    m.apply(.features(pdf: true, epub: true)); m.apply(.state("running", message: ""))
    m.setFeatures(epub: false); m.setFeatures(epub: true); m.setFeatures(epub: false)
    m.apply(.features(pdf: true, epub: false)); #expect(!m.epub)
    m.apply(.features(pdf: true, epub: true)); #expect(!m.epub)
    m.apply(.features(pdf: true, epub: false)); #expect(!m.epub)
    m.apply(.state("stopping", message: "")); m.apply(.features(pdf: false, epub: false)); m.apply(.state("stopped", message: ""))
    #expect(m.pdf && !m.epub && m.link == .off)
}

@MainActor @Test func oneNoticePerFinishedBook() {
    let (m, notices, _) = model()
    for n in 1...15 { m.apply(export(n, 15)) }
    m.apply(export(15, 15)); m.apply(export(15, 15))
    #expect(notices().map(\.body) == ["EPUB으로 저장했습니다"])
}

@MainActor @Test func aPartialBookIsAnnouncedAsPartialThenAsFinished() async throws {
    let (m, notices, _) = model()
    m.quiet = .milliseconds(30)
    m.apply(export(4, 15)); m.apply(export(9, 15))
    #expect(notices().isEmpty)
    for _ in 0..<500 where notices().isEmpty { try await Task.sleep(for: .milliseconds(10)) }        // other tests keep the main thread busy
    m.apply(export(10, 15)); try await Task.sleep(for: .milliseconds(100))
    m.apply(export(15, 15))
    #expect(notices().map(\.body) == ["본문 15장 중 9장까지 저장했습니다", "EPUB으로 저장했습니다"])
}

@MainActor @Test func aBookWithoutItsPicturesIsNotFinished() {
    let (m, notices, _) = model()
    func export(_ links: String) -> CoreEvent {
        event(#"{"type":"export","report":{"output":"/nowhere/out/a.epub","title":"가","documents":15,"expected_documents":15,"missing_spine":[],"missing_references":[\#(links)]}}"#)
    }
    m.apply(export(#"{"source":"r","reference":"../Images/a.jpg"},{"source":"r","reference":"../Fonts/a.ttf"}"#))
    #expect(!m.liveDone && notices().isEmpty)
    m.apply(.state("stopped", message: "")); #expect(notices().map(\.body) == ["저장했지만 이미지 1개가 빠져 있습니다"])
    m.apply(export(#"{"source":"r","reference":"../Fonts/a.ttf"}"#)); #expect(m.liveDone && notices().last?.body == "EPUB으로 저장했습니다")
}

@MainActor @Test func disconnectingAnnouncesAPartialBookAtOnce() {
    let (m, notices, _) = model()
    m.apply(export(3, nil)); m.apply(.state("stopped", message: ""))
    #expect(notices().map(\.body) == ["본문 3장을 저장했습니다"])
}

@MainActor @Test func noFractionWithoutAKnownTotal() {
    let (m, _, _) = model()
    m.connect(); m.apply(.state("running", message: ""))
    let items = #"[{"path":"1","status":"loaded","group":"document","expected":true,"order":1},{"path":"2","status":"pending","group":"document","expected":true,"order":2}]"#
    m.apply(event(#"{"type":"structure","snapshot":{"title":"가","known_total":false,"items":\#(items),"cover":null}}"#))
    #expect(m.barText == "1장" && m.gathering?.marks.isEmpty == true)
    m.apply(event(#"{"type":"structure","snapshot":{"title":"가","known_total":true,"items":\#(items),"cover":null}}"#))
    #expect(m.barText == "1/2")
}

@MainActor @Test func aDeadCoreIsAnErrorThatCanReconnect() {
    let (m, _, sent) = model()
    m.connect(); m.coreDied("boom")
    #expect(m.isFailed)
    m.connect()
    #expect(sent() == ["start", "start"] && m.link == .connecting)
}

@Test func noticeButtons() {
    #expect(route(actionID: "OPEN", path: "/a") == .open("/a"))
    #expect(route(actionID: "REVEAL", path: "/a") == .reveal("/a"))
    #expect(route(actionID: "com.apple.UNNotificationDefaultActionIdentifier", path: "/a") == .show("/a"))
    #expect(route(actionID: "OPEN", path: nil) == nil)
}

@MainActor @Test func openingABookIsNotYetProgress() {
    let (m, _, _) = model()
    m.connect(); m.apply(.state("running", message: ""))
    func s(_ status: String) -> CoreEvent { event(#"{"type":"structure","snapshot":{"title":"20261223T051948Z-ea70e2ad","known_total":false,"items":[{"path":"1","status":"\#(status)","group":"document"}],"cover":null}}"#) }
    m.apply(s("pending")); #expect(m.gathering == nil && m.barText.isEmpty)
    m.apply(s("loaded")); #expect(m.gathering?.title == "제목 확인 중" && m.barText == "1장")
}

@MainActor @Test func onlyTheUserTakesBackTheWishToConnect() {
    let (m, _, _) = model()
    m.connect(); m.apply(.state("running", message: "")); m.apply(.state("error", message: "끊김"))
    #expect(m.wantsLink && m.isFailed)
    m.connect(); m.apply(.state("running", message: "")); m.disconnect()
    #expect(!m.wantsLink)
}

@MainActor @Test func aPdfWithoutATitleIsNotCalledByItsIdentifier() {
    let (m, notices, _) = model()
    m.apply(event(#"{"type":"pdf","status":"saved","path":"/x/0191ca2c-15fe-4890-b53f-fdd97be59a29.pdf","name":"0191ca2c-15fe-4890-b53f-fdd97be59a29.pdf"}"#))
    m.apply(event(#"{"type":"pdf","status":"saved","path":"/x/가.pdf","name":"가.pdf"}"#))
    m.apply(event(#"{"type":"pdf","status":"error","path":"","name":"PDF","message":"x"}"#))
    #expect(notices().map(\.title) == ["PDF 책", "가"])
}

@MainActor @Test func unmatchedPiecesAreNotChapters() {
    let (m, _, _) = model()
    m.connect(); m.apply(.state("running", message: ""))
    m.apply(event(#"{"type":"structure","snapshot":{"title":"가","known_total":true,"cover":null,"items":[{"path":"b","status":"pending","group":"document","expected":true,"order":2},{"path":"a","status":"loaded","group":"document","expected":true,"order":1},{"path":"nav","status":"loaded","group":"document","expected":true,"order":null},{"path":"x","status":"loaded","group":"document","expected":false,"order":null}]}}"#))
    #expect(m.barText == "1/2" && m.gathering?.marks == [true, false] && m.gathering?.itemTotal == 3)
}

@MainActor @Test func aSecondBookAsksForAFreshConnection() {
    let (m, _, sent) = model()
    m.connect(); m.apply(.state("running", message: ""))
    m.apply(.log(time: "", level: "INFO", feature: "EPUB", message: "생성 대기: 서로 다른 목차가 수집됐습니다."))
    #expect(m.mixedBooks)
    m.nextBook(); m.apply(.state("stopping", message: "")); m.apply(.state("stopped", message: ""))
    #expect(sent() == ["start", "stop", "start"] && m.link == .connecting && !m.mixedBooks)
}
