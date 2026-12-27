import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation
import os

// MARK: - Bundle Identity & Errors

let appBundleIdentifier: String = Bundle.main.bundleIdentifier ?? "org.systemaudiorecorder.app"

enum RecorderError: Error, LocalizedError, CustomStringConvertible {
    case osStatus(String, OSStatus)
    case message(String)

    var description: String {
        switch self {
        case let .osStatus(op, status):
            if let fourCC = formatFourCC(status) {
                return "\(op) failed: OSStatus \(status) ('\(fourCC)')"
            }
            return "\(op) failed: OSStatus \(status)"
        case let .message(msg):
            return msg
        }
    }

    var errorDescription: String? { description }
}

enum AudioOutputFormat: String, CaseIterable, Identifiable {
    case wav
    case aac
    case alac
    case flac
    case caf

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wav: return "WAV"
        case .aac: return "M4A (AAC)"
        case .alac: return "M4A (ALAC)"
        case .flac: return "FLAC"
        case .caf: return "CAF"
        }
    }

    var shortLabel: String {
        switch self {
        case .wav: return "WAV"
        case .aac: return "AAC"
        case .alac: return "ALAC"
        case .flac: return "FLAC"
        case .caf: return "CAF"
        }
    }

    var fileExtension: String {
        switch self {
        case .wav: return "wav"
        case .aac, .alac: return "m4a"
        case .flac: return "flac"
        case .caf: return "caf"
        }
    }

    var audioFileTypeID: AudioFileTypeID {
        switch self {
        case .wav: return kAudioFileRF64Type // Standard RIFF/WAVE that seamlessly promotes to RF64 beyond 4 GB
        case .aac, .alac: return kAudioFileM4AType
        case .flac: return kAudioFileFLACType
        case .caf: return kAudioFileCAFType
        }
    }

    var supportedBitDepths: [Int] {
        switch self {
        case .wav, .caf: return [16, 24, 32]
        case .alac, .flac: return [16, 24]
        case .aac: return []
        }
    }

    var supportsBitDepth: Bool { !supportedBitDepths.isEmpty }
    var supportsBitRate: Bool { self == .aac }

    func normalizedBitDepth(_ requested: Int) -> Int {
        guard supportsBitDepth else { return 0 }
        if supportedBitDepths.contains(requested) {
            return requested
        }
        return supportedBitDepths.last ?? 16
    }

    static func fromCLI(_ raw: String) -> AudioOutputFormat? {
        switch raw.lowercased() {
        case "wav", "wave", "rf64": return .wav
        case "aac", "m4a": return .aac
        case "alac": return .alac
        case "flac": return .flac
        case "caf": return .caf
        default: return nil
        }
    }

    static func infer(fromExtension ext: String) -> AudioOutputFormat? {
        switch ext.lowercased() {
        case "wav", "wave": return .wav
        case "m4a": return .aac
        case "flac": return .flac
        case "caf": return .caf
        default: return nil
        }
    }

    static let supportedExtensions: Set<String> = ["wav", "wave", "m4a", "flac", "caf"]
}

enum MicRecordingMode: String, CaseIterable, Identifiable {
    case mix = "Mix into recording"
    case separateFile = "Separate mic file"

    var id: String { rawValue }
}

enum TapTarget: Equatable {
    case allSystem
    case includeProcesses([AudioObjectID], displayName: String)
    case excludeProcesses([AudioObjectID], displayName: String)

    var description: String {
        switch self {
        case .allSystem:
            return "All System Audio"
        case let .includeProcesses(_, displayName):
            return displayName
        case let .excludeProcesses(_, displayName):
            return "All except \(displayName)"
        }
    }

    var filenamePrefix: String {
        switch self {
        case .allSystem, .excludeProcesses:
            return "recording"
        case let .includeProcesses(_, displayName):
            let cleaned = sanitizeFilenameComponent(displayName)
            return cleaned.isEmpty ? "recording" : cleaned
        }
    }
}

struct RecordingConfig {
    var outputURL: URL
    var format: AudioOutputFormat = .wav
    var bitDepth: Int = 16
    var aacBitRateKbps: Int = 256
    var tapTarget: TapTarget = .allSystem
    var muteWhileRecording: Bool = false
    var waitForAudioThresholdDB: Double? = nil
    var stopAfterSilenceSeconds: Double? = nil
    var silenceThresholdDB: Double = -55.0
    var includeMicrophone: Bool = false
    var micDeviceUID: String? = nil
    var micMode: MicRecordingMode = .mix
    var micGain: Float = 1.0
}

// MARK: - Devices, Processes & Snapshots

struct OutputDeviceInfo: Equatable {
    let deviceID: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
    let channels: UInt32

    var summary: String {
        let rateText: String
        if sampleRate >= 1000 {
            let khz = sampleRate / 1000.0
            rateText = khz.rounded() == khz ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)
        } else if sampleRate > 0 {
            rateText = String(format: "%.0f Hz", sampleRate)
        } else {
            rateText = "Unknown rate"
        }
        return "\(name) · \(rateText) · \(channels)ch"
    }
}

struct InputDeviceInfo: Equatable, Identifiable {
    let deviceID: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
    let channels: UInt32

    var id: String { uid }
}

struct AudioProcessGroup: Equatable, Identifiable {
    let id: String
    let name: String
    let bundleID: String
    let pids: [pid_t]
    let objectIDs: [AudioObjectID]
    let isPlayingAudio: Bool
    let appURL: URL?
}

struct RecordingSnapshot {
    let leftPeak: Float
    let rightPeak: Float
    let micPeak: Float
    let overallPeak: Float
    let didClip: Bool
    let everClipped: Bool
    let totalFrames: UInt64
    let sampleRate: Double
    let writeError: OSStatus
    let micWriteError: OSStatus
    let isPaused: Bool
    let isWaitingForAudio: Bool
    let hasDetectedAudio: Bool
    let continuousSilenceSeconds: Double
    let silenceTriggeredStop: Bool
    let deviceDisconnected: Bool
    let defaultOutputChanged: Bool

    var intervalPeak: Float {
        max(leftPeak, rightPeak)
    }

    var capturedSeconds: Double {
        sampleRate > 0 ? Double(totalFrames) / sampleRate : 0
    }
}

struct RecordingResult {
    let url: URL
    let micURL: URL?
    let deviceName: String
    let targetDescription: String
    let format: AudioOutputFormat
    let sampleRate: Double
    let channels: UInt32
    let bitDepth: Int
    let aacBitRateKbps: Int
    let durationSeconds: Double
    let fileSizeBytes: Int64
    let micFileSizeBytes: Int64?
    let overallPeak: Float
    let everClipped: Bool
    let writeError: OSStatus
    let micWriteError: OSStatus
    let stopReason: String?

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var formattedMicSize: String? {
        micFileSizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    var formatSummary: String {
        switch format {
        case .aac:
            return "M4A AAC \(aacBitRateKbps) kbps"
        case .alac:
            return "M4A ALAC \(bitDepth)-bit"
        case .flac:
            return "FLAC \(bitDepth)-bit"
        case .wav:
            return bitDepth == 32 ? "WAV 32-bit float" : "WAV \(bitDepth)-bit"
        case .caf:
            return bitDepth == 32 ? "CAF 32-bit float" : "CAF \(bitDepth)-bit"
        }
    }

    var wasSilent: Bool {
        overallPeak == 0
    }
}

// MARK: - Formatting & File Utilities

func formatFourCC(_ status: OSStatus) -> String? {
    let val = UInt32(bitPattern: status)
    let bytes: [UInt8] = [
        UInt8((val >> 24) & 0xFF),
        UInt8((val >> 16) & 0xFF),
        UInt8((val >> 8) & 0xFF),
        UInt8(val & 0xFF),
    ]
    guard bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) else { return nil }
    return String(bytes: bytes, encoding: .ascii)
}

func formatDB(_ amplitude: Float) -> String {
    guard amplitude > 0 else { return "-inf dB" }
    let db = 20.0 * log10(Double(amplitude))
    return String(format: "%+.1f dB", db)
}

