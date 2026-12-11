import AppKit
import SwiftUI

struct LibraryActions {
    var copy: (Entry) -> Void
    var delete: (Entry) -> Void
    var retry: (Entry) -> Void
    var resummarize: (Entry) -> Void
}

struct LibraryView: View {
    @ObservedObject var store: Store
    let actions: LibraryActions
    @State private var query = ""
    @State private var open: Set<String> = []

    private var shown: [Entry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.entries }
        return store.entries.filter { ($0.title + " " + $0.summary + " " + $0.transcript).lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search transcripts", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .top], 16).padding(.bottom, 8)
            if shown.isEmpty {
                Spacer()
                Text(store.entries.isEmpty ? "Nothing recorded yet.\nPress ⌃⌥⌘T to start." : "No matches.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(shown) { e in card(e) }
                    }.padding(16)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 520)
    }

    @ViewBuilder private func card(_ e: Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(e.status == "processing" ? "Transcribing…" : e.title).font(.headline)
                Spacer()
                Text(meta(e)).font(.caption).foregroundStyle(.secondary)
            }
            switch e.status {
            case "processing":
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(e.stage ?? "Working…").font(.callout).foregroundStyle(.secondary)
                }
            case "failed":
                Text(e.error ?? "Failed").font(.callout).foregroundStyle(.red).textSelection(.enabled)
                HStack {
                    Button("Retry") { actions.retry(e) }
                    Button("Delete", role: .destructive) { actions.delete(e) }
                }
            default:
                Text(e.summary).font(.body).textSelection(.enabled)
                HStack {
                    Button(open.contains(e.id) ? "Hide transcript" : "Show transcript") {
                        if open.contains(e.id) { open.remove(e.id) } else { open.insert(e.id) }
                    }
                    Button("Copy") { actions.copy(e) }
                    if e.needsSummary == true { Button("Retry summary") { actions.resummarize(e) } }
                    Spacer()
                    Button("Delete", role: .destructive) { actions.delete(e) }
                }
                if open.contains(e.id) {
                    Divider()
                    Text(e.transcript.isEmpty ? "(no speech detected)" : e.transcript)
                        .font(.callout).textSelection(.enabled)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
    }

    private func meta(_ e: Entry) -> String {
        let d = e.date.formatted(date: .abbreviated, time: .shortened)
        let mins = Int((e.duration / 60).rounded())
        return e.duration > 0 ? "\(d) · \(mins < 1 ? "<1" : String(mins)) min" : d
    }
}
