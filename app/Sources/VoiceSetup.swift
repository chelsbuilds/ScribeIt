import AVFoundation
import SwiftUI

/// Where the saved voiceprint lives. It never leaves this Mac.
enum VoiceProfile {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/ScribeIt/voices/me.json")
    }
    static var savedOn: Date? {
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let s = o["created"] as? String else { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"; return f.date(from: s)
    }
    static func delete() { try? FileManager.default.removeItem(at: url) }
}

/// Records only the microphone, to a temporary file, for voice setup.
final class MicRecorder {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("scribeit-voice-\(UUID().uuidString).caf")

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw NSError(domain: "Transcribe", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "Microphone access is off. Enable ScribeIt in System Settings > Privacy & Security > Microphone."])
        }
        let fmt = engine.inputNode.outputFormat(forBus: 0)
        file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in
            try? self?.file?.write(from: buf)
        }
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
    }
}

@MainActor
final class VoiceSetupModel: ObservableObject {
    enum Phase { case idle, recording, learning, done(String), failed(String) }
    @Published var phase: Phase = .idle
    @Published var seconds = 0
    @Published var savedOn: Date? = VoiceProfile.savedOn
    var isBusy: () -> Bool = { false }      // true while a call is being recorded
    private var rec: MicRecorder?
    private var timer: Timer?

    func start() {
        if isBusy() { phase = .failed("Stop the current recording first."); return }
        let r = MicRecorder()
        Task {
            do {
                try await r.start()
                rec = r; seconds = 0; phase = .recording
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.seconds += 1 }
                }
            } catch { phase = .failed(error.localizedDescription) }
        }
    }

    func stop() {
        guard let r = rec else { return }
        timer?.invalidate(); r.stop(); rec = nil
        phase = .learning
        Task {
            defer { try? FileManager.default.removeItem(at: r.url) }
            do {
                let res = try await Pipeline.enroll(file: r.url)
                savedOn = VoiceProfile.savedOn
                phase = res.ok ? .done(res.message) : .failed(res.message)
            } catch { phase = .failed(error.localizedDescription) }
        }
    }

    func delete() { VoiceProfile.delete(); savedOn = nil; phase = .idle }
}

struct VoiceSetupView: View {
    @ObservedObject var model: VoiceSetupModel
    private let passage = """
    When the sunlight strikes raindrops in the air, they act as a prism and form a rainbow. The rainbow is a \
    division of white light into many beautiful colors. These take the shape of a long round arch, with its path \
    high above, and its two ends apparently beyond the horizon. There is, according to legend, a boiling pot of \
    gold at one end. People look, but no one ever finds it. When a man looks for something beyond his reach, his \
    friends say he is looking for the pot of gold at the end of the rainbow.
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("My voice").font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundStyle(Theme.foreground)
            Text(status).font(.system(size: 14)).foregroundStyle(Theme.mutedForeground)

            Text("Read this aloud, alone, at your normal volume")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.mutedForeground)
            Text(passage).font(.system(size: 16)).lineSpacing(4).foregroundStyle(Theme.foreground)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.secondary))

            HStack(spacing: 12) {
                switch model.phase {
                case .recording:
                    Button("Stop and save") { model.stop() }.buttonStyle(PressableStyle(kind: .primary))
                    Text("\(model.seconds) s").font(.system(size: 14).monospacedDigit()).foregroundStyle(Theme.mutedForeground)
                case .learning:
                    ProgressView().controlSize(.small)
                    Text("Learning your voice").font(.system(size: 14)).foregroundStyle(Theme.mutedForeground)
                default:
                    Button(model.savedOn == nil ? "Start recording" : "Record again") { model.start() }
                        .buttonStyle(PressableStyle(kind: .primary))
                    if model.savedOn != nil { Button("Delete my voice") { model.delete() }.buttonStyle(PressableStyle(kind: .destructive)) }
                }
                Spacer()
            }
            switch model.phase {
            case .done(let m): Text(m).font(.system(size: 14)).foregroundStyle(Theme.foreground)
            case .failed(let m): Text(m).font(.system(size: 14)).foregroundStyle(Theme.destructive)
            default: EmptyView()
            }
            Spacer(minLength: 0)
            Text("Your voiceprint is a list of numbers stored only on this Mac, at ~/Documents/ScribeIt/voices. It is never uploaded.")
                .font(.system(size: 12)).foregroundStyle(Theme.mutedForeground)
        }
        .padding(24).frame(minWidth: 520, minHeight: 520).background(Theme.background)
    }

    private var status: String {
        if let d = model.savedOn { return "Saved \(d.formatted(date: .abbreviated, time: .shortened)). Recordings label your voice as You, even when others are on your mic." }
        return "Teach ScribeIt your voice so it can label you correctly, even when other people are in the room."
    }
}
