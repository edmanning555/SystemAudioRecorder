import CoreAudio
import Darwin
import Foundation

private struct CLIConfig {
    var outputPath: String?
    var format: AudioOutputFormat?
    var bitDepth: Int?
    var aacBitRateKbps: Int = 256
    var durationSeconds: Double?

    var includeAppFilters: [String] = []
    var excludeAppFilters: [String] = []
    var muteWhileRecording: Bool = false

    var includeMicrophone: Bool = false
    var micDeviceQuery: String?
    var micSeparate: Bool = false
    var micGain: Float = 1.0

    var waitForAudio: Bool = false
    var stopOnSilenceSeconds: Double?
    var silenceThresholdDB: Double = -55.0

    var noOverwrite: Bool = false
    var quiet: Bool = false
    var jsonOutput: Bool = false

    var listApps: Bool = false
    var listAllProcesses: Bool = false
    var listMics: Bool = false
    var showHelp: Bool = false
}

private func printCLIUsage() {
    let text = """
    Usage: record-audio [options] [output.<wav|m4a|flac|caf>]

    Records Mac system audio (all apps or selected apps) using a native Core Audio
    Process Tap. Audio continues playing normally unless --mute is passed.

    Format & Output Options:
      -f, --format <fmt>           Format: wav (default), m4a/aac, alac, flac, caf
                                   (Auto-inferred from output filename extension if omitted)
      -b, --bit-depth <bits>       Bit depth: 16 (default), 24, or 32 (float; wav/caf only)
          --bitrate <kbps>         AAC bitrate in kbps (64-320, default: 256)
          --no-overwrite           Fail instead of overwriting an existing output file

    Capture Target & Behavior:
          --list-apps              List running audio apps and exit (add --all for daemons)
          --app <name|bundle|pid>  Record ONLY matching app(s) (repeatable)
          --exclude <name|id|pid>  Record all audio EXCEPT matching app(s) (repeatable)
          --mute                   Mute speaker playback while recording (silent capture)
      -d, --duration <seconds>     Stop automatically after <seconds> (e.g. -d 10)
          --wait-for-audio         Wait until audio exceeds threshold before writing
          --stop-on-silence <sec>  Auto-stop after <sec> of continuous silence
          --silence-threshold <dB> Silence/trigger threshold in dB (default: -55)

    Microphone Options:
          --list-mics              List available microphone input devices and exit
          --mic                    Mix microphone into the recording
          --mic-device <name|uid>  Select specific microphone (implies --mic)
          --mic-separate           Save microphone to a separate <name>-mic.<ext> file
          --mic-gain <0.0..2.0>    Microphone gain multiplier (default: 1.0)

    Output Control:
      -q, --quiet                  Suppress status output and live level meter
          --json                   Print final recording metadata as JSON to stdout
      -h, --help                   Show this help message

    If no output path is specified, saves a unique file to:
      ~/Music/Recordings/<prefix>-YYYY-MM-DD_HH-MM-SS.<ext>

    Signals:
      Ctrl-C / SIGTERM             Stop recording and finalize the audio file
      SIGUSR1                      Toggle pause / resume
    """
    print(text)
}

