import SwiftUI
import os

extension FileHandle {
    func readLog(_ receive: (String) -> Void) {
        var pending = Data()
        var eof = false
        repeat {
            // The dispatch block stays alive for the entire session.
            autoreleasepool {
                let chunk = availableData
                eof = chunk.isEmpty
                pending.append(chunk)
                let end: Int
                if eof {
                    end = pending.endIndex
                } else if let newline = chunk.lastIndex(of: 10) {
                    end = pending.endIndex - (chunk.endIndex - newline - 1)
                } else if pending.count > 65_536 {
                    // Keep the last (possibly partial) UTF-8 scalar and any trailing CR.
                    end = pending.suffix(4).lastIndex { $0 & 0xc0 != 0x80 } ?? pending.endIndex
                } else {
                    return
                }
                guard end > pending.startIndex else { return }
                receive(String(decoding: pending[..<end], as: UTF8.self))
                pending.removeSubrange(..<end)
            }
        } while !eof
    }
}

@MainActor @Observable
final class Console: NSObject, @preconcurrency NSLayoutManagerDelegate {
    let scrollView = NSTextView.scrollableTextView()
    private var text: NSTextView { scrollView.documentView as! NSTextView }
    private let style = NSMutableParagraphStyle()
    private nonisolated let pending = OSAllocatedUnfairLock(uncheckedState: (text: NSMutableString(), trimmed: false))
    private let matchStyle: [NSAttributedString.Key: NSColor] = [
        .backgroundColor: .systemYellow.withAlphaComponent(0.32), .foregroundColor: .black
    ]
    private(set) var isEmpty = true
    private var query = ""
    private var matches = [NSRange]()
    private(set) var current = 0
    var matchCount: Int { matches.count }

    override init() {
        super.init()
        text.layoutManager?.delegate = self
        text.layoutManager?.allowsNonContiguousLayout = true
        style.lineSpacing = 3
        text.isEditable = false
        text.isRichText = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 6, height: 8)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
    }

    private nonisolated static func trim(_ string: NSMutableString) -> Int {
        guard string.length > 300_000 else { return 0 }
        let excess = NSRange(location: 0, length: string.length - 250_000)
        let removed = string.rangeOfComposedCharacterSequences(for: excess)
        string.deleteCharacters(in: removed)
        return removed.length
    }

    nonisolated func append(_ output: String) {
        let line = output.utf8.contains(13) ? output.replacingOccurrences(of: "\r\n", with: "\n") : output
        let first = pending.withLock { batch in
            let first = batch.text.length == 0
            batch.text.append(line)
            if Self.trim(batch.text) > 0 { batch.trimmed = true }
            return first
        }
        // Only the first write schedules a refresh. Hidden windows drain on reopen.
        if first {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
                if self.text.window?.isVisible == true { self.flush() }
            }
        }
    }

    func flush() {
        let batch = pending.withLock { batch in
            defer { batch = (NSMutableString(), false) }
            return (text: batch.text as String, trimmed: batch.trimmed)
        }
        guard !batch.text.isEmpty, let storage = text.textStorage else { return }
        let follow = query.isEmpty && text.window?.isVisible == true && text.visibleRect.maxY >= text.bounds.maxY - 2
        let start = storage.length
        let output = NSAttributedString(string: batch.text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .paragraphStyle: style,
            .foregroundColor: NSColor.textColor
        ])
        let removed: Int
        if batch.trimmed {
            storage.setAttributedString(output)
            removed = start
        } else {
            storage.beginEditing()
            storage.append(output)
            removed = Self.trim(storage.mutableString)
            storage.endEditing()
        }
        if !query.isEmpty { updateMatches(start: start, removed: removed) }
        if isEmpty { isEmpty = false }
        if follow { scrollToEnd() }
    }

    func scrollToEnd() {
        text.scrollToEndOfDocument(nil)
    }

    func find(_ value: String, selectingNear location: Int = 0) {
        guard !value.isEmpty || !query.isEmpty else { return }
        query = value
        text.needsDisplay = true
        matches.removeAll()
        current = 0
        scan(from: 0, selectingNear: location)
    }

    private func updateMatches(start: Int, removed: Int) {
        if removed > 0 {
            let kept = matches.drop { $0.upperBound <= removed }
            // Cutting through a match can shift the next non-overlapping match.
            if let first = kept.first, first.location < removed {
                find(query, selectingNear: matches[current].location - removed)
                return
            }
            let selected = current - (matches.count - kept.count)
            matches = kept.map { NSRange(location: $0.location - removed, length: $0.length) }
            current = max(0, selected)
            if selected < 0 { moveMatch(by: 0) }
        }
        // A match can straddle two chunks of a running process's output.
        scan(from: max(matches.last?.upperBound ?? 0, start - removed - query.utf16.count + 1))
    }

    private func scan(from start: Int, selectingNear location: Int = 0) {
        let query = query
        guard !query.isEmpty else { return }
        let string = text.string as NSString
        let first = matches.isEmpty
        var found = [NSRange]()
        var offset = start
        while offset < string.length {
            let range = string.range(of: query, options: [.caseInsensitive, .literal],
                                     range: NSRange(location: offset, length: string.length - offset))
            guard range.location != NSNotFound else { break }
            found.append(range)
            offset = range.upperBound
        }
        guard !found.isEmpty else { return }
        matches.append(contentsOf: found)
        if first { moveMatch(by: matches.firstIndex { $0.location >= location } ?? 0) }
    }

    func moveMatch(by step: Int) {
        guard !matches.isEmpty else { return }
        current = (current + step + matches.count) % matches.count
        text.needsDisplay = true
        text.scrollRangeToVisible(matches[current])
    }

    // Provide highlights as AppKit draws, without laying out every offscreen match.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
                       forDrawingToScreen screen: Bool, atCharacterIndex index: Int,
                       effectiveRange range: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
        let matches = matches
        guard screen, let range, !matches.isEmpty else { return attrs }
        var low = 0, high = matches.count
        while low < high {
            let mid = (low + high) / 2
            if matches[mid].upperBound <= index { low = mid + 1 }
            else { high = mid }
        }
        if low < matches.count, matches[low].contains(index) {
            range.pointee = NSIntersectionRange(range.pointee, matches[low])
            return low == current ? [.backgroundColor: NSColor.systemYellow, .foregroundColor: NSColor.black] : matchStyle
        }
        let end = low < matches.count ? min(matches[low].location, range.pointee.upperBound) : range.pointee.upperBound
        range.pointee = NSRange(location: index, length: end - index)
        return attrs
    }

    func clear() {
        pending.withLock { $0 = (NSMutableString(), false) }
        text.string = ""
        matches.removeAll()
        current = 0
        isEmpty = true
    }

    func copy() {
        flush()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text.string, forType: .string)
    }
}

struct ConsoleView: NSViewRepresentable {
    let console: Console

    func makeNSView(context: Context) -> NSScrollView { console.scrollView }
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
