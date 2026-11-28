import AVFoundation
import CoreAudio
import Foundation

@main struct OwnProcessHardwareCheck {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { fatalError("Pass a non-sensitive local audio fixture path") }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let player = try AVAudioPlayer(contentsOf: url)
        player.volume = 0.1
        player.numberOfLoops = -1
        guard player.play() else { fatalError("Cannot start fixture") }
        Thread.sleep(forTimeInterval: 1)
        var pid = getpid(), id: AudioObjectID = 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &id)
        guard status == noErr, id != 0 else { fatalError("No process object: \(status)") }
        do {
            let watch = try ProcessSelectionWatch(ids: [id], queue: DispatchQueue(label: "test-watch"), onChanged: {}, onUnavailable: {})
            try watch.stop()
            fatalError("Own process was accepted")
        } catch let error as ProcessSelectionWatch.WatchError {
            guard error.status == kAudioHardwareIllegalOperationError else { throw error }
            print("Own Core Audio process rejected before tap creation")
        }
        player.stop()
    }
}
