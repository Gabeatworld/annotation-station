import AppKit
import Carbon

/// Bring the agent app to the front and post ⌘V (PLAN.md §2, M3).
/// Only the two known targets get a paste; everything else is clipboard-only (§8).
///
/// Target choice deviates from the plan on purpose: the app that was frontmost before the
/// overlay is the thing being annotated (a browser, Figma…), not the agent. So the target is
/// the most recently used *running* known target, wherever it is (other window, other display).
enum AutoPaste {
    /// Where Send pastes, in priority order when none has been used recently.
    ///
    /// Configurable rather than hardcoded, because the terminal people live in changes:
    ///
    ///     defaults write com.gabe.annotation-station pasteTargets -array \
    ///         com.anthropic.claudefordesktop com.mitchellh.ghostty com.github.Electron
    ///
    /// Find an app's id with `osascript -e 'id of app "Name"'`. Note that an Electron app run
    /// unpackaged from source reports `com.github.Electron`, which every other unpackaged
    /// Electron app on the machine reports too — adding it points Send at whichever of them was
    /// frontmost last, so only do it if that is a trade you want.
    static let defaultTargetsByPriority: [String] = [
        "com.anthropic.claudefordesktop",   // Claude Desktop (Code tab)
        "com.mitchellh.ghostty",            // Ghostty
    ]

    static var knownTargetsByPriority: [String] {
        let configured = (UserDefaults.standard.stringArray(forKey: "pasteTargets") ?? [])
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return configured.isEmpty ? defaultTargetsByPriority : configured
    }

    static var knownTargets: Set<String> { Set(knownTargetsByPriority) }

    /// Attach the annotated PNGs to the clipboard alongside the prompt, for sends that are
    /// copy-only — where no known target is going to read the paths off this disk.
    ///
    ///     defaults write com.gabe.annotation-station attachImages -bool true
    ///
    /// It deliberately does not apply when Send is pasting into a known target. Those are agents
    /// on this Mac that open the files themselves, and a clipboard carrying both text and files
    /// makes some apps take the files and drop the prompt.
    static var attachesImages: Bool {
        UserDefaults.standard.bool(forKey: "attachImages")
    }

    enum Outcome {
        /// ⌘V was posted to this app. Whether it acted on it is not observable from here — the
        /// old name for this case was `pasted`, which read as confirmation it never was.
        case sentPaste(String)
        case copiedOnly(reason: String)
    }

    static func isKnownTarget(_ app: NSRunningApplication?) -> Bool {
        guard let id = app?.bundleIdentifier else { return false }
        return knownTargets.contains(id)
    }

    /// Activates `app`, waits for it to become active (≤ 1 s), then posts ⌘V.
    /// Needs Accessibility; if missing, shows the system prompt once and reports `copiedOnly`.
    static func paste(into app: NSRunningApplication, completion: @escaping (Outcome) -> Void) {
        guard Permissions.hasAccessibility() else {
            Permissions.requestAccessibility()
            completion(.copiedOnly(reason: "Accessibility not granted"))
            return
        }
        let name = app.localizedName ?? app.bundleIdentifier ?? "target"
        app.activate(from: .current, options: [])
        waitUntilActive(app, attemptsLeft: 20) { active in
            guard active else {
                completion(.copiedOnly(reason: "\(name) did not become active"))
                return
            }
            // Settle so the target's key window is ready for input. Electron needs noticeably
            // longer than a Cocoa app to focus its web contents after activating.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if postCommandV() {
                    completion(.sentPaste(name))
                } else {
                    completion(.copiedOnly(reason: "could not synthesize ⌘V"))
                }
            }
        }
    }

    private static func waitUntilActive(_ app: NSRunningApplication, attemptsLeft: Int, completion: @escaping (Bool) -> Void) {
        if app.isActive { completion(true); return }
        guard attemptsLeft > 0 else { completion(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            waitUntilActive(app, attemptsLeft: attemptsLeft - 1, completion: completion)
        }
    }

    /// Posts ⌘V as four events, the way a keyboard does: Command down, V down, V up, Command up.
    ///
    /// Setting `.maskCommand` on the V events alone is enough for a native Cocoa app — Claude
    /// Desktop and Ghostty both took it — but not for a Chromium one. Chromium tracks modifier
    /// state from real flagsChanged events, so without a Command key event of its own it sees a
    /// bare "v" and types the letter, or ignores it. Electron apps are Chromium.
    ///
    /// Returns whether the events were *posted*. Nothing here can confirm the target acted on
    /// them; only the user can see that.
    private static func postCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let commandDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: true),
              let vDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let vUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: false)
        else { return false }

        commandDown.flags = .maskCommand
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand
        commandUp.flags = []

        for event in [commandDown, vDown, vUp, commandUp] {
            event.post(tap: .cghidEventTap)
            // Chromium drops a chord delivered in one batch; a frame between events is enough.
            usleep(12_000)
        }
        return true
    }
}

/// Remembers which known target the user touched last so Send goes there.
final class PasteTargetTracker {
    private var lastUsed: NSRunningApplication?
    private var observer: NSObjectProtocol?

    init() {
        if let front = NSWorkspace.shared.frontmostApplication, AutoPaste.isKnownTarget(front) {
            lastUsed = front
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  AutoPaste.isKnownTarget(app) else { return }
            self?.lastUsed = app
        }
    }

    deinit {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    /// The most recently used running target, else any running target by priority, else nil.
    func currentTarget() -> NSRunningApplication? {
        if let app = lastUsed, !app.isTerminated { return app }
        lastUsed = nil
        let running = NSWorkspace.shared.runningApplications
        for id in AutoPaste.knownTargetsByPriority {
            if let app = running.first(where: { $0.bundleIdentifier == id && !$0.isTerminated }) { return app }
        }
        return nil
    }
}
