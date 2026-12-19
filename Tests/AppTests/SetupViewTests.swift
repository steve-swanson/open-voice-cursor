import Providers
import SwiftUI
import XCTest
@testable import SkySteerApp

/// The one setup view in the states a new user meets.
@MainActor final class SetupViewTests: XCTestCase {
    /// Returns the height, which the window follows.
    @discardableResult
    private func draw(_ model: AppModel, _ name: String,
                      expanded: Bool = false, speechExpanded: Bool = false) throws -> CGFloat {
        let view = ConnectView(model: model, start: {},
                               unfolded: expanded ? [.access: true, .openAI: true] : [:],
                               choosingTalkKey: expanded, choosingHandsFreeSpeech: expanded || speechExpanded)
        var height: CGFloat = 0
        for dark in [false, true] {
            let size = try render(view, dark: dark, name: "setup-\(name)-\(dark ? "dark" : "light")")
            XCTAssertEqual(size.width, 460)
            XCTAssertLessThan(size.height, 700, "\(name) fits a small laptop screen without scrolling")
            height = size.height
        }
        return height
    }

    func testDrawsEachStep() async throws {
        let backend = FakeBackend()
        let first = AppModel(backend: backend)
        await first.refreshPermissions()
        try draw(first, "1-first-launch")
        await first.check(.screen, request: true)
        try draw(first, "2-screen-refused")

        backend.grants = .execute
        await first.refreshPermissions()
        let connect = try draw(first, "3-connect")

        backend.visionError = ProviderError.unauthorized
        first.draft.key = "test-key"
        await first.verifyModel()
        XCTAssertGreaterThan(try draw(first, "4-wrong-key"), connect)

        backend.visionError = nil
        backend.grants = .executeAndTalk
        await first.refreshPermissions()
        await first.verifyModel()
        let ready = try draw(first, "5-ready-to-start")
        XCTAssertLessThan(ready, connect, "finished steps fold")

        await first.startExecute()
        try draw(first, "6-running")
        first.draft.effort = .noReasoning
        XCTAssertNotNil(first.notice)
        try draw(first, "7-ended")
        XCTAssertFalse(backend.permissionCalls.contains { $0.0 == .microphone && $0.1 })
    }

    func testDrawsEachModelWithItsEfforts() async throws {
        let backend = FakeBackend(grants: .execute)
        let model = AppModel(backend: backend)
        await model.refreshPermissions()
        for id in OpenAIModel.offered.map(\.id) + ["custom-model"] {
            model.draft.model = id
            try draw(model, "model-\(id)")
        }
    }

    /// The menu bar shows Viki as a template, so macOS tints it to match a light or dark bar.
    func testTheMenuBarIconIsVikiAsATemplate() throws {
        let image = VikiCloudView.menuBarImage()
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        for dark in [false, true] {
            let bar = Image(nsImage: image).renderingMode(.template).foregroundStyle(.primary)
                .frame(width: 30, height: 24).scaleEffect(4).frame(width: 120, height: 96)
            try render(bar, dark: dark, name: "menu-bar-\(dark ? "dark" : "light")")
        }
    }

    func testDrawsTheChoiceOfTalkKeys() async throws {
        let model = AppModel(backend: FakeBackend())
        model.talkKey = .rightOption
        for dark in [false, true] {
            try render(PreferencesCard(model: model, choosing: .constant(true), choosingHandsFreeSpeech: .constant(false))
                .frame(width: 420).padding(), dark: dark,
                       name: "talk-key-choice-\(dark ? "dark" : "light")")
        }
    }

    func testDrawsHandsFreeSpeechModesWithExpandedSettings() async throws {
        let backend = FakeBackend(grants: .executeAndTalk)
        let model = await connectedModel(backend)
        await model.refreshPermissions()
        for mode in HandsFreeSpeechMode.allCases {
            model.setHandsFreeSpeechMode(mode)
            try draw(model, "speech-\(mode.rawValue)", speechExpanded: true)
        }
        try draw(model, "live-start-warning")
        try draw(model, "speech-all-expanded", expanded: true)
        await model.startExecute()
        try draw(model, "speech-running", speechExpanded: true)
    }

    /// Return checks the model once Mac access is allowed and the key step is open, and never starts a session.
    func testReturnChecksTheModelAndNeverStarts() async throws {
        for checked in [false, true] {
            let backend = FakeBackend(grants: .execute)
            let model = AppModel(backend: backend)
            // With a key there, the password field does not take the keyboard.
            model.draft.key = "test-key"
            await model.refreshPermissions()
            if checked { await model.verifyModel() }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 460, height: 560), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ConnectView(model: model, start: { XCTFail("Return never starts Execute") }))
            window.contentView?.layoutSubtreeIfNeeded()
            await drainMain()
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                       charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertEqual(window.performKeyEquivalent(with: enter), !checked)
            await drainMain()
            XCTAssertEqual(backend.visionCalls, 1)
            XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
            XCTAssertFalse(window.isVisible)
        }
    }

    /// Drawing setup looks at permissions and never asks, checks or sends.
    func testOpeningSetupAsksForNothing() async throws {
        let backend = FakeBackend()
        try draw(AppModel(backend: backend), "opened")
        await drainMain()
        XCTAssertFalse(backend.permissionCalls.contains { $0.1 })
        XCTAssertEqual(backend.visionCalls, 0)
        XCTAssertTrue(backend.primedModels.isEmpty)
    }

    func testTheKeyFieldIsReadyForPaste() async throws {
        let model = AppModel(backend: FakeBackend(grants: .execute))
        await model.refreshPermissions()
        let setup = try focusedEditor(of: ConnectView(model: model, start: {}))
        XCTAssertTrue(setup.editor.delegate is NSSecureTextField)
    }
}
