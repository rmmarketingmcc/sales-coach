// Sales Coach Recorder: records your online calls on your own Mac, for Sales Coach's live coach.
//
// Runs in the background (a LaunchAgent) and records on its own, with no bot in the call: when a
// browser or call app holds the microphone, it records the call audio (a Core Audio process tap,
// so the other side, also with headphones) and your microphone to separate tracks under
// ~/CallRecordings/<UTC timestamp>/. The coach (engine/coach.py) reads both tracks as they grow.
//
// Build: ./build.sh. Debug (launch through `open` so macOS checks THIS app's permissions, not the terminal's):
//   open -W "~/Applications/Sales Coach Recorder.app" --args --list      who holds the mic / plays audio now
//   open -W "~/Applications/Sales Coach Recorder.app" --args --test 15   record 15 s unconditionally
//   ... --test 15 --mic "MacBook Pro Microphone"                          read that mic directly, not the call app's
//   SALES_COACH_ROOT=<dir> <binary> --test 30 --mic-only --extra-app ffmpeg   follow ffmpeg's mic, outside ~/CallRecordings
// Your side is the mic the call app records from (Core Audio's per-process device list), not the Mac's default
// input, and a switch in the call app's settings mid-call starts a new mic segment on the new mic.
// It never records without a call: it only starts while a call app holds the mic, stops 30 s after
// the app lets go, and outside calendar meetings (.schedule.json, written by the coach) it also stops
// once nobody else has spoken for 10 min.
// Everything is logged to ~/CallRecordings/callrec.log.

import Accelerate
import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Config

// SALES_COACH_ROOT: a test run writes somewhere else, so the coach never takes it for a call.
let rootDir = ProcessInfo.processInfo.environment["SALES_COACH_ROOT"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CallRecordings")
let queueDir = rootDir.appendingPathComponent(".queue")
let logFile = rootDir.appendingPathComponent("callrec.log")
let pollInterval: TimeInterval = 1.0
let startAfterTicks = 3                   // a meeting app must hold the mic this many polls in a row
let stopAfterSilence: TimeInterval = 30   // ...and release it this long before we stop
let minKeepDuration: TimeInterval = 90    // shorter recordings (mic tests, voice notes) are deleted
let scheduleFile = rootDir.appendingPathComponent(".schedule.json")
var quietLimitOutsideMeetings: TimeInterval = 600  // stop when nobody else has spoken this long (--quiet-limit)
var forcedMic: String?                    // --mic "<device name>": read that device directly, never follow the call app
var micOnly = false                       // --mic-only: no system track (testing the mic from a terminal, where the tap can hang)
let remoteSoundRMS: Float = 0.003         // call audio louder than this (~-50 dBFS) counts as someone talking
let maxDuration: TimeInterval = 4 * 3600  // safety cap; a call still running starts a new recording
// A phone call on speaker: no app on the Mac holds the mic, so this file is the call. Sales Coach's menu creates it
// ("Start telefonopkald") and deletes it ("Stop"); recording runs exactly that long, both voices on the mic.
let phoneFlag = rootDir.appendingPathComponent(".phone_call")
// The next meeting's video link was opened: the coach writes this, and the recording in
// progress ends and a new one starts at once, so each meeting gets its own recording, coach and notes.
let splitFlag = rootDir.appendingPathComponent(".split")
// "Stop og slet" in the coach: the recording going on now is stopped and deleted, and nothing new starts until the
// call app lets go of the mic (the coach writes this file and deletes everything else of the call).
let stopFlag = rootDir.appendingPathComponent(".stop")

// Apps whose microphone use means "I'm in a call". Lowercase prefix of the Core Audio
// process bundle ID (browser helpers report e.g. com.google.chrome.helper).
var meetingApps = [
    "com.google.chrome", "com.apple.safari", "com.apple.webkit", "company.thebrowser",
    "com.brave.browser", "com.microsoft.edgemac", "org.mozilla.firefox", "com.vivaldi.vivaldi",
    "com.operasoftware.opera", "us.zoom.xos", "com.microsoft.teams", "com.tinyspeck.slackmacgap",
    "com.apple.facetime", "net.whatsapp.whatsapp", "desktop.whatsapp", "com.hnc.discord",
    "com.cisco.webex", "com.webex",
    // An iPhone call taken on the Mac (Continuity) and FaceTime audio run in this system daemon, not in an app. It
    // holds the mic only during such a call, so the call records by itself, with your mic and the call's audio as
    // two tracks, and stops when you hang up: no "Start telefonopkald" to press, and no Stop to forget.
    "com.apple.avconferenced",
]
let iPhoneCallApp = "com.apple.avconferenced"
// Kept out of the system-audio track: music during a call is only noise for the transcript.
let excludedFromTap = ["com.spotify.client", "com.apple.music", "com.roli"]

// MARK: - Logging

let logStamp: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

func log(_ message: String) {
    let line = "[\(logStamp.string(from: Date()))] \(message)\n"
    print(line, terminator: "")
    guard let data = line.data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: logFile) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: logFile)
    }
}

