// MicMatrix: measures the level the MacBook's built-in microphone delivers in each capture
// mode Firefox/Zen can end up in. Nothing is recorded or stored; only levels are computed.
//
// Modes:
//   plain        - ordinary HAL input unit (what a non-voice Firefox stream uses)
//   vpio on      - Apple VoiceProcessingIO, processing enabled (AEC + NS + AGC)
//   vpio bypass  - VoiceProcessingIO with bypass=1, AGC=0  (the state Firefox ends up in during Google Meet)
// plus plain capture while a VPIO unit is attached to the same mic ("hooked up elsewhere").

import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import Foundation

let AU_OUT_BUS: AudioUnitElement = 0
let AU_IN_BUS: AudioUnitElement = 1
let resultsPath: String? = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : nil

setvbuf(stdout, nil, _IOLBF, 0)
if let p = resultsPath { FileManager.default.createFile(atPath: p, contents: nil) }

func out(_ s: String) {
    print(s)
    if let p = resultsPath, let h = FileHandle(forWritingAtPath: p) {
        h.seekToEndOfFile()
        h.write((s + "\n").data(using: .utf8)!)
        h.closeFile()
    }
}

func dB(_ amp: Double) -> Double { amp <= 1e-10 ? -200 : 20 * log10(amp) }
func fmtDB(_ v: Double) -> String { v <= -199 ? "  -inf" : String(format: "%6.1f", v) }

struct MMError: Error, CustomStringConvertible {
    let description: String
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw MMError(description: "\(what) failed with OSStatus \(status)") }
}

func playCue(_ name: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = ["/System/Library/Sounds/\(name).aiff"]
    try? p.run()
    p.waitUntilExit()
}

// ---------- device lookup by UID

func deviceUID(_ id: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr, let v = s else { return "" }
    return v.takeRetainedValue() as String
}

func findDevice(uid: String) -> AudioObjectID? {
    var a = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr
    else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr
    else { return nil }
    return ids.first { deviceUID($0) == uid }
}

// ---------- level meter

final class Meter {
    struct Snap {
        let chRms: [Double]
        let chPeak: [Double]
        let mixRms: Double
        let mixPeak: Double
        let frames: Int
        let errors: Int
        let lastErr: OSStatus
    }

    private let lock = NSLock()
    private var sumSq: [Double]
    private var peak: [Float]
    private var mixSumSq = 0.0
    private var mixPeak: Float = 0
    private var frames = 0
    private var errors = 0
    private var lastErr: OSStatus = 0
    private var tmp: [Float]

    init(channels: Int, maxFrames: Int) {
        sumSq = [Double](repeating: 0, count: channels)
        peak = [Float](repeating: 0, count: channels)
        tmp = [Float](repeating: 0, count: maxFrames)
    }

    func reset() {
        lock.lock()
        for i in sumSq.indices { sumSq[i] = 0; peak[i] = 0 }
        mixSumSq = 0; mixPeak = 0; frames = 0; errors = 0; lastErr = 0
        lock.unlock()
    }

    func noteError(_ st: OSStatus) {
        lock.lock(); errors += 1; lastErr = st; lock.unlock()
    }

    func add(_ abl: UnsafeMutableAudioBufferListPointer, _ n: Int) {
        lock.lock(); defer { lock.unlock() }
        let ch = sumSq.count
        let len = vDSP_Length(n)
        tmp.withUnsafeMutableBufferPointer { t in
            let tp = t.baseAddress!
            vDSP_vclr(tp, 1, len)
            for c in 0..<ch {
                guard let d = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var s: Float = 0
                vDSP_svesq(d, 1, &s, len)
                sumSq[c] += Double(s)
                var p: Float = 0
                vDSP_maxmgv(d, 1, &p, len)
                peak[c] = max(peak[c], p)
                vDSP_vadd(d, 1, tp, 1, tp, 1, len)
            }
            var scale = 1 / Float(ch)
            vDSP_vsmul(tp, 1, &scale, tp, 1, len)
            var s: Float = 0
            vDSP_svesq(tp, 1, &s, len)
            mixSumSq += Double(s)
            var p: Float = 0
            vDSP_maxmgv(tp, 1, &p, len)
            mixPeak = max(mixPeak, p)
        }
        frames += n
    }

    func snapshot() -> Snap {
        lock.lock(); defer { lock.unlock() }
        let f = Double(max(frames, 1))
        return Snap(
            chRms: sumSq.map { dB(($0 / f).squareRoot()) },
            chPeak: peak.map { dB(Double($0)) },
            mixRms: dB((mixSumSq / f).squareRoot()),
            mixPeak: dB(Double(mixPeak)),
            frames: frames, errors: errors, lastErr: lastErr)
    }
}

// ---------- capture unit (plain HAL input, or VoiceProcessingIO)

let inputProc: AURenderCallback = { refCon, flags, ts, _, frames, _ in
    Unmanaged<Capture>.fromOpaque(refCon).takeUnretainedValue().render(flags, ts, frames)
}

