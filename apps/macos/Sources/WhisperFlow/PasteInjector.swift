import AppKit
import CoreGraphics
import Foundation

public struct ClipboardSnapshot: Equatable, Sendable {
    public struct Representation: Equatable, Sendable {
        public let typeRawValue: String
        public let data: Data

        public init(typeRawValue: String, data: Data) {
            self.typeRawValue = typeRawValue
            self.data = data
        }
    }

    public struct Item: Equatable, Sendable {
        public let representations: [Representation]

        public init(representations: [Representation]) {
            self.representations = representations
        }
    }

    public let items: [Item]

    public init(items: [Item]) {
        self.items = items
    }
}

public enum PasteInjector {
    public static let defaultRestoreDelay: TimeInterval = 0.15

    @MainActor
    public static func inject(text: String) {
        inject(
            text: text,
            pasteboard: .general,
            restoreDelay: defaultRestoreDelay,
            postPaste: postCommandV
        )
    }

    @MainActor
    public static func inject(
        text: String,
        pasteboard: NSPasteboard,
        restoreDelay: TimeInterval = defaultRestoreDelay,
        postPaste: () -> Void = postCommandV
    ) {
        let saved = snapshot(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let expectedChangeCount = pasteboard.changeCount

        postPaste()

        let pasteboardNameRaw = pasteboard.name.rawValue
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            let target = NSPasteboard(name: NSPasteboard.Name(rawValue: pasteboardNameRaw))
            _ = restore(saved, to: target, onlyIfChangeCountEquals: expectedChangeCount)
        }
    }

    @MainActor
    public static func snapshot(from pasteboard: NSPasteboard = .general) -> ClipboardSnapshot {
        let items: [ClipboardSnapshot.Item] = (pasteboard.pasteboardItems ?? []).compactMap { item in
            var representations: [ClipboardSnapshot.Representation] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    representations.append(
                        ClipboardSnapshot.Representation(typeRawValue: type.rawValue, data: data)
                    )
                }
            }
            guard !representations.isEmpty else { return nil }
            return ClipboardSnapshot.Item(representations: representations)
        }
        return ClipboardSnapshot(items: items)
    }

    @MainActor
    @discardableResult
    public static func restore(
        _ snapshot: ClipboardSnapshot,
        to pasteboard: NSPasteboard = .general,
        onlyIfChangeCountEquals expectedChangeCount: Int? = nil
    ) -> Bool {
        if let expectedChangeCount, pasteboard.changeCount != expectedChangeCount {
            return false
        }

        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else {
            return true
        }

        let restoredItems: [NSPasteboardItem] = snapshot.items.map { itemSnapshot in
            let pbItem = NSPasteboardItem()
            for representation in itemSnapshot.representations {
                let type = NSPasteboard.PasteboardType(rawValue: representation.typeRawValue)
                pbItem.setData(representation.data, forType: type)
            }
            return pbItem
        }
        pasteboard.writeObjects(restoredItems)
        return true
    }

    public static func postCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKeyCode: CGKeyCode = 9

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else {
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}
