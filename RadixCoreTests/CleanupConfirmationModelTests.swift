import Foundation
import os
import Testing

@testable import RadixCore

@MainActor
struct CleanupConfirmationModelTests {
    private let file = makeTestFileNode(
        id: "/scan/file", name: "file", fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSince1970: 1))
    )

    private func prepare(_ model: CleanupConfirmationModel, canAsk: () throws -> Bool = { true }) async throws {
        try await model.prepare(
            marks: [.init(node: file, scannedAt: .now)], action: .moveToTrash, trashSafetyPolicy: .live(), canAsk: canAsk
        )
    }

    @Test
    func testPreparingAsksAboutTheMarks() async throws {
        let model = CleanupConfirmationModel(systemActions: .inert)
        var changes: [String] = []
        model.onChange = { changes.append("question") }
        model.onPreparingChange = { [weak model] in changes.append(model?.isPreparing == true ? "started" : "ended") }

        try await prepare(model) {
            #expect(model.isPreparing)
            return true
        }

        #expect(changes == ["started", "question", "ended"])
        #expect(model.discardPileSelection?.nodes == [file])
        model.cancelSelection()
        #expect(model.selection == nil)
    }

    @Test
    func testPreparingDoesNotAskWhenThatIsNoLongerAllowed() async throws {
        let model = CleanupConfirmationModel(systemActions: .inert)
        try await prepare(model) { false }
        #expect(model.selection == nil)
        await #expect(throws: FileActionError.self) { try await prepare(model) { throw FileActionError.readOnlyMode } }
        #expect(model.selection == nil)
        #expect(!model.isPreparing)

        // Another question is open.
        model.ask(about: .init(nodes: [file]))
        try await prepare(model) {
            Issue.record("There is nothing to allow")
            return true
        }
        #expect(model.selection?.discardPileBatch == nil)
        #expect(model.discardPileSelection == nil)
    }

    @Test
    func testCancelledPreparationDoesNotAskOrEndTheNextOne() async throws {
        let started = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { _ in
            started.withLock { $0 += 1 }
            gate.wait()
            return .matches
        }
        let model = CleanupConfirmationModel(systemActions: actions)
        let first = Task { try await prepare(model) }
        try await waitUntil("the first check starts") { started.withLock { $0 } == 1 }
        model.cancelPreparation()
        #expect(!model.isPreparing)
        let second = Task { try await prepare(model) }
        try await waitUntil("the second check starts") { started.withLock { $0 } == 2 }

        gate.signal()
        gate.signal()
        // The first one can end either way, depending on when it notices.
        _ = await first.result
        try await second.value
        #expect(model.discardPileSelection?.nodes == [file])
        #expect(!model.isPreparing)
    }

    @Test
    func testWarnsOnlyAboutCloudStorage() {
        let model = CleanupConfirmationModel(systemActions: .inert)
        #expect(!model.warnAboutCloudStorage(for: .addToDiscardPile([file]), nodes: [file]))
        #expect(model.cloudWarning == nil)

        // Where an item really is counts too.
        let cloudURL = URL(filePath: "/Users/alex/Library/CloudStorage/Dropbox/file")
        #expect(model.warnAboutCloudStorage(for: .cleanup(.init(nodes: [file])), nodes: [file], and: [cloudURL]))
        #expect(model.cloudWarning?.kind == .moveToTrash)
        #expect(model.cloudWarning?.nodes == [file])
        model.cancelCloudWarning()
        #expect(model.cloudWarning == nil)
    }
}
