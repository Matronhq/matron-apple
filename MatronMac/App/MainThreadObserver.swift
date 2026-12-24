import Foundation

/// Observes a notification and handles it on the main thread without ever
/// making the posting thread wait.
///
/// `addObserver(forName:object:queue: .main)` blocks a background poster
/// until the main thread has run the block. For `UserDefaults
/// .didChangeNotification` that turns every background defaults write into
/// a wait on the main thread, and a writer holding a lock the main thread
/// wants then deadlocks the app: `LaunchTimeline` writes its record under
/// its lock from the sync engine while the main thread waits for that lock
/// to record its own mark.
///
/// A notification posted on the main thread is handled at once, before the
/// post returns (a window's will-close handler still sees the window); one
/// posted elsewhere is handled on the next main-queue turn.
enum MainThreadObserver {
    static func add(_ center: NotificationCenter, _ name: Notification.Name,
                    handler: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        center.addObserver(forName: name, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { handler() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { handler() } }
            }
        }
    }
}