// MARK: - Core Audio helpers

enum RecError: Error, CustomStringConvertible {
    case os(String, OSStatus)
    case other(String)

    var description: String {
        switch self {
        case .os(let what, let status): return "\(what) failed (OSStatus \(status))"
        case .other(let text): return text
        }
    }
}

func propertyAddress(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var address = propertyAddress(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    return status == noErr ? value : nil
}

func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = propertyAddress(selector)
    var ref: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ref)
    guard status == noErr, let ref else { return nil }
    return ref.takeRetainedValue() as String
}

func readObjectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var address = propertyAddress(selector, scope: scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

struct AudioProcess {
    let object: AudioObjectID
    let pid: pid_t
    let bundleID: String   // lowercase, "" for command-line tools
    let name: String       // lowercase executable name
    let input: Bool
    let output: Bool

    var label: String { bundleID.isEmpty ? name : bundleID }
}

func executableName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
    return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent.lowercased()
}

func describeProcess(_ object: AudioObjectID, input: Bool, output: Bool) -> AudioProcess {
    let pid = readValue(object, kAudioProcessPropertyPID, pid_t(-1)) ?? -1
    return AudioProcess(object: object, pid: pid,
                        bundleID: (readString(object, kAudioProcessPropertyBundleID) ?? "").lowercased(),
                        name: executableName(pid), input: input, output: output)
}

func processObjects() -> [AudioObjectID] {
    readObjectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
}

func isRunning(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
    (readValue(object, selector, UInt32(0)) ?? 0) != 0
}

/// Every process Core Audio knows about (used for --list and the tap exclusion list).
func audioProcesses() -> [AudioProcess] {
    processObjects().map {
        describeProcess($0, input: isRunning($0, kAudioProcessPropertyIsRunningInput),
                        output: isRunning($0, kAudioProcessPropertyIsRunningOutput))
    }
}

/// Processes holding the microphone right now. Cheap enough for a 1 s poll: names are
/// only resolved for the (usually zero or one) processes with input running.
func micHolders() -> [AudioProcess] {
    processObjects()
        .filter { isRunning($0, kAudioProcessPropertyIsRunningInput) }
        .map { describeProcess($0, input: true, output: false) }
        .filter { $0.pid != getpid() }
}

func isMeetingApp(_ process: AudioProcess) -> Bool {
    meetingApps.contains { process.bundleID.hasPrefix($0) || (!process.name.isEmpty && process.name == $0) }
}

func deviceName(_ device: AudioDeviceID) -> String {
    readString(device, kAudioObjectPropertyName) ?? "device \(device)"
}

func defaultInputDevice() -> AudioDeviceID? {
    let device = readValue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0)) ?? 0
    return device == 0 ? nil : device
}

/// The microphones these processes record from right now. A call app keeps its own mic choice, so this is not
/// always the Mac's default input: AirPods that connect a few seconds into a call become the default, and if their
/// mic is dead and you switch the call app back to the built-in mic, a recorder on the default input keeps the dead
/// line for the rest of the call (your whole side of the transcript is noise).
func inputDevices(of processes: [AudioProcess]) -> [AudioDeviceID] {
    let devices = Set(readObjectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices))
    var used: [AudioDeviceID] = []
    for process in processes {
        for device in readObjectList(process.object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        where devices.contains(device) && !used.contains(device) {
            used.append(device)
        }
    }
    return used
}

// MARK: - Writers

/// 16-bit PCM CAF: survives a crash mid-call (an unfinished AAC/m4a file is unreadable).
func pcmFileSettings(_ format: AVAudioFormat) -> [String: Any] {
    [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
     AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16,
     AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
}

let hostTimebase: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1_000_000_000
}()

func hostSeconds(_ ticks: UInt64) -> Double { Double(ticks) * hostTimebase }

func closeFile(_ file: AVAudioFile?) {
    guard let file else { return }
    if #available(macOS 15.0, *) { file.close() }
}

func bufferRMS(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let data = buffer.floatChannelData else { return 0 }
    let count = Int(buffer.frameLength) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
    guard count > 0 else { return 0 }
    var rms: Float = 0
    vDSP_rmsqv(data[0], 1, &rms, vDSP_Length(count))
    return rms
}

