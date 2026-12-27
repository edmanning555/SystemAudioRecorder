import AppKit
import Foundation
import SwiftUI

// MARK: - Option Enums

enum AutoStopOption: String, CaseIterable, Identifiable {
    case manual = "Manual"
    case sec10 = "10 sec"
    case sec30 = "30 sec"
    case min1 = "1 min"
    case min5 = "5 min"
    case min15 = "15 min"
    case min30 = "30 min"
    case hour1 = "1 hour"

    var id: String { rawValue }

    var seconds: Double? {
        switch self {
        case .manual: return nil
        case .sec10: return 10
        case .sec30: return 30
        case .min1: return 60
        case .min5: return 300
        case .min15: return 900
        case .min30: return 1800
        case .hour1: return 3600
        }
    }
}

enum SilenceStopOption: String, CaseIterable, Identifiable {
    case off = "Off"
    case sec3 = "3 sec"
    case sec5 = "5 sec"
    case sec10 = "10 sec"
    case sec30 = "30 sec"

    var id: String { rawValue }

    var seconds: Double? {
        switch self {
        case .off: return nil
        case .sec3: return 3
        case .sec5: return 5
        case .sec10: return 10
        case .sec30: return 30
        }
    }
}

enum BitDepthOption: Int, CaseIterable, Identifiable {
    case pcm16 = 16
    case pcm24 = 24
    case float32 = 32

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .pcm16: return "16-bit"
        case .pcm24: return "24-bit"
        case .float32: return "32-bit Float"
        }
    }
}

enum AACBitRateOption: Int, CaseIterable, Identifiable {
    case kbps128 = 128
    case kbps192 = 192
    case kbps256 = 256
    case kbps320 = 320

    var id: Int { rawValue }

    var label: String { "\(rawValue) kbps" }
}

enum CaptureSourceMode: String, CaseIterable, Identifiable {
    case allSystem = "All Audio"
    case selectedApps = "Only Apps"
    case excludeApps = "Exclude Apps"

    var id: String { rawValue }
}

// MARK: - ViewModel

@MainActor
final class RecorderViewModel: ObservableObject {
    // Live recording state
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var isArmedWaiting = false
    @Published var elapsedSeconds: Double = 0
    @Published var capturedSeconds: Double = 0
    @Published var liveFileSizeBytes: Int64 = 0
    @Published var activeFileName: String?

    // Stereo + mic metering with peak hold and clipping
    @Published var leftLevel: Double = 0
    @Published var rightLevel: Double = 0
    @Published var leftPeakHold: Double = 0
    @Published var rightPeakHold: Double = 0
    @Published var micLevel: Double = 0
    @Published var currentPeakDB: String = "-inf dB"
    @Published var didClipRecent = false
    @Published var waitingForAudio = false
    @Published var continuousSilenceSeconds: Double = 0

    // Hardware & process discovery
    @Published var deviceSummary: String = "Checking output device…"
    @Published var availableApps: [AudioProcessGroup] = []
    @Published var availableMics: [InputDeviceInfo] = []

    // Capture & format configuration (persisted)
    @Published var sourceMode: CaptureSourceMode = .allSystem
    @Published var selectedAppIDs: Set<String> = []
    @Published var outputFormat: AudioOutputFormat = .wav {
        didSet {
            UserDefaults.standard.set(outputFormat.rawValue, forKey: Keys.outputFormat)
            if outputFormat.supportsBitDepth && !outputFormat.supportedBitDepths.contains(bitDepth.rawValue) {
                bitDepth = BitDepthOption(rawValue: outputFormat.normalizedBitDepth(bitDepth.rawValue)) ?? .pcm16
            }
        }
    }
    @Published var bitDepth: BitDepthOption = .pcm16 {
        didSet { UserDefaults.standard.set(bitDepth.rawValue, forKey: Keys.bitDepth) }
    }
    @Published var aacBitRate: AACBitRateOption = .kbps256 {
        didSet { UserDefaults.standard.set(aacBitRate.rawValue, forKey: Keys.aacBitRate) }
    }
    @Published var autoStop: AutoStopOption = .manual {
        didSet { UserDefaults.standard.set(autoStop.rawValue, forKey: Keys.autoStop) }
    }
    @Published var saveDirectory: URL = defaultRecordingsDirectory() {
        didSet {
            UserDefaults.standard.set(saveDirectory.path, forKey: Keys.saveDir)
            refreshRecentRecordings()
        }
    }

