import SkySteerCore
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The floating pill and status bubble across every session state, drawn in memory.
@MainActor final class CapsuleViewTests: XCTestCase {
    @discardableResult
    private func draw(_ model: AppModel, _ name: String, typing: String? = nil, hovered: HUDControl? = nil) throws -> CGSize {
        let hud = HUDController()
        hud.typing = typing != nil
        hud.text = typing ?? ""
        hud.hoveredControl = hovered
        let view = HUDView(model: model, hud: hud, type: {}, submit: {}, cancel: {})
        // The panel rarely has the keyboard, so it is drawn the way a window without it looks.
        let size = try render(view.environment(\.controlActiveState, .inactive), name: "capsule-\(name)-light")
        try render(view.environment(\.controlActiveState, .inactive), dark: true, name: "capsule-\(name)-dark")
        let maxPanelWidth = HUDLayout.maxWidth + HUDLayout.shadowInsets.leading + HUDLayout.shadowInsets.trailing
        XCTAssertGreaterThanOrEqual(size.width, HUDLayout.minSize.width, name)
        XCTAssertLessThanOrEqual(size.width, maxPanelWidth, name)
        return size
    }

    func testDrawsATypedSession() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = await connectedModel(backend)
        await model.startExecute()
        let first = try draw(model, "1-ready")
        let typing = try draw(model, "2-typing", typing: "Click File in the menu bar.")
        try draw(model, "2b-typing-empty", typing: "")
        model.submitTask("Click File in the menu bar.")
        model.receive(LabEvent(.instruction, run: 1, note: "Click File in the menu bar."), generation: model.generation)
        try draw(model, "3-planning")
        model.receive(LabEvent(.finishedWithoutAction, run: 1, note: "No action was taken. The model replied: “Already open”"),
                      generation: model.generation)
        let after = try draw(model, "4-no-action")
        XCTAssertGreaterThan(after.height, first.height)
        XCTAssertGreaterThan(typing.width, 300, "typing composer has comfortable room for text")
        model.endSession()
        let off = try draw(model, "5-off")
        XCTAssertLessThan(off.height, first.height, "without a session there is no hint about talking")
        model.forgetKey()
        try draw(model, "6-off-needs-setup")
    }

    /// Every other state a real task passes through, with the longest fixed reasons.
    func testDrawsEachStateOfExecute() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.startExecute()
        model.submitTask("Export this report as a PDF.")
        let states: [(String, LabEvent)] = [
            ("running", LabEvent(.instruction, run: 1, note: "Export this report as a PDF.")),
            ("checking", LabEvent(.command, run: 1, verb: "click")),
            ("blocked", LabEvent(.rejected, run: 1, reason: .ownWindow)),
            ("paused", LabEvent(.stopped, run: 1, reason: .takeoverClick)),
            ("failed", LabEvent(.failed, run: 2, reason: .listeningLost)),
            ("done", LabEvent(.finished, run: 3, note: "Done")),
            ("done-detail", LabEvent(.finished, run: 3, note: "Saved Report.pdf.")),
            ("unverified", LabEvent(.finishedUnverified, run: 4, note: "Everything was sent, but the screen does not show whether it worked.")),
            ("asking", LabEvent(.asked, run: 5, note: "¿Cuál de los dos informes?")),
            ("stopped", LabEvent(.stopped, run: 6, reason: .cancelledByUser)),
        ]
        for (name, event) in states {
            model.receive(event, generation: model.generation)
            try draw(model, "execute-\(name)")
        }
        await model.toggleTalk()
        // Hands-free that hears nothing leaves the Stopped card; sound covers it.
        backend.runs.last?.statuses.last?(.listening)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .stopped)
        backend.runs.last?.statuses.last?(.speaking)
        model.receiveAudioLevel(0.11, generation: model.generation)
        await drainMain()
        XCTAssertEqual(model.hud.phase, .listening)
        let listeningSize = try draw(model, "execute-listening")
        try draw(model, "execute-listening-hover", hovered: .microphone)
        XCTAssertLessThan(listeningSize.width, HUDLayout.composerWidth, "listening pill stays much narrower than the composer")

        await model.toggleTalk()
        let key = try XCTUnwrap(backend.callbacks.last).onTalkKey
        key(.voice(.speaking))
        await drainMain()
        model.receiveAudioLevel(0.09, generation: model.generation)
        try draw(model, "execute-holding")
        key(.voice(.unheard))
        key(.voice(.listening))
        await drainMain()
        try draw(model, "execute-unheard")
        key(.needsMicrophone)
        await drainMain()
        XCTAssertNotNil(model.notice)
        try draw(model, "execute-notice")
        model.dismissNotice()
        XCTAssertNil(model.notice)
        model.receive(LabEvent(.answered, run: 7, note: String(repeating: "A long answer. ", count: 20)), generation: model.generation)
        try draw(model, "execute-answered")
    }

    func testReturnSendsAndEscapeClosesTheField() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let hud = HUDController()
        hud.typing = true
        hud.text = "Click File"
        var sent = 0, cancelled = 0
        let field = try focusedEditor(of: HUDView(model: model, hud: hud, type: {}, submit: { sent += 1 }, cancel: { cancelled += 1 }))
        field.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual([sent, cancelled], [0, 1])
        field.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual([sent, cancelled], [1, 1])
    }

    func testDrawsRecordingBadgeWithoutChangingCapsuleSize() async throws {
        let model = await connectedModel(FakeBackend(grants: .execute))
        await model.startExecute()
        let off = try draw(model, "recording-off")
        model.toggleRecording()
        XCTAssertTrue(model.isRecording)
        let on = try draw(model, "recording-on")
        XCTAssertEqual(on, off, "recording dot sits on the Viki icon without growing the pill")
    }

    func testDrawsUnavailableTargetWhileLiveTalkKeepsListening() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        backend.savedHandsFreeSpeechMode = HandsFreeSpeechMode.live.rawValue
        let model = await connectedModel(backend)
        await model.startExecute()
        await model.toggleTalk()
        try XCTUnwrap(backend.runs.last?.continuousStatuses.last)(.ready)
        await drainMain()
        let listening = try draw(model, "live-listening")
        let note = "I couldn't find the requested sample. The first sample is visible."
        model.receive(LabEvent(.failed, run: 1, reason: .targetUnavailable, note: note), generation: model.generation)
        XCTAssertTrue(model.talking)
        XCTAssertEqual(model.hud.title, "Not Completed")
        XCTAssertEqual(model.hud.detail, note)
        XCTAssertFalse(model.canContinue)
        let terminal = try draw(model, "live-target-unavailable")
        XCTAssertGreaterThan(terminal.height, listening.height)
        model.endSession()
    }
}