private func parseCLIArgs(_ args: [String]) throws -> CLIConfig {
    var config = CLIConfig()
    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            config.showHelp = true
            return config
        case "--list-apps":
            config.listApps = true
        case "--all":
            config.listAllProcesses = true
        case "--list-mics":
            config.listMics = true
        case "-f", "--format":
            i += 1
            guard i < args.count, let fmt = AudioOutputFormat.fromCLI(args[i]) else {
                throw RecorderError.message("Invalid value for \(arg). Expected wav, m4a, aac, alac, flac, or caf.")
            }
            config.format = fmt
        case "-b", "--bit-depth":
            i += 1
            guard i < args.count, let bits = Int(args[i]), [16, 24, 32].contains(bits) else {
                throw RecorderError.message("Invalid value for \(arg). Expected 16, 24, or 32.")
            }
            config.bitDepth = bits
        case "--bitrate":
            i += 1
            guard i < args.count, let kbps = Int(args[i]), (64...320).contains(kbps) else {
                throw RecorderError.message("Invalid value for \(arg). Expected integer between 64 and 320.")
            }
            config.aacBitRateKbps = kbps
        case "-d", "--duration":
            i += 1
            guard i < args.count, let secs = Double(args[i]), secs > 0 else {
                throw RecorderError.message("Invalid value for \(arg). Expected positive number of seconds.")
            }
            config.durationSeconds = secs
        case "--app":
            i += 1
            guard i < args.count, !args[i].isEmpty else {
                throw RecorderError.message("Missing value for \(arg).")
            }
            config.includeAppFilters.append(args[i])
        case "--exclude":
            i += 1
            guard i < args.count, !args[i].isEmpty else {
                throw RecorderError.message("Missing value for \(arg).")
            }
            config.excludeAppFilters.append(args[i])
        case "--mute":
            config.muteWhileRecording = true
        case "--mic":
            config.includeMicrophone = true
        case "--mic-device":
            i += 1
            guard i < args.count, !args[i].isEmpty else {
                throw RecorderError.message("Missing value for \(arg).")
            }
            config.includeMicrophone = true
            config.micDeviceQuery = args[i]
        case "--mic-separate":
            config.includeMicrophone = true
            config.micSeparate = true
        case "--mic-gain":
            i += 1
            guard i < args.count, let gain = Float(args[i]), gain >= 0, gain <= 2.0 else {
                throw RecorderError.message("Invalid value for \(arg). Expected number between 0.0 and 2.0.")
            }
            config.micGain = gain
        case "--wait-for-audio":
            config.waitForAudio = true
        case "--stop-on-silence":
            i += 1
            guard i < args.count, let secs = Double(args[i]), secs > 0 else {
                throw RecorderError.message("Invalid value for \(arg). Expected positive number of seconds.")
            }
            config.stopOnSilenceSeconds = secs
        case "--silence-threshold":
            i += 1
            guard i < args.count, let db = Double(args[i]), db <= 0, db >= -100 else {
                throw RecorderError.message("Invalid value for \(arg). Expected dB value between -100 and 0.")
            }
            config.silenceThresholdDB = db
        case "--no-overwrite":
            config.noOverwrite = true
        case "-q", "--quiet":
            config.quiet = true
        case "--json":
            config.jsonOutput = true
            config.quiet = true
        default:
            if arg.hasPrefix("-") {
                throw RecorderError.message("Unknown option: \(arg). Use --help for usage.")
            }
            if config.outputPath != nil {
                throw RecorderError.message("Too many positional arguments: \(arg). Only one output file path is accepted.")
            }
            config.outputPath = arg
        }
        i += 1
    }

    if !config.includeAppFilters.isEmpty && !config.excludeAppFilters.isEmpty {
        throw RecorderError.message("Cannot combine --app and --exclude in the same recording.")
    }

    return config
}

private func matchProcesses(
    queries: [String],
    groups: [AudioProcessGroup]
) throws -> (objectIDs: [AudioObjectID], matchedNames: [String]) {
    var matchedIDs: [AudioObjectID] = []
    var matchedNames: [String] = []

    for query in queries {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pidVal = pid_t(trimmed) {
            if let obj = translatePIDToAudioProcessObject(pidVal) {
                matchedIDs.append(obj)
                if let grp = groups.first(where: { $0.pids.contains(pidVal) }) {
                    matchedNames.append(grp.name)
                } else {
                    matchedNames.append("PID \(pidVal)")
                }
                continue
            }
            throw RecorderError.message("No active Core Audio process found for PID \(pidVal). Run --list-apps to see available processes.")
        }

        let lower = trimmed.lowercased()
        let matches = groups.filter { grp in
            grp.name.lowercased() == lower ||
                grp.bundleID.lowercased() == lower ||
                grp.name.lowercased().contains(lower) ||
                grp.bundleID.lowercased().contains(lower)
        }
        guard !matches.isEmpty else {
            throw RecorderError.message("No running audio app matched '\(query)'. Run --list-apps to inspect available apps.")
        }
        for grp in matches {
            matchedIDs.append(contentsOf: grp.objectIDs)
            if !matchedNames.contains(grp.name) {
                matchedNames.append(grp.name)
            }
        }
    }

    return (Array(Set(matchedIDs)), matchedNames)
}

private func resolveMicDeviceUID(query: String?) throws -> String? {
    guard let query else { return nil }
    let devices = listInputDevices()
    guard !devices.isEmpty else {
        throw RecorderError.message("No microphone devices are connected.")
    }
    let lower = query.lowercased()
    if lower == "default" {
        return nil
    }
    if let exact = devices.first(where: { $0.uid.lowercased() == lower || $0.name.lowercased() == lower }) {
        return exact.uid
    }
    if let partial = devices.first(where: { $0.name.lowercased().contains(lower) }) {
        return partial.uid
    }
    let available = devices.map { "'\($0.name)'" }.joined(separator: ", ")
    throw RecorderError.message("No microphone matched '\(query)'. Available: \(available)")
}

