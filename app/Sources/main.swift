import AppKit
import Carbon.HIToolbox
import SwiftUI

enum IconState { case idle, recording, processing }

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    let store = Store()
    let recorder = Recorder()
    var statusItem: NSStatusItem!
    var toggleItem: NSMenuItem!
    var window: NSWindow?
    var recordingID: String?
    var busy = 0     // transcriptions in flight

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        toggleItem = NSMenuItem(title: "Start", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        let lib = NSMenuItem(title: "Library", action: #selector(openLibrary), keyEquivalent: ""); lib.target = self
        menu.addItem(lib)
        let folder = NSMenuItem(title: "Open data folder", action: #selector(openFolder), keyEquivalent: ""); folder.target = self
        menu.addItem(folder)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refreshIcon()

        let mods = cmdKey | optionKey | controlKey
        HotKeys.register(id: 1, keyCode: kVK_ANSI_T, modifiers: mods) { [weak self] in self?.toggle() }
        HotKeys.register(id: 2, keyCode: kVK_ANSI_L, modifiers: mods) { [weak self] in self?.openLibrary() }
    }

    // MARK: icon (tiny monochrome dot; follows the menu bar's light/dark appearance)
    func refreshIcon() {
        let state: IconState = recordingID != nil ? .recording : (busy > 0 ? .processing : .idle)
        let img = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor.black.set()
            let r = rect.insetBy(dx: 2, dy: 2)
            let p = NSBezierPath(ovalIn: r)
            switch state {
            case .idle: p.lineWidth = 1; p.stroke()
            case .recording: p.fill()
            case .processing: p.lineWidth = 1; p.stroke(); NSBezierPath(ovalIn: r.insetBy(dx: 1.4, dy: 1.4)).fill()
            }
            return true
        }
        img.isTemplate = true
        statusItem.button?.image = img
        toggleItem.title = recordingID != nil ? "Stop" : "Start"
    }

    // MARK: recording
    @objc func toggle() {
        if recordingID == nil { start() } else { stop() }
    }

    func start() {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let id = f.string(from: Date())
        Task {
            do {
                try await recorder.start(in: store.recordingDir(id))
                recordingID = id
                refreshIcon()
                if let w = recorder.warning { alert("Recording started, but…", w) }
            } catch {
                alert("Couldn't start recording", error.localizedDescription)
                refreshIcon()
            }
        }
    }

    func stop() {
        guard let id = recordingID else { return }
        recordingID = nil
        Task {
            let duration = await recorder.stop()
            var e = Entry(id: id, date: Date().addingTimeInterval(-duration), duration: duration, title: "", summary: "",
                          transcript: "", status: "processing", error: nil)
            store.save(e)
            e = await process(e)
        }
    }

    /// Transcribe → summarise → copy to clipboard. Used for new recordings and retries.
    @discardableResult
    func process(_ entry: Entry) async -> Entry {
        var e = entry
        e.status = "processing"; e.error = nil
        store.save(e)
        busy += 1; refreshIcon()
        defer { busy -= 1; refreshIcon() }
        let dir = store.recordingDir(e.id)
        do {
            let out = try await Pipeline.transcribe(dir: dir, config: store.config)
            let (title, summary) = await Summarizer.run(out.transcript)
            e.transcript = out.transcript; e.title = title; e.summary = summary
            if out.duration > 0 { e.duration = out.duration }
            e.status = "done"
            store.save(e)
            if !out.transcript.isEmpty { copy(out.transcript) }
            if !store.config.keepAudio { try? FileManager.default.removeItem(at: dir) }
        } catch {
            e.status = "failed"; e.error = error.localizedDescription
            store.save(e)
        }
        return e
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: windows
    @objc func openLibrary() {
        if window == nil {
            let actions = LibraryActions(
                copy: { [weak self] in self?.copy($0.transcript) },
                delete: { [weak self] in self?.store.delete($0) },
                retry: { [weak self] e in guard let self else { return }; Task { await self.process(e) } })
            let w = NSWindow(contentViewController: NSHostingController(rootView: LibraryView(store: store, actions: actions)))
            w.title = "Transcribe"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 640, height: 640))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func openFolder() { NSWorkspace.shared.open(store.root) }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