func bufferPeak(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let data = buffer.floatChannelData else { return 0 }
    let count = Int(buffer.frameLength) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
    guard count > 0 else { return 0 }
    var peak: Float = 0
    vDSP_maxmgv(data[0], 1, &peak, vDSP_Length(count))
    return peak
}

/// System audio (everything the Mac plays, minus music apps) via a Core Audio process
/// tap on a tap-only aggregate device. No physical sub-device, so switching output
/// (AirPods <-> speakers) mid-call does not change what we read.
final class SystemTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "callrec.systemtap", qos: .userInitiated)
    private(set) var peak: Float = 0
    private var callbacks = 0
    private var unreadable = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var lastSoundAt: Date?
    var onFormatChange: (() -> Void)?

    /// When the call audio last had someone talking (survives segment rolls).
    var lastSound: Date? { queue.sync { lastSoundAt } }

    private func writeSilence(_ frames: AVAudioFramePosition, format: AVAudioFormat, to file: AVAudioFile) {
        let chunk = AVAudioFrameCount(format.sampleRate)
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(AVAudioFramePosition(chunk), remaining))
            for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            do { try file.write(from: silence) } catch {
                log("system audio silence write failed: \(error)")
                return
            }
            framesWritten += AVAudioFramePosition(silence.frameLength)
            remaining -= AVAudioFramePosition(silence.frameLength)
        }
    }

    func start(writingTo url: URL) throws {
        let excluded = audioProcesses()
            .filter { process in excludedFromTap.contains { process.bundleID.hasPrefix($0) } || process.pid == getpid() }
            .map(\.object)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "Sales Coach Recorder"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw RecError.os("AudioHardwareCreateProcessTap", status) }

        var address = propertyAddress(kAudioTapPropertyFormat)
        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &streamDescription)
        guard status == noErr else { throw RecError.os("read tap format", status) }
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw RecError.other("unsupported tap format")
        }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sales Coach Recorder tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString],
            ],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw RecError.os("AudioHardwareCreateAggregateDevice", status) }

        let file = try AVAudioFile(forWriting: url, settings: pcmFileSettings(format),
                                   commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
        self.file = file
        peak = 0
        callbacks = 0
        unreadable = 0
        framesWritten = 0
        let startSeconds = hostSeconds(mach_absolute_time())
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, queue) { [weak self] now, input, inputTime, _, _ in
            guard let self, let file = self.file else { return }
            self.callbacks += 1
            // Keep the file on the wall clock: if the tap went quiet (nothing playing),
            // write the gap as silence so this track stays aligned with the mic track.
            let host = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : now.pointee.mHostTime
            let expected = AVAudioFramePosition((hostSeconds(host) - startSeconds) * format.sampleRate)
            if expected - self.framesWritten > AVAudioFramePosition(format.sampleRate / 10) {
                self.writeSilence(expected - self.framesWritten, format: format, to: file)
            }
            if self.callbacks == 1 {
                let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                log("system audio: first buffer list has \(list.count) buffer(s): "
                    + list.map { "\($0.mNumberChannels) ch / \($0.mDataByteSize) B" }.joined(separator: ", "))
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                  buffer.frameLength > 0 else {
                self.unreadable += 1
                return
            }
            do { try file.write(from: buffer) } catch { log("system audio write failed: \(error)") }
            self.framesWritten += AVAudioFramePosition(buffer.frameLength)
            self.peak = max(self.peak, bufferPeak(buffer))
            if bufferRMS(buffer) > remoteSoundRMS { self.lastSoundAt = Date() }
        }
        guard status == noErr else { throw RecError.os("AudioDeviceCreateIOProcIDWithBlock", status) }
        status = AudioDeviceStart(aggregateID, ioProc)
        guard status == noErr else { throw RecError.os("AudioDeviceStart", status) }

        // A format change (e.g. AirPods switching to headset mode) would make the buffers
        // above lie about their layout; the owner rolls to a new segment instead.
        status = AudioObjectAddPropertyListenerBlock(tapID, &address, DispatchQueue.main) { [weak self] _, _ in
            self?.onFormatChange?()
        }
        if status != noErr { log("tap format listener not installed (OSStatus \(status))") }
        log("system audio: \(Int(format.sampleRate)) Hz, \(format.channelCount) ch, excluding \(excluded.count) music process(es)")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(aggregateID, ioProc)
                AudioDeviceDestroyIOProcID(aggregateID, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        queue.sync {
            if file != nil { log("system audio stopped: \(callbacks) callbacks, \(unreadable) unreadable") }
            closeFile(file)
            file = nil
        }
        ioProc = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }
}

