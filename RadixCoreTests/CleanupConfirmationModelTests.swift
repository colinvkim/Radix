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
        let started = OSAllocatedUnfairLock(initialState: Set<String>())
        let gates = ["first": DispatchSemaphore(value: 0), "second": DispatchSemaphore(value: 0)]
        defer { gates.values.forEach { $0.signal() } }
        var actions = AppSystemActions.inert
        // The last step of a check, so a cancelled one still returns a result.
        actions.inspectContents = { url in
            started.withLock { _ = $0.insert(url.lastPathComponent) }
            gates[url.lastPathComponent]?.wait()
            return .init(newestChange: .init(timespec()), usesLocalClock: true, movedWhileRead: false)
        }
        let model = CleanupConfirmationModel(systemActions: actions)
        func prepare(_ name: String) -> Task<Void, any Error> {
            let node = makeTestFileNode(id: "/scan/" + name, name: name, fileIdentity: file.fileIdentity)
            return Task {
                try await model.prepare(
                    marks: [.init(node: node, scannedAt: .now)], action: .deletePermanently,
                    trashSafetyPolicy: .live(), canAsk: { true }
                )
            }
        }

        let first = prepare("first")
        try await waitUntil("the first check starts") { started.withLock { $0.contains("first") } }
        model.cancelPreparation()
        #expect(!model.isPreparing)
        // Its check may only start once the first one makes room for it.
        let second = prepare("second")
        try await waitUntil("the second preparation starts") { model.isPreparing }

        gates["first"]?.signal()
        try await first.value
        #expect(model.selection == nil)
        #expect(model.isPreparing)

        gates["second"]?.signal()
        try await second.value
        #expect(model.discardPileSelection?.nodes.map(\.name) == ["second"])
        #expect(!model.isPreparing)
    }

    @Test
    func testCancelledPreparationStopsReadingFiles() async throws {
        let inspected = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var actions = AppSystemActions.inert
        actions.inspectContents = { _ in
            inspected.withLock { $0 += 1 }
            gate.wait()
            return .init(newestChange: .init(timespec()), usesLocalClock: true, movedWhileRead: false)
        }
        let model = CleanupConfirmationModel(systemActions: actions)
        let marks = (1...3).map { index in
            DiscardPileState.Mark(
                node: makeTestFileNode(id: "/scan/\(index)", name: "\(index)", fileIdentity: file.fileIdentity), scannedAt: .now
            )
        }
        let preparation = Task {
            try await model.prepare(
                marks: marks, action: .deletePermanently, trashSafetyPolicy: .live(), canAsk: { true }
            )
        }
        try await waitUntil("the first file is read") { inspected.withLock { $0 } == 1 }
        model.cancelPreparation()
        for _ in marks { gate.signal() }

        await #expect(throws: CancellationError.self) { try await preparation.value }
        #expect(inspected.withLock { $0 } == 1)
        #expect(model.selection == nil)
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