let silenceProc: AURenderCallback = { _, flags, _, _, _, ioData in
    if let ioData = ioData {
        for b in UnsafeMutableAudioBufferListPointer(ioData) {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
        }
    }
    flags.pointee.insert(.unitRenderAction_OutputIsSilence)
    return noErr
}

final class Capture {
    let label: String
    let vpio: Bool
    private(set) var unit: AudioUnit!
    private(set) var channels = 1
    private(set) var deviceChannels = 0
    private(set) var sampleRate = 48000.0
    let meter: Meter
    private var abl: UnsafeMutableAudioBufferListPointer
    private let maxFrames = 8192
    private var running = false
    private var disposed = false

    init(label: String, vpio: Bool, input: AudioDeviceID, output: AudioDeviceID) throws {
        self.label = label
        self.vpio = vpio
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: vpio ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw MMError(description: "audio component not found")
        }
        var u: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &u), "AudioComponentInstanceNew")
        let unit = u!
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var inDev = input
        var outDev = output
        if vpio {
            // Same device assignment cubeb-coreaudio-rs uses for its VPIO unit.
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, AU_IN_BUS, &inDev, u32),
                "VPIO set input device")
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, AU_OUT_BUS, &outDev, u32),
                "VPIO set output device")
        } else {
            var one: UInt32 = 1
            var zero: UInt32 = 0
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, AU_IN_BUS, &one, u32),
                "enable input")
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, AU_OUT_BUS, &zero, u32),
                "disable output")
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &inDev, u32),
                "set input device")
        }

        var devFmt = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioUnitGetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, AU_IN_BUS, &devFmt, &asbdSize),
            "get device-side input format")
        deviceChannels = Int(devFmt.mChannelsPerFrame)
        sampleRate = vpio ? 48000 : (devFmt.mSampleRate > 0 ? devFmt.mSampleRate : 48000)
        channels = vpio ? 1 : max(1, deviceChannels)

        var fmt = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        try check(
            AudioUnitSetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, AU_IN_BUS, &fmt, asbdSize),
            "set client input format")

        meter = Meter(channels: channels, maxFrames: maxFrames)
        abl = AudioBufferList.allocate(maximumBuffers: channels)
        for i in 0..<channels {
            abl[i] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4), mData: malloc(maxFrames * 4))
        }
        self.unit = unit

        let me = Unmanaged.passUnretained(self).toOpaque()
        let cbSize = UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        if vpio {
            var outFmt = fmt
            outFmt.mChannelsPerFrame = 2
            try check(
                AudioUnitSetProperty(
                    unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, AU_OUT_BUS, &outFmt, asbdSize),
                "set client output format")
            var rcb = AURenderCallbackStruct(inputProc: silenceProc, inputProcRefCon: me)
            try check(
                AudioUnitSetProperty(
                    unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, AU_OUT_BUS, &rcb, cbSize),
                "set output render callback")
        }
        var icb = AURenderCallbackStruct(inputProc: inputProc, inputProcRefCon: me)
        try check(
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &icb, cbSize),
            "set input callback")
        try check(AudioUnitInitialize(unit), "AudioUnitInitialize")
    }

    func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
        _ frames: UInt32
    ) -> OSStatus {
        let n = Int(frames)
        if n > maxFrames { meter.noteError(-1); return noErr }
        for i in 0..<channels { abl[i].mDataByteSize = UInt32(n * 4) }
        let st = AudioUnitRender(unit, flags, ts, AU_IN_BUS, frames, abl.unsafeMutablePointer)
        if st != noErr { meter.noteError(st); return noErr }
        meter.add(abl, n)
        return noErr
    }

    /// Mirrors cubeb's set_input_processing_params: AGC first, then bypass.
    func setVoiceProcessing(bypass: Bool, agc: Bool) throws {
        precondition(vpio)
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var a: UInt32 = agc ? 1 : 0
        try check(
            AudioUnitSetProperty(
                unit, kAUVoiceIOProperty_VoiceProcessingEnableAGC, kAudioUnitScope_Global, AU_IN_BUS, &a, u32),
            "set VPIO AGC")
        var b: UInt32 = bypass ? 1 : 0
        try check(
            AudioUnitSetProperty(
                unit, kAUVoiceIOProperty_BypassVoiceProcessing, kAudioUnitScope_Global, AU_IN_BUS, &b, u32),
            "set VPIO bypass")
    }

    func start() throws {
        try check(AudioOutputUnitStart(unit), "AudioOutputUnitStart(\(label))")
        running = true
    }

    func stop() {
        if running { AudioOutputUnitStop(unit); running = false }
    }

    func dispose() {
        if disposed { return }
        stop()
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for i in 0..<channels { free(abl[i].mData) }
        free(abl.unsafeMutablePointer)
        disposed = true
    }
}

// ---------- measurement helpers

var summary: [(String, Double, Double)] = []