/// Your microphone, read straight from the device like the system tap: the default input, or a chosen device (the
/// mic the call app records from, when that is not the default input).
final class MicRecorder {
    private var file: AVAudioFile?
    private let lock = NSLock()
    private(set) var peak: Float = 0
    /// The device being recorded; nil while stopped.
    private(set) var device: AudioDeviceID?
    var onConfigChange: (() -> Void)?
    // The device's IOProc and the listeners that roll the segment when it changes or goes away.
    private var chosen = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "callrec.mic", qos: .userInitiated)
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var defaultListener: (AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)?

    func start(writingTo url: URL, device wanted: AudioDeviceID?) throws {
        if let wanted { try startDevice(wanted, writingTo: url) } else { try startDefault(writingTo: url) }
    }

    /// The default input, straight from the device. AVAudioEngine can freeze the recorder: its inputNode may never
    /// return after a Bluetooth mic changes (the main thread stuck reading the hardware format), so no stop rule
    /// runs and the recording grows for hours. A new default input (headset plugged in, AirPods connected) rolls
    /// to a new segment, as the engine's configuration change did.
    private func startDefault(writingTo url: URL) throws {
        guard let id = defaultInputDevice() else {
            throw RecError.other("no microphone input (no default input device)")
        }
        try startDevice(id, writingTo: url)
        var watched = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onConfigChange?() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &watched, DispatchQueue.main, block) == noErr {
            defaultListener = (watched, block)
        }
    }

    /// An IOProc on the device itself: AVAudioEngine pointed at a chosen AirPods mic restarted itself every second
    /// and recorded nothing.
    private func startDevice(_ id: AudioDeviceID, writingTo url: URL) throws {
        var address = propertyAddress(kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput)
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &description)
        guard status == noErr, description.mSampleRate > 0, description.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &description) else {
            throw RecError.other("\(deviceName(id)) has no readable input format (OSStatus \(status))")
        }
        file = try AVAudioFile(forWriting: url, settings: pcmFileSettings(format),
                               commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
        peak = 0
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, id, queue) { [weak self] _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard list.count > 0 else { return }
            // One stream is the mic; a device with more input streams adds buffers the format does not describe.
            let record = { (source: UnsafePointer<AudioBufferList>) in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: source, deallocator: nil),
                      buffer.frameLength > 0 else { return }
                self?.write(buffer)
            }
            if format.isInterleaved {
                var first = AudioBufferList(mNumberBuffers: 1, mBuffers: list[0])
                withUnsafePointer(to: &first) { record($0) }
            } else {
                record(input)
            }
        }
        guard status == noErr else {
            closeAndForgetFile()
            throw RecError.os("AudioDeviceCreateIOProcIDWithBlock (\(deviceName(id)))", status)
        }
        status = AudioDeviceStart(id, ioProc)
        guard status == noErr else {
            if let ioProc { AudioDeviceDestroyIOProcID(id, ioProc) }
            ioProc = nil
            closeAndForgetFile()
            throw RecError.os("AudioDeviceStart (\(deviceName(id)))", status)
        }
        chosen = id
        // Its format changes (AirPods switching to headset mode) or it goes away: the owner rolls to a new segment.
        for (selector, scope) in [(kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput),
                                  (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                                  (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)] {
            var watched = propertyAddress(selector, scope: scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onConfigChange?() }
            if AudioObjectAddPropertyListenerBlock(id, &watched, DispatchQueue.main, block) == noErr {
                listeners.append((watched, block))
            }
        }
        device = id
        log("mic: \(deviceName(id)), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        do { try file.write(from: buffer) } catch { log("mic write failed: \(error)") }
        peak = max(peak, bufferPeak(buffer))
    }

    private func closeAndForgetFile() {
        lock.lock()
        closeFile(file)
        file = nil
        lock.unlock()
    }

    func stop() {
        if var listener = defaultListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listener.0, DispatchQueue.main, listener.1)
        }
        defaultListener = nil
        if chosen != kAudioObjectUnknown {
            for (address, block) in listeners {
                var address = address
                AudioObjectRemovePropertyListenerBlock(chosen, &address, DispatchQueue.main, block)
            }
            listeners = []
            if let ioProc {
                AudioDeviceStop(chosen, ioProc)
                AudioDeviceDestroyIOProcID(chosen, ioProc)
            }
            queue.sync {}   // a callback still running finishes before the file closes
        }
        ioProc = nil
        chosen = AudioObjectID(kAudioObjectUnknown)
        device = nil
        closeAndForgetFile()
    }
}

