import AVFoundation
import CoreGraphics
import ScreenCaptureKit

enum RecorderError: LocalizedError {
    case noDisplay, noPermission
    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display found to attach system-audio capture to."
        case .noPermission:
            return "Screen & System Audio Recording permission is needed to capture meeting audio. Enable Transcribe in System Settings > Privacy & Security > Screen & System Audio Recording, then try again."
        }
    }
}

/// Records two tracks: system.caf (everything the Mac plays, i.e. the other people on a call, works with or
/// without headphones) and mic.caf (you).
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var sysFile: AVAudioFile?
    private var micFile: AVAudioFile?
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "transcribe.audio")
    private(set) var startedAt: Date?
    private(set) var warning: String?

    func start(in dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        warning = nil

        // 1) System audio (ScreenCaptureKit). Needs the Screen & System Audio Recording permission.
        var haveSystem = false
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first else { throw RecorderError.noDisplay }
                let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = 16000
                cfg.channelCount = 1
                cfg.width = 2; cfg.height = 2                      // we don't want video; keep it trivially small
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                sysURL = dir.appendingPathComponent("system.caf")
                try await s.startCapture()
                stream = s
                haveSystem = true
            } catch {
                warning = "System audio unavailable: \(error.localizedDescription)"
            }
        } else {
            warning = RecorderError.noPermission.localizedDescription
        }

        // 2) Microphone.
        var haveMic = false
        if await AVCaptureDevice.requestAccess(for: .audio) {
            let input = engine.inputNode
            let fmt = input.outputFormat(forBus: 0)
            if fmt.sampleRate > 0 {
                micFile = try AVAudioFile(forWriting: dir.appendingPathComponent("mic.caf"), settings: fmt.settings)
                input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in
                    try? self?.micFile?.write(from: buf)
                }
                try engine.start()
                haveMic = true
            }
        }
        if !haveSystem && !haveMic {
            throw warning.map { NSError(domain: "Transcribe", code: 1, userInfo: [NSLocalizedDescriptionKey: $0]) }
                ?? RecorderError.noPermission
        }
        startedAt = Date()
    }

    private var sysURL: URL?

    func stop() async -> TimeInterval {
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        queue.sync { sysFile = nil }       // closes the file
        micFile = nil
        let d = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        startedAt = nil
        return d
    }

    // SCStreamOutput
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, sb.numSamples > 0,
              let fd = sb.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        var asbd = asbdPtr.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return }
        let frames = AVAudioFrameCount(sb.numSamples)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        pcm.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                           into: pcm.mutableAudioBufferList) == noErr else { return }
        if sysFile == nil, let url = sysURL {
            sysFile = try? AVAudioFile(forWriting: url, settings: format.settings)
        }
        try? sysFile?.write(from: pcm)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        warning = "System audio stopped: \(error.localizedDescription)"
    }
}
