import AppKit
import Foundation

/// Workspace notifications are delivered independently of SwiftUI windows.
/// Display sleep is deliberately not observed: it is not a session lock.
@MainActor
final class MacRecordingLifecycle {
    private let model: RecordingSessionModel
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var sessionActive = true
    private var sleeping = false
    private var screenLocked = false
    private let sleepAcknowledgement: MacSleepAcknowledgement

    init(model: RecordingSessionModel, workspace: NSWorkspace = .shared) {
        self.model = model
        self.sleepAcknowledgement = MacSleepAcknowledgement(model: model)
        let center = workspace.notificationCenter
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (MacRecordingLifecycle) -> Void) {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
            observers.append((center, observer))
        }
        observe(NSWorkspace.sessionDidResignActiveNotification) { owner in
            owner.sessionActive = false
            owner.interrupt()
        }
        observe(NSWorkspace.sessionDidBecomeActiveNotification) { owner in
            owner.sessionActive = true
            owner.restoreIfActive()
        }
        observe(NSWorkspace.willSleepNotification) { owner in
            owner.sleeping = true
            owner.interrupt()
        }
        observe(NSWorkspace.didWakeNotification) { owner in
            owner.sleeping = false
            owner.restoreIfActive()
        }
        // macOS also posts these distributed lock notifications. They are not
        // documented API, so their delivery is validated on supported systems.
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            let observer = distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.screenLocked = locked
                    if locked { self.interrupt() }
                    else { self.restoreIfActive() }
                }
            }
            observers.append((distributed, observer))
        }
        observe(NSWorkspace.willPowerOffNotification) { owner in
            owner.sessionActive = false
            owner.interrupt()
        }
    }

    deinit {
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    private func interrupt() {
        // Update eligibility in notification order before scheduling cleanup.
        model.markSystemInactive()
        Task { await model.finishSystemInterruption() }
    }

    private func restoreIfActive() {
        if sessionActive && !sleeping && !screenLocked { model.systemSessionBecameActive() }
    }
}
