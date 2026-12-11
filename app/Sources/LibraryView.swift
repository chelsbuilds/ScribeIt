import AppKit
import SwiftUI

struct LibraryActions {
    var copy: (Entry) -> Void
    var delete: (Entry) -> Void
    var retry: (Entry) -> Void
    var resummarize: (Entry) -> Void
    var voice: () -> Void
}

struct LibraryView: View {
    @ObservedObject var store: Store
    let actions: LibraryActions
    @State private var query = ""
    @State private var open: Set<String> = []
    @State private var copied: String?
    @Environment(\.colorScheme) private var scheme

    private var shown: [Entry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.entries }
        return store.entries.filter { ($0.title + " " + $0.summary + " " + $0.transcript).lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Recordings")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.foreground)
                Spacer()
                Button("My voice") { actions.voice() }.buttonStyle(PressableStyle())
                Text(query.isEmpty ? "\(store.entries.count) total" : "\(shown.count) of \(store.entries.count)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Theme.mutedForeground)
            }
            search
            if shown.isEmpty { emptyState } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(shown) { card($0) }
                    }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 560, minHeight: 520)
        .background(Theme.background)
    }

    // MARK: pieces
    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.mutedForeground)
            TextField("Search", text: $query)
                .textFieldStyle(.plain).font(.system(size: 14))
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.mutedForeground).help("Clear search")
            }
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Theme.secondary))
    }

    private var emptyState: some View {
        let none = store.entries.isEmpty
        return VStack(spacing: 8) {
            Spacer()
            Image(systemName: none ? "waveform" : "magnifyingglass")
                .font(.system(size: 28)).foregroundStyle(Theme.mutedForeground)
            Text(none ? "No recordings yet" : "No matches")
                .font(.system(size: 20, weight: .semibold, design: .rounded)).foregroundStyle(Theme.foreground)
            Text(none ? "Transcripts and summaries of what you record show up here" : "Nothing contains that word")
                .font(.system(size: 14)).foregroundStyle(Theme.mutedForeground).multilineTextAlignment(.center)
            if none {
                Text("Press ⌃⌥⌘T to start").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.foreground).padding(.top, 4)
            } else {
                Button("Clear search") { query = "" }.buttonStyle(PressableStyle(kind: .primary)).padding(.top, 4)
            }
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private func card(_ e: Entry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(e.status == "processing" ? "Transcribing" : e.title)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.foreground).lineLimit(2)
                Spacer(minLength: 8)
                Text(meta(e)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.mutedForeground)
            }
            switch e.status {
            case "processing":
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(e.stage ?? "Working").font(.system(size: 14)).foregroundStyle(Theme.mutedForeground)
                }
            case "failed":
                Text(e.error ?? "Something went wrong").font(.system(size: 14))
                    .foregroundStyle(Theme.destructive).textSelection(.enabled).lineLimit(6)
                HStack(spacing: 8) {
                    Button("Try again") { actions.retry(e) }.buttonStyle(PressableStyle(kind: .primary))
                    Button("Delete") { actions.delete(e) }.buttonStyle(PressableStyle(kind: .destructive))
                }
            default:
                Text(e.summary).font(.system(size: 14)).foregroundStyle(Theme.foreground)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(copied == e.id ? "Copied" : "Copy") {
                        actions.copy(e); copied = e.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == e.id { copied = nil } }
                    }.buttonStyle(PressableStyle(kind: .primary))
                    Button(open.contains(e.id) ? "Hide transcript" : "Show transcript") {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            if open.contains(e.id) { open.remove(e.id) } else { open.insert(e.id) }
                        }
                    }.buttonStyle(PressableStyle())
                    if e.needsSummary == true { Button("Retry summary") { actions.resummarize(e) }.buttonStyle(PressableStyle()) }
                    Spacer()
                    Button("Delete") { actions.delete(e) }.buttonStyle(PressableStyle(kind: .destructive))
                }
                if open.contains(e.id) {
                    Text(e.transcript.isEmpty ? "No speech detected" : e.transcript)
                        .font(.system(size: 14)).foregroundStyle(Theme.foreground).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Theme.cardRadius - 16, style: .continuous).fill(Theme.secondary))
                        .transition(.opacity)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).stroke(Theme.border, lineWidth: 1))
        .overlay(alignment: .top) {   // subtle inset top hairline for depth on dark surfaces
            if scheme == .dark {
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1).padding(.horizontal, Theme.cardRadius)
            }
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.06), radius: 8, y: 4)
    }

    private func meta(_ e: Entry) -> String {
        let d = e.date.formatted(date: .abbreviated, time: .shortened)
        let mins = Int((e.duration / 60).rounded())
        return e.duration > 0 ? "\(d) · \(mins < 1 ? "<1" : String(mins)) min" : d
    }
}
