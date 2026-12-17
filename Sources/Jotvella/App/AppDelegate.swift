import AppKit

/// Bridges AppKit reopen events (Dock click, Finder relaunch) back to SwiftUI so
/// the main window can be recreated after every window has been closed.
@MainActor
enum WindowLaunchCoordinator {
    static var openMainWindow: (() -> Void)?
}

@MainActor
final class JotvellaAppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the store exists. Quitting saves through it first.
    static weak var store: NotebookStore?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store = Self.store else { return .terminateNow }
        store.saveNow()
        guard let reason = store.saveError else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Your latest changes could not be saved"
        alert.informativeText = "\(reason)\n\nIf you quit now, they will be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        DispatchQueue.main.async {
            if let window = sender.windows.first(where: { $0.canBecomeKey }) {
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
            } else {
                WindowLaunchCoordinator.openMainWindow?()
            }
            sender.activate(ignoringOtherApps: true)
        }
        return false
    }
}