// MARK: - One recording

let folderStamp: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
    return f
}()

final class Recording {
    let started: Date
    let dir: URL
    let trigger: String
    private let system = SystemTap()
    private let mic = MicRecorder()
    private var segments: [[String: Any]] = []
    private var systemPeak: Float = 0
    private var micPeak: Float = 0
    private var errors: [String] = []

    init(trigger: String) {
        let now = Date()
        self.trigger = trigger
        started = now
        dir = rootDir.appendingPathComponent(folderStamp.string(from: now))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        system.onFormatChange = { [weak self] in self?.rollSystem() }
        mic.onConfigChange = { [weak self] in
            log("mic configuration changed, starting a new segment")
            self?.rollMic()
        }
    }

    var duration: TimeInterval { Date().timeIntervalSince(started) }

    func start() {
        if !micOnly { startSegment(track: "system") }
        if !startSegment(track: "mic") {   // a mic still settling from a change just before the call: try again
            micGeneration += 1
            restartMic(generation: micGeneration, attempt: 1)
        }
        writeMeta(status: "recording")
    }

    /// quiet: a failed try is not logged again (the mic retry in followCallMic tries every few seconds all call).
    @discardableResult
    private func startSegment(track: String, quiet: Bool = false) -> Bool {
        let index = segments.filter { ($0["track"] as? String) == track }.count + 1
        let name = "\(track)_\(index).caf"
        let url = dir.appendingPathComponent(name)
        do {
            if track == "system" { try system.start(writingTo: url) } else { try mic.start(writingTo: url, device: micTarget()) }
            segments.append(["track": track, "file": name, "offset": duration])
            return true
        } catch {
            let message = "\(track) track not recording: \(error)"
            if !quiet {
                errors.append(message)
                log(message)
            }
            return false
        }
    }

    private func rollSystem() {
        log("system audio format changed, starting a new segment")
        systemPeak = max(systemPeak, system.peak)
        system.stop()
        startSegment(track: "system")
        writeMeta(status: "recording")
    }

    private var micGeneration = 0
    private var stopped = false

    private func rollMic() {
        micPeak = max(micPeak, mic.peak)
        if let device = mic.device { lastMicDevice = device }
        mic.stop()
        micGeneration += 1
        restartMic(generation: micGeneration, attempt: 0)
    }

    private var lastMicDevice: AudioDeviceID?
    private var micMismatchPolls = 0
    private var micMissingPolls = 0
    private var micRetryFailed = false
    private let micRetryEvery = 5   // polls (pollInterval 1 s)

    /// The mic to record: the one the call app records from (the one we were on if the app still uses it, else
    /// the default input if the app uses that too), else the default input (nil). A phone call on speaker has no
    /// call app on the Mac; --mic forces a device by name (testing).
    private func micTarget() -> AudioDeviceID? {
        if let forcedMic {
            return readObjectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
                .first { deviceName($0) == forcedMic }   // read directly even when it is the default (testing)
        }
        guard trigger != "phone" else { return nil }
        let used = inputDevices(of: micHolders().filter(isMeetingApp))
        let fallback = defaultInputDevice()
        let target: AudioDeviceID?
        if let lastMicDevice, used.contains(lastMicDevice) {
            target = lastMicDevice
        } else if let fallback, used.contains(fallback) {
            target = fallback
        } else {
            target = used.first
        }
        return target == fallback ? nil : target   // the default input: followed by its own listener
    }

    /// Every poll: when the call app records from another mic than we do (switched in the call app's settings
    /// mid-call, or never on the default), roll to a new segment on its mic. Two polls in a row, so the moment of
    /// a switch (the app briefly on both mics, or on none) is not a roll.
    func followCallMic(_ holders: [AudioProcess]) {
        guard forcedMic == nil, !stopped else {
            micMismatchPolls = 0
            return
        }
        guard let current = mic.device else {
            // No mic track: it failed at the start and its quick retries ran out. A laptop mic can have no input
            // format for the first seconds while AirPods take over, and then the whole call lost your side. Keep
            // trying every few seconds for as long as the call runs; a new generation cancels any restart still
            // pending, so two starts never race.
            micMismatchPolls = 0
            micMissingPolls += 1
            guard micMissingPolls >= micRetryEvery else { return }
            micMissingPolls = 0
            micGeneration += 1
            if startSegment(track: "mic", quiet: micRetryFailed) {
                log("mic track recovered on \(mic.device.map(deviceName) ?? "the default input")")
                micRetryFailed = false
                writeMeta(status: "recording")
            } else {
                micRetryFailed = true
            }
            return
        }
        micMissingPolls = 0
        guard trigger != "phone" else {
            micMismatchPolls = 0
            return
        }
        let used = inputDevices(of: holders)
        guard !used.isEmpty, !used.contains(current) else {
            micMismatchPolls = 0
            return
        }
        micMismatchPolls += 1
        guard micMismatchPolls >= 2 else { return }
        micMismatchPolls = 0
        log("call app records from \(used.map(deviceName).joined(separator: ", ")), not \(deviceName(current)): "
            + "starting a new mic segment")
        rollMic()
    }

