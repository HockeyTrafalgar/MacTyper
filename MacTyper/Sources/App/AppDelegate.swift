import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController!
    private var overlay: OverlayController!
    private var audio: AudioCapture!
    private var pasteService: PasteService!
    private var controller: DictationController!
    private var hotkeys: HotkeyMonitor!
    private var mouse: MouseLongPressMonitor!

    private var settingsWindow: NSWindow?
    private var historyWindow: NSWindow?
    private var tapRetryTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.app.info("MacTyper starting")
        Permissions.logStatus()
        MediaPauser.restoreVolumeAfterCrash()

        overlay = OverlayController()
        audio = AudioCapture()
        pasteService = PasteService()
        controller = DictationController(audio: audio, paste: pasteService, overlay: overlay)
        DictationControllerShared.instance = controller

        statusItem = StatusItemController()
        statusItem.onToggleDictation = { [weak self] in self?.controller.toggleFromMenu() }
        statusItem.onOpenSettings = { [weak self] in self?.showSettings() }
        statusItem.onOpenHistory = { [weak self] in self?.showHistory() }
        controller.onStateChange = { [weak self] recording in
            self?.statusItem.setRecording(recording)
        }

        hotkeys = HotkeyMonitor()
        hotkeys.controller = controller
        mouse = MouseLongPressMonitor()
        mouse.controller = controller

        NotificationCenter.default.addObserver(
            forName: .macTyperNeedsAPIKey, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.showSettings() }
        }

        // Debug/testing hook: `notifyutil`-free way to toggle dictation from
        // scripts (used by the test harness; harmless locally).
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.timurvalishev.mactyper.toggle"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Log.app.info("toggle via distributed notification")
            Task { @MainActor in self?.controller.toggleFromMenu() }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.timurvalishev.mactyper.history"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.showHistory() }
        }

        // Debug/testing hook: select a capture mic by UID (the `object` of
        // the notification), same path as the Settings picker.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.timurvalishev.mactyper.setMic"),
            object: nil, queue: .main
        ) { [weak self] note in
            let uid = note.object as? String ?? ""
            Log.app.info("setMic via distributed notification: '\(uid, privacy: .public)'")
            AppSettings.shared.microphoneUID = uid
            self?.audio.preferredDeviceChanged()
        }

        // Microphone: prompt from onboarding/launch, not mid-first-dictation.
        if !Permissions.microphoneGranted {
            Permissions.requestMicrophone { granted in
                Log.app.info("microphone request → \(granted)")
            }
        }
        // Register with TCC so MacTyper appears in the Input Monitoring
        // list right away (the row does not exist until the app asks).
        if !Permissions.inputMonitoringGranted {
            Permissions.requestInputMonitoring()
        }
        audio.start()
        AppSettings.shared.repairLoginItemPathIfNeeded()

        startInputMonitors()

        if !Permissions.allGranted || AppSettings.shared.apiKey.isEmpty {
            showSettings()
        }
        Log.app.info("🟢 ready — hold Right ⌘ to talk")
    }

    /// Create the event taps; retry every 3 s while Input Monitoring is
    /// missing (a tap created before the grant stays dead — recreate once
    /// events can actually flow).
    private func startInputMonitors() {
        // A tap created without Input Monitoring may "succeed" and then be
        // silently disabled by the system on the first event — preflight is
        // the real health signal, tapCreate alone is not.
        let listenGranted = Permissions.inputMonitoringGranted
        let keyboardOK = hotkeys.start() && listenGranted
        var mouseOK = listenGranted
        if AppSettings.shared.mouseTriggerEnabled {
            mouseOK = mouse.start() && listenGranted
        }
        if keyboardOK && mouseOK {
            tapRetryTimer?.invalidate()
            tapRetryTimer = nil
        } else if tapRetryTimer == nil {
            Log.app.warning("event taps unavailable — retrying every 3 s until Input Monitoring is granted")
            tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.startInputMonitors() }
            }
        }
    }

    /// Called from Settings when the mouse-trigger toggle changes.
    func reconfigureMouseTrigger() {
        if AppSettings.shared.mouseTriggerEnabled {
            mouse.start()
        } else {
            mouse.stop()
        }
    }

    // MARK: - Windows

    private func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(
                onMouseTriggerChanged: { [weak self] in
                    self?.reconfigureMouseTrigger()
                },
                onAllPermissionsGranted: { [weak self] in
                    // Permissions may have just gone live — make sure the taps exist.
                    self?.startInputMonitors()
                },
                onMicrophoneChanged: { [weak self] in
                    self?.audio.preferredDeviceChanged()
                })
            let win = NSWindow(contentViewController: NSHostingController(rootView: view))
            win.title = "MacTyper Settings"
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.isReleasedWhenClosed = false
            settingsWindow = win
        }
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showHistory() {
        if historyWindow == nil {
            let win = NSWindow(contentViewController: NSHostingController(rootView: HistoryView()))
            win.title = "Dictation History"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.setContentSize(NSSize(width: 560, height: 480))
            win.isReleasedWhenClosed = false
            if !win.setFrameUsingName("DictationHistory") { win.center() }
            win.setFrameAutosaveName("DictationHistory")
            historyWindow = win
        }
        historyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys?.stop()
        mouse?.stop()
        MediaPauser.shared.resumeNowIfPaused()
    }
}

// MARK: - Entry point

@main
struct MacTyperMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // LSUIElement — no Dock icon
        app.mainMenu = makeMainMenu()
        installEditKeyFallback()
        app.run()
    }

    /// Belt-and-suspenders for Edit shortcuts in our own windows: menu key-
    /// equivalent dispatch can be unreliable in accessory apps, so handle
    /// ⌘V/⌘C/⌘X/⌘A/⌘Z directly by sending the standard responder actions.
    private static func installEditKeyFallback() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods == .command || mods == [.command, .shift] else { return event }
            let key = event.charactersIgnoringModifiers?.lowercased()
            let action: Selector?
            switch key {
            case "v": action = #selector(NSText.paste(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "x": action = #selector(NSText.cut(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = mods.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
            default: action = nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: nil) {
                return nil  // handled
            }
            return event
        }
    }

    /// Even a menu-bar app needs a main menu: ⌘V/⌘C/⌘X/⌘A in text fields
    /// (e.g. the API-key field) are dispatched through the Edit menu's key
    /// equivalents and silently do nothing without one.
    private static func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Close Window",
                        action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit MacTyper",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All",
                         action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return mainMenu
    }
}