func dbToLinear(_ db: Double) -> Float {
    Float(pow(10.0, db / 20.0))
}

func normalizedLevel(_ amplitude: Float, minDB: Double = -60.0) -> Double {
    guard amplitude > 0 else { return 0 }
    let db = max(minDB, min(0.0, 20.0 * log10(Double(amplitude))))
    return (db - minDB) / (0.0 - minDB)
}

func formatElapsed(_ seconds: Double, includeTenths: Bool = false) -> String {
    let clamped = max(0, seconds)
    let total = Int(clamped.rounded(.down))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if includeTenths {
        let tenths = Int((clamped * 10).rounded(.down)) % 10
        if h > 0 {
            return String(format: "%d:%02d:%02d.%d", h, m, s, tenths)
        }
        return String(format: "%02d:%02d.%d", m, s, tenths)
    }
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}

func sanitizeDisplayName(_ raw: String) -> String {
    let invisibleScalars: Set<UInt32> = [0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF]
    let filtered = raw.unicodeScalars.filter { !invisibleScalars.contains($0.value) }
    return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
}

func sanitizeFilenameComponent(_ raw: String) -> String {
    let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
    let cleaned = sanitizeDisplayName(raw)
        .components(separatedBy: forbidden)
        .joined(separator: "-")
        .replacingOccurrences(of: " ", with: "-")
        .trimmingCharacters(in: CharacterSet(charactersIn: ".- "))
    if cleaned.count > 40 {
        return String(cleaned.prefix(40))
    }
    return cleaned
}

func defaultRecordingsDirectory() -> URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Recordings", isDirectory: true)
}

func makeUniqueRecordingURL(
    in directory: URL? = nil,
    prefix: String = "recording",
    format: AudioOutputFormat = .wav
) throws -> URL {
    let fm = FileManager.default
    let dir = directory ?? defaultRecordingsDirectory()
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let stamp = formatter.string(from: Date())
    let safePrefix = sanitizeFilenameComponent(prefix)
    let basePrefix = safePrefix.isEmpty ? "recording" : safePrefix
    let ext = format.fileExtension

    let baseURL = dir.appendingPathComponent("\(basePrefix)-\(stamp).\(ext)")
    if !fm.fileExists(atPath: baseURL.path) {
        return baseURL
    }
    var suffix = 2
    while true {
        let candidate = dir.appendingPathComponent("\(basePrefix)-\(stamp)-\(suffix).\(ext)")
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        suffix += 1
    }
}

func makeDefaultRecordingURL(in directory: URL? = nil, format: AudioOutputFormat = .wav) throws -> URL {
    try makeUniqueRecordingURL(in: directory, prefix: "recording", format: format)
}

func makeCompanionMicURL(for mainURL: URL) -> URL {
    let ext = mainURL.pathExtension
    let stem = mainURL.deletingPathExtension().lastPathComponent
    let dir = mainURL.deletingLastPathComponent()
    let fm = FileManager.default
    let first = dir.appendingPathComponent("\(stem)-mic.\(ext)")
    if !fm.fileExists(atPath: first.path) {
        return first
    }
    var suffix = 2
    while true {
        let candidate = dir.appendingPathComponent("\(stem)-mic-\(suffix).\(ext)")
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        suffix += 1
    }
}

func resolveOutputURL(
    from pathArg: String?,
    format: AudioOutputFormat,
    prefix: String = "recording",
    noOverwrite: Bool = false
) throws -> URL {
    let fm = FileManager.default
    let url: URL
    if let pathArg {
        let expanded = (pathArg as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else {
            url = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(expanded)
        }
        if noOverwrite && fm.fileExists(atPath: url.path) {
            throw RecorderError.message("Output file already exists (use without --no-overwrite to replace): \(url.path)")
        }
    } else {
        url = try makeUniqueRecordingURL(in: nil, prefix: prefix, format: format)
    }
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return url
}

// MARK: - Core Audio Hardware Helpers

func getDefaultOutputDeviceID() throws -> AudioObjectID {
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &size,
        &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else {
        throw RecorderError.osStatus("Get default output device", status)
    }
    return deviceID
}

func getDefaultInputDeviceID() -> AudioObjectID? {
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &size,
        &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
}

func getStringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String {
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
    guard status == noErr, let cfString = value?.takeRetainedValue() else {
        throw RecorderError.osStatus("Read string property \(selector)", status)
    }
    return cfString as String
}

func getASBDProperty(
    objectID: AudioObjectID,
    selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope
) throws -> AudioStreamBasicDescription {
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &asbd)
    guard status == noErr else {
        throw RecorderError.osStatus("Read stream format property", status)
    }
    return asbd
}

func getStreamConfigurationCounts(deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> (bufferCount: Int, channelCount: UInt32) {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
        return (0, 0)
    }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
        return (0, 0)
    }
    let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    var channels: UInt32 = 0
    for buf in abl {
        channels += buf.mNumberChannels
    }
    return (abl.count, channels)
}

func getDeviceNominalSampleRate(_ deviceID: AudioObjectID) -> Double {
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr, rate > 0 {
        return rate
    }
    return 0
}

func getCurrentOutputDeviceInfo() throws -> OutputDeviceInfo {
    let deviceID = try getDefaultOutputDeviceID()
    let uid = try getStringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID)
    let name = (try? getStringProperty(objectID: deviceID, selector: kAudioObjectPropertyName)) ?? uid
    let asbd = try? getASBDProperty(
        objectID: deviceID,
        selector: kAudioDevicePropertyStreamFormat,
        scope: kAudioDevicePropertyScopeOutput
    )
    let nominal = getDeviceNominalSampleRate(deviceID)
    let (_, outChannels) = getStreamConfigurationCounts(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
    return OutputDeviceInfo(
        deviceID: deviceID,
        uid: uid,
        name: name,
        sampleRate: nominal > 0 ? nominal : (asbd?.mSampleRate ?? 48000),
        channels: outChannels > 0 ? outChannels : (asbd?.mChannelsPerFrame ?? 2)
    )
}

func listInputDevices() -> [InputDeviceInfo] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
          size > 0
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var deviceIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
        return []
    }

    var results: [InputDeviceInfo] = []
    for devID in deviceIDs {
        let (_, inChannels) = getStreamConfigurationCounts(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
        guard inChannels > 0 else { continue }
        guard let uid = try? getStringProperty(objectID: devID, selector: kAudioDevicePropertyDeviceUID) else { continue }
        if uid.hasPrefix("\(appBundleIdentifier).aggregate.") { continue }
        let name = (try? getStringProperty(objectID: devID, selector: kAudioObjectPropertyName)) ?? uid
        let rate = getDeviceNominalSampleRate(devID)
        results.append(InputDeviceInfo(deviceID: devID, uid: uid, name: name, sampleRate: rate, channels: inChannels))
    }
    return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

func translatePIDToAudioProcessObject(_ pid: pid_t) -> AudioObjectID? {
    var mutablePID = pid
    var objID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        UInt32(MemoryLayout<pid_t>.size),
        &mutablePID,
        &size,
        &objID
    )
    guard status == noErr, objID != kAudioObjectUnknown else { return nil }
    return objID
}

private func parentPID(of pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.stride
    let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
    guard ret == Int32(size), info.pbi_ppid > 1 else { return nil }
    return pid_t(info.pbi_ppid)
}

private func processExecutableName(of pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let ret = proc_name(pid, &buffer, UInt32(buffer.count))
    guard ret > 0 else { return nil }
    return String(cString: buffer)
}