private func meterBar(_ amplitude: Float, width: Int = 10) -> String {
    let norm = normalizedLevel(amplitude)
    let filled = Int((norm * Double(width)).rounded())
    return String(repeating: "#", count: filled) + String(repeating: "-", count: max(0, width - filled))
}

private func formatResultJSON(_ result: RecordingResult) -> String {
    var dict: [String: Any] = [
        "path": result.url.path,
        "format": result.format.rawValue,
        "formatSummary": result.formatSummary,
        "device": result.deviceName,
        "target": result.targetDescription,
        "sampleRate": result.sampleRate,
        "channels": result.channels,
        "bitDepth": result.bitDepth,
        "durationSeconds": (result.durationSeconds * 1000).rounded() / 1000,
        "fileSizeBytes": result.fileSizeBytes,
        "peakDB": result.overallPeak > 0 ? (20.0 * log10(Double(result.overallPeak)) * 10).rounded() / 10 : NSNull(),
        "clipped": result.everClipped,
        "wasSilent": result.wasSilent,
        "writeError": Int(result.writeError),
    ]
    if let micURL = result.micURL {
        dict["micPath"] = micURL.path
        dict["micFileSizeBytes"] = result.micFileSizeBytes ?? 0
        dict["micWriteError"] = Int(result.micWriteError)
    }
    if let reason = result.stopReason {
        dict["stopReason"] = reason
    }
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        return str
    }
    return "{}"
}

