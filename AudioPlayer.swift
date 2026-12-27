import AppKit
import AVFoundation
import Carbon
import Foundation

// MARK: - Inline Audio Player

@MainActor
final class InlineAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var currentURL: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var playbackError: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func togglePlay(url: URL) {
        playbackError = nil
        if currentURL == url, let player {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                stopTimer()
            } else {
                if player.currentTime >= player.duration - 0.05 {
                    player.currentTime = 0
                }
                if player.play() {
                    isPlaying = true
                    startTimer()
                }
            }
            return
        }

        stop()
        do {
            let newPlayer = try AVAudioPlayer(contentsOf: url)
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            player = newPlayer
            currentURL = url
            duration = max(newPlayer.duration, 0)
            currentTime = 0
            if newPlayer.play() {
                isPlaying = true
                startTimer()
            } else {
                playbackError = "Unable to start playback."
            }
        } catch {
            playbackError = "Playback failed: \(error.localizedDescription)"
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = max(0, min(time, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        currentURL = nil
    }

    func updateURLIfMatching(oldURL: URL, newURL: URL) {
        if currentURL == oldURL {
            let wasPlaying = isPlaying
            let pos = currentTime
            stop()
            currentURL = newURL
            if wasPlaying {
                togglePlay(url: newURL)
                seek(to: pos)
            }
        }
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                self.isPlaying = player.isPlaying
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = 0
        }
    }
}

// MARK: - Global Hotkey Manager (Option + Command + R)

final class GlobalHotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?
    private(set) var isRegistered = false

    func register(onTrigger: @escaping () -> Void) -> Bool {
        unregister()
        self.onTrigger = onTrigger

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.onTrigger?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &handlerRef
        )
        guard installStatus == noErr else {
            return false
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x53415231), id: 1) // 'SAR1'
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            UInt32(cmdKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if regStatus == noErr {
            isRegistered = true
            return true
        } else {
            unregister()
            return false
        }
    }

    func unregister() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let handler = handlerRef {
            RemoveEventHandler(handler)
            handlerRef = nil
        }
        isRegistered = false
        onTrigger = nil
    }

    deinit {
        unregister()
    }
}

// MARK: - Recent Recordings Scanner & File Ops

struct RecentRecordingItem: Identifiable, Equatable {
    let url: URL
    let name: String
    let fileSizeBytes: Int64
    let modifiedAt: Date
    let durationSeconds: Double?

    var id: URL { url }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }
}

func scanRecentRecordings(in directory: URL, limit: Int = 8) -> [RecentRecordingItem] {
    let fm = FileManager.default
    guard let urls = try? fm.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    var candidates: [(url: URL, modDate: Date, size: Int64)] = []
    for url in urls {
        let ext = url.pathExtension.lowercased()
        guard AudioOutputFormat.supportedExtensions.contains(ext) else { continue }
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true
        else { continue }
        candidates.append((url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0)))
    }

    candidates.sort { $0.modDate > $1.modDate }

    return candidates.prefix(limit).map { item in
        var duration: Double? = nil
        if let audioFile = try? AVAudioFile(forReading: item.url), audioFile.fileFormat.sampleRate > 0 {
            duration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        }
        return RecentRecordingItem(
            url: item.url,
            name: item.url.lastPathComponent,
            fileSizeBytes: item.size,
            modifiedAt: item.modDate,
            durationSeconds: duration
        )
    }
}

func renameRecordingFile(at url: URL, to newNameInput: String) throws -> URL {
    let trimmed = newNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        throw RecorderError.message("Filename cannot be empty.")
    }
    let ext = url.pathExtension
    let sanitizedBase: String
    if !ext.isEmpty && trimmed.lowercased().hasSuffix(".\(ext.lowercased())") {
        let stem = String(trimmed.dropLast(ext.count + 1))
        sanitizedBase = sanitizeFilenameComponent(stem)
    } else {
        sanitizedBase = sanitizeFilenameComponent(trimmed)
    }
    guard !sanitizedBase.isEmpty else {
        throw RecorderError.message("Filename contains no valid characters.")
    }
    let finalName = ext.isEmpty ? sanitizedBase : "\(sanitizedBase).\(ext)"
    let destURL = url.deletingLastPathComponent().appendingPathComponent(finalName)
    if destURL == url {
        return url
    }
    if FileManager.default.fileExists(atPath: destURL.path) {
        throw RecorderError.message("A file named '\(finalName)' already exists.")
    }
    try FileManager.default.moveItem(at: url, to: destURL)
    return destURL
}

func trashRecordingFile(at url: URL) throws {
    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
}

// MARK: - Colored Menu Bar Status Icon (Non-Template NSImage)

enum MenuBarStatusIcon {
    static let recordingDot: NSImage = makeStatusDot(color: NSColor(calibratedRed: 0.94, green: 0.22, blue: 0.22, alpha: 1.0), paused: false)
    static let pausedDot: NSImage = makeStatusDot(color: NSColor(calibratedRed: 0.95, green: 0.60, blue: 0.12, alpha: 1.0), paused: true)
    static let armedDot: NSImage = makeStatusDot(color: NSColor(calibratedRed: 0.95, green: 0.60, blue: 0.12, alpha: 1.0), paused: false)

    private static func makeStatusDot(color: NSColor, paused: Bool) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        let img = NSImage(size: size, flipped: false) { rect in
            let outerRect = rect.insetBy(dx: 1.5, dy: 1.5)
            color.withAlphaComponent(0.26).setFill()
            NSBezierPath(ovalIn: outerRect).fill()

            let innerRect = rect.insetBy(dx: 3.5, dy: 3.5)
            color.setFill()
            if paused {
                let leftBar = NSRect(x: innerRect.minX + 0.5, y: innerRect.minY, width: 2.4, height: innerRect.height)
                let rightBar = NSRect(x: innerRect.maxX - 2.9, y: innerRect.minY, width: 2.4, height: innerRect.height)
                NSBezierPath(roundedRect: leftBar, xRadius: 0.8, yRadius: 0.8).fill()
                NSBezierPath(roundedRect: rightBar, xRadius: 0.8, yRadius: 0.8).fill()
            } else {
                NSBezierPath(ovalIn: innerRect).fill()
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}
