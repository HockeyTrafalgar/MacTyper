import Foundation
import AppKit
import CoreGraphics

/// Delivers the transcript: pasteboard → synthetic Cmd+V → conditional
/// clipboard restore. Ported from `_paste_text` + the clipboard-session
/// logic in the Python reference.
///
/// The transcript goes on the pasteboard as a *promise* (lazy data
/// provider), so we learn the moment the target app actually reads it.
/// That read is the only reliable proof the Cmd+V landed: the clipboard is
/// restored only after it, and when nothing reads the text the paste is
/// reported as lost and the transcript stays on the clipboard — instead of
/// a busy target processing the keystroke late and pasting the restored
/// old clipboard, or the text silently going nowhere.
final class PasteService {
    enum Outcome {
        /// The target read the transcript off the pasteboard.
        case delivered
        /// Cmd+V was posted but nothing read the pasteboard in time — the
        /// text is still on the clipboard for a manual Cmd+V.
        case notConsumed
        /// macOS refused the synthetic keystroke (Accessibility).
        case blocked
    }

    /// How long a target may take to read the pasteboard after Cmd+V
    /// before the paste is reported as lost.
    private static let consumeTimeoutS: TimeInterval = 3
    private let settings = AppSettings.shared

    // Per-session clipboard snapshot: complete pasteboard items (every
    // type's data), so images, files and rich text survive the restore —
    // not just plain strings.
    private var originalItems: [[NSPasteboard.PasteboardType: Data]] = []
    private var provider: PromisedText?
    private var writeChangeCount = 0
    /// True while we read the pasteboard ourselves (snapshot), so our own
    /// read of a still-pending promise isn't mistaken for the target's.
    private var selfReading = false

    // Throttle for on-the-spot TCC re-registration (at most one
    // CGRequestPostEventAccess per minute while access is broken).
    private var lastPostAccessRequest = Date.distantPast

    /// Snapshot the user's clipboard at dictation-session start — the only
    /// moment it still holds THEIR content.
    func sessionBegin() {
        originalItems = []
        guard settings.restoreClipboard else { return }
        selfReading = true
        defer { selfReading = false }
        for item in NSPasteboard.general.pasteboardItems ?? [] {
            var payload: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // Lazily-promised types can return nil; keep what we can.
                if let data = item.data(forType: type) {
                    payload[type] = data
                }
            }
            if !payload.isEmpty { originalItems.append(payload) }
        }
        Log.paste.debug("clipboard snapshot: \(self.originalItems.count) item(s)")
    }

    /// Paste `text` into the focused app. `completion` (main queue) reports
    /// whether the target actually read it; on `.delivered` the session's
    /// clipboard snapshot is restored after `clipboardRestoreDelayS`.
    func paste(_ text: String, completion: @escaping (Outcome) -> Void = { _ in }) {
        guard !text.isEmpty else { completion(.delivered); return }
        let target = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        Log.paste.debug("pasting \(text.count) chars")
        let pb = NSPasteboard.general
        pb.clearContents()
        let promised = PromisedText(text: text)
        let item = NSPasteboardItem()
        item.setDataProvider(promised, forTypes: [.string])
        pb.writeObjects([item])
        provider = promised
        writeChangeCount = pb.changeCount
        Thread.sleep(forTimeInterval: 0.03)

        // Stale-TCC guard: re-register post-event access on the spot
        // (refreshes a stale grant, may pop the system prompt; throttled).
        if !CGPreflightPostEventAccess() {
            if Date().timeIntervalSince(lastPostAccessRequest) >= 60 {
                lastPostAccessRequest = Date()
                Log.paste.warning("paste blocked: no post-event access — re-registering with TCC")
                CGRequestPostEventAccess()
            }
            if !CGPreflightPostEventAccess() {
                Log.paste.warning("paste BLOCKED: no post-event access (Accessibility) — text left on clipboard for manual Cmd+V")
                completion(.blocked)
                return
            }
            Log.paste.info("post-event access recovered — pasting")
        }

        let postedAt = Date()
        let snapshot = originalItems  // a newer session may re-snapshot before the read
        var reported = false
        promised.onFirstRead = { [weak self] in
            guard let self, !self.selfReading else { return false }
            let ms = Int(Date().timeIntervalSince(postedAt) * 1000)
            Log.paste.info("paste read by target \(target, privacy: .public) after \(ms) ms")
            self.scheduleRestore(snapshot, after: promised)
            if !reported { reported = true; completion(.delivered) }
            return true
        }

        releaseStuckModifiers()
        let src = CGEventSource(stateID: .combinedSessionState)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        vUp?.flags = .maskCommand
        vDown?.post(tap: .cghidEventTap)
        vUp?.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.consumeTimeoutS) {
            guard !reported, !promised.wasRead else { return }
            reported = true
            // A late read still restores the clipboard (onFirstRead stays
            // armed); until then the transcript waits on the clipboard.
            Log.paste.warning("paste NOT read by target \(target, privacy: .public) within \(Self.consumeTimeoutS, format: .fixed(precision: 1)) s — text left on clipboard")
            completion(.notConsumed)
        }
    }

    /// Post key-ups for both Command keys so a still-held trigger modifier
    /// can't turn our synthetic V into a different shortcut.
    private func releaseStuckModifiers() {
        let src = CGEventSource(stateID: .combinedSessionState)
        for keyCode in [CGKeyCode(54), CGKeyCode(55)] {
            let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
            up?.post(tap: .cghidEventTap)
        }
    }

    /// Restore the pre-dictation clipboard a moment after the target read
    /// our text, only if the pasteboard still holds OUR write — never
    /// clobbers something the user copied after dictating. Compared by
    /// changeCount: reading the string back would itself fulfil the promise.
    private func scheduleRestore(_ items: [[NSPasteboard.PasteboardType: Data]], after promised: PromisedText) {
        guard settings.restoreClipboard, !items.isEmpty else { return }
        // Skip when the snapshot is just the same string we pasted.
        if items.count == 1,
           let data = items[0][.string],
           String(data: data, encoding: .utf8) == promised.text {
            return
        }
        let expected = writeChangeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + settings.clipboardRestoreDelayS) { [weak self] in
            let pb = NSPasteboard.general
            guard self?.provider === promised, pb.changeCount == expected else {
                Log.paste.debug("clipboard changed since our paste — not restoring")
                return
            }
            let restored = items.map { payload -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in payload {
                    item.setData(data, forType: type)
                }
                return item
            }
            pb.clearContents()
            if pb.writeObjects(restored) {
                Log.paste.debug("clipboard restored (\(items.count) item(s), incl. non-text types)")
            } else {
                Log.paste.warning("clipboard restore write failed")
            }
        }
    }
}

/// Lazily-provided pasteboard string: AppKit asks for the data only when
/// some app reads it, which is how a paste is confirmed to have landed.
private final class PromisedText: NSObject, NSPasteboardItemDataProvider {
    let text: String
    private(set) var wasRead = false
    /// Called on each read until it returns true (a read that counts).
    var onFirstRead: (() -> Bool)?

    init(text: String) { self.text = text }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        item.setString(text, forType: type)
        guard !wasRead, let onFirstRead else { return }
        if onFirstRead() {
            wasRead = true
            self.onFirstRead = nil
        }
    }
}