    // Advanced capture options (persisted)
    @Published var muteWhileRecording: Bool = false {
        didSet { UserDefaults.standard.set(muteWhileRecording, forKey: Keys.muteWhileRecording) }
    }
    @Published var waitForAudioToStart: Bool = false {
        didSet { UserDefaults.standard.set(waitForAudioToStart, forKey: Keys.waitForAudio) }
    }
    @Published var silenceStop: SilenceStopOption = .off {
        didSet { UserDefaults.standard.set(silenceStop.rawValue, forKey: Keys.silenceStop) }
    }
    @Published var includeMicrophone: Bool = false {
        didSet { UserDefaults.standard.set(includeMicrophone, forKey: Keys.includeMic) }
    }
    @Published var selectedMicUID: String = "" { // empty = System Default
        didSet { UserDefaults.standard.set(selectedMicUID, forKey: Keys.micUID) }
    }
    @Published var micMode: MicRecordingMode = .mix {
        didSet { UserDefaults.standard.set(micMode.rawValue, forKey: Keys.micMode) }
    }
    @Published var micGain: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(micGain, forKey: Keys.micGain)
            engine.setMicGain(Float(micGain))
        }
    }
    @Published var globalShortcutEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(globalShortcutEnabled, forKey: Keys.globalShortcut)
            applyGlobalShortcut()
        }
    }
    @Published var menuBarOnly: Bool = false {
        didSet {
            UserDefaults.standard.set(menuBarOnly, forKey: Keys.menuBarOnly)
            applyActivationPolicy()
        }
    }

    // Results, history & notices
    @Published var lastResult: RecordingResult?
    @Published var recentRecordings: [RecentRecordingItem] = []
    @Published var errorMessage: String?
    @Published var warningMessage: String?

    let player = InlineAudioPlayer()

    private let engine = RecorderEngine()
    private let deviceMonitor = AudioDeviceMonitor()
    private let hotKeyManager = GlobalHotKeyManager()
    private var timer: Timer?
    private var startedAt: Date?
    private var tickCounter: Int = 0
    private var leftPeakHoldAge: Int = 0
    private var rightPeakHoldAge: Int = 0
    private var clipFlashTicks: Int = 0
    private var warnedOutputChange = false

    private enum Keys {
        static let saveDir = "saveDirectoryPath"
        static let outputFormat = "outputFormat"
        static let bitDepth = "bitDepth"
        static let aacBitRate = "aacBitRate"
        static let autoStop = "autoStop"
        static let muteWhileRecording = "muteWhileRecording"
        static let waitForAudio = "waitForAudio"
        static let silenceStop = "silenceStop"
        static let includeMic = "includeMicrophone"
        static let micUID = "micDeviceUID"
        static let micMode = "micMode"
        static let micGain = "micGain"
        static let globalShortcut = "globalShortcutEnabled"
        static let menuBarOnly = "menuBarOnly"
    }

    init() {
        let d = UserDefaults.standard
        if let savedPath = d.string(forKey: Keys.saveDir) {
            saveDirectory = URL(fileURLWithPath: savedPath, isDirectory: true)
        }
        if let rawFmt = d.string(forKey: Keys.outputFormat), let fmt = AudioOutputFormat(rawValue: rawFmt) {
            outputFormat = fmt
        }
        if let savedBits = d.object(forKey: Keys.bitDepth) as? Int, let opt = BitDepthOption(rawValue: savedBits) {
            bitDepth = opt
        }
        if let savedBR = d.object(forKey: Keys.aacBitRate) as? Int, let opt = AACBitRateOption(rawValue: savedBR) {
            aacBitRate = opt
        }
        if let rawAuto = d.string(forKey: Keys.autoStop), let opt = AutoStopOption(rawValue: rawAuto) {
            autoStop = opt
        }
        muteWhileRecording = d.bool(forKey: Keys.muteWhileRecording)
        waitForAudioToStart = d.bool(forKey: Keys.waitForAudio)
        if let rawSil = d.string(forKey: Keys.silenceStop), let opt = SilenceStopOption(rawValue: rawSil) {
            silenceStop = opt
        }
        includeMicrophone = d.bool(forKey: Keys.includeMic)
        selectedMicUID = d.string(forKey: Keys.micUID) ?? ""
        if let rawMicMode = d.string(forKey: Keys.micMode), let mode = MicRecordingMode(rawValue: rawMicMode) {
            micMode = mode
        }
        if d.object(forKey: Keys.micGain) != nil {
            micGain = max(0, min(2.0, d.double(forKey: Keys.micGain)))
        }
        if d.object(forKey: Keys.globalShortcut) != nil {
            globalShortcutEnabled = d.bool(forKey: Keys.globalShortcut)
        }
        menuBarOnly = d.bool(forKey: Keys.menuBarOnly)

        refreshDeviceInfo()
        refreshAudioApps()
        refreshRecentRecordings()
        applyGlobalShortcut()

        deviceMonitor.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshDeviceInfo()
            }
        }
    }

    deinit {
        deviceMonitor.stop()
        hotKeyManager.unregister()
    }

    var shortSavePath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = saveDirectory.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    var displaySeconds: Double {
        guard isRecording else { return 0 }
        if capturedSeconds > 0 { return capturedSeconds }
        if isArmedWaiting { return 0 }
        return elapsedSeconds
    }

    var liveFormattedSize: String {
        ByteCountFormatter.string(fromByteCount: liveFileSizeBytes, countStyle: .file)
    }

    var statusText: String {
        if isRecording {
            if isPaused { return "Paused" }
            if isArmedWaiting { return "Armed" }
            if waitingForAudio { return "Waiting…" }
            return muteWhileRecording ? "Recording (Muted)" : "Recording"
        }
        if let result = lastResult {
            if result.writeError != noErr || result.micWriteError != noErr {
                return "Write error"
            }
            if result.wasSilent {
                return "Silence detected"
            }
        }
        return "Ready"
    }

    var statusColor: Color {
        if isRecording {
            if isPaused || isArmedWaiting || waitingForAudio { return .orange }
            return .red
        }
        if let result = lastResult {
            if result.writeError != noErr || result.micWriteError != noErr { return .red }
            if result.wasSilent { return .orange }
        }
        return .green
    }

    var availableBitDepthOptions: [BitDepthOption] {
        outputFormat.supportedBitDepths.compactMap { BitDepthOption(rawValue: $0) }
    }

    func applyActivationPolicy() {
        let target: NSApplication.ActivationPolicy = menuBarOnly ? .accessory : .regular
        if NSApplication.shared.activationPolicy() != target {
            NSApplication.shared.setActivationPolicy(target)
            if !menuBarOnly {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
    }

    private func applyGlobalShortcut() {
        if globalShortcutEnabled {
            let ok = hotKeyManager.register { [weak self] in
                Task { @MainActor [weak self] in
                    self?.toggleRecording()
                }
            }
            if !ok {
                warningMessage = "Could not register global shortcut ⌥⌘R (may be in use by another app)."
            }
        } else {
            hotKeyManager.unregister()
        }
    }

    func refreshDeviceInfo() {
        if !isRecording {
            do {
                let info = try getCurrentOutputDeviceInfo()
                deviceSummary = info.summary
            } catch {
                deviceSummary = "Unavailable (\(error))"
            }
        }
        availableMics = listInputDevices()
        if !selectedMicUID.isEmpty && !availableMics.contains(where: { $0.uid == selectedMicUID }) {
            selectedMicUID = ""
        }
    }

    func refreshAudioApps() {
        availableApps = listAudioProcesses(excludingSelf: true, includeSystemDaemons: false)
        let validIDs = Set(availableApps.map(\.id))
        selectedAppIDs = selectedAppIDs.intersection(validIDs)
    }

    func refreshRecentRecordings() {
        recentRecordings = scanRecentRecordings(in: saveDirectory, limit: 8)
    }

    func toggleAppSelection(_ id: String) {
        if selectedAppIDs.contains(id) {
            selectedAppIDs.remove(id)
        } else {
            selectedAppIDs.insert(id)
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func togglePause() {
        guard isRecording else { return }
        engine.togglePause()
        isPaused = engine.isPaused
    }

    func startRecording() {
        errorMessage = nil
        warningMessage = nil
        warnedOutputChange = false
        player.stop()

        do {
            // Re-scan audio processes right before recording so objectIDs are fresh
            let tapTarget: TapTarget
            switch sourceMode {
            case .allSystem:
                tapTarget = .allSystem
            case .selectedApps:
                let fresh = listAudioProcesses(excludingSelf: true, includeSystemDaemons: false)
                availableApps = fresh
                let chosen = fresh.filter { selectedAppIDs.contains($0.id) }
                guard !chosen.isEmpty else {
                    throw RecorderError.message("Select at least one app to record, or switch Source to All Audio.")
                }
                let ids = Array(Set(chosen.flatMap(\.objectIDs)))
                let label = chosen.count == 1 ? chosen[0].name : "\(chosen.count) Apps"
                tapTarget = .includeProcesses(ids, displayName: label)
            case .excludeApps:
                let fresh = listAudioProcesses(excludingSelf: true, includeSystemDaemons: false)
                availableApps = fresh
                let excluded = fresh.filter { selectedAppIDs.contains($0.id) }
                if excluded.isEmpty {
                    tapTarget = .allSystem
                } else {
                    let ids = Array(Set(excluded.flatMap(\.objectIDs)))
                    let label = excluded.count == 1 ? excluded[0].name : "\(excluded.count) Apps"
                    tapTarget = .excludeProcesses(ids, displayName: label)
                }
            }

            let url = try makeUniqueRecordingURL(
                in: saveDirectory,
                prefix: tapTarget.filenamePrefix,
                format: outputFormat
            )

            let config = RecordingConfig(
                outputURL: url,
                format: outputFormat,
                bitDepth: outputFormat.normalizedBitDepth(bitDepth.rawValue),
                aacBitRateKbps: aacBitRate.rawValue,
                tapTarget: tapTarget,
                muteWhileRecording: muteWhileRecording,
                waitForAudioThresholdDB: waitForAudioToStart ? -55.0 : nil,
                stopAfterSilenceSeconds: silenceStop.seconds,
                silenceThresholdDB: -55.0,
                includeMicrophone: includeMicrophone,
                micDeviceUID: selectedMicUID.isEmpty ? nil : selectedMicUID,
                micMode: micMode,
                micGain: Float(micGain)
            )

            let started = try engine.start(config: config)
            deviceSummary = started.device.summary
            activeFileName = url.lastPathComponent
            startedAt = Date()
            elapsedSeconds = 0
            capturedSeconds = 0
            liveFileSizeBytes = 0
            leftLevel = 0
            rightLevel = 0
            leftPeakHold = 0
            rightPeakHold = 0
            micLevel = 0
            leftPeakHoldAge = 0
            rightPeakHoldAge = 0
            clipFlashTicks = 0
            didClipRecent = false
            currentPeakDB = "-inf dB"
            isPaused = false
            isArmedWaiting = waitForAudioToStart
            waitingForAudio = false
            continuousSilenceSeconds = 0
            tickCounter = 0
            isRecording = true

            let pollTimer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tick()
                }
            }
            RunLoop.main.add(pollTimer, forMode: .common)
            timer = pollTimer
        } catch {
            errorMessage = "\(error)"
            isRecording = false
        }
    }

    func stopRecording(reason: String? = nil) {
        timer?.invalidate()
        timer = nil
        let result = engine.stop(reason: reason)
        isRecording = false
        isPaused = false
        isArmedWaiting = false
        waitingForAudio = false
        leftLevel = 0
        rightLevel = 0
        leftPeakHold = 0
        rightPeakHold = 0
        micLevel = 0
        didClipRecent = false
        currentPeakDB = "-inf dB"
        activeFileName = nil
        startedAt = nil
        continuousSilenceSeconds = 0

        if let result {
            lastResult = result
            if result.writeError != noErr {
                errorMessage = "Audio write error during capture (OSStatus \(result.writeError))."
            } else if result.micWriteError != noErr {
                errorMessage = "Microphone write error during capture (OSStatus \(result.micWriteError))."
            }
        }
        refreshDeviceInfo()
        refreshRecentRecordings()
    }

    private func tick() {
        guard isRecording else { return }
        tickCounter += 1

        let snap = engine.snapshotAndResetInterval()
        let wallElapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        elapsedSeconds = wallElapsed
        capturedSeconds = snap.capturedSeconds
        isPaused = snap.isPaused
        isArmedWaiting = snap.isWaitingForAudio
        continuousSilenceSeconds = snap.continuousSilenceSeconds
        waitingForAudio = !snap.isPaused && !snap.isWaitingForAudio && snap.totalFrames == 0 && wallElapsed > 0.6

        if tickCounter % 10 == 0 {
            liveFileSizeBytes = engine.currentFileSizeBytes()
        }

        // Stereo L/R meters with smooth ballistics + peak hold
        let instL = normalizedLevel(snap.leftPeak)
        leftLevel = instL >= leftLevel ? instL : max(instL, leftLevel * 0.82)
        if leftLevel >= leftPeakHold {
            leftPeakHold = leftLevel
            leftPeakHoldAge = 0
        } else {
            leftPeakHoldAge += 1
            if leftPeakHoldAge > 24 {
                leftPeakHold = max(leftLevel, leftPeakHold - 0.015)
            }
        }

        let instR = normalizedLevel(snap.rightPeak)
        rightLevel = instR >= rightLevel ? instR : max(instR, rightLevel * 0.82)
        if rightLevel >= rightPeakHold {
            rightPeakHold = rightLevel
            rightPeakHoldAge = 0
        } else {
            rightPeakHoldAge += 1
            if rightPeakHoldAge > 24 {
                rightPeakHold = max(rightLevel, rightPeakHold - 0.015)
            }
        }

        if includeMicrophone {
            let instMic = normalizedLevel(snap.micPeak)
            micLevel = instMic >= micLevel ? instMic : max(instMic, micLevel * 0.82)
        }

        if snap.didClip {
            didClipRecent = true
            clipFlashTicks = 30
        } else if clipFlashTicks > 0 {
            clipFlashTicks -= 1
            if clipFlashTicks == 0 {
                didClipRecent = false
            }
        }

        currentPeakDB = formatDB(snap.intervalPeak)

        // Surface live hardware / write errors immediately
        if snap.deviceDisconnected {
            warningMessage = "Output audio device disconnected; saved recording up to disconnect."
            stopRecording(reason: "Output device disconnected")
            return
        }
        if snap.defaultOutputChanged && !warnedOutputChange {
            warnedOutputChange = true
            warningMessage = "Default output device changed while recording. Audio routed to the new device may not be captured."
        }
        if snap.writeError != noErr {
            stopRecording(reason: "Write error (OSStatus \(snap.writeError))")
            return
        }
        if snap.silenceTriggeredStop, let sil = silenceStop.seconds {
            stopRecording(reason: "Auto-stopped after \(Int(sil))s of silence")
            return
        }
        if let maxDur = autoStop.seconds {
            if snap.capturedSeconds >= maxDur || (!snap.isWaitingForAudio && !snap.isPaused && wallElapsed >= maxDur + 5.0) {
                stopRecording(reason: "Auto-stopped at \(autoStop.rawValue)")
                return
            }
        }
    }

    // MARK: File & System Actions

    func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = saveDirectory
        panel.prompt = "Choose"
        panel.message = "Select where audio recordings should be saved."
        if panel.runModal() == .OK, let url = panel.url {
            saveDirectory = url
        }
    }

    func openSaveFolder() {
        try? FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveDirectory)
    }

    func revealFile(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    func renameFile(_ url: URL, to newName: String) {
        errorMessage = nil
        do {
            let newURL = try renameRecordingFile(at: url, to: newName)
            player.updateURLIfMatching(oldURL: url, newURL: newURL)
            if let last = lastResult, last.url == url {
                lastResult = RecordingResult(
                    url: newURL,
                    micURL: last.micURL,
                    deviceName: last.deviceName,
                    targetDescription: last.targetDescription,
                    format: last.format,
                    sampleRate: last.sampleRate,
                    channels: last.channels,
                    bitDepth: last.bitDepth,
                    aacBitRateKbps: last.aacBitRateKbps,
                    durationSeconds: last.durationSeconds,
                    fileSizeBytes: last.fileSizeBytes,
                    micFileSizeBytes: last.micFileSizeBytes,
                    overallPeak: last.overallPeak,
                    everClipped: last.everClipped,
                    writeError: last.writeError,
                    micWriteError: last.micWriteError,
                    stopReason: last.stopReason
                )
            }
            refreshRecentRecordings()
        } catch {
            errorMessage = "\(error)"
        }
    }

    func trashFile(_ url: URL) {
        errorMessage = nil
        if player.currentURL == url {
            player.stop()
        }
        do {
            try trashRecordingFile(at: url)
            if lastResult?.url == url {
                lastResult = nil
            }
            refreshRecentRecordings()
        } catch {
            errorMessage = "Could not move file to Trash: \(error.localizedDescription)"
        }
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Stereo Level Meter (Fixed Masked Full-Width Gradient + Peak Hold)

struct SingleChannelMeterView: View {
    let label: String
    let level: Double
    let peakHold: Double?
    let tintGradient: LinearGradient

    init(
        label: String,
        level: Double,
        peakHold: Double? = nil,
        tintGradient: LinearGradient = LinearGradient(
            stops: [
                .init(color: .green, location: 0.0),
                .init(color: .green, location: 0.65),
                .init(color: .yellow, location: 0.85),
                .init(color: .red, location: 1.0),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    ) {
        self.label = label
        self.level = level
        self.peakHold = peakHold
        self.tintGradient = tintGradient
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .leading)

            GeometryReader { geo in
                let clamped = max(0, min(1, level))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3.5)
                        .fill(Color.primary.opacity(0.10))

                    // Draw full-width gradient and MASK it to the current level so low levels stay green
                    RoundedRectangle(cornerRadius: 3.5)
                        .fill(tintGradient)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: max(0, geo.size.width * clamped))
                                .animation(.linear(duration: 0.05), value: clamped)
                        }

                    if let hold = peakHold, hold > 0.02 {
                        let holdX = max(0, min(geo.size.width - 2, geo.size.width * min(1, hold) - 1))
                        RoundedRectangle(cornerRadius: 1)
                            .fill(hold >= 0.98 ? Color.red : Color.primary.opacity(0.75))
                            .frame(width: 2, height: geo.size.height)
                            .offset(x: holdX)
                    }
                }
            }
            .frame(height: 8)
        }
    }
}

