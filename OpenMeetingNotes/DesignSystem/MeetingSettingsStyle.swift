import SwiftUI

/// A warm writing surface with a distinct keyboard-focus border.
private struct NotebookInputStyle: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .scrollContentBackground(.hidden)
            .foregroundStyle(Color(red: 0.23, green: 0.15, blue: 0.09))
            .tint(NotebookStyle.ink)
            .focused($isFocused)
            .focusEffectDisabled()
            .padding(8)
            .background(Color(red: 0.97, green: 0.91, blue: 0.80), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isFocused ? NotebookStyle.ink.opacity(0.8) : Color(red: 0.78, green: 0.60, blue: 0.44),
                                  lineWidth: isFocused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled ? 1 : 0.55)
    }
}

extension View {
    func notebookInput() -> some View { modifier(NotebookInputStyle()) }
}

/// Notebook surfaces shared by the meeting sheet and its language popover.
struct MeetingSettingsCard<Content: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 15) {
                Image(systemName: symbol)
                    .font(.system(size: 27, weight: .medium))
                    .frame(width: 49, height: 49)
                    .background(NotebookStyle.highlight.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(NotebookStyle.edge.opacity(0.65)))
                    .shadow(color: NotebookStyle.ink.opacity(0.15), radius: 1, y: 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 25, weight: .bold, design: .serif))
                    Text(subtitle).font(.system(size: 16)).foregroundStyle(NotebookStyle.ink.opacity(0.75))
                }
                Spacer(minLength: 0)
            }
            Divider().overlay(NotebookStyle.edge.opacity(0.3))
            content
        }
        .padding(18)
        .background(NotebookStyle.paper.opacity(0.35), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(NotebookStyle.edge.opacity(0.65)))
        .shadow(color: NotebookStyle.ink.opacity(0.12), radius: 2, y: 2)
    }
}

struct MeetingSettingsDoneStyle: ButtonStyle {
    var fontSize: CGFloat = 17
    var horizontalPadding: CGFloat = 28
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, horizontalPadding).padding(.vertical, 9)
            .background(Color(red: 0.29, green: 0.49, blue: 0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.35)).padding(1))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(red: 0.23, green: 0.35, blue: 0.05)))
            .shadow(color: NotebookStyle.ink.opacity(0.25), radius: 1, y: 2)
            .brightness(configuration.isPressed ? -0.1 : 0)
            .opacity(isEnabled ? 1 : 0.5)
    }
}

struct MeetingSettingsActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        NotebookButtonStyle().makeBody(configuration: configuration)
            .font(.system(size: 17))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct MeetingSettingsSecondaryStyle: ButtonStyle {
    var fontSize: CGFloat = 17
    var height: CGFloat? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(NotebookStyle.ink)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .frame(height: height)
            .background(
                NotebookStyle.ink.opacity(configuration.isPressed ? 0.29 : 0.20),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct MeetingSettingsModelLabel: View {
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(value).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold))
        }
        .font(.system(size: 17))
        .padding(.horizontal, 13).padding(.vertical, 8)
        .background(NotebookStyle.paper.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(NotebookStyle.edge.opacity(0.7)))
        .shadow(color: NotebookStyle.ink.opacity(0.12), radius: 1, y: 2)
    }
}

struct MeetingSettingsModelPicker<Value: Hashable>: View {
    let title: String
    let selection: Value
    let options: [(value: Value, name: String)]
    let select: (Value) -> Void
    @State private var showingOptions = false

    private var selectedName: String {
        options.first(where: { $0.value == selection })?.name ?? "Loading models…"
    }

    var body: some View {
        Button { showingOptions = true } label: {
            MeetingSettingsModelLabel(value: selectedName)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selectedName)
        .popover(isPresented: $showingOptions) {
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(options.indices, id: \.self) { index in
                        let option = options[index]
                        Button {
                            select(option.value)
                            showingOptions = false
                        } label: {
                            HStack {
                                Text(option.name)
                                Spacer()
                                if option.value == selection {
                                    Image(systemName: "checkmark").foregroundStyle(Color(red: 0.29, green: 0.49, blue: 0.08))
                                }
                            }
                            .padding(10).contentShape(Rectangle())
                            .background(option.value == selection ? NotebookStyle.highlight.opacity(0.55) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(option.value == selection ? .isSelected : [])
                    }
                }.padding(8)
            }
            .frame(width: 390, height: min(CGFloat(options.count) * 43 + 16, 320))
            .font(.system(size: 16))
            .foregroundStyle(NotebookStyle.ink)
            .background(NotebookStyle.paper)
            .preferredColorScheme(.light)
        }
    }
}

/// Uses a fixed header slice so resizing never moves paper behind the title.
struct SettingsPanelBackground: View {
    var body: some View {
        Image("SettingsPanel")
            .resizable(capInsets: EdgeInsets(top: 80, leading: 20, bottom: 20, trailing: 20))
            .accessibilityHidden(true)
    }
}

struct SettingsPanelHeader: View {
    let title: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "gearshape").accessibilityHidden(true)
            Text(title)
            Spacer()
        }
        .font(.system(size: 30, weight: .bold, design: .serif))
        .foregroundStyle(NotebookStyle.paper)
        .padding(.horizontal, 55)
        .frame(height: 60)
    }
}

/// Clear the native backing surface exposed around the rounded artwork.
struct SettingsWindowSurface: NSViewRepresentable {
    var activate = false
    func makeNSView(context: Context) -> NSView {
        let view = SurfaceView()
        view.activate = activate
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { }

    private final class SurfaceView: NSView {
        var activate = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isOpaque = false
            window?.backgroundColor = .clear
            window?.titlebarAppearsTransparent = true
            if activate, let window {
                DispatchQueue.main.async { window.makeKeyAndOrderFront(nil) }
            }
        }
    }
}

/// A continuous paper section for the meeting's processing preferences.
struct MeetingSettingsSection<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 28, weight: .bold, design: .serif))
                Text(subtitle)
                    .font(.system(size: 17))
                    .foregroundStyle(NotebookStyle.ink.opacity(0.75))
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Processing actions stay secondary to closing the preferences window.
struct MeetingSettingsRerunStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 18))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .foregroundStyle(NotebookStyle.ink)
            .background(
                NotebookStyle.paper.opacity(configuration.isPressed ? 0.9 : 0.35),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8).strokeBorder(
                    Color(red: 0.58, green: 0.43, blue: 0.12))
            )
            .shadow(color: NotebookStyle.ink.opacity(0.08), radius: 2, y: 2)
            .opacity(isEnabled ? 1 : 0.45)
    }
}
