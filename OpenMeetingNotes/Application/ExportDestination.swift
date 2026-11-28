import Foundation

/// A scoped user-selected destination and its lifetime; platform file-panel
/// details are supplied by the composition root.
@MainActor struct ExportDestination {
    let url: URL
    let finish: () -> Void
}
