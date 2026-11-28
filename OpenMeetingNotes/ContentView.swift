import SwiftUI

struct ContentView: View {
    @State var model: HistoryModel
    @State var captureModel: CaptureSourcesModel
    @State var recordingModel: RecordingSessionModel
    @AppStorage("recordSpecificApplication") private
        var recordSpecificApplication = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var audioMenuOpen = false
    @State private var microphoneMenuOpen = false
    @State private var audioSearch = ""
    @State private var reelAngle: Double = 0
    @State private var reelsStartedAt: Date?

    var body: some View {
        GeometryReader { geometry in
            let artworkSize = CGSize(
                width: geometry.size.width,
                height: geometry.size.width * 1024 / 1536
            )
            let consoleHeight = artworkSize.height * 0.264
            let notebookHeight = max(0, geometry.size.height - consoleHeight)
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    artworkSlice(
                        width: geometry.size.width,
                        height: consoleHeight,
                        imageHeight: artworkSize.height,
                        topOffset: 0
                    )
                    TimelineView(
                        .animation(
                            paused: reelsStartedAt == nil || reduceMotion
                        )
                    ) { timeline in
                        let angle =
                            reelAngle
                            + (reelsStartedAt.map {
                                timeline.date.timeIntervalSince($0) * 45
                            } ?? 0)
                        GeometryReader { _ in
                            ForEach([400.0, 628.0], id: \.self) { centerX in
                                spinningReel(
                                    centerX: centerX,
                                    angle: angle,
                                    size: artworkSize
                                )
                            }
                            movingTape(angle: angle, size: artworkSize)
                        }
                        .frame(
                            width: artworkSize.width,
                            height: consoleHeight,
                            alignment: .top
                        )
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    recordingConsole
                }.frame(height: consoleHeight, alignment: .top).clipped()
                ZStack {
                    let imageHeight = notebookHeight / 0.736
                    artworkSlice(
                        width: geometry.size.width,
                        height: notebookHeight,
                        imageHeight: imageHeight,
                        topOffset: imageHeight * 0.264
                    )
                    HistoryView(
                        model: model,
                        activeRecordingID: recordingModel.state == .recording
                            ? recordingModel.meetingID : nil,
                        liveStatus: recordingModel.liveStatus,
                        startingProcessingIDs: recordingModel
                            .startingProcessingIDs,
                        automaticProcessingResults: recordingModel
                            .automaticProcessingResults
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(height: notebookHeight)
                .contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(NotebookStyle.ink)
        .preferredColorScheme(.light)
        .frame(minWidth: 1000, minHeight: 700)
        .alert(
            "Processing unavailable",
            isPresented: Binding(
                get: { recordingModel.automaticProcessingFailed },
                set: {
                    if !$0 {
                        recordingModel.dismissAutomaticProcessingFailure()
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                recordingModel.dismissAutomaticProcessingFailure()
            }
        } message: {
            Text(recordingModel.automaticProcessingMessage ?? "")
        }
        .alert(
            "Recording",
            isPresented: Binding(
                get: { recordingModel.errorMessage != nil },
                set: { if !$0 { recordingModel.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { recordingModel.dismissError() }
        } message: {
            Text(recordingModel.errorMessage ?? "")
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UserDefaults.didChangeNotification
            )
        ) { _ in
            recordingModel.refreshInheritedLanguages()
        }
        .onAppear {
            recordingModel.refreshInheritedLanguages()
            captureModel.refresh(
                allowMicrophoneSelectionChanges: !recordingModel
                    .sourceSelectionLocked
            )
            if recordingModel.state == .recording { reelsStartedAt = Date() }
            #if DEBUG
                if CommandLine.arguments.contains("--design-spin") {
                    reelsStartedAt = Date()
                }
                if CommandLine.arguments.contains("--design-preview")
                    && CommandLine.arguments.contains("--design-home-compact")
                {
                    NSApp.windows.first(where: {
                        $0.title == "Open Meeting Notes"
                    })?.setContentSize(NSSize(width: 1300, height: 700))
                }
            #endif
        }
        .task {
            while !Task.isCancelled {
                await recordingModel.refresh()
                do { try await Task.sleep(for: .milliseconds(300)) } catch {
                    break
                }
            }
        }
        .task {
            while !Task.isCancelled {
                captureModel.refreshMicrophones(
                    allowSelectionChanges: !recordingModel.sourceSelectionLocked
                )
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .onChange(of: recordingModel.startingProcessingIDs) { _, _ in
            Task { await model.load(silently: true) }
        }
        .onChange(of: recordingModel.state) { _, state in
            if state == .recording {
                if reelsStartedAt == nil { reelsStartedAt = Date() }
            } else if let startedAt = reelsStartedAt {
                reelAngle =
                    (reelAngle + Date().timeIntervalSince(startedAt) * 45)
                    .truncatingRemainder(dividingBy: 360)
                reelsStartedAt = nil
            }
            if state == .recording || state == .finished {
                Task { await model.load(silently: true) }
            }
        }
    }

    private func artworkSlice(
        width: CGFloat,
        height: CGFloat,
        imageHeight: CGFloat,
        topOffset: CGFloat
    ) -> some View {
        Color.clear
            .frame(width: width, height: height)
            .overlay(alignment: .top) {
                Image("RecorderNotebook").resizable()
                    .frame(width: width, height: imageHeight)
                    .offset(y: -topOffset)
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func spinningReel(centerX: Double, angle: Double, size: CGSize)
        -> some View
    {
        // Rotate in the artwork's coordinate space before matching its stretched display size.
        let scale = size.width / 1536
        let diameter = 226.0 * scale
        let verticalScale = (size.height / 1024) / scale
        return Image("RecorderReel")
            .resizable()
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
            .rotationEffect(.degrees(-angle))
            .scaleEffect(x: 1, y: verticalScale)
            .position(x: centerX * scale, y: 117 * size.height / 1024)
    }

    private func movingTape(angle: Double, size: CGSize) -> some View {
        Canvas { context, _ in
            context.scaleBy(x: size.width / 1536, y: size.height / 1024)
            var tape = Path()
            tape.move(to: CGPoint(x: 389, y: 240))
            tape.addLine(to: CGPoint(x: 465, y: 225))
            tape.move(to: CGPoint(x: 563, y: 225))
            tape.addLine(to: CGPoint(x: 643, y: 240))
            context.stroke(
                tape,
                with: .color(.init(red: 0.24, green: 0.09, blue: 0.04)),
                style: StrokeStyle(lineWidth: 3, lineCap: .round)
            )
            context.stroke(
                tape,
                with: .color(
                    .init(red: 0.80, green: 0.48, blue: 0.27).opacity(0.7)
                ),
                style: StrokeStyle(lineWidth: 0.8, lineCap: .round)
            )
            if reelsStartedAt != nil && !reduceMotion {
                context.stroke(
                    tape,
                    with: .color(.white.opacity(0.25)),
                    style: StrokeStyle(
                        lineWidth: 0.7,
                        lineCap: .round,
                        dash: [24, 65],
                        dashPhase: -angle / 3
                    )
                )
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var newMeetingLanguageSummary: String {
        let languages =
            recordingModel.languageOverride ?? recordingModel.inheritedLanguages
        let names = languages.map(LanguageSelector.displayName)
        return
            "New meeting languages: \(names.isEmpty ? "Automatic (system language)" : names.joined(separator: ", ")). Apple Speech uses \(names.first ?? "the system language")."
    }

    private var recordingConsole: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            VStack(spacing: 4) {
                HStack(spacing: -4) {
                    Image(systemName: "record.circle")
                    Image(systemName: "record.circle")
                }.font(.system(size: 23))
                Text("Open Meeting Notes").font(.system(size: 15, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text("MEETING RECORDER").font(.system(size: 9, weight: .bold))
                    .tracking(1.5)
            }
            .frame(width: width * 0.15, height: height * 0.5)
            .position(x: width * 0.11, y: height * 0.38)

            analogMeter(
                level: recordingLevel(
                    recordingModel.microphoneID,
                    fallback: captureModel.monitoring
                        ? captureModel.microphoneLevel : 0
                ),
                label: "Microphone"
            )
            .frame(width: width * 0.094, height: height * 0.30).position(
                x: width * 0.548,
                y: height * 0.36
            )
            analogMeter(
                level: recordingLevel(
                    recordingModel.applicationID,
                    fallback: captureModel.processMonitoring
                        ? captureModel.processLevel : 0
                ),
                label: "Application audio"
            )
            .frame(width: width * 0.094, height: height * 0.30).position(
                x: width * 0.660,
                y: height * 0.36
            )
            HStack(spacing: 8) {
                Text("MIC LEVEL").frame(maxWidth: .infinity)
                Text("APP AUDIO LEVEL").frame(maxWidth: .infinity)
            }.font(.system(size: 11, weight: .bold)).frame(width: width * 0.22)
                .position(x: width * 0.60, y: height * 0.60)
            Text(recordingTransportLabel)
                .font(
                    .system(
                        size: max(11, height * 0.065),
                        weight: .medium,
                        design: .monospaced
                    )
                )
                .monospacedDigit().tracking(1)
                .foregroundStyle(NotebookStyle.paper)
                .padding(.horizontal, 7).padding(.vertical, 5)
                .background(
                    Color(red: 0.18, green: 0.10, blue: 0.07),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .accessibilityLabel(
                    recordingShowsTransition
                        ? recordingModel.menuStatus
                        : "Recording time \(recordingTime)"
                )
                .position(x: width * 0.535, y: height * 0.78)
            HStack(spacing: height * 0.045) {
                Button {
                    Task {
                        if recordingModel.state == .paused {
                            await recordingModel.resume()
                        } else {
                            await recordingModel.start(
                                sources: captureModel,
                                allSystemAudio: !recordSpecificApplication
                            )
                        }
                    }
                } label: {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: recordingModel.state == .recording
                                    ? [
                                        .orange, .red,
                                        Color(
                                            red: 0.48,
                                            green: 0.03,
                                            blue: 0.01
                                        ),
                                    ]
                                    : [
                                        Color(
                                            red: 0.48,
                                            green: 0.18,
                                            blue: 0.12
                                        ),
                                        Color(
                                            red: 0.24,
                                            green: 0.08,
                                            blue: 0.05
                                        ),
                                    ],
                                center: .init(x: 0.38, y: 0.30),
                                startRadius: 1,
                                endRadius: 24
                            )
                        )
                        .overlay(
                            Circle().stroke(
                                Color.black.opacity(0.8),
                                lineWidth: 3
                            )
                        )
                        .overlay(
                            Circle().inset(by: 4).stroke(
                                Color.white.opacity(0.25),
                                lineWidth: 1
                            )
                        )
                        .frame(width: height * 0.16, height: height * 0.16)
                        .shadow(color: .black.opacity(0.5), radius: 2, y: 2)
                        .overlay(alignment: .bottom) {
                            Text(
                                recordingModel.state == .paused
                                    ? "Resume" : "Record"
                            )
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(NotebookStyle.ink)
                            .fixedSize().offset(y: 17)
                        }
                }
                .buttonStyle(SolidTransportButtonStyle())
                .help(
                    recordingModel.state == .paused
                        ? "Continue recording" : "Start recording"
                )
                .accessibilityLabel(
                    recordingModel.state == .paused
                        ? "Continue recording" : "Start recording"
                )
                .help(
                    recordingModel.state == .paused
                        ? "Continue recording" : newMeetingLanguageSummary
                )
                .accessibilityHint(
                    recordingModel.state == .paused
                        ? "Continue the current meeting"
                        : newMeetingLanguageSummary
                )
                .disabled(
                    recordingModel.busy || recordingModel.state == .recording
                        || (recordingModel.state != .paused
                            && (![.idle, .finished, .failed].contains(
                                recordingModel.state
                            ) || !recordingModel.systemSessionActive
                                || captureModel.microphoneAccess != .authorized
                                || captureModel.selectedMicrophoneID == nil
                                || (recordSpecificApplication
                                    && captureModel.selectedApplicationID == nil)))
                )
                transportButton(
                    "Pause",
                    symbol: "pause.fill",
                    size: height * 0.14,
                    enabled: recordingModel.state == .recording
                        && !recordingModel.busy
                ) { await recordingModel.pause() }
                transportButton(
                    "Stop",
                    symbol: "stop.fill",
                    size: height * 0.14,
                    enabled: (recordingModel.state == .recording
                        || recordingModel.state == .paused)
                        && !recordingModel.busy
                ) { await recordingModel.stop() }
            }.position(x: width * 0.652, y: height * 0.78)
            sourceMenu(
                title: "Microphone",
                symbol: "mic",
                selected: captureModel.microphones.first(where: {
                    $0.id == captureModel.selectedMicrophoneID
                })?.name ?? "Select microphone",
                entries: captureModel.microphones.map { ($0.id, $0.name) },
                selection: $captureModel.selectedMicrophoneID
            )
            .frame(width: width * 0.23).position(
                x: width * 0.85,
                y: height * 0.36
            )
            Button {
                captureModel.refresh(
                    allowMicrophoneSelectionChanges: !recordingModel
                        .sourceSelectionLocked
                )
                if !audioMenuOpen { audioSearch = "" }
                audioMenuOpen.toggle()
            } label: {
                sourceLabel(
                    title: "Application Audio",
                    symbol: "speaker.wave.2",
                    selected: recordSpecificApplication
                        ? (captureModel.applications.first(where: {
                            $0.id == captureModel.selectedApplicationID
                        }).map { $0.displayName ?? $0.id }
                            ?? "Select application") : "All system audio"
                )
            }
            .buttonStyle(.plain).disabled(
                !recordingModel.canChangeCaptureSources
            )
            .popover(isPresented: $audioMenuOpen) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Search audio processes", text: $audioSearch)
                        .notebookInput()
                        .padding(.horizontal, 4)
                    sourceOption(
                        "All system audio",
                        selected: !recordSpecificApplication
                    ) {
                        chooseApplication(nil)
                        audioMenuOpen = false
                    }
                    Divider()
                    let matches = captureModel.applications.filter {
                        $0.matchesSearch(audioSearch)
                    }
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            if matches.isEmpty {
                                Text("No audio processes found")
                                    .foregroundStyle(.secondary)
                                    .frame(
                                        maxWidth: .infinity,
                                        alignment: .leading
                                    )
                                    .padding(8)
                            }
                            ForEach(matches) { source in
                                sourceOption(
                                    source.displayName ?? source.id,
                                    selected: recordSpecificApplication
                                        && captureModel.selectedApplicationID
                                            == source.id
                                ) {
                                    chooseApplication(source.id)
                                    audioMenuOpen = false
                                }
                            }
                        }
                    }.frame(maxHeight: 220)
                    Divider()
                    sourceRefreshButton
                }.padding(12).frame(width: 300)

            }
            .frame(width: width * 0.23).position(
                x: width * 0.85,
                y: height * 0.72
            )
        }
    }

    private var recordingShowsTransition: Bool {
        recordingModel.busy
            || [.starting, .pausing, .resuming, .stopping, .cleanupRequired]
                .contains(recordingModel.state)
    }

    private var recordingTransportLabel: String {
        recordingShowsTransition ? recordingModel.menuStatus : recordingTime
    }

    private var recordingTime: String {
        let active =
            recordingModel.state == .recording
            || recordingModel.state == .paused
        let elapsed =
            active && recordingModel.elapsed.isFinite
            ? max(0, min(recordingModel.elapsed, 3_153_600_000)) : 0
        let seconds = Int(elapsed)
        return String(
            format: "%02d:%02d:%02d",
            seconds / 3600,
            (seconds / 60) % 60,
            seconds % 60
        )
    }

    private func transportButton(
        _ title: String,
        symbol: String,
        size: CGFloat,
        enabled: Bool,
        action: @escaping () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .bold))
                .foregroundStyle(NotebookStyle.ink)
                .frame(width: size * 1.12, height: size)
                .background(
                    LinearGradient(
                        colors: [
                            NotebookStyle.paper,
                            Color(red: 0.75, green: 0.58, blue: 0.43),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4).stroke(
                        NotebookStyle.ink.opacity(0.8),
                        lineWidth: 1
                    )
                )
                .shadow(color: .black.opacity(0.35), radius: 1, y: 2)
                .overlay(alignment: .bottom) {
                    Text(title).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(NotebookStyle.ink)
                        .fixedSize().offset(y: 17)
                }
        }.buttonStyle(SolidTransportButtonStyle()).disabled(!enabled)
            .opacity(enabled ? 1 : 0.45).help(title).accessibilityLabel(title)
    }

    private func recordingLevel(_ id: UUID?, fallback: Float) -> Double {
        #if DEBUG
            if CommandLine.arguments.contains("--design-meter") { return 0.25 }
        #endif
        let value =
            recordingModel.state == .recording
            ? (id.flatMap { recordingModel.tracks[$0]?.diagnostics.level }
                ?? fallback) : fallback
        return value.isFinite ? min(max(Double(value), 0), 1) : 0
    }

    private func analogMeter(level: Double, label: String) -> some View {
        AnalogMeter(
            fraction: AnalogMeterScale.fraction(for: level),
            label: label
        )
        .animation(
            .easeOut(duration: 0.3),
            value: AnalogMeterScale.fraction(for: level)
        )
    }

    private func sourceMenu(
        title: String,
        symbol: String,
        selected: String,
        entries: [(String, String)],
        selection: Binding<String?>
    ) -> some View {
        Button {
            captureModel.refresh(
                allowMicrophoneSelectionChanges: !recordingModel
                    .sourceSelectionLocked
            )
            microphoneMenuOpen.toggle()
        } label: {
            sourceLabel(title: title, symbol: symbol, selected: selected)
        }
        .buttonStyle(.plain)
        .disabled(!recordingModel.canChangeCaptureSources)
        .popover(isPresented: $microphoneMenuOpen) {
            VStack(alignment: .leading, spacing: 8) {
                if captureModel.microphoneAccess == .notDetermined {
                    Button("Allow Microphone Access") {
                        Task { await captureModel.requestMicrophone() }
                    }
                }
                if captureModel.microphoneAccess == .denied
                    || captureModel.microphoneAccess == .restricted
                {
                    Link(
                        "Open Microphone Settings",
                        destination: URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                        )!
                    )
                }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if recordingModel.state != .recording
                            && recordingModel.state != .paused
                        {
                            sourceOption(
                                "None",
                                selected: selection.wrappedValue == nil
                            ) {
                                selection.wrappedValue = nil
                                microphoneMenuOpen = false
                            }
                        }
                        ForEach(entries, id: \.0) { entry in
                            sourceOption(
                                entry.1,
                                selected: selection.wrappedValue == entry.0
                            ) {
                                chooseMicrophone(entry.0)
                                microphoneMenuOpen = false
                            }
                        }
                    }
                }.frame(maxHeight: 220)
                Divider()
                sourceRefreshButton
            }.padding(12).frame(width: 300)

        }
    }

    private func chooseMicrophone(_ id: String) {
        guard
            recordingModel.state == .recording
                || recordingModel.state == .paused
        else {
            captureModel.selectedMicrophoneID = id
            return
        }
        Task {
            if await recordingModel.changeCaptureSources(microphone: id) {
                captureModel.selectedMicrophoneID = id
            }
        }
    }

    private func chooseApplication(_ id: String?) {
        guard
            recordingModel.state == .recording
                || recordingModel.state == .paused
        else {
            if let id { captureModel.selectedApplicationID = id }
            recordSpecificApplication = id != nil
            return
        }
        Task {
            if await recordingModel.changeCaptureSources(
                application: id ?? RecordingSessionModel.allSystemAudio
            ) {
                if let id { captureModel.selectedApplicationID = id }
                recordSpecificApplication = id != nil
            }
        }
    }

    private func sourceOption(
        _ title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").font(
                        .system(size: 11, weight: .semibold)
                    )
                }
            }
            .foregroundStyle(NotebookStyle.ink)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? NotebookStyle.edge.opacity(0.18) : .clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sourceRefreshButton: some View {
        Button {
            captureModel.refresh(
                allowMicrophoneSelectionChanges: !recordingModel
                    .sourceSelectionLocked
            )
        } label: {
            Label("Refresh Sources", systemImage: "arrow.clockwise")
                .foregroundStyle(NotebookStyle.ink)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func sourceLabel(title: String, symbol: String, selected: String)
        -> some View
    {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title2).frame(width: 25)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(selected).font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.caption)
        }.foregroundStyle(NotebookStyle.ink).padding(.horizontal, 10).padding(
            .vertical,
            6
        ).frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())

    }

}