    /// The new device a moment after the change (its format settles), a few tries; a newer change or the end of
    /// the recording cancels it.
    private func restartMic(generation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.5 : 1.0)) { [weak self] in
            guard let self, !self.stopped, generation == self.micGeneration else { return }
            if !self.startSegment(track: "mic") && attempt < 5 {
                self.restartMic(generation: generation, attempt: attempt + 1)
                return
            }
            self.writeMeta(status: "recording")
        }
    }

    func stop() {
        stopped = true
        systemPeak = max(systemPeak, system.peak)
        micPeak = max(micPeak, mic.peak)
        system.stop()
        mic.stop()
    }

    var peaks: (system: Float, mic: Float) { (systemPeak, micPeak) }

    var lastRemoteSound: Date { max(started, system.lastSound ?? started) }

    func writeMeta(status: String, reason: String? = nil) {
        var meta: [String: Any] = [
            "status": status,
            "started": logStamp.string(from: started),
            "trigger": trigger,
            "segments": segments,
            "pid": Int(getpid()),
        ]
        if status != "recording" {
            meta["ended"] = logStamp.string(from: Date())
            meta["duration_s"] = Int(duration)
            meta["system_peak"] = Double(systemPeak)
            meta["mic_peak"] = Double(micPeak)
            if let reason { meta["stop_reason"] = reason }
        }
        if !errors.isEmpty { meta["errors"] = errors }
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
    }
}

// MARK: - Detection loop

func queueProcessing() {
    try? FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
    try? logStamp.string(from: Date()).write(to: queueDir.appendingPathComponent("trigger"),
                                             atomically: true, encoding: .utf8)
}

/// A crash or reboot mid-call leaves meta.json at "recording": mark them done so the coach can finish them.
func recoverInterruptedRecordings() {
    guard let folders = try? FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil) else { return }
    var recovered = 0
    for folder in folders {
        let metaURL = folder.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: metaURL),
              var meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              meta["status"] as? String == "recording" else { continue }
        meta["status"] = "done"
        meta["stop_reason"] = "recorder restarted mid-call"
        if let out = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: metaURL, options: .atomic)
            recovered += 1
        }
    }
    if recovered > 0 {
        log("recovered \(recovered) interrupted recording(s)")
        queueProcessing()
    }
}

/// Calendar meetings with guests or a meeting link, written every minute by the coach
/// (the recorder reads no calendar of its own).
struct Schedule {
    let fresh: Bool        // file updated within the last 2 hours
    let inMeeting: Bool    // now is within [start - 10 min, end + 30 min] of one of them

    static func now() -> Schedule {
        guard let data = try? Data(contentsOf: scheduleFile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let updated = (json["updated"] as? String).flatMap(logStamp.date(from:)) else {
            return Schedule(fresh: false, inMeeting: false)
        }
        let now = Date()
        let meetings = json["meetings"] as? [[String: Any]] ?? []
        let inMeeting = meetings.contains { meeting in
            guard let start = (meeting["start"] as? String).flatMap(logStamp.date(from:)),
                  let end = (meeting["end"] as? String).flatMap(logStamp.date(from:)) else { return false }
            return now >= start.addingTimeInterval(-600) && now <= end.addingTimeInterval(1800)
        }
        return Schedule(fresh: now.timeIntervalSince(updated) < 7200, inMeeting: inMeeting)
    }
}

/// Every rule that stops a recording runs on the main thread's 1 s poll, so a main thread stuck in a system call
/// stops them all: one recording can then run for half a day (gigabytes) and miss the next call. This checks the
/// poll from its own queue and exits when it has not run for `limit`; launchd (KeepAlive) starts the recorder again
/// and recoverInterruptedRecordings hands the cut-off recording to the coach. Uptime, not wall time, so a Mac
/// waking from sleep is not a stall.
final class MainWatchdog {
    static let limit: TimeInterval = 90
    private let lock = NSLock()
    private var lastBeat = DispatchTime.now()
    private var timer: DispatchSourceTimer?

