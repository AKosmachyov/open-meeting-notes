import AVFoundation
import AppKit
import CoreAudio
import CoreServices

@MainActor
final class MacCaptureSourceDiscovery: CaptureSourceDiscovery {
    private var displayNames: [String: String] = [:]
    struct AudioDiscoveryError: Error { let status: OSStatus }

    func microphoneAuthorization() -> CaptureAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }

    func requestMicrophoneAuthorization() async -> CaptureAuthorization {
        if microphoneAuthorization() == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        return microphoneAuthorization()
    }

    func microphones() throws -> [MicrophoneSource] {
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.filter { isReadableCaptureSourceName($0.localizedName) }
            .map { MicrophoneSource(id: $0.uniqueID, name: $0.localizedName, isSystemDefault: $0.uniqueID == defaultID) }
            .sorted { lhs, rhs in
                if (lhs.id == defaultID) != (rhs.id == defaultID) { return lhs.id == defaultID }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    func applications() throws -> [ApplicationAudioSource] {
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        guard status == noErr else { throw AudioDiscoveryError(status: status) }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        status = ids.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return noErr }
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, base)
        }
        guard status == noErr else { throw AudioDiscoveryError(status: status) }
        let ownGroup = Bundle.main.bundleIdentifier.map(audioProcessGroupID)
        let processes: [AudioProcess] = ids.compactMap { id in
            guard let rawPID = value(id, selector: kAudioProcessPropertyPID) else { return nil }
            let pid = pid_t(bitPattern: rawPID)
            guard pid > 0, pid != getpid() else { return nil }
            let bundle = bundleID(id)
            guard bundle.resolved, let group = audioProcessGroupID(bundleIdentifier: bundle.value, pid: rawPID) else { return nil }
            if let ownGroup, group == ownGroup { return nil }
            return AudioProcess(objectID: id, processID: pid, bundleIdentifier: group,
                                isOutputActive: (value(id, selector: kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        }
        return groupAudioProcesses(processes).compactMap { source in
            guard let name = displayName(for: source.id)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isReadableCaptureSourceName(name), name != source.id else { return nil }
            var named = source
            named.displayName = name
            return named
        }
    }

    private func displayName(for bundleID: String) -> String? {
        if bundleID.hasPrefix("process:"), let pid = Int32(bundleID.dropFirst("process:".count)) {
            guard let application = NSRunningApplication(processIdentifier: pid) else { return nil }
            if let url = application.bundleURL, isSystemAudioService(bundleURL: url) { return nil }
            return application.localizedName
        }
        if let cached = displayNames[bundleID] { return cached.isEmpty ? nil : cached }
        guard let urls = LSCopyApplicationURLsForBundleIdentifier(bundleID as CFString, nil)?.takeRetainedValue() as? [URL],
              let url = urls.first, !isSystemAudioService(bundleURL: url),
              let bundle = Bundle(url: url) else {
            displayNames[bundleID] = ""
            return nil
        }
        let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
        if let name, !name.isEmpty { displayNames[bundleID] = name; return name }
        displayNames[bundleID] = ""
        return nil
    }

    private func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func value(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = property(selector)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private func bundleID(_ id: AudioObjectID) -> (resolved: Bool, value: String?) {
        var address = property(kAudioProcessPropertyBundleID)
        guard AudioObjectHasProperty(id, &address) else { return (true, nil) }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return (false, nil) }
        return (true, value.map { $0.takeRetainedValue() as String })
    }
}
