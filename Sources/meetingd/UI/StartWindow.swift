import AppKit
import SwiftUI
import AVFoundation
import EventKit
import UserNotifications

/// One macOS permission: its state, and "Allow" = ask macOS (that also puts the app in the Settings
/// list), then open that list when macOS won't ask again.
enum Permission: String, CaseIterable, Identifiable {
    case mic, screen, accessibility, calendar, notifications
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mic: "Microphone"; case .screen: "Screen & System Audio Recording"; case .accessibility: "Accessibility"
        case .calendar: "Calendar"; case .notifications: "Notifications"
        }
    }
    var why: String {
        switch self {
        case .mic: "Your voice"
        case .screen: "The other side's voice and shared slides. After allowing it, quit and open the app again."
        case .accessibility: "Notices when a call starts and ends"
        case .calendar: "Meeting titles and attendees"
        case .notifications: "Tells you when a recording starts"
        }
    }
    var granted: Bool {
        switch self {
        case .mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .screen: WindowProbe.canReadTitles
        case .accessibility: AXProbe.trusted
        case .calendar: CalendarProbe.authorized
        case .notifications: Notifier.authorized
        }
    }
    private var pane: String {
        let p = "x-apple.systempreferences:com.apple.preference.security?Privacy_"
        switch self {
        case .mic: return p + "Microphone"; case .screen: return p + "ScreenCapture"; case .accessibility: return p + "Accessibility"
        case .calendar: return p + "Calendars"
        case .notifications: return "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        }
    }
    private func openPane() { if let u = URL(string: pane) { NSWorkspace.shared.open(u) } }

    func ask(calendar: CalendarProbe) {
        switch self {
        case .mic where AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined: MicAudio.requestAccess { _ in }
        case .calendar where EKEventStore.authorizationStatus(for: .event) == .notDetermined: calendar.requestAccess()
        case .screen: CGRequestScreenCaptureAccess(); openPane()
        case .accessibility: AXProbe.prompt(); openPane()
        default: openPane()
        }
    }
}

/// What the window shows. No @State in this project: the Command Line Tools have no SwiftUI macro plugin.
final class StartModel: ObservableObject {
    @Published var status = ""
    @Published var iconHidden = false
    @Published var recording = false
    @Published var inPerson = false
    @Published var granted: [Permission: Bool] = [:]
    @Published var language = Team.language
    @Published var gettingLanguage: String?
    @Published var engine = "checking…"
    @Published var engineOK = true
    @Published var engineFix: String?
    @Published var words = ""
    @Published var wordsNote = ""
    @Published var capturable = LiveOverlay.capturable
    var onInPerson: (() -> Void)?, onHistory: (() -> Void)?, onLanguage: ((String) -> Void)?
    var onAllow: ((Permission) -> Void)?, onCapturable: ((Bool) -> Void)?

    func addWords() {
        guard let r = Glossary.add(words) else { wordsNote = "Couldn't read or save the word list. Nothing was changed."; return }
        if r.rejected.isEmpty { words = "" } else { words = r.rejected.joined(separator: ", ") }
        wordsNote = [r.added.isEmpty ? nil : "Added: \(r.added.joined(separator: ", ")). Used from the next recording.",
                     r.known.isEmpty ? nil : "Already known: \(r.known.joined(separator: ", ")).",
                     r.rejected.isEmpty ? nil : "Can't use: \(r.rejected.joined(separator: ", ")) (2–39 characters, no # or :)."]
            .compactMap { $0 }.joined(separator: " ")
    }
}

