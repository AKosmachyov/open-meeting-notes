import Foundation

@main struct ProcessSelectionWatchCheck {
    static func main() {
        precondition(audioProcessGroupID(bundleIdentifier: nil, pid: 123) == "process:123")
        precondition(audioProcessGroupID(bundleIdentifier: "", pid: 123) == "process:123")
        precondition(audioProcessGroupID(bundleIdentifier: nil, pid: 0) == nil)
        precondition(audioProcessGroupID(bundleIdentifier: "com.example.App.helper", pid: 123) == "com.example.App")
        let expected: [UInt32: UInt32] = [1: 100, 2: 200]
        precondition(observeProcessSelection(expected: expected, present: [1, 2, 3], identities: [1: 100, 2: 200], groupMembers: [1, 2]) == .unchanged)
        precondition(observeProcessSelection(expected: expected, present: [1], identities: [1: 100], groupMembers: [1]) == .changed)
        precondition(observeProcessSelection(expected: expected, present: [1, 2], identities: [1: 100, 2: 201], groupMembers: [1, 2]) == .changed)
        precondition(observeProcessSelection(expected: expected, present: [1, 2], identities: [1: 100], groupMembers: [1, 2]) == .unavailable)
        precondition(observeProcessSelection(expected: expected, present: [1, 2], identities: [1: 100, 2: 200], groupMembers: [1, 2, 3]) == .changed)
        precondition(observeProcessSelection(expected: expected, present: [1, 2], identities: [1: 100, 2: 200],
                                             groupMembers: [1], unresolvedSelectedBundles: [2]) == .unavailable)
        precondition(audioProcessGroupID("com.example.Meeting.helper.renderer") == "com.example.Meeting")
        precondition(audioProcessGroupID("com.example.Other") == "com.example.Other")
        precondition(isSafeProcessSelection(identities: expected, group: "com.example.Meeting", ownPID: 999, ownBundleID: "com.example.Notes"))
        precondition(!isSafeProcessSelection(identities: expected, group: "com.example.Meeting", ownPID: 100, ownBundleID: "com.example.Notes"))
        precondition(!isSafeProcessSelection(identities: expected, group: "com.example.Notes", ownPID: 999, ownBundleID: "com.example.Notes.helper.renderer"))
        precondition(!isSafeProcessSelection(identities: [1: 0], group: "com.example.Meeting", ownPID: 999, ownBundleID: nil))
        precondition(!isSafeProcessSelection(identities: [:], group: "com.example.Meeting", ownPID: 999, ownBundleID: nil))
        print("Process selection checks passed")
    }
}
