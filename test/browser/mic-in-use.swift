// Prints the audio input devices that some process is currently using and exits 1 if there are any.
// Reads device state only: it does not open the microphone and needs no permission.
import CoreAudio
import Foundation

func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

let system = AudioObjectID(kAudioObjectSystemObject)
var devicesAddress = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
var size: UInt32 = 0
guard AudioObjectGetPropertyDataSize(system, &devicesAddress, 0, nil, &size) == noErr else {
    print("could not list audio devices")
    exit(2)
}
var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
guard AudioObjectGetPropertyData(system, &devicesAddress, 0, nil, &size, &devices) == noErr else {
    print("could not list audio devices")
    exit(2)
}

var busy: [String] = []
for device in devices {
    var streamsAddress = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
    var streamsSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &streamsAddress, 0, nil, &streamsSize) == noErr, streamsSize > 0 else {
        continue // not an input device
    }
    var runningAddress = address(kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal)
    var running: UInt32 = 0
    var runningSize = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(device, &runningAddress, 0, nil, &runningSize, &running) == noErr, running != 0 else {
        continue
    }
    var nameAddress = address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal)
    var name: Unmanaged<CFString>?
    var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, &name)
    busy.append(status == noErr ? (name?.takeRetainedValue() as String?) ?? "device \(device)" : "device \(device)")
}

if busy.isEmpty {
    print("idle")
    exit(0)
}
print(busy.joined(separator: ", "))
exit(1)