/// The app's one ordinary window: the menu bar icon can be hidden by the notch, and then nothing else shows
/// that the app runs. Opens at launch and when the app is opened again.
final class StartWindow: NSObject, NSWindowDelegate {
    let model = StartModel()
    var onRefresh: (() -> Void)?                 // the controller fills in the live state
    private(set) var window: NSWindow?
    private var timer: Timer?
    private var engineBusy = false, ticks = 0

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "meetingteam"
            w.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: StartView(model: model))
            host.sizingOptions = .preferredContentSize       // notes come and go: the window follows
            w.contentViewController = host
            w.center()
            w.delegate = self
            window = w
        }
        ticks = 0
        refresh()
        if timer == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(t, forMode: .common); timer = t
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()      // macOS may refuse the activation; still show above other apps
    }
    func windowWillClose(_ n: Notification) { timer?.invalidate(); timer = nil }

    private func refresh() {
        onRefresh?()
        let g = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, $0.granted) })
        if model.granted != g { model.granted = g }
        if ticks % 5 == 0 { Notifier.refreshAuthorized(); checkEngine() }
        ticks += 1
    }
    /// Blocks up to 5 s, so off the main thread; one at a time.
    private func checkEngine() {
        guard !engineBusy else { return }
        engineBusy = true
        let l = Team.language
        DispatchQueue.global(qos: .utility).async {
            let s = LiveTranscriber.modelState(l)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.engineBusy = false
                (self.model.engine, self.model.engineOK, self.model.engineFix) = Self.engine(s)
            }
        }
    }
    static func engine(_ s: String?) -> (String, Bool, String?) {
        switch s {
        case "ready": ("Ready", true, nil)
        case "downloading": ("Downloading the speech model…", true, nil)
        case "outdated": ("An older version is running", false, "brew services restart meetingteam")
        case "busy": ("Busy transcribing", true, nil)
        case nil: ("Not running (the first start takes a few minutes)", false, "brew services start meetingteam")
        case let e?: ("Problem: \(e.prefix(120))", false, "brew services restart meetingteam")
        }
    }
}

struct StartView: View {
    @ObservedObject var model: StartModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: model.recording ? "record.circle.fill" : "waveform").font(.title)
                    .foregroundStyle(model.recording ? Color.red : Color.accentColor).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.status).font(.headline)
                    Text("Calls are detected and recorded by themselves. You can close this window.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if model.iconHidden {
                Label("The menu bar icon can't be seen right now (often a full menu bar). Open the app again to get back to this window.", systemImage: "menubar.rectangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(model.inPerson ? "End in-person meeting" : "Start in-person meeting") { model.onInPerson?() }
                    .buttonStyle(.borderedProminent).disabled(model.recording && !model.inPerson)
                Button("Past meetings") { model.onHistory?() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            section("Permissions") {
                ForEach(Permission.allCases) { p in
                    let ok = model.granted[p] == true
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? Color.green : Color.secondary)
                            .accessibilityLabel(ok ? "Allowed" : "Not allowed")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.title)
                            if !ok { Text(p.why).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if !ok { Button("Allow…") { model.onAllow?(p) }.accessibilityLabel("Allow \(p.title)") }
                    }
                }
            }
            section("Speech") {
                Picker("Meeting language", selection: Binding(get: { model.gettingLanguage ?? model.language }, set: { model.onLanguage?($0) })) {
                    Text("English").tag("en"); Text("Türkçe").tag("tr")
                }.pickerStyle(.segmented).fixedSize()
                if let l = model.gettingLanguage {
                    Text("Getting \(Team.languageName(l)) ready. Until then meetings stay in \(Team.languageName(model.language)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Label("Speech engine: \(model.engine)", systemImage: model.engineOK ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(model.engineOK ? Color.primary : Color.orange)
                if let f = model.engineFix {
                    HStack {
                        Text(f).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(f, forType: .string) }
                    }
                }
            }
            section("Words it should know") {
                HStack {
                    TextField("Names and terms, separated by commas", text: $model.words).onSubmit { model.addWords() }
                    Button("Add") { model.addWords() }.disabled(model.words.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Open list") { Glossary.ensureSeed(); Glossary.open() }
                }
                if !model.wordsNote.isEmpty {
                    Text(model.wordsNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle("Show the live panel in screenshots and screen shares", isOn: Binding(get: { model.capturable }, set: { model.onCapturable?($0) }))
        }
        .padding(22).frame(width: 520)
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(title).font(.headline); content() }
    }
}
