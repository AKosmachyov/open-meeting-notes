import CoreAudio
import Foundation
import Synchronization

/// Compares object identity as well as membership; a reused object ID is not
/// silently treated as the originally selected process.
enum ProcessSelectionObservation: Equatable { case unchanged, changed, unavailable }

nonisolated func observeProcessSelection(expected: [UInt32: UInt32], present: Set<UInt32>,
                                         identities: [UInt32: UInt32], groupMembers: Set<UInt32>,
                                         unresolvedSelectedBundles: Set<UInt32> = []) -> ProcessSelectionObservation {
    guard expected.keys.allSatisfy({ present.contains($0) }) else { return .changed }
    guard unresolvedSelectedBundles.isEmpty else { return .unavailable }
    guard Set(expected.keys) == groupMembers else { return .changed }
    guard expected.keys.allSatisfy({ identities[$0] != nil }) else { return .unavailable }
    return expected.allSatisfy { identities[$0.key] == $0.value } ? .unchanged : .changed
}

/// Refuse this app's own audio, including helpers in its discovered bundle
/// group. This prevents the app's playback from being selected as meeting audio.
nonisolated func isSafeProcessSelection(identities: [UInt32: UInt32], group: String,
                                        ownPID: UInt32, ownBundleID: String?) -> Bool {
    guard !identities.isEmpty, !group.isEmpty,
          identities.values.allSatisfy({ $0 != 0 && $0 != ownPID }) else { return false }
    if let ownBundleID, !ownBundleID.isEmpty, audioProcessGroupID(ownBundleID) == group { return false }
    return true
}

private final class ProcessSelectionWatchState: Sendable {
    let active = Atomic<Bool>(true)
    nonisolated init() {}
}

/// Detects membership changes under the same bundle/helper heuristic used by
/// discovery. Unknown or differently named services cannot be grouped reliably.
final class ProcessSelectionWatch: @unchecked Sendable {
    struct WatchError: Error { let status: OSStatus }
    private let queue: DispatchQueue
    nonisolated(unsafe) private let listener: AudioObjectPropertyListenerBlock
    private let state: ProcessSelectionWatchState
    nonisolated(unsafe) private var registered = false // control queue only

    nonisolated init(ids: [UInt32], queue: DispatchQueue,
                     onChanged: @escaping @Sendable () -> Void,
                     onUnavailable: @escaping @Sendable () -> Void) throws {
        let initial = try Self.snapshot(ids: ids)
        guard initial.present.count == Set(ids).count && initial.identities.count == Set(ids).count,
              let group = initial.group, !group.isEmpty else {
            throw WatchError(status: kAudioHardwareBadObjectError)
        }
        let expected = initial.identities
        guard isSafeProcessSelection(identities: expected, group: group, ownPID: UInt32(getpid()),
                                     ownBundleID: Bundle.main.bundleIdentifier) else {
            throw WatchError(status: kAudioHardwareIllegalOperationError)
        }
        let state = ProcessSelectionWatchState()
        self.state = state
        self.queue = queue
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            guard state.active.load(ordering: .acquiring) else { return }
            do {
                let snapshot = try Self.snapshot(ids: ids, group: group)
                switch observeProcessSelection(expected: expected, present: snapshot.present, identities: snapshot.identities, groupMembers: snapshot.groupMembers,
                                               unresolvedSelectedBundles: snapshot.unresolvedSelectedBundles) {
                case .changed: onChanged()
                case .unavailable: onUnavailable()
                case .unchanged: break
                }
            } catch { onUnavailable() }
        }
        self.listener = listener
        var address = Self.address()
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        guard status == noErr else { throw WatchError(status: status) }
        registered = true
        // Close the interval between the initial snapshot and registration.
        withUnsafePointer(to: &address) { listener(1, $0) }
    }

    nonisolated func stop() throws {
        state.active.store(false, ordering: .releasing)
        guard registered else { return }
        var address = Self.address()
        let status = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        guard status == noErr else { throw WatchError(status: status) }
        // The owner calls stop from its separate control queue. Drain callbacks
        // that had already passed the active check before finishing the writer.
        queue.sync {}
        registered = false
    }

    private nonisolated static func address() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                   mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private struct Snapshot {
        let present: Set<UInt32>
        let identities: [UInt32: UInt32]
        let group: String?
        let groupMembers: Set<UInt32>
        let unresolvedSelectedBundles: Set<UInt32>
    }

    private nonisolated static func snapshot(ids: [UInt32], group: String? = nil) throws -> Snapshot {
        var address = address(), size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        guard status == noErr else { throw WatchError(status: status) }
        var objects = [UInt32](repeating: 0, count: Int(size) / MemoryLayout<UInt32>.size)
        status = objects.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return noErr }
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, base)
        }
        guard status == noErr else { throw WatchError(status: status) }
        let present = Set(objects)
        var identities: [UInt32: UInt32] = [:], groups: [UInt32: String] = [:]
        for id in present {
            var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var pid: UInt32 = 0, pidSize = UInt32(MemoryLayout<UInt32>.size)
            let pidKnown = AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid) == noErr
            if ids.contains(id), pidKnown { identities[id] = pid }
            var bundleAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let bundleKnown = !AudioObjectHasProperty(id, &bundleAddress) ||
                AudioObjectGetPropertyData(id, &bundleAddress, 0, nil, &bundleSize, &bundle) == noErr
            if bundleKnown, pidKnown {
                let name = bundle.map { $0.takeRetainedValue() as String }
                groups[id] = audioProcessGroupID(bundleIdentifier: name, pid: pid)
            }
        }
        let selectedGroups = Set(ids.compactMap { groups[$0] })
        let selectedGroup = group ?? (selectedGroups.count == 1 && ids.allSatisfy { groups[$0] != nil } ? selectedGroups.first : nil)
        let members = selectedGroup.map { target in Set(groups.compactMap { $0.value == target ? $0.key : nil }) } ?? []
        let unresolved = Set(ids.filter { present.contains($0) && groups[$0] == nil })
        return Snapshot(present: present.intersection(ids), identities: identities, group: selectedGroup,
                        groupMembers: members, unresolvedSelectedBundles: unresolved)
    }
}