func listAudioProcesses(excludingSelf: Bool = true, includeSystemDaemons: Bool = false) -> [AudioProcessGroup] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
          size > 0
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var objectIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objectIDs) == noErr else {
        return []
    }

    let myPID = getpid()
    let myBundleID = appBundleIdentifier
    let runningApps = NSWorkspace.shared.runningApplications
    var regularAppsByBundle: [String: NSRunningApplication] = [:]
    var appsByPID: [pid_t: NSRunningApplication] = [:]
    for app in runningApps {
        appsByPID[app.processIdentifier] = app
        if app.activationPolicy == .regular, let bid = app.bundleIdentifier {
            regularAppsByBundle[bid] = app
        }
    }

    struct Bucket {
        var name: String
        var bundleID: String
        var pids: [pid_t] = []
        var objectIDs: [AudioObjectID] = []
        var isPlayingAudio: Bool = false
        var appURL: URL?
        var isRegularApp: Bool = false
    }

    var buckets: [String: Bucket] = [:]

    for objID in objectIDs {
        var pid: pid_t = 0
        var pSize = UInt32(MemoryLayout<pid_t>.size)
        var pAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(objID, &pAddr, 0, nil, &pSize, &pid) == noErr, pid > 0 else { continue }
        if excludingSelf && pid == myPID { continue }

        let bundleID = (try? getStringProperty(objectID: objID, selector: kAudioProcessPropertyBundleID)) ?? ""
        if excludingSelf && !myBundleID.isEmpty && bundleID == myBundleID { continue }

        var runningOut: UInt32 = 0
        var rSize = UInt32(MemoryLayout<UInt32>.size)
        var rAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let _ = AudioObjectGetPropertyData(objID, &rAddr, 0, nil, &rSize, &runningOut)
        let isPlaying = runningOut != 0

        // Resolve the owning user-facing app (handles Chrome/Electron helpers and Safari WebKit.GPU)
        var resolvedApp: NSRunningApplication? = appsByPID[pid]
        if resolvedApp?.activationPolicy != .regular {
            // Walk up parent PIDs (up to 4 hops) to find owning regular app
            var cur = pid
            for _ in 0..<4 {
                guard let ppid = parentPID(of: cur) else { break }
                if let parentApp = appsByPID[ppid], parentApp.activationPolicy == .regular {
                    resolvedApp = parentApp
                    break
                }
                cur = ppid
            }
        }
        if resolvedApp?.activationPolicy != .regular && !bundleID.isEmpty {
            // Match helper bundle IDs like com.google.Chrome.helper -> com.google.Chrome
            for (regBid, regApp) in regularAppsByBundle {
                if bundleID.hasPrefix(regBid + ".") {
                    resolvedApp = regApp
                    break
                }
            }
        }
        if resolvedApp?.activationPolicy != .regular &&
            (bundleID == "com.apple.WebKit.GPU" || bundleID == "com.apple.WebKit.WebContent") {
            if let safari = regularAppsByBundle["com.apple.Safari"] {
                resolvedApp = safari
            }
        }

        let isRegular = resolvedApp?.activationPolicy == .regular
        let isUserFacingBundle = resolvedApp != nil && !(bundleID.hasPrefix("com.apple.") && !isRegular && !isPlaying)

        if !includeSystemDaemons && !isRegular && !isPlaying {
            // Skip background macOS daemons unless actively outputting audio or explicitly requested
            if bundleID.isEmpty || bundleID.hasPrefix("com.apple.") || !isUserFacingBundle {
                continue
            }
        }

        let groupKey: String
        let groupName: String
        let groupBundle: String
        let groupURL: URL?

        if let app = resolvedApp, isRegular {
            groupBundle = app.bundleIdentifier ?? bundleID
            groupKey = !groupBundle.isEmpty ? groupBundle : "pid-\(app.processIdentifier)"
            groupName = sanitizeDisplayName(app.localizedName ?? groupBundle)
            groupURL = app.bundleURL
        } else if bundleID == "com.apple.WebKit.GPU" || bundleID == "com.apple.WebKit.WebContent" {
            groupKey = "com.apple.WebKit.Audio"
            groupName = "Safari / WebKit Audio"
            groupBundle = bundleID
            groupURL = nil
        } else if !bundleID.isEmpty {
            groupKey = bundleID
            groupName = sanitizeDisplayName(resolvedApp?.localizedName ?? processExecutableName(of: pid) ?? bundleID)
            groupBundle = bundleID
            groupURL = resolvedApp?.bundleURL
        } else {
            let procName = processExecutableName(of: pid) ?? "PID \(pid)"
            groupKey = "pid-\(pid)"
            groupName = sanitizeDisplayName(procName)
            groupBundle = ""
            groupURL = nil
        }

        var bucket = buckets[groupKey] ?? Bucket(
            name: groupName,
            bundleID: groupBundle,
            appURL: groupURL,
            isRegularApp: isRegular
        )
        if !bucket.pids.contains(pid) { bucket.pids.append(pid) }
        if !bucket.objectIDs.contains(objID) { bucket.objectIDs.append(objID) }
        if isPlaying { bucket.isPlayingAudio = true }
        if bucket.appURL == nil { bucket.appURL = groupURL }
        buckets[groupKey] = bucket
    }

    return buckets.map { key, b in
        AudioProcessGroup(
            id: key,
            name: b.name,
            bundleID: b.bundleID,
            pids: b.pids.sorted(),
            objectIDs: b.objectIDs,
            isPlayingAudio: b.isPlayingAudio,
            appURL: b.appURL
        )
    }
    .sorted { lhs, rhs in
        if lhs.isPlayingAudio != rhs.isPlayingAudio {
            return lhs.isPlayingAudio
        }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
}

// MARK: - Live Hardware Monitor

final class AudioDeviceMonitor {
    private let queue = DispatchQueue(label: "\(appBundleIdentifier).device-monitor")
    private var defaultOutBlock: AudioObjectPropertyListenerBlock?
    private var defaultInBlock: AudioObjectPropertyListenerBlock?
    private var devicesBlock: AudioObjectPropertyListenerBlock?
    private var rateBlock: AudioObjectPropertyListenerBlock?
    private var aliveBlock: AudioObjectPropertyListenerBlock?
    private var watchedOutputDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var onChange: (() -> Void)?

    func start(onChange: @escaping () -> Void) {
        stop()
        self.onChange = onChange

        let sysObj = AudioObjectID(kAudioObjectSystemObject)

        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rewatchCurrentOutputDevice()
            self?.notify()
        }
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(sysObj, &outAddr, queue, outBlock) == noErr {
            defaultOutBlock = outBlock
        }

        let inBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.notify()
        }
        var inAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(sysObj, &inAddr, queue, inBlock) == noErr {
            defaultInBlock = inBlock
        }

        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rewatchCurrentOutputDevice()
            self?.notify()
        }
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(sysObj, &devAddr, queue, devBlock) == noErr {
            devicesBlock = devBlock
        }

        rewatchCurrentOutputDevice()
    }

    func stop() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        if let block = defaultOutBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, queue, block)
            defaultOutBlock = nil
        }
        if let block = defaultInBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, queue, block)
            defaultInBlock = nil
        }
        if let block = devicesBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, queue, block)
            devicesBlock = nil
        }
        unwatchOutputDevice()
        onChange = nil
    }

    deinit {
        stop()
    }

    private func unwatchOutputDevice() {
        guard watchedOutputDeviceID != kAudioObjectUnknown else { return }
        if let block = rateBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedOutputDeviceID, &addr, queue, block)
            rateBlock = nil
        }
        if let block = aliveBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedOutputDeviceID, &addr, queue, block)
            aliveBlock = nil
        }
        watchedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    private func rewatchCurrentOutputDevice() {
        unwatchOutputDevice()
        guard let devID = try? getDefaultOutputDeviceID() else { return }
        watchedOutputDeviceID = devID

        let rBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.notify()
        }
        var rAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(devID, &rAddr, queue, rBlock) == noErr {
            rateBlock = rBlock
        }

        let aBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.notify()
        }
        var aAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(devID, &aAddr, queue, aBlock) == noErr {
            aliveBlock = aBlock
        }
    }

    private func notify() {
        guard let callback = onChange else { return }
        DispatchQueue.main.async {
            callback()
        }
    }
}

// MARK: - File ASBD & ExtAudioFile Factory

