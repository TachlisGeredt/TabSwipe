import AppKit
import Foundation
import TabSwipeCore

/// Coordinates permissions, event-driven browser monitoring, gesture tapping, and tab switching.
final class DaemonRunner {
    private let permissions = PermissionsManager()
    private let tabSwitcher = TabSwitcher()
    private let tabBoundary = BrowserTabBoundary()
    private let haptics = HapticFeedback()
    private let actionQueue = DispatchQueue(label: "com.tabswipe.action", qos: .userInteractive)
    private var workspaceMonitor: WorkspaceMonitor?
    private var gestureTap: GestureEventTap?
    private var activeBrowser: ActiveBrowser?
    private var signalSources: [DispatchSourceSignal] = []
    private var sessionObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var refreshRetryWorkItem: DispatchWorkItem?
    private var settleWorkItem: DispatchWorkItem?

    func run() {
        // Run as a completely invisible background agent (no Dock icon, no menu bar, no windows).
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        installSignalHandlers()
        log("TabSwipe daemon starting.")

        if !PermissionsManager.isTrusted() {
            log("Accessibility permission not granted; prompting macOS to register tabswipe and waiting (checking every 5s)...")
            PermissionsManager.requestPermissionPrompt()
        }

        permissions.waitUntilTrusted(intervalSeconds: 5.0) { [weak self] in
            self?.activate()
        }

        app.run()
    }

    private func activate() {
        let tap = GestureEventTap(onLog: { [weak self] message in
            self?.log(message)
        }) { [weak self] action in
            guard let self = self, let browser = self.activeBrowser else { return }
            self.actionQueue.async { [weak self] in
                guard let self = self else { return }
                if self.tabBoundary.isAtEdge(for: action, pid: browser.pid) {
                    self.haptics.wallBump()
                    return
                }
                self.tabSwitcher.perform(action, shortcuts: browser.shortcuts, targetPID: browser.pid)
                self.haptics.tap()
            }
        }

        guard tap.start() else {
            log("Failed to create CGEventTap even though Accessibility reported trusted; retrying in 5s.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.activate()
            }
            return
        }

        gestureTap = tap

        let monitor = WorkspaceMonitor { [weak self] browser in
            guard let self = self else { return }
            let previous = self.activeBrowser
            self.activeBrowser = browser
            self.gestureTap?.setEnabled(browser != nil)

            if previous != browser {
                if let browser = browser {
                    self.log("Focused browser: \(browser.localizedName) (\(browser.bundleIdentifier)); event tap enabled.")
                } else if previous != nil {
                    self.log("Focused app is not a supported browser; event tap disabled.")
                }
            }
        }
        workspaceMonitor = monitor
        monitor.start()
        installSessionObservers()

        log("TabSwipe active (event tap enabled only when a supported browser is focused).")
    }

    private func installSessionObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleSessionResume(reason: name.rawValue)
            }
            sessionObservers.append(obs)
        }

        let dnc = DistributedNotificationCenter.default()
        let unlockObs = dnc.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSessionResume(reason: "com.apple.screenIsUnlocked")
        }
        distributedObservers.append(unlockObs)
    }

    private func handleSessionResume(reason: String, attempt: Int = 1) {
        refreshRetryWorkItem?.cancel()
        refreshRetryWorkItem = nil

        log("Session resume (\(reason)); refreshing event tap (attempt \(attempt)).")
        let refreshed = gestureTap?.refresh() ?? false
        workspaceMonitor?.start()

        if !refreshed && attempt < 3 {
            let workItem = DispatchWorkItem { [weak self] in
                self?.handleSessionResume(reason: reason, attempt: attempt + 1)
            }
            refreshRetryWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        }

        // Schedule a settle pass after unlock/wake so frontmost app and WindowServer have stabilized.
        if attempt == 1 {
            settleWorkItem?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.log("Post-resume settle check; refreshing event tap and frontmost app.")
                self.gestureTap?.refresh()
                self.workspaceMonitor?.start()
            }
            settleWorkItem = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: settle)
        }
    }

    private func shutdown() {
        log("TabSwipe daemon stopping.")
        refreshRetryWorkItem?.cancel()
        refreshRetryWorkItem = nil
        settleWorkItem?.cancel()
        settleWorkItem = nil
        permissions.stopWaiting()
        for obs in sessionObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        sessionObservers.removeAll()
        for obs in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        distributedObservers.removeAll()
        workspaceMonitor?.stop()
        gestureTap?.stop()
        NSApplication.shared.terminate(nil)
    }

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.shutdown()
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func log(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