#Preview {
    ContentView(
        model: AppComposition().makeHistoryModel(),
        captureModel: AppComposition().makeCaptureSourcesModel(),
        recordingModel: AppComposition().makeRecordingSessionModel()
    )
}

// Shared materials for the notebook-inspired macOS interface.
enum NotebookStyle {
    static let leather = Color(red: 0.43, green: 0.16, blue: 0.07)
    static let paper = Color(red: 0.98, green: 0.93, blue: 0.85)
    static let ink = Color(red: 0.20, green: 0.12, blue: 0.08)
    static let edge = Color(red: 0.70, green: 0.43, blue: 0.25)
    static let highlight = Color(red: 1.0, green: 0.84, blue: 0.57)
}

struct NotebookSpine: View {
    var body: some View {
        VStack(spacing: 17) {
            ForEach(0..<11, id: \.self) { _ in
                Capsule().fill(
                    LinearGradient(
                        colors: [.brown, .yellow.opacity(0.8), .brown],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 24, height: 7).overlay(
                    Capsule().stroke(.brown, lineWidth: 1)
                )
            }
        }.frame(width: 26).frame(maxHeight: .infinity).background(
            NotebookStyle.edge.opacity(0.25)
        )
        .accessibilityHidden(true)
    }
}

/// Quiet secondary actions that retain the notebook's high-contrast ink.
struct NotebookTextButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(NotebookStyle.ink)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

struct NotebookButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).foregroundStyle(.white)
            .padding(.horizontal, 18).padding(.vertical, 9)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.82, green: 0.23, blue: 0.07),
                        NotebookStyle.leather,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8).stroke(
                    NotebookStyle.leather,
                    lineWidth: 1
                )
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct SolidTransportButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.brightness(configuration.isPressed ? -0.1 : 0)
    }
}