    func beat() {
        lock.lock()
        lastBeat = DispatchTime.now()
        lock.unlock()
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "callrec.watchdog", qos: .utility))
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stalled = Double(DispatchTime.now().uptimeNanoseconds - self.lastBeat.uptimeNanoseconds) / 1e9
            self.lock.unlock()
            guard stalled >= MainWatchdog.limit else { return }
            log("main loop stuck for \(Int(stalled)) s, exiting so launchd starts the recorder again")
            _exit(70)
        }
        timer.resume()
        self.timer = timer
    }
}

let watchdog = MainWatchdog()

final class Controller {
    private var recording: Recording?
    private var holdTicks = 0
    private var lastMicUse = Date.distantPast
    // After a quiet-stop the call tab is usually still open; don't start again until it lets go of the mic.
    private var waitForMicRelease = false
    private var schedule = Schedule(fresh: false, inMeeting: false)
    private var scheduleReadAt = Date.distantPast

    func tick() {
        watchdog.beat()
        let holders = micHolders().filter(isMeetingApp)
        let now = Date()
        let phone = FileManager.default.fileExists(atPath: phoneFlag.path)
        if FileManager.default.fileExists(atPath: stopFlag.path) {
            let at = (try? FileManager.default.attributesOfItem(atPath: stopFlag.path))?[.modificationDate] as? Date
            try? FileManager.default.removeItem(at: stopFlag)
            if let current = recording, let at, now.timeIntervalSince(at) < 30 {   // an old one is ignored
                current.stop()
                recording = nil
                try? FileManager.default.removeItem(at: current.dir)
                try? FileManager.default.removeItem(at: phoneFlag)
                waitForMicRelease = current.trigger != "phone"
                log("recording deleted on request: \(current.dir.lastPathComponent)")
                return
            }
        }
        if FileManager.default.fileExists(atPath: splitFlag.path) {
            let at = (try? FileManager.default.attributesOfItem(atPath: splitFlag.path))?[.modificationDate] as? Date
            try? FileManager.default.removeItem(at: splitFlag)
            if let current = recording, let at, now.timeIntervalSince(at) < 30 {   // an old one is ignored
                let trigger = current.trigger
                finish(current, reason: "the next meeting's Meet was opened")
                let next = Recording(trigger: trigger)
                log("recording started (\(trigger), next meeting) -> \(next.dir.lastPathComponent)")
                next.start()
                self.recording = next
                lastMicUse = now
                return
            }
        }
        if let recording, recording.trigger == "phone" {
            recording.followCallMic(holders)   // only the retry of a mic that failed: both voices are on it
            if !phone {
                finish(recording, reason: "phone call stopped in Sales Coach")
            } else if recording.duration >= maxDuration {
                try? FileManager.default.removeItem(at: phoneFlag)
                finish(recording, reason: "max duration reached")
            }
            return
        }
        if recording == nil && phone {
            let recording = Recording(trigger: "phone")
            log("recording started (phone call on speaker) -> \(recording.dir.lastPathComponent)")
            recording.start()
            self.recording = recording
            return
        }
        if let recording {
            // "Start telefonopkald" pressed out of habit while the iPhone call already records by itself: the flag
            // would start a second, empty recording the moment this one ends.
            if phone && recording.trigger.contains(iPhoneCallApp) { try? FileManager.default.removeItem(at: phoneFlag) }
            if !holders.isEmpty { lastMicUse = now }
            recording.followCallMic(holders)
            if now.timeIntervalSince(scheduleReadAt) >= 30 {
                schedule = Schedule.now()
                scheduleReadAt = now
            }
            // Never cut a calendar meeting. Outside one, a call where nobody else has said
            // anything for a while is a forgotten tab or a solo session, not a meeting.
            let quietLimit: TimeInterval? = schedule.inMeeting ? nil : (schedule.fresh ? quietLimitOutsideMeetings : 1800)
            if now.timeIntervalSince(lastMicUse) >= stopAfterSilence {
                finish(recording, reason: "call app released the mic")
            } else if let quietLimit, now.timeIntervalSince(recording.lastRemoteSound) >= quietLimit {
                let span = quietLimit >= 120 ? "\(Int(quietLimit / 60)) min" : "\(Int(quietLimit)) s"
                finish(recording, reason: "nobody else spoke for \(span) outside a calendar meeting")
                waitForMicRelease = true
            } else if recording.duration >= maxDuration {
                finish(recording, reason: "max duration reached")
            }
            return
        }
        if waitForMicRelease {
            if holders.isEmpty { waitForMicRelease = false }
            return
        }
        holdTicks = holders.isEmpty ? 0 : holdTicks + 1
        guard holdTicks >= startAfterTicks else { return }
        holdTicks = 0
        lastMicUse = now
        let trigger = Array(Set(holders.map(\.label))).sorted().joined(separator: ", ")
        let recording = Recording(trigger: trigger)
        log("recording started (\(trigger)) -> \(recording.dir.lastPathComponent)")
        recording.start()
        self.recording = recording
    }

