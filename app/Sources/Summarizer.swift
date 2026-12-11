import Foundation
import FoundationModels

/// Titles and summaries come from Apple's on-device model (Apple Intelligence). Nothing leaves the Mac.
/// If it isn't available, falls back to a plain excerpt.
enum Summarizer {
    static func run(_ transcript: String) async -> (title: String, summary: String, ai: Bool) {
        let e = excerpt(transcript)
        let fallback = (e.0, e.1, false)
        guard case .available = SystemLanguageModel.default.availability else { return fallback }
        do {
            var material = transcript
            var rounds = 0
            // The model has a small context window: condense long transcripts in pieces first.
            while words(material) > 1000 && rounds < 4 {
                var notes: [String] = []
                for piece in chunks(material, size: 900) {
                    notes.append(try await ask(
                        "Condense this excerpt of a conversation into 3-6 short bullet points. Keep names, numbers, decisions and action items.",
                        piece))
                }
                material = notes.joined(separator: "\n")
                rounds += 1
            }
            let out = try await ask("""
                Write a title and a summary for the following recording. Reply in exactly this format and nothing else:
                TITLE: <at most 8 words, no quotes>
                SUMMARY: <2-3 plain sentences>
                """, material)
            if let r = parse(out) { return (r.0, r.1, true) }
            return fallback
        } catch {
            return fallback
        }
    }

    private static func ask(_ instructions: String, _ text: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        return try await session.respond(to: text).content
    }

    private static func words(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }

    private static func chunks(_ s: String, size: Int) -> [String] {
        let w = s.split(whereSeparator: \.isWhitespace)
        return stride(from: 0, to: w.count, by: size).map { w[$0..<min($0 + size, w.count)].joined(separator: " ") }
    }

    private static func parse(_ s: String) -> (String, String)? {
        guard let t = s.range(of: "TITLE:"), let sm = s.range(of: "SUMMARY:"), t.upperBound <= sm.lowerBound else { return nil }
        let clean: (String) -> String = {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"*")))
        }
        let title = clean(String(s[t.upperBound..<sm.lowerBound]))
        let summary = clean(String(s[sm.upperBound...]))
        return title.isEmpty || summary.isEmpty ? nil : (title, summary)
    }

    private static func excerpt(_ transcript: String) -> (String, String) {
        let flat = transcript.replacingOccurrences(of: "\n", with: " ")
        if flat.trimmingCharacters(in: .whitespaces).isEmpty { return ("Untitled recording", "No speech detected.") }
        let title = flat.split(separator: " ").prefix(7).joined(separator: " ") + "…"
        return (title, String(flat.prefix(240)) + (flat.count > 240 ? "…" : ""))
    }
}