private func makeFileASBD(
    matching clientASBD: AudioStreamBasicDescription,
    format: AudioOutputFormat,
    bitDepth: Int
) -> AudioStreamBasicDescription {
    let channels = max(clientASBD.mChannelsPerFrame, 1)
    let normalizedDepth = format.normalizedBitDepth(bitDepth)

    switch format {
    case .wav, .caf:
        let bytesPerSample = UInt32(normalizedDepth / 8)
        let bytesPerFrame = bytesPerSample * channels
        let flags: AudioFormatFlags = normalizedDepth == 32
            ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
            : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked)
        return AudioStreamBasicDescription(
            mSampleRate: clientASBD.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: UInt32(normalizedDepth),
            mReserved: 0
        )

    case .aac:
        // Apple's AAC encoder tops out at 48 kHz; ExtAudioFile resamples transparently if source is 96/192 kHz.
        let targetRate = min(max(clientASBD.mSampleRate, 8000), 48000)
        return AudioStreamBasicDescription(
            mSampleRate: targetRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: min(channels, 2),
            mBitsPerChannel: 0,
            mReserved: 0
        )

    case .alac:
        let flags: AudioFormatFlags = normalizedDepth == 24
            ? kAppleLosslessFormatFlag_24BitSourceData
            : kAppleLosslessFormatFlag_16BitSourceData
        return AudioStreamBasicDescription(
            mSampleRate: clientASBD.mSampleRate,
            mFormatID: kAudioFormatAppleLossless,
            mFormatFlags: flags,
            mBytesPerPacket: 0,
            mFramesPerPacket: 4096,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

    case .flac:
        let flags: AudioFormatFlags = normalizedDepth == 24
            ? kAppleLosslessFormatFlag_24BitSourceData
            : kAppleLosslessFormatFlag_16BitSourceData
        return AudioStreamBasicDescription(
            mSampleRate: clientASBD.mSampleRate,
            mFormatID: kAudioFormatFLAC,
            mFormatFlags: flags,
            mBytesPerPacket: 0,
            mFramesPerPacket: 4096,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }
}

private func createExtAudioFile(
    url: URL,
    clientASBD: AudioStreamBasicDescription,
    format: AudioOutputFormat,
    bitDepth: Int,
    aacBitRateKbps: Int
) throws -> ExtAudioFileRef {
    var fileASBD = makeFileASBD(matching: clientASBD, format: format, bitDepth: bitDepth)
    var mutableClient = clientASBD

    var createdFile: ExtAudioFileRef?
    let createStatus = ExtAudioFileCreateWithURL(
        url as CFURL,
        format.audioFileTypeID,
        &fileASBD,
        nil,
        AudioFileFlags.eraseFile.rawValue,
        &createdFile
    )
    guard createStatus == noErr, let file = createdFile else {
        throw RecorderError.osStatus("Create \(format.shortLabel) file at \(url.path)", createStatus)
    }

    let formatStatus = ExtAudioFileSetProperty(
        file,
        kExtAudioFileProperty_ClientDataFormat,
        UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
        &mutableClient
    )
    guard formatStatus == noErr else {
        ExtAudioFileDispose(file)
        throw RecorderError.osStatus("Set client audio format", formatStatus)
    }

    if format == .aac {
        var converter: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &converterSize, &converter) == noErr,
           let conv = converter {
            var bitRate = UInt32(max(64, min(320, aacBitRateKbps)) * 1000)
            let _ = AudioConverterSetProperty(
                conv,
                kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout<UInt32>.size),
                &bitRate
            )
            var nullConfig: UnsafeRawPointer? = nil
            let _ = ExtAudioFileSetProperty(
                file,
                kExtAudioFileProperty_ConverterConfig,
                UInt32(MemoryLayout<UnsafeRawPointer?>.size),
                &nullConfig
            )
        }
    }

    let primeStatus = ExtAudioFileWriteAsync(file, 0, nil)
    guard primeStatus == noErr else {
        ExtAudioFileDispose(file)
        throw RecorderError.osStatus("Initialize async audio writer", primeStatus)
    }

    return file
}

// MARK: - Multi-Format Stereo Level Analysis

@inline(__always)
private func softClip(_ x: Float) -> Float {
    if x > 0.95 {
        return 0.95 + 0.05 * tanhf((x - 0.95) / 0.05)
    } else if x < -0.95 {
        return -0.95 + 0.05 * tanhf((x + 0.95) / 0.05)
    }
    return x
}

private func peakInBuffer(
    data: UnsafeRawPointer,
    byteSize: Int,
    bitsPerChannel: UInt32,
    isFloat: Bool,
    isSignedInt: Bool,
    strideSamples: Int = 1,
    offsetSample: Int = 0
) -> Float {
    var peak: Float = 0
    if isFloat && bitsPerChannel == 32 {
        let count = byteSize / MemoryLayout<Float>.size
        let ptr = data.assumingMemoryBound(to: Float.self)
        var i = offsetSample
        while i < count {
            let v = abs(ptr[i])
            if v > peak { peak = v }
            i += strideSamples
        }
    } else if isSignedInt && bitsPerChannel == 16 {
        let count = byteSize / MemoryLayout<Int16>.size
        let ptr = data.assumingMemoryBound(to: Int16.self)
        var i = offsetSample
        while i < count {
            let v = abs(Float(ptr[i])) / 32768.0
            if v > peak { peak = v }
            i += strideSamples
        }
    } else if isSignedInt && bitsPerChannel == 32 {
        let count = byteSize / MemoryLayout<Int32>.size
        let ptr = data.assumingMemoryBound(to: Int32.self)
        var i = offsetSample
        while i < count {
            let v = abs(Float(ptr[i])) / 2147483648.0
            if v > peak { peak = v }
            i += strideSamples
        }
    } else if isSignedInt && bitsPerChannel == 24 {
        let totalSamples = byteSize / 3
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var i = offsetSample
        while i < totalSamples {
            let base = i * 3
            let b0 = Int32(bytes[base])
            let b1 = Int32(bytes[base + 1]) << 8
            let b2 = Int32(Int8(bitPattern: bytes[base + 2])) << 16
            let sample = b0 | b1 | b2
            let v = abs(Float(sample)) / 8388608.0
            if v > peak { peak = v }
            i += strideSamples
        }
    }
    return peak
}

private func analyzeStereoLevels(
    in bufferList: UnsafePointer<AudioBufferList>,
    startIndex: Int,
    asbd: AudioStreamBasicDescription
) -> (left: Float, right: Float) {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
    guard startIndex < buffers.count else { return (0, 0) }

    let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
    let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    let bits = asbd.mBitsPerChannel
    let activeCount = buffers.count - startIndex

    if isNonInterleaved || activeCount > 1 {
        let leftBuf = buffers[startIndex]
        let left: Float
        if let data = leftBuf.mData, leftBuf.mDataByteSize > 0 {
            left = peakInBuffer(data: data, byteSize: Int(leftBuf.mDataByteSize), bitsPerChannel: bits, isFloat: isFloat, isSignedInt: isSignedInt)
        } else {
            left = 0
        }

        let right: Float
        if activeCount >= 2 {
            let rightBuf = buffers[startIndex + 1]
            if let data = rightBuf.mData, rightBuf.mDataByteSize > 0 {
                right = peakInBuffer(data: data, byteSize: Int(rightBuf.mDataByteSize), bitsPerChannel: bits, isFloat: isFloat, isSignedInt: isSignedInt)
            } else {
                right = 0
            }
        } else {
            right = left
        }
        return (left, right)
    } else {
        let buf = buffers[startIndex]
        guard let data = buf.mData, buf.mDataByteSize > 0 else { return (0, 0) }
        let channels = max(Int(asbd.mChannelsPerFrame), 1)
        if channels == 1 {
            let p = peakInBuffer(data: data, byteSize: Int(buf.mDataByteSize), bitsPerChannel: bits, isFloat: isFloat, isSignedInt: isSignedInt)
            return (p, p)
        }
        let left = peakInBuffer(data: data, byteSize: Int(buf.mDataByteSize), bitsPerChannel: bits, isFloat: isFloat, isSignedInt: isSignedInt, strideSamples: channels, offsetSample: 0)
        let right = peakInBuffer(data: data, byteSize: Int(buf.mDataByteSize), bitsPerChannel: bits, isFloat: isFloat, isSignedInt: isSignedInt, strideSamples: channels, offsetSample: 1)
        return (left, right)
    }
}