// MARK: - Inline Audio Player Strip

struct InlinePlayerStrip: View {
    let url: URL
    @ObservedObject var player: InlineAudioPlayer

    private var isActive: Bool {
        player.currentURL == url
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                player.togglePlay(url: url)
            } label: {
                Image(systemName: (isActive && player.isPlaying) ? "pause.fill" : "play.fill")
                    .font(.caption)
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help((isActive && player.isPlaying) ? "Pause playback" : "Play recording")

            if isActive && player.duration > 0 {
                Slider(
                    value: Binding(
                        get: { player.currentTime },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...max(player.duration, 0.01)
                )
                .controlSize(.mini)

                Text("\(formatElapsed(player.currentTime)) / \(formatElapsed(player.duration))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 66, alignment: .trailing)
            } else {
                Text("Play inline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }
}

// MARK: - Rename Popover Button

struct RenameButton: View {
    let url: URL
    let onRename: (String) -> Void

    @State private var isPresented = false
    @State private var draftName = ""

    var body: some View {
        Button {
            draftName = url.deletingPathExtension().lastPathComponent
            isPresented = true
        } label: {
            Image(systemName: "pencil")
        }
        .help("Rename recording")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Rename Recording")
                    .font(.caption.weight(.semibold))
                TextField("Filename", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit {
                        commit()
                    }
                HStack {
                    Spacer()
                    Button("Cancel") { isPresented = false }
                        .controlSize(.small)
                    Button("Rename") { commit() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(12)
        }
    }

    private func commit() {
        onRename(draftName)
        isPresented = false
    }
}

// MARK: - Main Content View

struct RecorderContentView: View {
    @ObservedObject var model: RecorderViewModel
    @ObservedObject var player: InlineAudioPlayer

    @State private var showAdvancedOptions = false
    @State private var showRecentRecordings = false

    init(model: RecorderViewModel) {
        self.model = model
        self.player = model.player
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerSection
                meterAndTransportCard
                optionsSection
                advancedOptionsSection
                bannersSection
                lastRecordingSection
                recentRecordingsSection
                footerSection
            }
            .padding(16)
        }
        .frame(width: 446)
        .frame(minHeight: 410, maxHeight: 740)
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: Header

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("System Audio Recorder")
                    .font(.headline)
                Text(model.deviceSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(model.statusColor)
                    .frame(width: 8, height: 8)
                Text(model.statusText)
                    .font(.caption.weight(.medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(model.statusColor.opacity(0.12), in: Capsule())
        }
    }

    // MARK: Timer, Stereo Meters & Transport

    private var meterAndTransportCard: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(formatElapsed(model.displaySeconds, includeTenths: true))
                        .font(.system(size: 36, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(model.isRecording ? (model.isPaused ? .orange : .primary) : .secondary)

                    if model.isRecording, let maxDur = model.autoStop.seconds {
                        Text("/ \(formatElapsed(maxDur))")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if model.isRecording {
                    HStack(spacing: 8) {
                        if let file = model.activeFileName {
                            Text(file)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text("·")
                        Text(model.liveFormattedSize)
                            .monospacedDigit()
                        if model.silenceStop.seconds != nil && model.continuousSilenceSeconds >= 0.8 && !model.isPaused {
                            Text("· silence \(String(format: "%.0f", model.continuousSilenceSeconds))s")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            // Stereo L / R meters (+ optional Mic bar)
            HStack(alignment: .center, spacing: 10) {
                VStack(spacing: 4) {
                    SingleChannelMeterView(label: "L", level: model.leftLevel, peakHold: model.leftPeakHold)
                    SingleChannelMeterView(label: "R", level: model.rightLevel, peakHold: model.rightPeakHold)
                    if model.includeMicrophone {
                        SingleChannelMeterView(
                            label: "MIC",
                            level: model.micLevel,
                            peakHold: nil,
                            tintGradient: LinearGradient(
                                colors: [.cyan, .blue, .orange, .red],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                    }
                }

                VStack(alignment: .trailing, spacing: 3) {
                    Text(model.currentPeakDB)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)

                    if model.didClipRecent {
                        Text("CLIP")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.red, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            }

            // Transport controls
            if model.isRecording {
                HStack(spacing: 8) {
                    Button(action: model.togglePause) {
                        HStack(spacing: 6) {
                            Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                            Text(model.isPaused ? "Resume" : "Pause")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .controlSize(.large)
                    .buttonStyle(.bordered)
                    .keyboardShortcut("p", modifiers: .command)

                    Button(action: { model.stopRecording() }) {
                        HStack(spacing: 6) {
                            Image(systemName: "stop.fill")
                            Text("Stop")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(.gray)
                    .keyboardShortcut("r", modifiers: .command)
                }
            } else {
                Button(action: model.startRecording) {
                    HStack(spacing: 8) {
                        Image(systemName: "record.circle.fill")
                            .font(.title3)
                        Text(model.waitForAudioToStart ? "Arm Recording" : "Start Recording")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Core Options

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Source")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $model.sourceMode) {
                        ForEach(CaptureSourceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.isRecording)
                    .gridCellColumns(3)
                    .onChange(of: model.sourceMode) { _, newValue in
                        if newValue != .allSystem {
                            model.refreshAudioApps()
                        }
                    }
                }

                GridRow {
                    Text("Format")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $model.outputFormat) {
                        ForEach(AudioOutputFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .disabled(model.isRecording)

                    Text(model.outputFormat.supportsBitRate ? "Bitrate" : "Quality")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if model.outputFormat.supportsBitRate {
                        Picker("", selection: $model.aacBitRate) {
                            ForEach(AACBitRateOption.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .disabled(model.isRecording)
                    } else {
                        Picker("", selection: $model.bitDepth) {
                            ForEach(model.availableBitDepthOptions) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                        .labelsHidden()
                        .disabled(model.isRecording)
                    }
                }

                GridRow {
                    Text("Auto-stop")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $model.autoStop) {
                        ForEach(AutoStopOption.allCases) { opt in
                            Text(opt.rawValue).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .disabled(model.isRecording)

                    Text("Save to")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(model.shortSavePath)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 2)
                        Button("Choose…", action: model.chooseSaveFolder)
                            .disabled(model.isRecording)
                        Button(action: model.openSaveFolder) {
                            Image(systemName: "folder")
                        }
                        .help("Open recordings folder")
                    }
                    .controlSize(.small)
                }
            }

            if model.sourceMode != .allSystem {
                appSelectionList
            }
        }
    }

    private var appSelectionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.sourceMode == .selectedApps ? "Choose app(s) to capture:" : "Choose app(s) to exclude:")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.refreshAudioApps()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .disabled(model.isRecording)
            }

            if model.availableApps.isEmpty {
                Text("No active audio apps detected. Play audio in an app, then click Refresh.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.availableApps) { app in
                            let selected = model.selectedAppIDs.contains(app.id)
                            Button {
                                model.toggleAppSelection(app.id)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    if let url = app.appURL {
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                            .resizable()
                                            .frame(width: 16, height: 16)
                                    } else {
                                        Image(systemName: "app.fill")
                                            .frame(width: 16, height: 16)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(app.name)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    if app.isPlayingAudio {
                                        HStack(spacing: 3) {
                                            Circle().fill(.green).frame(width: 6, height: 6)
                                            Text("Playing")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.vertical, 2)
                                .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isRecording)
                        }
                    }
                }
                .frame(maxHeight: 112)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Collapsible Capture & App Options

    private var advancedOptionsSection: some View {
        DisclosureGroup("Capture & App Options", isExpanded: $showAdvancedOptions) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Mute speakers while recording (silent capture)", isOn: $model.muteWhileRecording)
                    .disabled(model.isRecording)

                Toggle("Wait for audio before writing (skip leading silence)", isOn: $model.waitForAudioToStart)
                    .disabled(model.isRecording)

                HStack {
                    Text("Auto-stop after silence")
                        .font(.caption)
                    Spacer()
                    Picker("", selection: $model.silenceStop) {
                        ForEach(SilenceStopOption.allCases) { opt in
                            Text(opt.rawValue).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(model.isRecording)
                }

                Divider()

                Toggle("Include microphone", isOn: $model.includeMicrophone)
                    .disabled(model.isRecording)

                if model.includeMicrophone {
                    VStack(alignment: .leading, spacing: 6) {
                        if model.availableMics.isEmpty {
                            Text("No microphone input device connected.")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else {
                            HStack {
                                Text("Mic")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker("", selection: $model.selectedMicUID) {
                                    Text("System Default").tag("")
                                    ForEach(model.availableMics) { mic in
                                        Text(mic.name).tag(mic.uid)
                                    }
                                }
                                .labelsHidden()
                                .disabled(model.isRecording)
                            }

                            HStack {
                                Text("Mode")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Picker("", selection: $model.micMode) {
                                    ForEach(MicRecordingMode.allCases) { m in
                                        Text(m.rawValue).tag(m)
                                    }
                                }
                                .labelsHidden()
                                .disabled(model.isRecording)
                            }

                            HStack {
                                Text("Gain")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Slider(value: $model.micGain, in: 0...2.0, step: 0.05)
                                    .controlSize(.mini)
                                Text("\(Int((model.micGain * 100).rounded()))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.leading, 18)
                }

                Divider()

                Toggle("Global shortcut (⌥⌘R from any app)", isOn: $model.globalShortcutEnabled)
                Toggle("Menu bar only (hide Dock icon)", isOn: $model.menuBarOnly)
            }
            .font(.caption)
            .padding(.top, 6)
        }
        .font(.caption.weight(.medium))
    }

    // MARK: Warning & Error Banners

    @ViewBuilder
    private var bannersSection: some View {
        if let warning = model.warningMessage {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(warning)
                    .font(.caption)
                Spacer()
                Button {
                    model.warningMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            .padding(8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }

        if let error = model.errorMessage ?? player.playbackError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.caption)
                Spacer()
                Button {
                    model.errorMessage = nil
                    player.playbackError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            .padding(8)
            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: Last Recording Card

    @ViewBuilder
    private var lastRecordingSection: some View {
        if let result = model.lastResult {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.url.lastPathComponent)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 4) {
                            Text("\(String(format: "%.1f", result.durationSeconds))s · \(result.formattedSize) · \(result.formatSummary) · peak \(formatDB(result.overallPeak))")
                            if result.everClipped {
                                Text("CLIP")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.red, in: RoundedRectangle(cornerRadius: 3))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        if let reason = result.stopReason {
                            Text(reason)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        RenameButton(url: result.url) { newName in
                            model.renameFile(result.url, to: newName)
                        }
                        Button {
                            model.revealFile(result.url)
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .help("Reveal in Finder")
                        Button {
                            model.copyPath(result.url)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("Copy file path")
                        Button(role: .destructive) {
                            model.trashFile(result.url)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Move to Trash")
                    }
                    .controlSize(.small)
                }

                InlinePlayerStrip(url: result.url, player: player)

                if let micURL = result.micURL, let micSize = result.formattedMicSize {
                    HStack {
                        Image(systemName: "mic.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("Mic track: \(micURL.lastPathComponent) (\(micSize))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Reveal") {
                            model.revealFile(micURL)
                        }
                        .controlSize(.mini)
                    }
                }

                if result.writeError != noErr || result.micWriteError != noErr {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text("Write error occurred (OSStatus \(result.writeError != noErr ? result.writeError : result.micWriteError)). File may be incomplete.")
                            .font(.caption2)
                    }
                    .padding(8)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                } else if result.wasSilent {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.slash.fill")
                            .foregroundStyle(.orange)
                        Text("Digital silence captured. If audio was playing, allow SystemAudioRecorder under Screen & System Audio Recording → System Audio Recording Only.")
                            .font(.caption2)
                        Spacer()
                        Button("Open Settings", action: model.openPrivacySettings)
                            .controlSize(.small)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: Recent Recordings

    @ViewBuilder
    private var recentRecordingsSection: some View {
        if !model.recentRecordings.isEmpty {
            DisclosureGroup("Recent Recordings (\(model.recentRecordings.count))", isExpanded: $showRecentRecordings) {
                VStack(spacing: 4) {
                    ForEach(model.recentRecordings) { item in
                        HStack(spacing: 6) {
                            Button {
                                player.togglePlay(url: item.url)
                            } label: {
                                Image(systemName: (player.currentURL == item.url && player.isPlaying) ? "pause.circle.fill" : "play.circle")
                                    .font(.body)
                            }
                            .buttonStyle(.borderless)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack(spacing: 4) {
                                    if let dur = item.durationSeconds {
                                        Text(formatElapsed(dur))
                                        Text("·")
                                    }
                                    Text(item.formattedSize)
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }

                            Spacer()

                            HStack(spacing: 4) {
                                RenameButton(url: item.url) { newName in
                                    model.renameFile(item.url, to: newName)
                                }
                                Button {
                                    model.revealFile(item.url)
                                } label: {
                                    Image(systemName: "magnifyingglass")
                                }
                                .help("Reveal in Finder")
                                Button(role: .destructive) {
                                    model.trashFile(item.url)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .help("Move to Trash")
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium))
        }
    }

    // MARK: Footer

    private var footerSection: some View {
        HStack {
            Button("Privacy Settings…", action: model.openPrivacySettings)
                .buttonStyle(.link)
                .font(.caption)
            Spacer()
            Text(model.globalShortcutEnabled ? "⌘R record · ⌥⌘R global" : "⌘R record/stop")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Menu Bar Dropdown & Label

struct MenuBarContentView: View {
    @ObservedObject var model: RecorderViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.statusText)
        if model.isRecording {
            Text("\(formatElapsed(model.displaySeconds)) · \(model.liveFormattedSize) · \(model.currentPeakDB)")
        }
        Divider()
        Button(model.isRecording ? "Stop Recording" : "Start Recording") {
            model.toggleRecording()
        }
        if model.isRecording {
            Button(model.isPaused ? "Resume Recording" : "Pause Recording") {
                model.togglePause()
            }
        } else {
            Toggle("Mute Speakers While Recording", isOn: $model.muteWhileRecording)
        }
        Divider()
        if !model.recentRecordings.isEmpty {
            Menu("Recent Recordings") {
                ForEach(model.recentRecordings.prefix(6)) { item in
                    Button(item.name) {
                        model.revealFile(item.url)
                    }
                }
            }
        }
        Button("Show Recorder Window") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("Open Recordings Folder") {
            model.openSaveFolder()
        }
        Button("Privacy Settings…") {
            model.openPrivacySettings()
        }
        Divider()
        Button("Quit") {
            if model.isRecording {
                model.stopRecording()
            }
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

struct MenuBarLabelView: View {
    @ObservedObject var model: RecorderViewModel

    var body: some View {
        if model.isRecording {
            HStack(spacing: 4) {
                Image(nsImage: model.isPaused ? MenuBarStatusIcon.pausedDot : (model.isArmedWaiting ? MenuBarStatusIcon.armedDot : MenuBarStatusIcon.recordingDot))
                Text(model.isPaused ? "PAUSED" : (model.isArmedWaiting ? "ARMED" : formatElapsed(model.displaySeconds)))
                    .monospacedDigit()
            }
        } else {
            Image(systemName: "waveform.circle")
        }
    }
}

// MARK: - AppDelegate & Scene

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: RecorderViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            if let model {
                model.applyActivationPolicy()
                if !model.menuBarOnly {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            } else {
                NSApplication.shared.setActivationPolicy(.regular)
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Run synchronously on the main thread so WAV/M4A/FLAC headers are always finalized before exit
        MainActor.assumeIsolated {
            if let model, model.isRecording {
                model.stopRecording(reason: "App quit")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

struct SystemAudioRecorderGUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: RecorderViewModel

    init() {
        let vm = RecorderViewModel()
        _model = StateObject(wrappedValue: vm)
    }

    var body: some Scene {
        let _ = bindDelegate()

        Window("System Audio Recorder", id: "main") {
            RecorderContentView(model: model)
                .onAppear {
                    appDelegate.model = model
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContentView(model: model)
        } label: {
            MenuBarLabelView(model: model)
        }
    }

    private func bindDelegate() -> Bool {
        appDelegate.model = model
        return true
    }
}