private struct AnalogMeter: View, Animatable {
    var fraction: Double
    var label: String
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            context.fill(
                Path(roundedRect: bounds, cornerRadius: 7),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.96, green: 0.68, blue: 0.33),
                        Color(red: 1, green: 0.91, blue: 0.65),
                    ]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            let center = CGPoint(x: size.width * 0.5, y: size.height * 1.25)
            let radius = min(size.height * 1.05, size.width * 0.62)
            for tick in 0...12 {
                let angle = (-135.0 + Double(tick) * 7.5) * .pi / 180
                let length =
                    size.height * (tick.isMultiple(of: 2) ? 0.15 : 0.09)
                var line = Path()
                line.move(
                    to: CGPoint(
                        x: center.x + cos(angle) * radius,
                        y: center.y + sin(angle) * radius
                    )
                )
                line.addLine(
                    to: CGPoint(
                        x: center.x + cos(angle) * (radius - length),
                        y: center.y + sin(angle) * (radius - length)
                    )
                )
                context.stroke(
                    line,
                    with: .color(tick > 9 ? .red : NotebookStyle.ink),
                    lineWidth: 1
                )
            }
            let angle = (-135 + 90 * fraction) * .pi / 180
            var needle = Path()
            needle.move(to: center)
            needle.addLine(
                to: CGPoint(
                    x: center.x + cos(angle) * radius * 0.93,
                    y: center.y + sin(angle) * radius * 0.93
                )
            )
            context.stroke(
                needle,
                with: .color(NotebookStyle.ink),
                lineWidth: 2
            )
            for (index, label) in [
                "−60", "−50", "−40", "−30", "−20", "−10", "0",
            ].enumerated() {
                let angle = (-135.0 + Double(index) * 15) * .pi / 180
                let labelRadius = radius + size.height * 0.16
                let x = min(
                    max(center.x + cos(angle) * labelRadius, size.width * 0.13),
                    size.width * 0.87
                )
                context.draw(
                    Text(label).font(
                        .system(
                            size: max(4.5, min(8, size.width * 0.075)),
                            weight: .bold
                        )
                    ),
                    at: CGPoint(x: x, y: center.y + sin(angle) * labelRadius)
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityLabel("\(label) level")
        .accessibilityValue(
            "\(Int((fraction * 60 - 60).rounded())) decibels relative to full scale"
        )
    }

}