// MARK: - Stereo Ring Buffer & Microphone Capture

private final class StereoFloatRingBuffer: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private let capacityFrames: Int
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var availableFrames: Int = 0

    init(capacityFrames: Int) {
        self.capacityFrames = max(capacityFrames, 4096)
        self.storage = [Float](repeating: 0, count: self.capacityFrames * 2)
    }

    func push(interleaved samples: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if frameCount >= capacityFrames {
            // Keep only the most recent frames if producer outruns consumer
            let skip = frameCount - capacityFrames
            for f in 0..<capacityFrames {
                storage[f * 2] = samples[(skip + f) * 2]
                storage[f * 2 + 1] = samples[(skip + f) * 2 + 1]
            }
            readIndex = 0
            writeIndex = 0
            availableFrames = capacityFrames
            return
        }

        let overflow = (availableFrames + frameCount) - capacityFrames
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacityFrames
            availableFrames -= overflow
        }

        for f in 0..<frameCount {
            let idx = writeIndex * 2
            storage[idx] = samples[f * 2]
            storage[idx + 1] = samples[f * 2 + 1]
            writeIndex = (writeIndex + 1) % capacityFrames
        }
        availableFrames += frameCount
    }

    /// Non-blocking pop safe for Core Audio real-time IOProc. Returns frames read (remainder untouched).
    func tryPop(into dest: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        guard os_unfair_lock_trylock(&lock) else { return 0 }
        defer { os_unfair_lock_unlock(&lock) }

        let toRead = min(frameCount, availableFrames)
        for f in 0..<toRead {
            let idx = readIndex * 2
            dest[f * 2] = storage[idx]
            dest[f * 2 + 1] = storage[idx + 1]
            readIndex = (readIndex + 1) % capacityFrames
        }
        availableFrames -= toRead
        return toRead
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        availableFrames = 0
        os_unfair_lock_unlock(&lock)
    }
}

private final class MicCaptureSession {
    private let audioEngine = AVAudioEngine()
    private var separateExtFile: ExtAudioFileRef?
    private var separateURL: URL?
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    let ringBuffer: StereoFloatRingBuffer

    init(targetSampleRate: Double) {
        self.ringBuffer = StereoFloatRingBuffer(capacityFrames: Int(max(targetSampleRate, 48000) * 3))
    }

    func start(
        targetSampleRate: Double,
        deviceUID: String?,
        mode: MicRecordingMode,
        separateURL: URL?,
        format: AudioOutputFormat,
        bitDepth: Int,
        aacBitRateKbps: Int,
        meter: MeterState
    ) throws {
        // Check microphone authorization
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .denied || authStatus == .restricted {
            throw RecorderError.message("Microphone access is denied. Enable it in System Settings → Privacy & Security → Microphone.")
        }
        if authStatus == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                granted = ok
                sem.signal()
            }
            sem.wait()
            if !granted {
                throw RecorderError.message("Microphone permission was not granted.")
            }
        }

        let inputDevices = listInputDevices()
        guard !inputDevices.isEmpty else {
            throw RecorderError.message("No microphone input device is connected.")
        }

        let inputNode = audioEngine.inputNode
        if let uid = deviceUID, let chosen = inputDevices.first(where: { $0.uid == uid }), let audioUnit = inputNode.audioUnit {
            var devID = chosen.deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw RecorderError.osStatus("Select microphone device '\(chosen.name)'", status)
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw RecorderError.message("Microphone input format is unavailable.")
        }

        guard let targetFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 2,
            interleaved: true
        ) else {
            throw RecorderError.message("Failed to construct stereo microphone conversion format.")
        }
        guard let conv = AVAudioConverter(from: inputFormat, to: targetFmt) else {
            throw RecorderError.message("Failed to create microphone sample-rate converter.")
        }
        self.outputFormat = targetFmt
        self.converter = conv

        var createdSeparateFile: ExtAudioFileRef? = nil
        if mode == .separateFile, let sepURL = separateURL {
            let file = try createExtAudioFile(
                url: sepURL,
                clientASBD: targetFmt.streamDescription.pointee,
                format: format,
                bitDepth: bitDepth,
                aacBitRateKbps: aacBitRateKbps
            )
            self.separateExtFile = file
            self.separateURL = sepURL
            createdSeparateFile = file
        }

        let ratio = targetSampleRate / inputFormat.sampleRate
        let ring = self.ringBuffer

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak conv] buffer, _ in
            guard let conv else { return }
            let outCapacity = AVAudioFrameCount(max(Double(buffer.frameLength) * ratio + 64, 1024))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCapacity) else { return }

            var provided = false
            var convErr: NSError?
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            let status = conv.convert(to: outBuf, error: &convErr, withInputFrom: inputBlock)
            guard status != .error, outBuf.frameLength > 0 else { return }

            let abl = UnsafeMutableAudioBufferListPointer(outBuf.mutableAudioBufferList)
            guard let first = abl.first, let rawData = first.mData else { return }
            let frames = Int(outBuf.frameLength)
            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            let gain = meter.currentMicGain()

            var peak: Float = 0
            let sampleCount = frames * 2
            var i = 0
            while i < sampleCount {
                let scaled = softClip(floatPtr[i] * gain)
                if mode == .separateFile {
                    floatPtr[i] = scaled
                }
                let v = abs(scaled)
                if v > peak { peak = v }
                i += 1
            }
            meter.recordMicPeak(peak)

            if mode == .mix {
                if !meter.isPausedOrWaiting() {
                    ring.push(interleaved: floatPtr, frameCount: frames)
                }
            } else if let sepFile = createdSeparateFile {
                if !meter.isPausedOrWaiting() {
                    let writeStatus = ExtAudioFileWriteAsync(sepFile, UInt32(frames), outBuf.audioBufferList)
                    if writeStatus != noErr {
                        meter.recordMicWriteError(writeStatus)
                    }
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            stop()
            throw RecorderError.message("Failed to start microphone capture: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func stop() -> (url: URL?, disposeError: OSStatus) {
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        ringBuffer.reset()
        var disposeErr: OSStatus = noErr
        if let file = separateExtFile {
            disposeErr = ExtAudioFileDispose(file)
            separateExtFile = nil
        }
        let url = separateURL
        separateURL = nil
        converter = nil
        outputFormat = nil
        return (url, disposeErr)
    }
}

// MARK: - Meter & Real-Time State

private final class MeterState: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var intervalLeftPeak: Float = 0
    private var intervalRightPeak: Float = 0
    private var intervalMicPeak: Float = 0
    private var overallPeak: Float = 0
    private var intervalClipped: Bool = false
    private var everClipped: Bool = false
    private var totalFrames: UInt64 = 0
    private var lastWriteError: OSStatus = noErr
    private var lastMicWriteError: OSStatus = noErr

    private var paused: Bool = false
    private var waitingForAudio: Bool = false
    private var hasDetectedAudio: Bool = false
    private var consecutiveSilentFrames: UInt64 = 0
    private var silenceTriggeredStop: Bool = false
    private var deviceDisconnected: Bool = false
    private var defaultOutputChanged: Bool = false
    private var micGain: Float = 1.0

    init(waitingForAudio: Bool = false, micGain: Float = 1.0) {
        self.waitingForAudio = waitingForAudio
        self.micGain = micGain
    }

    func setPaused(_ value: Bool) {
        os_unfair_lock_lock(&lock)
        paused = value
        if value {
            consecutiveSilentFrames = 0
        }
        os_unfair_lock_unlock(&lock)
    }

    func isPaused() -> Bool {
        os_unfair_lock_lock(&lock)
        let v = paused
        os_unfair_lock_unlock(&lock)
        return v
    }

    func isPausedOrWaiting() -> Bool {
        os_unfair_lock_lock(&lock)
        let v = paused || waitingForAudio
        os_unfair_lock_unlock(&lock)
        return v
    }

    func setMicGain(_ value: Float) {
        os_unfair_lock_lock(&lock)
        micGain = max(0, min(2.0, value))
        os_unfair_lock_unlock(&lock)
    }

    func currentMicGain() -> Float {
        os_unfair_lock_lock(&lock)
        let g = micGain
        os_unfair_lock_unlock(&lock)
        return g
    }

    func recordMicPeak(_ peak: Float) {
        os_unfair_lock_lock(&lock)
        if peak > intervalMicPeak { intervalMicPeak = peak }
        os_unfair_lock_unlock(&lock)
    }

    func recordMicWriteError(_ status: OSStatus) {
        guard status != noErr else { return }
        os_unfair_lock_lock(&lock)
        if lastMicWriteError == noErr {
            lastMicWriteError = status
        }
        os_unfair_lock_unlock(&lock)
    }

    func recordWriteError(_ status: OSStatus) {
        guard status != noErr else { return }
        os_unfair_lock_lock(&lock)
        if lastWriteError == noErr {
            lastWriteError = status
        }
        os_unfair_lock_unlock(&lock)
    }

    func markDeviceDisconnected() {
        os_unfair_lock_lock(&lock)
        deviceDisconnected = true
        os_unfair_lock_unlock(&lock)
    }

    func markDefaultOutputChanged() {
        os_unfair_lock_lock(&lock)
        defaultOutputChanged = true
        os_unfair_lock_unlock(&lock)
    }

    /// Evaluates pause/wait-for-audio state and returns whether the IOProc should write this chunk.
    func shouldWriteAudio(
        leftPeak: Float,
        rightPeak: Float,
        waitThresholdLinear: Float?
    ) -> Bool {
        let combined = max(leftPeak, rightPeak)
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if leftPeak > intervalLeftPeak { intervalLeftPeak = leftPeak }
        if rightPeak > intervalRightPeak { intervalRightPeak = rightPeak }

        if paused {
            return false
        }

        if waitingForAudio {
            let threshold = waitThresholdLinear ?? 0.001778 // -55 dB
            if combined >= threshold {
                waitingForAudio = false
                hasDetectedAudio = true
            } else {
                return false
            }
        }
        return true
    }

    func recordWritten(
        leftPeak: Float,
        rightPeak: Float,
        frames: UInt64,
        writeStatus: OSStatus,
        silenceThresholdLinear: Float,
        silenceStopFrames: UInt64?
    ) {
        let peak = max(leftPeak, rightPeak)
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if leftPeak > intervalLeftPeak { intervalLeftPeak = leftPeak }
        if rightPeak > intervalRightPeak { intervalRightPeak = rightPeak }
        if peak > overallPeak { overallPeak = peak }
        if peak >= 0.999 {
            intervalClipped = true
            everClipped = true
        }
        totalFrames += frames
        if writeStatus != noErr && lastWriteError == noErr {
            lastWriteError = writeStatus
        }

        if peak >= silenceThresholdLinear {
            hasDetectedAudio = true
            consecutiveSilentFrames = 0
        } else if hasDetectedAudio {
            consecutiveSilentFrames += frames
            if let limit = silenceStopFrames, consecutiveSilentFrames >= limit {
                silenceTriggeredStop = true
            }
        }
    }

    func currentTotalFrames() -> UInt64 {
        os_unfair_lock_lock(&lock)
        let frames = totalFrames
        os_unfair_lock_unlock(&lock)
        return frames
    }

    func snapshotAndResetInterval(sampleRate: Double) -> RecordingSnapshot {
        os_unfair_lock_lock(&lock)
        let snap = makeSnapshotLocked(sampleRate: sampleRate)
        intervalLeftPeak = 0
        intervalRightPeak = 0
        intervalMicPeak = 0
        intervalClipped = false
        os_unfair_lock_unlock(&lock)
        return snap
    }

    func finalSnapshot(sampleRate: Double) -> RecordingSnapshot {
        os_unfair_lock_lock(&lock)
        let snap = makeSnapshotLocked(sampleRate: sampleRate)
        os_unfair_lock_unlock(&lock)
        return snap
    }

    private func makeSnapshotLocked(sampleRate: Double) -> RecordingSnapshot {
        let silenceSec = sampleRate > 0 ? Double(consecutiveSilentFrames) / sampleRate : 0
        return RecordingSnapshot(
            leftPeak: intervalLeftPeak,
            rightPeak: intervalRightPeak,
            micPeak: intervalMicPeak,
            overallPeak: overallPeak,
            didClip: intervalClipped,
            everClipped: everClipped,
            totalFrames: totalFrames,
            sampleRate: sampleRate,
            writeError: lastWriteError,
            micWriteError: lastMicWriteError,
            isPaused: paused,
            isWaitingForAudio: waitingForAudio,
            hasDetectedAudio: hasDetectedAudio,
            continuousSilenceSeconds: silenceSec,
            silenceTriggeredStop: silenceTriggeredStop,
            deviceDisconnected: deviceDisconnected,
            defaultOutputChanged: defaultOutputChanged
        )
    }
}