func runCLI(args: [String]) -> Never {
    do {
        let config = try parseCLIArgs(args)
        if config.showHelp {
            printCLIUsage()
            exit(0)
        }

        if config.listApps {
            let apps = listAudioProcesses(excludingSelf: true, includeSystemDaemons: config.listAllProcesses)
            if config.jsonOutput {
                let payload = apps.map { grp -> [String: Any] in
                    [
                        "name": grp.name,
                        "bundleID": grp.bundleID,
                        "pids": grp.pids.map { Int($0) },
                        "isPlayingAudio": grp.isPlayingAudio,
                    ]
                }
                if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    print(str)
                }
            } else if apps.isEmpty {
                print("No audio apps found.")
            } else {
                for app in apps {
                    let badge = app.isPlayingAudio ? " [PLAYING]" : ""
                    let pidList = app.pids.map(String.init).joined(separator: ",")
                    let bid = app.bundleID.isEmpty ? "" : " (\(app.bundleID))"
                    print("\(app.name)\(bid)  pid=\(pidList)\(badge)")
                }
            }
            exit(0)
        }

        if config.listMics {
            let mics = listInputDevices()
            let defaultID = getDefaultInputDeviceID()
            if config.jsonOutput {
                let payload = mics.map { m -> [String: Any] in
                    [
                        "name": m.name,
                        "uid": m.uid,
                        "channels": m.channels,
                        "sampleRate": m.sampleRate,
                        "isDefault": m.deviceID == defaultID,
                    ]
                }
                if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    print(str)
                }
            } else if mics.isEmpty {
                print("No microphone input devices connected.")
            } else {
                for mic in mics {
                    let def = mic.deviceID == defaultID ? " [DEFAULT]" : ""
                    print("\(mic.name) (\(mic.channels)ch, \(Int(mic.sampleRate)) Hz)  uid=\(mic.uid)\(def)")
                }
            }
            exit(0)
        }

        // Resolve format & validate output path extension
        let resolvedFormat: AudioOutputFormat
        if let explicitFmt = config.format {
            resolvedFormat = explicitFmt
            if let path = config.outputPath {
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if !ext.isEmpty && ext != explicitFmt.fileExtension && !(explicitFmt == .wav && ext == "wave") {
                    fputs("Warning: Output extension '.\(ext)' does not match format '\(explicitFmt.shortLabel)' (expected '.\(explicitFmt.fileExtension)').\n", stderr)
                }
            }
        } else if let path = config.outputPath {
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            if ext.isEmpty {
                resolvedFormat = .wav
            } else if let inferred = AudioOutputFormat.infer(fromExtension: ext) {
                resolvedFormat = inferred
            } else {
                throw RecorderError.message(
                    "Unsupported file extension '.\(ext)'. Supported extensions: .wav, .m4a, .flac, .caf (or pass --format)."
                )
            }
        } else {
            resolvedFormat = .wav
        }

        // Validate bit depth against chosen format
        let chosenBitDepth: Int
        if let requestedBits = config.bitDepth {
            if !resolvedFormat.supportsBitDepth {
                if !config.quiet {
                    fputs("Note: --bit-depth is ignored for \(resolvedFormat.displayName); using --bitrate \(config.aacBitRateKbps) kbps.\n", stderr)
                }
                chosenBitDepth = 0
            } else if !resolvedFormat.supportedBitDepths.contains(requestedBits) {
                let allowed = resolvedFormat.supportedBitDepths.map(String.init).joined(separator: ", ")
                throw RecorderError.message("Bit depth \(requestedBits) is not supported for \(resolvedFormat.displayName). Allowed: \(allowed).")
            } else {
                chosenBitDepth = requestedBits
            }
        } else {
            chosenBitDepth = resolvedFormat.normalizedBitDepth(16)
        }

        // Resolve process tap target
        let tapTarget: TapTarget
        if !config.includeAppFilters.isEmpty {
            let allGroups = listAudioProcesses(excludingSelf: true, includeSystemDaemons: true)
            let matched = try matchProcesses(queries: config.includeAppFilters, groups: allGroups)
            tapTarget = .includeProcesses(matched.objectIDs, displayName: matched.matchedNames.joined(separator: ", "))
        } else if !config.excludeAppFilters.isEmpty {
            let allGroups = listAudioProcesses(excludingSelf: true, includeSystemDaemons: true)
            let matched = try matchProcesses(queries: config.excludeAppFilters, groups: allGroups)
            tapTarget = .excludeProcesses(matched.objectIDs, displayName: matched.matchedNames.joined(separator: ", "))
        } else {
            tapTarget = .allSystem
        }

        let micUID = config.includeMicrophone ? try resolveMicDeviceUID(query: config.micDeviceQuery) : nil
        let outputURL = try resolveOutputURL(
            from: config.outputPath,
            format: resolvedFormat,
            prefix: tapTarget.filenamePrefix,
            noOverwrite: config.noOverwrite
        )

        let engineConfig = RecordingConfig(
            outputURL: outputURL,
            format: resolvedFormat,
            bitDepth: chosenBitDepth,
            aacBitRateKbps: config.aacBitRateKbps,
            tapTarget: tapTarget,
            muteWhileRecording: config.muteWhileRecording,
            waitForAudioThresholdDB: config.waitForAudio ? config.silenceThresholdDB : nil,
            stopAfterSilenceSeconds: config.stopOnSilenceSeconds,
            silenceThresholdDB: config.silenceThresholdDB,
            includeMicrophone: config.includeMicrophone,
            micDeviceUID: micUID,
            micMode: config.micSeparate ? .separateFile : .mix,
            micGain: config.micGain
        )

        let engine = RecorderEngine()

        let stopSemaphore = DispatchSemaphore(value: 0)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGUSR1, SIG_IGN)

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInteractive))
        sigIntSource.setEventHandler { stopSemaphore.signal() }
        sigIntSource.resume()

        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInteractive))
        sigTermSource.setEventHandler { stopSemaphore.signal() }
        sigTermSource.resume()

        let sigUsr1Source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global(qos: .userInteractive))
        sigUsr1Source.setEventHandler { engine.togglePause() }
        sigUsr1Source.resume()

        let started = try engine.start(config: engineConfig)
        let sampleRateLabel = String(format: "%.0f Hz", started.asbd.mSampleRate)
        let fmtLabel: String
        switch resolvedFormat {
        case .aac: fmtLabel = "M4A AAC \(config.aacBitRateKbps) kbps"
        case .alac: fmtLabel = "M4A ALAC \(chosenBitDepth)-bit"
        case .flac: fmtLabel = "FLAC \(chosenBitDepth)-bit"
        case .wav: fmtLabel = chosenBitDepth == 32 ? "WAV 32-bit float" : "WAV \(chosenBitDepth)-bit PCM"
        case .caf: fmtLabel = chosenBitDepth == 32 ? "CAF 32-bit float" : "CAF \(chosenBitDepth)-bit PCM"
        }

        if !config.quiet {
            print("Recording \(tapTarget.description) from: \(started.device.name)\(config.muteWhileRecording ? " [MUTED]" : "")")
            print("Format: \(sampleRateLabel), \(started.asbd.mChannelsPerFrame)ch, \(fmtLabel)")
            if config.includeMicrophone {
                print("Microphone: \(config.micSeparate ? "Separate file" : "Mixed") (gain \(String(format: "%.0f%%", config.micGain * 100)))")
            }
            print("Saving to: \(outputURL.path)")
            if config.waitForAudio {
                print("Armed: Waiting for audio above \(String(format: "%.0f", config.silenceThresholdDB)) dB…")
            }
            if let dur = config.durationSeconds {
                print("Duration: \(dur)s (or press Ctrl-C to stop early)")
            } else if let sil = config.stopOnSilenceSeconds {
                print("Auto-stop: after \(sil)s of silence (or press Ctrl-C to stop)")
            } else {
                print("Press Ctrl-C to stop recording (kill -USR1 \(getpid()) to pause/resume).")
            }
            fflush(stdout)
        }

        let isTTY = isatty(STDOUT_FILENO) != 0 && !config.quiet
        let startTime = Date()
        var lastPrintTime = startTime
        var stopReason: String? = nil
        var warnedOutputChange = false

        while true {
            let waitResult = stopSemaphore.wait(timeout: .now() + 0.1)
            let now = Date()
            let elapsed = now.timeIntervalSince(startTime)

            if waitResult == .success {
                break
            }

            let snap = engine.snapshotAndResetInterval()

            if snap.deviceDisconnected {
                stopReason = "Output audio device disconnected"
                if !config.quiet {
                    if isTTY { print("") }
                    fputs("Warning: Output audio device disconnected; stopping recording.\n", stderr)
                }
                break
            }
            if snap.defaultOutputChanged && !warnedOutputChange {
                warnedOutputChange = true
                if !config.quiet {
                    if isTTY { print("") }
                    fputs("Warning: System default output device changed mid-recording; audio routed to the new device may not be captured.\n", stderr)
                }
            }
            if snap.writeError != noErr {
                stopReason = "Write error (OSStatus \(snap.writeError))"
                break
            }
            if snap.silenceTriggeredStop, let sil = config.stopOnSilenceSeconds {
                stopReason = "Auto-stopped after \(String(format: "%.0f", sil))s of silence"
                break
            }

            let capturedSeconds = snap.capturedSeconds
            if let maxDur = config.durationSeconds {
                if capturedSeconds >= maxDur || (!config.waitForAudio && !snap.isPaused && elapsed >= maxDur + 5.0) {
                    stopReason = "Reached duration limit (\(maxDur)s)"
                    break
                }
            }

            if isTTY && now.timeIntervalSince(lastPrintTime) >= 0.1 {
                let shownSeconds = snap.capturedSeconds > 0 ? snap.capturedSeconds : (snap.isWaitingForAudio ? 0 : elapsed)
                let sizeStr = ByteCountFormatter.string(fromByteCount: engine.currentFileSizeBytes(), countStyle: .file)
                var tag = ""
                if snap.isPaused {
                    tag = " [PAUSED]"
                } else if snap.isWaitingForAudio {
                    tag = " [WAITING]"
                } else if snap.didClip {
                    tag = " [CLIP]"
                }
                let micPart = config.includeMicrophone ? " M[\(meterBar(snap.micPeak, width: 6))]" : ""
                let line = "\r[\(formatElapsed(shownSeconds))] L[\(meterBar(snap.leftPeak))] R[\(meterBar(snap.rightPeak))]\(micPart) \(formatDB(snap.intervalPeak)) (\(sizeStr))\(tag)   "
                FileHandle.standardOutput.write(Data(line.utf8))
                lastPrintTime = now
            }
        }

        if isTTY {
            print("")
        }

        sigIntSource.cancel()
        sigTermSource.cancel()
        sigUsr1Source.cancel()

        if let result = engine.stop(reason: stopReason) {
            if config.jsonOutput {
                print(formatResultJSON(result))
            } else if !config.quiet {
                let clipNote = result.everClipped ? " [CLIPPED]" : ""
                let reasonNote = result.stopReason.map { " · \($0)" } ?? ""
                print("Saved: \(result.url.path) (\(String(format: "%.2f", result.durationSeconds))s, \(result.formattedSize), \(result.formatSummary), peak \(formatDB(result.overallPeak))\(clipNote))\(reasonNote)")
                if let micURL = result.micURL, let micSize = result.formattedMicSize {
                    print("Mic saved: \(micURL.path) (\(micSize))")
                }
            }

            if result.writeError != noErr {
                fputs("Warning: Encountered write error during capture (OSStatus \(result.writeError)).\n", stderr)
            }
            if result.micWriteError != noErr {
                fputs("Warning: Encountered microphone write error during capture (OSStatus \(result.micWriteError)).\n", stderr)
            }

            if result.wasSilent && !config.jsonOutput {
                fputs(
                    """
                    Note: Only digital silence was captured.
                    If audio was playing, grant System Audio Recording permission in:
                      System Settings -> Privacy & Security -> Screen & System Audio Recording
                    (Under "System Audio Recording Only", toggle SystemAudioRecorder or your terminal ON, then retry.)

                    """,
                    stderr
                )
            }
        }
        exit(0)
    } catch {
        fputs("Error: \(error)\n", stderr)
        exit(1)
    }
}
