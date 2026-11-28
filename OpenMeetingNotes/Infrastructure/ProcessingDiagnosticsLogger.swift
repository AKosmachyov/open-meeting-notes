import Foundation
import OSLog

struct ProcessingDiagnosticsLogger: ProcessingDiagnostics {
    private let logger = Logger(subsystem: "OpenMeetingNotes", category: "processing")
    func record(_ event: ProcessingDiagnosticEvent) async {
        logger.info("Processing event: \(event.rawValue, privacy: .public)")
    }
}