// MARK: - RecorderEngine

final class RecorderEngine {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var extFile: ExtAudioFileRef?
    private var deviceStarted = false
    private var micSession: MicCaptureSession?

    private var meter = MeterState()
    private var activeConfig: RecordingConfig?
    private var activeDeviceName = ""
    private var activeDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var activeASBD = AudioStreamBasicDescription()
    private var sleepActivity: NSObjectProtocol?

    // Live device watch during active recording
    private let listenerQueue = DispatchQueue(label: "\(appBundleIdentifier).active-watch")
    private var activeAliveBlock: AudioObjectPropertyListenerBlock?
    private var activeDefaultOutBlock: AudioObjectPropertyListenerBlock?

    // Pre-allocated real-time scratch buffers for mic mixing / buffer slicing (never allocated inside IOProc)
    private var mixScratchInterleaved: UnsafeMutablePointer<Float>?
    private var mixScratchLeft: UnsafeMutablePointer<Float>?
    private var mixScratchRight: UnsafeMutablePointer<Float>?
    private var mixScratchMicPop: UnsafeMutablePointer<Float>?
    private var scratchABL2: UnsafeMutableRawPointer?
    private let mixScratchCapacityFrames = 16384

    private(set) var isRecording = false

    deinit {
        _ = stop()
    }

    var isPaused: Bool {
        meter.isPaused()
    }

    func setPaused(_ paused: Bool) {
        guard isRecording else { return }
        meter.setPaused(paused)
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    func setMicGain(_ gain: Float) {
        meter.setMicGain(gain)
    }

    @discardableResult
    func start(outputURL: URL, bitDepth: Int) throws -> (device: OutputDeviceInfo, asbd: AudioStreamBasicDescription) {
        try start(config: RecordingConfig(outputURL: outputURL, format: .wav, bitDepth: bitDepth))
    }

    @discardableResult
    func start(config: RecordingConfig) throws -> (device: OutputDeviceInfo, asbd: AudioStreamBasicDescription) {
        if isRecording {
            throw RecorderError.message("Recording is already in progress.")
        }

        try FileManager.default.createDirectory(
            at: config.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let device = try getCurrentOutputDeviceInfo()

        // Exclude our own process (and any sibling SystemAudioRecorder instance) in global tap modes
        // so inline playback inside the app never causes feedback
        var selfObjects: [AudioObjectID] = []
        if let myAudioObj = translatePIDToAudioProcessObject(getpid()) {
            selfObjects.append(myAudioObj)
        }
        let myBundleID = appBundleIdentifier
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == myBundleID {
            if let obj = translatePIDToAudioProcessObject(app.processIdentifier), !selfObjects.contains(obj) {
                selfObjects.append(obj)
            }
        }

        let tapDescription: CATapDescription
        switch config.tapTarget {
        case .allSystem:
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: selfObjects)
        case let .includeProcesses(ids, _):
            guard !ids.isEmpty else {
                throw RecorderError.message("No target audio processes selected to record.")
            }
            tapDescription = CATapDescription(stereoMixdownOfProcesses: ids)
        case let .excludeProcesses(ids, _):
            let combined = Array(Set(ids + selfObjects))
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: combined)
        }

        tapDescription.uuid = UUID()
        tapDescription.name = "SystemAudioRecorder Tap"
        tapDescription.muteBehavior = config.muteWhileRecording ? .mutedWhenTapped : .unmuted
        tapDescription.isPrivate = true
        tapDescription.isExclusive = true

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw RecorderError.osStatus("Create Core Audio process tap", tapStatus)
        }
        tapID = createdTapID

