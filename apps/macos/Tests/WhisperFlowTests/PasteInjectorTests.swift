import AppKit
import Foundation
import Testing
@testable import WhisperFlow

@MainActor
@Suite("PasteInjectorTests")
struct PasteInjectorTests {
    private func makePrivatePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("com.whisperflow.tests.\(UUID().uuidString)"))
    }

    @Test("Snapshot and restore preserve multi-type pasteboard items")
    func testSnapshotAndRestorePreservesMultiTypeItem() {
        let pb = makePrivatePasteboard()
        defer { pb.releaseGlobally() }

        let customType = NSPasteboard.PasteboardType("com.whisperflow.test.binary")
        let binaryPayload = Data([0x01, 0x02, 0xFE, 0xFF, 0x42])
        let rtfPayload = Data("{\\rtf1\\ansi Hello}".utf8)
        let stringPayload = "Original clipboard text"

        let item = NSPasteboardItem()
        item.setString(stringPayload, forType: .string)
        item.setData(rtfPayload, forType: .rtf)
        item.setData(binaryPayload, forType: customType)

        pb.clearContents()
        #expect(pb.writeObjects([item]))

        let snapshot = PasteInjector.snapshot(from: pb)

        pb.clearContents()
        pb.setString("Dictated text", forType: .string)
        let expectedChangeCount = pb.changeCount
        #expect(pb.string(forType: .string) == "Dictated text")
        #expect(pb.data(forType: customType) == nil)

        let restored = PasteInjector.restore(
            snapshot,
            to: pb,
            onlyIfChangeCountEquals: expectedChangeCount
        )
        #expect(restored == true)
        #expect(pb.string(forType: .string) == stringPayload)
        #expect(pb.data(forType: .rtf) == rtfPayload)
        #expect(pb.data(forType: customType) == binaryPayload)
    }

    @Test("Restore is skipped when changeCount advances externally")
    func testRestoreSkippedWhenChangeCountChangesExternally() {
        let pb = makePrivatePasteboard()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("Before dictation", forType: .string)
        let snapshot = PasteInjector.snapshot(from: pb)

        pb.clearContents()
        pb.setString("Dictated text", forType: .string)
        let changeCountAfterInject = pb.changeCount

        pb.clearContents()
        pb.setString("User copied something new", forType: .string)
        #expect(pb.changeCount != changeCountAfterInject)

        let restored = PasteInjector.restore(
            snapshot,
            to: pb,
            onlyIfChangeCountEquals: changeCountAfterInject
        )
        #expect(restored == false)
        #expect(pb.string(forType: .string) == "User copied something new")
    }

    @Test("Restore clears pasteboard when original clipboard was empty")
    func testRestoreClearsEmptyOriginalClipboard() {
        let pb = makePrivatePasteboard()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        let snapshot = PasteInjector.snapshot(from: pb)
        #expect(snapshot.items.isEmpty)

        pb.setString("Temporary dictated text", forType: .string)
        let expectedChangeCount = pb.changeCount

        let restored = PasteInjector.restore(
            snapshot,
            to: pb,
            onlyIfChangeCountEquals: expectedChangeCount
        )
        #expect(restored == true)
        #expect(pb.string(forType: .string) == nil)
        #expect((pb.pasteboardItems ?? []).isEmpty)
    }

    @Test("Inject writes text, invokes paste callback, and restores after delay")
    func testInjectRestoresAfterDelay() async throws {
        let pb = makePrivatePasteboard()
        defer { pb.releaseGlobally() }

        let customType = NSPasteboard.PasteboardType("com.whisperflow.test.inject")
        let customData = Data("rich-payload".utf8)
        let originalItem = NSPasteboardItem()
        originalItem.setString("Original", forType: .string)
        originalItem.setData(customData, forType: customType)

        pb.clearContents()
        #expect(pb.writeObjects([originalItem]))

        var pastedTextSeenDuringCallback: String?
        PasteInjector.inject(
            text: "Привет, ClickHouse!",
            pasteboard: pb,
            restoreDelay: 0.05,
            postPaste: {
                pastedTextSeenDuringCallback = pb.string(forType: .string)
            }
        )

        #expect(pastedTextSeenDuringCallback == "Привет, ClickHouse!")

        try await Task.sleep(nanoseconds: 150_000_000)

        #expect(pb.string(forType: .string) == "Original")
        #expect(pb.data(forType: customType) == customData)
    }

    @Test("Inject does not clobber external copy made during restore delay")
    func testInjectSkipsRestoreIfUserCopiesDuringDelay() async throws {
        let pb = makePrivatePasteboard()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("Original", forType: .string)

        PasteInjector.inject(
            text: "Dictated",
            pasteboard: pb,
            restoreDelay: 0.05,
            postPaste: {
                pb.clearContents()
                pb.setString("External user copy", forType: .string)
            }
        )

        try await Task.sleep(nanoseconds: 150_000_000)

        #expect(pb.string(forType: .string) == "External user copy")
    }
}
