import Foundation
import IOKit
import IOKit.pwr_mgt

/// The power system waits for an acknowledgement of an impending system sleep.
/// A bounded delay gives the current segment a chance to flush; it cannot
/// guarantee finalization if the OS forces sleep or the process is killed.
@MainActor
final class MacSleepAcknowledgement {
    private weak var model: RecordingSessionModel?
    private var connection: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private var tracker = SleepAcknowledgementTracker()

    init(model: RecordingSessionModel) {
        self.model = model
        connection = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { context, _, type, argument in
            guard let context else { return }
            let owner = Unmanaged<MacSleepAcknowledgement>.fromOpaque(context).takeUnretainedValue()
            let token = Int(bitPattern: argument)
            MainActor.assumeIsolated { owner.handle(type: type, token: token) }
        }, &notifier)
        if connection != 0, let port { IONotificationPortSetDispatchQueue(port, .main) }
    }

    isolated deinit {
        // Notifications are delivered on the main queue, so unregister on
        // the same actor before the callback context can be deallocated.
        for token in tracker.drain() { IOAllowPowerChange(connection, token) }
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if let port { IONotificationPortDestroy(port) }
        if connection != 0 { IOServiceClose(connection) }
    }

    private func handle(type: natural_t, token: Int) {
        // IOMessage.h defines these via macros not imported by Swift:
        // iokit_common_msg(value) == err_system(0x38) | value.
        switch type {
        case 0xe0000270: // kIOMessageCanSystemSleep
            IOAllowPowerChange(connection, token)
        case 0xe0000280: // kIOMessageSystemWillSleep
            guard let generation = tracker.begin(token) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.model?.prepareForTermination()
                self.acknowledge(token, generation: generation)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                self?.acknowledge(token, generation: generation)
            }
        default:
            break
        }
    }

    private func acknowledge(_ token: Int, generation: UUID) {
        guard tracker.finish(token, generation: generation) else { return }
        IOAllowPowerChange(connection, token)
    }
}
