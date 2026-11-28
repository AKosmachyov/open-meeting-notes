import AppKit
import UniformTypeIdentifiers

/// AppKit bridge for a streaming export destination. SwiftUI FileDocument would
/// require materializing an entire potentially large WAV in memory.
@MainActor enum MacSaveFilePicker {
    static func choose(title: String, extension ext: String) async -> ExportDestination? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
        panel.nameFieldStringValue = "\(title).\(ext)"
        return await withCheckedContinuation { continuation in
            let completion: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { continuation.resume(returning: nil); return }
                let scoped = url.startAccessingSecurityScopedResource()
                continuation.resume(returning: ExportDestination(url: url, finish: { if scoped { url.stopAccessingSecurityScopedResource() } }))
            }
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window.attachedSheet ?? window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }
}
