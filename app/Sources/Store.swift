import Foundation

struct Entry: Codable, Identifiable, Equatable {
    var id: String            // yyyyMMdd-HHmmss
    var date: Date
    var duration: Double
    var title: String
    var summary: String
    var transcript: String
    var status: String        // "processing" | "done" | "failed"
    var error: String?
    var needsSummary: Bool? = nil   // true when the AI title/summary failed and an excerpt was used
    var stage: String? = nil   // live progress text while processing
}

struct Config: Codable {
    var model = "full"        // "full" (2B, most accurate) or "nano" (450M, faster)
    var language: String? = nil   // e.g. "en"; nil = auto-detect
    var mode = "clean"        // "clean" or "verbatim"
    var keepAudio = false     // keep the raw recordings after a successful transcription
}

@MainActor
final class Store: ObservableObject {
    @Published var entries: [Entry] = []
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/ScribeIt")
    var entriesDir: URL { root.appendingPathComponent("entries") }
    var recordingsDir: URL { root.appendingPathComponent("recordings") }
    private(set) var config = Config()

    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    init() {
        let fm = FileManager.default
        try? fm.createDirectory(at: entriesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        let cfgURL = root.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: cfgURL), let c = try? decoder.decode(Config.self, from: data) {
            config = c
        } else {
            try? encoder.encode(config).write(to: cfgURL)
        }
        let dirs = (try? fm.contentsOfDirectory(at: entriesDir, includingPropertiesForKeys: nil)) ?? []
        entries = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("entry.json")) else { return nil }
            return try? decoder.decode(Entry.self, from: data)
        }.sorted { $0.date > $1.date }
        // A crash/quit mid-processing leaves "processing" behind; mark it so it can be retried.
        for i in entries.indices where entries[i].status == "processing" {
            entries[i].status = "failed"; entries[i].error = "Interrupted before it finished."
            write(entries[i])
        }
    }

    func recordingDir(_ id: String) -> URL { recordingsDir.appendingPathComponent(id) }

    func save(_ e: Entry) {
        if let i = entries.firstIndex(where: { $0.id == e.id }) { entries[i] = e } else { entries.insert(e, at: 0) }
        entries.sort { $0.date > $1.date }
        write(e)
    }

    private func write(_ e: Entry) {
        let dir = entriesDir.appendingPathComponent(e.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? encoder.encode(e).write(to: dir.appendingPathComponent("entry.json"))
    }

    func delete(_ e: Entry) {
        entries.removeAll { $0.id == e.id }
        try? FileManager.default.removeItem(at: entriesDir.appendingPathComponent(e.id))
        try? FileManager.default.removeItem(at: recordingDir(e.id))
    }
}