func measure(_ title: String, _ caps: [Capture], settle: Double, seconds: Double) {
    Thread.sleep(forTimeInterval: settle)
    caps.forEach { $0.meter.reset() }
    Thread.sleep(forTimeInterval: seconds)
    out("")
    out("[\(title)]")
    for c in caps {
        let s = c.meter.snapshot()
        let per = zip(s.chRms, s.chPeak).map { "\(fmtDB($0.0))/\(fmtDB($0.1))" }.joined(separator: "  ")
        var line = String(
            format: "  %-12@ %d ch client (device side %d ch) @ %.0f Hz | level %@ dBFS rms, %@ dBFS peak",
            c.label as NSString, c.channels, c.deviceChannels, c.sampleRate, fmtDB(s.mixRms), fmtDB(s.mixPeak))
        if c.channels > 1 { line += " | per-channel rms/peak: \(per)" }
        if s.frames == 0 { line += " | NO AUDIO CALLBACKS" }
        if s.errors > 0 { line += " | render errors: \(s.errors) (last \(s.lastErr))" }
        if s.frames > 0 && s.mixPeak <= -199 { line += " | DIGITAL SILENCE" }
        out(line)
        summary.append(("\(title) / \(c.label)", s.mixRms, s.mixPeak))
    }
}

// ---------- main

out("MicMatrix - built-in microphone level per capture mode")
out("started \(Date())")

switch AVCaptureDevice.authorizationStatus(for: .audio) {
case .authorized:
    break
case .notDetermined:
    out("requesting microphone permission (click Allow in the macOS dialog)...")
    let sem = DispatchSemaphore(value: 0)
    var granted = false
    AVCaptureDevice.requestAccess(for: .audio) { ok in granted = ok; sem.signal() }
    sem.wait()
    if !granted { out("RESULT: ABORTED - microphone permission was not granted"); exit(2) }
default:
    out("RESULT: ABORTED - microphone access is denied for MicMatrix (System Settings > Privacy & Security > Microphone)")
    exit(2)
}

guard let mic = findDevice(uid: "BuiltInMicrophoneDevice"), let spk = findDevice(uid: "BuiltInSpeakerDevice") else {
    out("RESULT: ABORTED - built-in microphone or speakers not found")
    exit(3)
}
out("built-in mic device id \(mic), built-in speaker device id \(spk)")
out("")
out(">>> START TALKING NOW and keep a steady, normal speaking volume (count out loud) until the end chime (~50 s)")
playCue("Tink")
Thread.sleep(forTimeInterval: 1.0)

do {
    // A: plain capture, nothing else attached.
    let plainA = try Capture(label: "plain", vpio: false, input: mic, output: spk)
    try plainA.start()
    measure("A  plain HAL input, no voice-processing unit anywhere", [plainA], settle: 1.0, seconds: 4.0)
    plainA.dispose()

    // B: voice processing unit, processing on (what a lone processed track gets).
    let vp = try Capture(label: "vpio", vpio: true, input: mic, output: spk)
    try vp.setVoiceProcessing(bypass: false, agc: true)
    try vp.start()
    measure("B  VPIO, processing ON (bypass=0, AGC=1)", [vp], settle: 2.5, seconds: 5.0)

    // C: the state Firefox ends up in during Google Meet.
    try vp.setVoiceProcessing(bypass: true, agc: false)
    measure("C  VPIO, BYPASS (bypass=1, AGC=0)  <- Firefox's state in Meet", [vp], settle: 1.5, seconds: 5.0)

    // C2: bypass but AGC left on.
    try vp.setVoiceProcessing(bypass: true, agc: true)
    measure("C2 VPIO, bypass=1 but AGC=1", [vp], settle: 1.5, seconds: 4.0)
    try vp.setVoiceProcessing(bypass: true, agc: false)

    // D: plain capture while the bypassed VPIO unit is still running on the same mic.
    let plainD = try Capture(label: "plain", vpio: false, input: mic, output: spk)
    try plainD.start()
    measure("D  plain HAL input WHILE a bypassed VPIO unit runs on the mic", [plainD, vp], settle: 1.0, seconds: 4.0)
    plainD.dispose()

    // E: VPIO unit stopped but still allocated (like an idle, pooled unit).
    vp.stop()
    let plainE = try Capture(label: "plain", vpio: false, input: mic, output: spk)
    try plainE.start()
    measure("E  plain HAL input, VPIO unit stopped but still allocated", [plainE], settle: 1.0, seconds: 4.0)

    // F1: dispose the VPIO unit while the same plain capture keeps running (does it recover by itself?).
    vp.dispose()
    measure("F1 same plain capture, right after the VPIO unit is disposed", [plainE], settle: 1.5, seconds: 4.0)
    plainE.dispose()

    // F2: a fresh plain capture with no VPIO unit left.
    let plainF = try Capture(label: "plain", vpio: false, input: mic, output: spk)
    try plainF.start()
    measure("F2 fresh plain HAL input, no VPIO unit left", [plainF], settle: 1.0, seconds: 4.0)
    plainF.dispose()
} catch {
    out("RESULT: FAILED - \(error)")
    playCue("Basso")
    exit(4)
}

playCue("Glass")
out("")
out(">>> DONE - you can stop talking")
out("")
out("summary (dBFS rms / peak):")
for (name, rms, peak) in summary {
    out(String(format: "  %@ / %@   %@", fmtDB(rms), fmtDB(peak), name))
}
out("RESULT: OK")