    func finish(_ recording: Recording, reason: String) {
        recording.stop()
        self.recording = nil
        let duration = recording.duration
        if duration < minKeepDuration {
            try? FileManager.default.removeItem(at: recording.dir)
            log("discarded \(Int(duration)) s recording (\(reason), shorter than \(Int(minKeepDuration)) s)")
            return
        }
        recording.writeMeta(status: "done", reason: reason)
        let peaks = recording.peaks
        log("recording saved: \(recording.dir.lastPathComponent), \(Int(duration)) s, \(reason), "
            + String(format: "peaks system %.3f mic %.3f", peaks.system, peaks.mic))
        if peaks.system == 0 { log("WARNING: system audio was silent. Check System Settings > Privacy > Screen & System Audio Recording") }
        if peaks.mic == 0 { log("WARNING: mic was silent. Check System Settings > Privacy > Microphone") }
        queueProcessing()
    }

    func shutdown() {
        if let recording { finish(recording, reason: "recorder shut down") }
    }
}

// MARK: - Main

setvbuf(stdout, nil, _IOLBF, 0)
try? FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
let arguments = CommandLine.arguments

if arguments.contains("--list") {
    log("default input: \(defaultInputDevice().map(deviceName) ?? "none")")
    for process in audioProcesses() where process.input || process.output {
        let mics = process.input ? inputDevices(of: [process]).map(deviceName) : []
        log("\(process.input ? "MIC " : "    ")\(process.output ? "OUT " : "    ")pid \(process.pid) \(process.label)"
            + (isMeetingApp(process) ? "  [call app]" : "") + (mics.isEmpty ? "" : "  from \(mics.joined(separator: ", "))"))
    }
    exit(0)
}

micOnly = arguments.contains("--mic-only")
if let index = arguments.firstIndex(of: "--mic"), index + 1 < arguments.count {
    forcedMic = arguments[index + 1]   // record this device by name (testing)
}

if let index = arguments.firstIndex(of: "--quiet-limit"), index + 1 < arguments.count,
   let seconds = Double(arguments[index + 1]) {
    quietLimitOutsideMeetings = seconds   // for testing the quiet-stop
}

if let index = arguments.firstIndex(of: "--extra-app"), index + 1 < arguments.count {
    meetingApps.append(arguments[index + 1].lowercased())   // for testing detection with e.g. ffmpeg
}

// Ask for microphone access up front so the prompt never lands in the middle of a call.
AVCaptureDevice.requestAccess(for: .audio) { granted in log("microphone permission: \(granted ? "granted" : "DENIED")") }

if let index = arguments.firstIndex(of: "--test") {
    let seconds = index + 1 < arguments.count ? Double(arguments[index + 1]) ?? 10 : 10
    let recording = Recording(trigger: "test")
    log("test recording for \(Int(seconds)) s -> \(recording.dir.lastPathComponent)")
    recording.start()
    let follow = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { _ in
        recording.followCallMic(micHolders().filter(isMeetingApp))
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        follow.invalidate()
        recording.stop()
        recording.writeMeta(status: "test", reason: "test")
        let peaks = recording.peaks
        log(String(format: "test done: peaks system %.3f mic %.3f", peaks.system, peaks.mic))
        exit(0)
    }
    RunLoop.main.run()
}

log("Sales Coach Recorder started (pid \(getpid()))")
recoverInterruptedRecordings()
let controller = Controller()
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        log("received signal \(sig), stopping")
        controller.shutdown()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}
Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { _ in controller.tick() }
watchdog.start()
// Testing the watchdog: --stall-main <s> blocks the main thread after 5 s, as a hung audio call does.
//   SALES_COACH_ROOT=<dir> <binary> --stall-main 200   -> "main loop stuck for 90 s, exiting" after ~95 s
if let index = arguments.firstIndex(of: "--stall-main"), index + 1 < arguments.count,
   let seconds = Double(arguments[index + 1]) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { log("test: blocking the main thread"); Thread.sleep(forTimeInterval: seconds) }
}
RunLoop.main.run()