        do {
            let aggregateConfig: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SystemAudioRecorder Aggregate",
                kAudioAggregateDeviceUIDKey: "\(appBundleIdentifier).aggregate.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: device.uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: device.uid]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ]
                ],
            ]

            var createdAggID = AudioObjectID(kAudioObjectUnknown)
            let aggStatus = AudioHardwareCreateAggregateDevice(aggregateConfig as CFDictionary, &createdAggID)
            guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
                throw RecorderError.osStatus("Create aggregate audio device", aggStatus)
            }
            aggregateDeviceID = createdAggID

            // If the default output device also has built-in input streams (e.g. USB headset / AirPods),
            // its input buffers appear before the tap's input buffer(s) in inInputData.
            let (subDeviceInputBuffers, _) = getStreamConfigurationCounts(
                deviceID: device.deviceID,
                scope: kAudioDevicePropertyScopeInput
            )
            let tapBufferStartIndex = subDeviceInputBuffers

            // Prefer the tap's exact format; fall back to aggregate input stream format.
            let clientASBD: AudioStreamBasicDescription
            if let tapASBD = try? getASBDProperty(
                objectID: tapID,
                selector: kAudioTapPropertyFormat,
                scope: kAudioObjectPropertyScopeGlobal
            ), tapASBD.mSampleRate > 0, tapASBD.mChannelsPerFrame > 0 {
                clientASBD = tapASBD
            } else {
                clientASBD = try getASBDProperty(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyStreamFormat,
                    scope: kAudioDevicePropertyScopeInput
                )
            }

            let file = try createExtAudioFile(
                url: config.outputURL,
                clientASBD: clientASBD,
                format: config.format,
                bitDepth: config.bitDepth,
                aacBitRateKbps: config.aacBitRateKbps
            )
            extFile = file

            let waitThresholdLinear = config.waitForAudioThresholdDB.map(dbToLinear)
            let silenceThresholdLinear = dbToLinear(config.silenceThresholdDB)
            let silenceStopFrames: UInt64? = config.stopAfterSilenceSeconds.map { sec in
                UInt64(max(1, (sec * clientASBD.mSampleRate).rounded()))
            }

            let meterState = MeterState(
                waitingForAudio: waitThresholdLinear != nil,
                micGain: config.micGain
            )
            meter = meterState

            // Optional microphone capture
            var activeMicRing: StereoFloatRingBuffer? = nil
            if config.includeMicrophone {
                let micCap = MicCaptureSession(targetSampleRate: clientASBD.mSampleRate)
                let sepURL = config.micMode == .separateFile ? makeCompanionMicURL(for: config.outputURL) : nil
                try micCap.start(
                    targetSampleRate: clientASBD.mSampleRate,
                    deviceUID: config.micDeviceUID,
                    mode: config.micMode,
                    separateURL: sepURL,
                    format: config.format,
                    bitDepth: config.bitDepth,
                    aacBitRateKbps: config.aacBitRateKbps,
                    meter: meterState
                )
                micSession = micCap
                if config.micMode == .mix {
                    activeMicRing = micCap.ringBuffer
                    mixScratchInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: mixScratchCapacityFrames * 2)
                    mixScratchLeft = UnsafeMutablePointer<Float>.allocate(capacity: mixScratchCapacityFrames)
                    mixScratchRight = UnsafeMutablePointer<Float>.allocate(capacity: mixScratchCapacityFrames)
                    mixScratchMicPop = UnsafeMutablePointer<Float>.allocate(capacity: mixScratchCapacityFrames * 2)
                }
            }

            // Pre-allocate a 2-buffer AudioBufferList header for real-time non-interleaved mixing / slicing
            scratchABL2 = UnsafeMutableRawPointer.allocate(
                byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride * 7,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )

            let bytesPerFrame = max(clientASBD.mBytesPerFrame, 1)
            let isFloat32 = (clientASBD.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && clientASBD.mBitsPerChannel == 32
            let isNonInterleaved = (clientASBD.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            let scratchInterleaved = mixScratchInterleaved
            let scratchL = mixScratchLeft
            let scratchR = mixScratchRight
            let scratchMic = mixScratchMicPop
            let scratchABL = scratchABL2
            let scratchCap = mixScratchCapacityFrames

            var createdProcID: AudioDeviceIOProcID?
            let ioProcStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, aggregateDeviceID, nil) { _, inInputData, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
                guard tapBufferStartIndex < buffers.count else { return }
                let firstTapBuf = buffers[tapBufferStartIndex]
                guard firstTapBuf.mData != nil, firstTapBuf.mDataByteSize > 0 else { return }

                let frameCount = firstTapBuf.mDataByteSize / bytesPerFrame
                guard frameCount > 0 else { return }

                let (rawL, rawR) = analyzeStereoLevels(in: inInputData, startIndex: tapBufferStartIndex, asbd: clientASBD)

                guard meterState.shouldWriteAudio(
                    leftPeak: rawL,
                    rightPeak: rawR,
                    waitThresholdLinear: waitThresholdLinear
                ) else {
                    return
                }

                let activeBufCount = buffers.count - tapBufferStartIndex
                var writeStatus: OSStatus = noErr
                var finalL = rawL
                var finalR = rawR

                if let ring = activeMicRing,
                   isFloat32,
                   let micPop = scratchMic,
                   Int(frameCount) <= scratchCap {
                    let frames = Int(frameCount)
                    let popped = ring.tryPop(into: micPop, frameCount: frames)
                    if popped < frames {
                        let startIdx = popped * 2
                        let rem = (frames - popped) * 2
                        for j in 0..<rem {
                            micPop[startIdx + j] = 0
                        }
                    }
                    let gain = meterState.currentMicGain()

                    if !isNonInterleaved && activeBufCount == 1 && clientASBD.mChannelsPerFrame == 2,
                       let dst = scratchInterleaved,
                       let srcRaw = firstTapBuf.mData {
                        let src = srcRaw.assumingMemoryBound(to: Float.self)
                        var pL: Float = 0
                        var pR: Float = 0
                        var f = 0
                        while f < frames {
                            let iL = f * 2
                            let iR = iL + 1
                            let sL = softClip(src[iL] + micPop[iL] * gain)
                            let sR = softClip(src[iR] + micPop[iR] * gain)
                            dst[iL] = sL
                            dst[iR] = sR
                            let aL = abs(sL)
                            let aR = abs(sR)
                            if aL > pL { pL = aL }
                            if aR > pR { pR = aR }
                            f += 1
                        }
                        finalL = pL
                        finalR = pR
                        var mixedABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(
                                mNumberChannels: 2,
                                mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                                mData: UnsafeMutableRawPointer(dst)
                            )
                        )
                        writeStatus = ExtAudioFileWriteAsync(file, frameCount, &mixedABL)
                    } else if isNonInterleaved && activeBufCount >= 2,
                              let dstL = scratchL,
                              let dstR = scratchR,
                              let srcLRaw = buffers[tapBufferStartIndex].mData,
                              let srcRRaw = buffers[tapBufferStartIndex + 1].mData {
                        let srcL = srcLRaw.assumingMemoryBound(to: Float.self)
                        let srcR = srcRRaw.assumingMemoryBound(to: Float.self)
                        var pL: Float = 0
                        var pR: Float = 0
                        var f = 0
                        while f < frames {
                            let sL = softClip(srcL[f] + micPop[f * 2] * gain)
                            let sR = softClip(srcR[f] + micPop[f * 2 + 1] * gain)
                            dstL[f] = sL
                            dstR[f] = sR
                            let aL = abs(sL)
                            let aR = abs(sR)
                            if aL > pL { pL = aL }
                            if aR > pR { pR = aR }
                            f += 1
                        }
                        finalL = pL
                        finalR = pR
                        let byteCount = UInt32(frames * MemoryLayout<Float>.size)
                        if let ablRaw = scratchABL {
                            let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
                            ablPtr.pointee.mNumberBuffers = 2
                            let ptr = UnsafeMutableAudioBufferListPointer(ablPtr)
                            ptr[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteCount, mData: UnsafeMutableRawPointer(dstL))
                            ptr[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteCount, mData: UnsafeMutableRawPointer(dstR))
                            writeStatus = ExtAudioFileWriteAsync(file, frameCount, ablPtr)
                        } else {
                            writeStatus = writeTapSlice(file: file, frameCount: frameCount, inInputData: inInputData, startIndex: tapBufferStartIndex, scratchABL: scratchABL)
                        }
                    } else {
                        writeStatus = writeTapSlice(file: file, frameCount: frameCount, inInputData: inInputData, startIndex: tapBufferStartIndex, scratchABL: scratchABL)
                    }
                } else {
                    writeStatus = writeTapSlice(file: file, frameCount: frameCount, inInputData: inInputData, startIndex: tapBufferStartIndex, scratchABL: scratchABL)
                }

                meterState.recordWritten(
                    leftPeak: finalL,
                    rightPeak: finalR,
                    frames: UInt64(frameCount),
                    writeStatus: writeStatus,
                    silenceThresholdLinear: silenceThresholdLinear,
                    silenceStopFrames: silenceStopFrames
                )
            }
            guard ioProcStatus == noErr, let proc = createdProcID else {
                throw RecorderError.osStatus("Create audio IOProc", ioProcStatus)
            }
            ioProcID = proc

            // Prevent macOS idle sleep & abrupt termination while recording
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
                reason: "Recording system audio"
            )

            installActiveDeviceListeners(deviceID: device.deviceID, meterState: meterState)

            let startStatus = AudioDeviceStart(aggregateDeviceID, proc)
            guard startStatus == noErr else {
                throw RecorderError.osStatus("Start audio capture device", startStatus)
            }

            deviceStarted = true
            isRecording = true
            activeConfig = config
            activeDeviceName = device.name
            activeDeviceID = device.deviceID
            activeASBD = clientASBD
            return (device, clientASBD)
        } catch {
            _ = cleanupResources()
            throw error
        }
    }

    func currentTotalFrames() -> UInt64 {
        meter.currentTotalFrames()
    }

    func currentFileSizeBytes() -> Int64 {
        guard let url = activeConfig?.outputURL else { return 0 }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func snapshotAndResetInterval() -> RecordingSnapshot {
        meter.snapshotAndResetInterval(sampleRate: activeASBD.mSampleRate)
    }

    func stop(reason: String? = nil) -> RecordingResult? {
        let wasRecording = isRecording
        let cfg = activeConfig
        let deviceName = activeDeviceName
        let asbd = activeASBD

        // Stop IOProc, mic, and flush/dispose ExtAudioFile BEFORE reading final snapshot & file sizes
        let cleanup = cleanupResources()
        if cleanup.mainDisposeStatus != noErr {
            meter.recordWriteError(cleanup.mainDisposeStatus)
        }
        if cleanup.micDisposeStatus != noErr {
            meter.recordMicWriteError(cleanup.micDisposeStatus)
        }

        let final = meter.finalSnapshot(sampleRate: asbd.mSampleRate)

        isRecording = false
        activeConfig = nil
        activeDeviceID = AudioObjectID(kAudioObjectUnknown)

        guard wasRecording, let config = cfg else {
            return nil
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: config.outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let micSize: Int64? = cleanup.micURL.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value
        }

        return RecordingResult(
            url: config.outputURL,
            micURL: cleanup.micURL,
            deviceName: deviceName,
            targetDescription: config.tapTarget.description,
            format: config.format,
            sampleRate: asbd.mSampleRate,
            channels: asbd.mChannelsPerFrame,
            bitDepth: config.format.normalizedBitDepth(config.bitDepth),
            aacBitRateKbps: config.aacBitRateKbps,
            durationSeconds: final.capturedSeconds,
            fileSizeBytes: fileSize,
            micFileSizeBytes: micSize,
            overallPeak: final.overallPeak,
            everClipped: final.everClipped,
            writeError: final.writeError,
            micWriteError: final.micWriteError,
            stopReason: reason
        )
    }

    private func installActiveDeviceListeners(deviceID: AudioObjectID, meterState: MeterState) {
        let aBlock: AudioObjectPropertyListenerBlock = { _, _ in
            var alive: UInt32 = 1
            var size = UInt32(MemoryLayout<UInt32>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &alive) != noErr || alive == 0 {
                meterState.markDeviceDisconnected()
            }
        }
        var aliveAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(deviceID, &aliveAddr, listenerQueue, aBlock) == noErr {
            activeAliveBlock = aBlock
        }

        let dBlock: AudioObjectPropertyListenerBlock = { _, _ in
            if let currentDefault = try? getDefaultOutputDeviceID(), currentDefault != deviceID {
                meterState.markDefaultOutputChanged()
            }
        }
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, listenerQueue, dBlock) == noErr {
            activeDefaultOutBlock = dBlock
        }
    }

    private func removeActiveDeviceListeners() {
        if let block = activeAliveBlock, activeDeviceID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(activeDeviceID, &addr, listenerQueue, block)
            activeAliveBlock = nil
        }
        if let block = activeDefaultOutBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, block)
            activeDefaultOutBlock = nil
        }
    }

    private func cleanupResources() -> (mainDisposeStatus: OSStatus, micURL: URL?, micDisposeStatus: OSStatus) {
        removeActiveDeviceListeners()

        if deviceStarted, let proc = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, proc)
        }
        deviceStarted = false
        if let proc = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
        }
        ioProcID = nil

        var micURL: URL? = nil
        var micDisposeStatus: OSStatus = noErr
        if let mic = micSession {
            let res = mic.stop()
            micURL = res.url
            micDisposeStatus = res.disposeError
            micSession = nil
        }

        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)

        var mainDisposeStatus: OSStatus = noErr
        if let file = extFile {
            mainDisposeStatus = ExtAudioFileDispose(file)
            extFile = nil
        }

        mixScratchInterleaved?.deallocate()
        mixScratchInterleaved = nil
        mixScratchLeft?.deallocate()
        mixScratchLeft = nil
        mixScratchRight?.deallocate()
        mixScratchRight = nil
        mixScratchMicPop?.deallocate()
        mixScratchMicPop = nil
        scratchABL2?.deallocate()
        scratchABL2 = nil

        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }

        return (mainDisposeStatus, micURL, micDisposeStatus)
    }
}

@inline(__always)
private func writeTapSlice(
    file: ExtAudioFileRef,
    frameCount: UInt32,
    inInputData: UnsafePointer<AudioBufferList>,
    startIndex: Int,
    scratchABL: UnsafeMutableRawPointer?
) -> OSStatus {
    if startIndex == 0 {
        return ExtAudioFileWriteAsync(file, frameCount, inInputData)
    }
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    let count = buffers.count - startIndex
    if count == 1 {
        var single = AudioBufferList(mNumberBuffers: 1, mBuffers: buffers[startIndex])
        return ExtAudioFileWriteAsync(file, frameCount, &single)
    }
    if let raw = scratchABL, count <= 8 {
        let ptr = raw.assumingMemoryBound(to: AudioBufferList.self)
        ptr.pointee.mNumberBuffers = UInt32(count)
        let dst = UnsafeMutableAudioBufferListPointer(ptr)
        for i in 0..<count {
            dst[i] = buffers[startIndex + i]
        }
        return ExtAudioFileWriteAsync(file, frameCount, ptr)
    }
    return kAudioHardwareUnspecifiedError
}
