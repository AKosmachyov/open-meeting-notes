import SwiftUI

/// Shared semantic states use system typography, colors, and accessibility behavior.
struct LoadingStateView: View {
    let title: String
    var body: some View {
        ProgressView(title)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ErrorStateView: View {
    let title: String
    let message: String
    let retry: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again", action: retry)
        }
    }
}

struct EmptyStateView: View {
    let title: String
    let systemImage: String
    let message: String
    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(message))
    }
}

#Preview("Loading") { LoadingStateView(title: "Loading meetings") }
#Preview("Error") { ErrorStateView(title: "History unavailable", message: "Try again.", retry: {}) }
#Preview("Empty") { EmptyStateView(title: "No meetings yet", systemImage: "waveform", message: "Recorded meetings appear here.") }
