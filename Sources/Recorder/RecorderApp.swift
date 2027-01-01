import AppKit
import AVFoundation
import Calls
import CoreAudio
import ServiceManagement
import SwiftUI

@main
struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("showMenuBar") private var showMenuBar = true

    var body: some Scene {
        Window("Kagu", id: "main") {
            ContentView(model: delegate.model)
        }
        .defaultSize(width: 1180, height: 700)
        .defaultLaunchBehavior(.presented)  // also when it was closed at the last quit, else a launch shows nothing
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Recording") { Task { await delegate.model.start() } }
                    .keyboardShortcut("n")
                    .disabled(delegate.model.state != .idle)
                Button("Stop Recording") { delegate.model.stop() }
                    .keyboardShortcut(".")
                    .disabled(delegate.model.state != .recording)
                Button(delegate.model.isPaused ? "Resume Recording" : "Pause Recording") { delegate.model.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(delegate.model.state != .recording)
                Divider()
                Button("Import Audio...") { delegate.model.chooseAudio() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                ImportCommand()
            }
            CommandGroup(replacing: .appInfo) {
                Button("About Kagu") {
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(string: "Kagu. Rhynochetos jubatus. Sings in pairs.", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])])
                }
                Button("Check for Updates...") { Updater.shared?.check() }
            }
            RecordingMenu()
            CommandMenu("Playback") {
                Button("Play or Pause") { delegate.model.player.toggle() }.keyboardShortcut(.space, modifiers: .option)
                    .disabled(!delegate.model.player.isLoaded)
                // The keys are the plain arrows, outside text fields (ContentView); a menu shortcut would take them from text fields.
                Button("Skip Back 15 Seconds") { delegate.model.player.skip(-15) }
                    .disabled(!delegate.model.player.isLoaded)
                Button("Skip Forward 15 Seconds") { delegate.model.player.skip(15) }
                    .disabled(!delegate.model.player.isLoaded)
                Divider()
                Picker("Speed", selection: Binding(get: { delegate.model.player.rate }, set: { delegate.model.player.rate = $0 })) {
                    ForEach(Player.rates, id: \.self) { Text(Player.name($0)).tag($0) }
                }
            }
        }
        Window("Transcribe Audio File", id: "import") {
            ImportView(transcriber: delegate.model.transcriber)
        }
        .windowStyle(.hiddenTitleBar)  // the title is inside the window, as in the mockup
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        Settings {
            SettingsView(transcriber: delegate.model.transcriber, folder: delegate.model.folder)
        }
        MenuBarExtra(isInserted: $showMenuBar) {
            MenuBarMenu(model: delegate.model)
        } label: {
            MenuBarLabel(model: delegate.model)
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor let model = Recorder()
    @MainActor private lazy var calls = CallWatcher(model: model)

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        // Scripted runs: `--record <seconds>` presses record on launch, stops and quits after N seconds.
        let args = CommandLine.arguments
        let scripted = ["--selftest", "--record", "--download", "--tag", "--play", "--transcribe-file", "--transcribe-raw", "--import-audio"]
        if !args.contains(where: scripted.contains) {
            log("Kagu \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
            calls.start()
            Updater.shared = Updater(model: model) { [calls] in calls.isInCall }
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.quitWhenFree() } }
            RunLoop.main.add(timer, forMode: .common)
        }
        if !args.dropFirst().contains(where: { $0.hasPrefix("--") }) { Watch.setUp() }
        // Opened by KaguWatch for a call: Kagu only asks to record it; the window waits for the Dock icon or the menu bar.
        if Watch.openedForCall {
            log("opened for a call")
            model.hideWindowAtLaunch = true  // a window SwiftUI makes later closes itself (ContentView)
            DispatchQueue.main.async { [model] in
                for window in NSApp.windows where window.identifier?.rawValue.hasPrefix("main") == true {
                    window.close()
                    model.hideWindowAtLaunch = false
                }
            }
            // ponytail: a window opened by hand in the first 10 s closes once; a launch-scene hook if that ever bites.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [model] in model.hideWindowAtLaunch = false }
        }
        // Test aid: `--appearance light|dark` forces the look of the whole app.
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
            NSApp.appearance = NSAppearance(named: args[i + 1] == "light" ? .aqua : .darkAqua)
        }
        if args.contains("--selftest") {
            Task { @MainActor in
                let failures = await Selftest.run()
                print(failures.isEmpty ? "selftest ok" : "selftest FAILED:\n- " + failures.joined(separator: "\n- "))
                exit(failures.isEmpty ? 0 : 1)
            }
            return
        }
        if let i = args.firstIndex(of: "--record"), i + 1 < args.count, let seconds = Double(args[i + 1]) {
            model.whenIdle { [model] in
                Task { @MainActor in
                    await model.start()
                    // `--pause <a> <b>` pauses at a seconds and resumes at b (wall clock), a test aid for Pause.
                    if let p = args.firstIndex(of: "--pause"), p + 2 < args.count, let a = Double(args[p + 1]), let b = Double(args[p + 2]), a < b, b < seconds {
                        try? await Task.sleep(for: .seconds(a))
                        model.togglePause()
                        try? await Task.sleep(for: .seconds(b - a))
                        model.togglePause()
                        try? await Task.sleep(for: .seconds(seconds - b))
                    } else {
                        try? await Task.sleep(for: .seconds(seconds))
                    }
                    model.stop()
                    model.whenIdle { model.transcriber.whenIdle { NSApp.terminate(nil) } }
                }
            }
        }
        // Scripted runs: `--download largeV3|turbo` downloads and verifies a model, prints progress and quits.
        if let i = args.firstIndex(of: "--download"), i + 1 < args.count,
           let which = WhisperModel.allCases.first(where: { "\($0)" == args[i + 1] }) {
            let store = model.transcriber.models
            store.download(which)
            Task { @MainActor in
                while store.state(which) != .installed, store.state(which) != .missing {
                    print("\(store.state(which))")
                    try? await Task.sleep(for: .seconds(5))
                }
                print("final: \(store.state(which)) \(store.message ?? "")")
                NSApp.terminate(nil)
            }
        }
        // Scripted runs: `--tag <file name> <tag>` sets a Finder tag through the library, prints the tags read back and quits.
        if let i = args.firstIndex(of: "--tag"), i + 2 < args.count {
            let url = model.library.folder.appending(path: args[i + 1])
            model.library.setTags([args[i + 2]], for: url)
            Task { @MainActor [model] in
                try? await Task.sleep(for: .seconds(1.5))
                print("tags: \(model.library.items.first { $0.url == url }?.tags ?? [])")
                NSApp.terminate(nil)
            }
        }
        // Scripted runs: `--play <m4a>` plays one second through the player, prints where it got to and quits.
        if let i = args.firstIndex(of: "--play"), i + 1 < args.count {
            Task { @MainActor in
                let player = Player()
                player.load(URL(fileURLWithPath: args[i + 1]))
                player.toggle()
                try? await Task.sleep(for: .seconds(1.2))
                let first = player.time
                player.seek(to: 5)
                player.toggle()
                print("duration \(player.duration) s, after 1.2 s at \(first) s, playing \(player.isPlaying), after seek \(player.time) s, paused \(!player.isPlaying)")
                NSApp.terminate(nil)
            }
        }
        // Scripted runs: `--import-audio <file>...` is Import Audio without the file picker; prints what the library then holds and quits.
        if let i = args.firstIndex(of: "--import-audio"), i + 1 < args.count {
            let files = args[(i + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
            Task { @MainActor [model] in
                model.importAudio(files, into: model.folder)
                try? await Task.sleep(for: .seconds(8))
                model.library.reload()
                try? await Task.sleep(for: .seconds(1))
                for item in model.library.items { print("item \(item.url.lastPathComponent), \(Int(item.duration)) s, \(item.date)") }
                print("message: \(model.message ?? "none")")
                NSApp.terminate(nil)
            }
        }
        // Scripted runs: `--transcribe-file <audio file>` is Transcribe Audio File without the file picker.
        if let i = args.firstIndex(of: "--transcribe-file"), i + 1 < args.count {
            Task { @MainActor [model] in
                await model.transcriber.request(URL(fileURLWithPath: args[i + 1]))
                model.transcriber.whenIdle {
                    for (url, state) in model.transcriber.states { if case .failed(let text) = state { print("failed \(url.lastPathComponent): \(text)") } }
                    NSApp.terminate(nil)
                }
            }
        }
        // Scripted runs: `--transcribe-raw <Recording x.raw.caf>` transcribes a copy of a raw recording and quits.
        if let i = args.firstIndex(of: "--transcribe-raw"), i + 1 < args.count {
            let source = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor [model] in
                await model.transcriber.transcribeRaw(source)
                model.transcriber.whenIdle {
                    for (url, state) in model.transcriber.states { if case .failed(let text) = state { print("failed \(url.lastPathComponent): \(text)") } }
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// Seconds in a row Kagu had nothing to do.
    @MainActor private var freeFor = 0

    /// Kagu quits once it has had nothing to do for 30 s: no window open (or minimized, or hidden), nothing recording,
    /// saving, recovering, importing, downloading a model, playing, transcribing or updating, no call in the last minute. KaguWatch opens it again for a call.
    @MainActor private func quitWhenFree() {
        let window = NSApp.isHidden || NSApp.modalWindow != nil || NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain }
        let busy = model.state != .idle || model.isRecovering || model.starting || model.messageIsBusy || model.player.isPlaying
            || model.transcriber.isBusy || model.isFetching || calls.isInCall || model.updating
        freeFor = window || busy ? 0 : freeFor + 5
        guard freeFor >= 30 else { return }
        log("nothing to do, quitting")
        NSApp.terminate(nil)
    }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An update quits only when idle, but a transcript may have been asked for since: let it finish first.
        if model.updating, model.transcriber.isBusy {
            model.transcriber.whenIdle { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        model.transcriber.shutDown()  // the engine is a child process: it must not outlive the app
        guard model.state != .idle || model.isRecovering else { return .terminateNow }
        model.stop()
        model.whenIdle { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@MainActor @Observable
final class Recorder {
    enum State { case idle, recording, saving }

    private(set) var state = State.idle
    private(set) var started: Date?
    private(set) var isPaused = false
    /// Seconds actually in the file (paused time not counted), from the frames the capture wrote.
    private(set) var elapsed: Double = 0
    /// `elapsed` in whole seconds, changed once a second: the menu bar shows it without redrawing 15 times a second.
    private(set) var wholeSeconds = 0
    /// The call app this recording runs during (CallWatcher sets it); the saved take gets it as a Finder tag.
    var callApp: String?
    /// The last levels (newest last), for the recording window's moving waveform.
    private(set) var levelHistory: [Float] = []
    /// Opens the library window from anywhere (set by a view that has `openWindow`).
    var openMainWindow: (() -> Void)?
    /// Opened at login: the first library window closes as it appears.
    var hideWindowAtLaunch = false
    private let recordingWindow = RecordingWindow()
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    private(set) var micName = ""
    private(set) var lastFile: URL?
    private(set) var message: String?
    /// The log line of the error in `message`, shown under it as its condition report.
    private(set) var report: Int?
    /// A System Settings pane the notice can open (a permission), or a folder it can show in Finder.
    private(set) var messageLink: URL?
    /// The notice is good news (recovered, imported): a check mark instead of the warning sign.
    private(set) var messageIsNews = false
    /// The notice is work in progress (an import): a spinner instead of an icon.
    private(set) var messageIsBusy = false
    /// The System Settings pane that fixes the current `warning`, when one does.
    private(set) var warningLink: URL?
    /// While saving: when it began and how long it should take, from this Mac's earlier saves.
    private(set) var savingSince: Date?
    private(set) var savingEstimate: Double?
    private(set) var warning: String?

    let transcriber = Transcriber()
    let player = Player()
    /// The recording whose title field is open in the detail pane: Kagu does not rename it by itself meanwhile.
    @ObservationIgnored var editingTitle: URL?
    let folder = Library.defaultFolder
    let library: Library
    private let keepRaw = CommandLine.arguments.contains("--keep-raw")
    private var capture: Capture?
    private var meterTimer: Timer?
    private var ticks = 0
    private(set) var headset = HeadsetHold()
    /// The owner chose Keep Recording after a call: this recording ends only by hand.
    var keepGoing = false
    /// Called at a stop that was not the end of the call as far as Kagu knows, so the call watcher can offer to record the rest.
    @ObservationIgnored var onEarlyStop: (() -> Void)?
    /// When the Mac was last heard at the level of a voice, for the log line of a stop.
    @ObservationIgnored private var macHeard: Date?
    private(set) var starting = false  // true while waiting for the mic permission answer or trying a failed start again
    /// Set while an update installs: Kagu is about to quit, so nothing new starts.
    var updating = false
    private var idleWaiters: [() -> Void] = []
    /// Converting a recording left by a crash. Separate from `state`, so it never keeps a new recording from starting.
    private(set) var isRecovering = false
    /// Leftovers tried in this run: a file that failed is not tried (and reported) again by the second look.
    private var attempted: Set<URL> = []
    /// Frames in the file at the last tick and for how many ticks that stayed the same, to notice a stream that stopped.
    private var lastFrames = 0
    private var stalledTicks = 0
    /// For the warning about missing system audio permission: how long something played, and the loudest Mac sample so far.
    private var outputTicks = 0
    private var systemPeakEver: Float = 0
    /// Set every second while recording when the disk has under 15 minutes of room left.
    private var lowDisk: String?
    /// Warnings already sent as a notification during this recording: each once, however often it comes and goes.
    private var alerted: Set<String> = []

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Reserves left by a crash; one whose recording is still written belongs to another copy of the app
        // (a crashed take younger than 10 s keeps its reserve until recovery converts it).
        let reserves = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "reserve" }
        if !reserves.isEmpty {
            let leftovers = Set(Convert.leftovers(in: folder))
            for file in reserves where !FileManager.default.fileExists(atPath: file.deletingPathExtension().path) || leftovers.contains(file.deletingPathExtension()) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        library = Library(folder: folder)
        transcriber.shouldPause = { [unowned self] in self.state != .idle || self.isRecovering }
        library.onMove = { [transcriber, player] in transcriber.moved($0, to: $1); player.moved($0, to: $1) }
        transcriber.summaries.onWritten = { [unowned self] source, parts in await retitle(source, from: parts) }
        transcriber.resumeInterrupted(recordings: folder)
        recoverLeftovers()
        // A file that changed in the last seconds is skipped above (it may still be written); look again once it settled.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            while self?.isRecovering == true { try? await Task.sleep(for: .seconds(1)) }  // after the first look, not instead of it
            self?.recoverLeftovers()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(reason: "Saved because the Mac went to sleep.", offerRest: true) }
        }
        // A save that failed on a full disk is kept as a leftover; switching back to Kagu after freeing space saves it.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.state == .idle { self.recoverLeftovers(withRoom: true) } }
        }
    }

    /// What saving takes per second of audio: the m4a, the hidden tracks file and the two WAVs for a transcript.
    private static let savingBytesPerSecond = 90_000

    /// Free bytes on the recordings volume as `start()` counts them (space macOS can purge included), read fresh each time.
    private var freeBytes: Int { freeSpace(at: folder) ?? 1 << 50 }  // unknown: plenty, never Int.max (sums follow)

    func toggle() {
        switch state {
        case .idle: Task { await start() }
        case .recording: stop()
        case .saving: break
        }
    }

    func start() async {
        if updating { return fail("Kagu is installing an update and opens again in a moment.") }
        guard state == .idle, !starting else { log("start ignored: \(state)"); return }
        starting = true
        defer { starting = false }
        dismissMessage()
        warning = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { return fail(Self.micDenied, link: Self.micSettings) }
        default:
            return fail(Self.micDenied, link: Self.micSettings)
        }
        let free = freeSpace(at: folder) ?? 0
        guard free > 1 << 30 else { return fail("Not enough disk space. Free up at least 1 GB to record.") }

        let stamp = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .current))
        var url = folder.appending(path: ".Recording \(stamp).caf")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: Convert.finalURL(for: url).path) {
            url = folder.appending(path: ".Recording \(stamp) \(n).caf")
            n += 1
        }
        do {
            let capture = try await trying { try Capture(url: url) }
            capture.onFault = { [weak self] reason in self?.stop(reason: "Saved early: \(reason).", offerRest: true) }
            self.capture = capture
            micName = capture.micName
            headset = HeadsetHold()
            keepGoing = false
            macHeard = nil
            started = Date()
            isPaused = false
            elapsed = 0
            wholeSeconds = 0
            callApp = nil
            levelHistory = []
            lastFrames = 0
            stalledTicks = 0
            outputTicks = 0
            systemPeakEver = 0
            lowDisk = nil
            alerted = []
            state = .recording
            recordingWindow.show(model: self)
            AccessibilityNotification.Announcement("Recording started").post()
            log("recording: \(url.lastPathComponent)")
            let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)  // keeps fault checks running while a menu is open
            meterTimer = timer
        } catch {
            let text = error.localizedDescription
            fail(text, link: text.contains("Screen & System Audio Recording") ? Self.screenSettings : nil)
        }
    }

    func stop(reason: String? = nil, offerRest: Bool = false) {
        guard state == .recording, let capture else { return }
        state = .saving
        let seconds = elapsed
        savingSince = Date()
        savingEstimate = SaveRate.estimate(for: seconds)
        meterTimer?.invalidate()
        started = nil
        isPaused = false
        recordingWindow.close()
        warning = nil
        micLevel = 0
        systemLevel = 0
        if let reason {
            if offerRest { onEarlyStop?() }
            notify(reason, expires: false, important: true)
            CallWatcher.alert("Recording stopped", reason)  // a stop nobody asked for, maybe behind a full-screen call
        }
        let keepRaw = keepRaw
        let tag = callApp
        let m4a = Convert.finalURL(for: capture.url)
        let tracksFolder = Tracks.folder(stamp: m4a.deletingPathExtension().lastPathComponent)
        AccessibilityNotification.Announcement("Recording stopped").post()
        Task.detached {
            var error = capture.stop()
            var tracks: URL?
            let empty = error == nil && capture.framesWritten == 0
            if empty { try? FileManager.default.removeItem(at: capture.url) }
            if error == nil, !empty {
                do { tracks = try Convert.run(caf: capture.url, to: m4a, keepRaw: keepRaw, tracksFolder: tracksFolder) } catch let e { error = e }
            }
            await MainActor.run {
                self.capture = nil
                if error == nil, let since = self.savingSince { SaveRate.record(saving: Date().timeIntervalSince(since), audio: seconds) }
                self.savingSince = nil
                self.savingEstimate = nil
                if let error {
                    self.fail("Could not finish saving: \(error.localizedDescription) The audio is kept. With enough free disk space Kagu tries again in a few seconds, and when you switch back to it.")
                    self.unsaved[m4a.lastPathComponent] = .some(tag)
                    Task {
                        try? await Task.sleep(for: .seconds(12))  // a file written in the last 10 s is not a leftover yet
                        while self.state != .idle || self.isRecovering { try? await Task.sleep(for: .seconds(1)) }
                        self.recoverLeftovers(withRoom: true)
                    }
                } else if empty { self.fail("Nothing was recorded: the audio stream did not start.") } else {
                    if let tag { self.library.setTags([tag], for: m4a) }  // "Google Meet", "Discord": findable and filterable later
                    self.lastFile = m4a
                }
                self.finishTracks(m4a: m4a, tracks: tracks)
                self.becomeIdle()
            }
        }
        // After the save has begun: these reads can wait on an audio server that hangs.
        if let reason {
            // Enough to see later whether a stop cut a call: a running output alone can be silent.
            let output = callApp.map { app in ", \(app) output \(audioUsers(kAudioProcessPropertyIsRunningOutput).compactMap(Calls.app).map(CallWatcher.name).contains(app) ? "open" : "closed")" } ?? ""
            log("stopped: \(reason) | Mac heard \(macHeard.map { "\(Int(Date().timeIntervalSince($0))) s ago" } ?? "never")\(output)")
        }
    }

    /// The two tracks of a saved recording go into a transcript right away, or are dropped: the hidden sidecar
    /// next to the recording keeps the two sides for a transcript made later.
    private func finishTracks(m4a: URL, tracks: URL?) {
        guard let tracks else { return }
        if transcriber.wantsTracks { transcriber.enqueueRecording(m4a: m4a, tracks: tracks) } else { try? FileManager.default.removeItem(at: tracks) }
    }

    /// A recording that still has Kagu's default name gets a title from its summary, so nobody renames every meeting by hand.
    /// Looked up again by where the recording is after the model pass: a name chosen meanwhile, or a transcript made again, wins.
    private func retitle(_ source: URL, from parts: Summary.Parts) async {
        func isDefault(_ url: URL) -> Bool { library.items.first { $0.url.standardizedFileURL == url.standardizedFileURL }?.hasDefaultName == true }
        guard isDefault(source), let title = await Summary.title(for: parts) else { return }
        let now = transcriber.summaries.running ?? source  // renamed during the pass?
        guard transcriber.states[now] == nil, editingTitle?.standardizedFileURL != now.standardizedFileURL else { return }
        guard let new = library.retitle(now, to: title) else {
            if let problem = library.moveProblem {
                library.moveProblem = nil
                show(problem)
            }
            return
        }
        log("title: \(now.deletingPathExtension().lastPathComponent) -> \(new.deletingPathExtension().lastPathComponent)")
        // With no window open nothing follows the selection: the next launch must not look for the old name.
        if UserDefaults.standard.string(forKey: "lastSelection") == now.path { UserDefaults.standard.set(new.path, forKey: "lastSelection") }
    }

    func dismissMessage() {
        message = nil
        report = nil
        messageLink = nil
        messageIsNews = false
        messageIsBusy = false
    }

    /// Pause keeps the mic open but writes nothing; Resume carries on in the same file.
    func togglePause() {
        guard state == .recording, let capture else { return }
        isPaused.toggle()
        capture.paused.store(isPaused, ordering: .relaxed)
        log(isPaused ? "recording: paused at \(Int(elapsed)) s" : "recording: resumed")
        AccessibilityNotification.Announcement(isPaused ? "Paused" : "Recording").post()
    }

    /// File > Import Audio: picks audio files (from the phone) and brings them into the Recordings folder.
    func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.message = "Choose audio files to add to the library. Each becomes a recording."
        panel.prompt = "Import"
        if panel.runModal() == .OK { importAudio(panel.urls, into: folder) }
    }

    private var importing = 0
    /// Files are being imported or a speech model is downloading: quitting by itself would lose that.
    var isFetching: Bool { importing > 0 || transcriber.models.isBusy }

    func importAudio(_ urls: [URL], into directory: URL) {
        importing += 1
        Task {
            defer { importing -= 1 }
            var imported: [URL] = []
            var failed: [String] = []
            if urls.count > 1 || urls.contains(where: { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 20_000_000 }) {
                notify(urls.count == 1 ? "Importing \(urls[0].lastPathComponent)..." : "Importing \(urls.count) files...", expires: false, busy: true)
            }
            // A file already in the library (dragged in from Finder) stays one recording.
            for url in urls where !url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") {
                do { imported.append(try await Library.importAudio(url, into: directory)) } catch {
                    failed.append(url.lastPathComponent)
                    log("import failed for \(url.lastPathComponent): \(error)")
                }
            }
            if let first = imported.first { lastFile = first }  // the list shows and selects it
            let done = imported.count == 1 ? "Imported 1 recording." : "Imported \(imported.count) recordings."
            if !failed.isEmpty {
                fail((imported.isEmpty ? "" : done + " ") + "Could not import \(failed.formatted(.list(type: .and))). Kagu reads m4a, mp3, wav, aiff and caf audio.")
            } else if imported.count > 1 {
                notify(done, news: true)
            } else if message?.hasPrefix("Importing") == true {
                dismissMessage()
            }
        }
    }

    func showRecordingWindow() { if state != .idle { recordingWindow.show(model: self) } }

    /// A short notice from a view (a failed export, a transcript that could not be replaced).
    func show(_ text: String) { fail(text) }

    /// A short note that goes away by itself (a name that is taken, an update that waits): not an error to file.
    func tell(_ text: String, lasting: Bool = false) { notify(text, expires: !lasting) }

    /// Runs `action` once nothing is recording or saving.
    func whenIdle(_ action: @escaping () -> Void) {
        if state == .idle && !isRecovering { action() } else { idleWaiters.append(action) }
    }

    private func tick() {
        guard let capture else { return }
        let fault = capture.fault.load(ordering: .relaxed)
        if let reason = Capture.faultText[fault] {
            return stop(reason: "Saved early: \(reason).", offerRest: Capture.canGoOn(after: fault))
        }
        let peaks = capture.takePeaks()
        systemPeakEver = max(systemPeakEver, peaks.system)
        if peaks.system > 0.008 { macHeard = Date() }  // the level `Convert` counts as voice
        micLevel = max(peaks.mic, micLevel * 0.85)
        systemLevel = max(peaks.system, systemLevel * 0.85)
        elapsed = Double(capture.framesKept.load(ordering: .relaxed)) / capture.sampleRate
        if elapsed.isFinite, Int(elapsed) != wholeSeconds { wholeSeconds = Int(elapsed) }
        if !isPaused, ticks % 3 == 0 {  // 5 values a second
            levelHistory.append(max(micLevel, systemLevel))
            if levelHistory.count > 120 { levelHistory.removeFirst(levelHistory.count - 120) }
        }
        // A stream that stopped without any device notice (another app holding the mic, a stuck audio server).
        let frames = capture.framesKept.load(ordering: .relaxed)
        stalledTicks = !isPaused && frames == lastFrames ? stalledTicks + 1 : 0
        lastFrames = frames
        if stalledTicks > 75 { return stop(reason: "Saved early: the audio stream stopped.", offerRest: true) }  // 5 s
        // The raw file grows 6 bytes a frame (3 channels of 16 bit at the file rate). Saving needs `savingBytesPerSecond`
        // for every second recorded, out of the free space plus the space the capture set aside. When real free space
        // runs out the capture gets that space back and goes on (it also does so by itself when a write fails);
        // only when both no longer cover saving does it stop. `-diskReserveMB <n>` takes that much off, a test aid.
        if ticks % 15 == 0 {  // every second: another app can fill a disk fast
            let free = freeBytes - UserDefaults.standard.integer(forKey: "diskReserveMB") * 1_000_000
            let held = capture.reserveHeld.load(ordering: .relaxed)
            let room = free + (held ? Capture.reserveBytes : 0)
            let need = 100_000_000 + Int(elapsed) * Self.savingBytesPerSecond
            if room < need { return stop(reason: "Saved early: the disk is full.") }
            if held, free < 100_000_000 { capture.giveBackReserve() }
            let seconds = (room - need) / (Int(Capture.fileRate) * 6 + Self.savingBytesPerSecond)
            lowDisk = seconds >= 15 * 60 ? nil : held
                ? "The disk is almost full. Free up space, or Kagu saves and stops before it runs out."
                : "The disk is full. Free up space now, or Kagu saves and stops soon."
        }
        // Without the system audio permission the tap delivers exact zeros while something plays.
        if !isPaused, ticks % 15 == 0, capture.outputIsPlayingElsewhere() { outputTicks += 15 }  // paused, nothing is heard on purpose
        let silent = !isPaused && capture.micZeroRun.load(ordering: .relaxed) > Int(capture.sampleRate)
        // A running output can be silent (a call before anyone talks), so a whole minute, and not one sample heard.
        let deaf = !isPaused && systemPeakEver == 0 && outputTicks >= 900
        let text = lowDisk ?? (silent ? "No sound from the mic. Another app may be using it, or Kagu has no mic access."
            : deaf ? "No sound from the Mac yet. If you hear the call, allow Kagu in System Settings, Privacy & Security, Screen & System Audio Recording." : nil)
        warningLink = lowDisk == nil && !silent && deaf ? Self.screenSettings : nil
        if let text, text != warning {
            AccessibilityNotification.Announcement(text).post()
            log("warning: \(text)")
            if alerted.insert(text).inserted { CallWatcher.alert("Kagu is still recording", text) }
        }
        warning = text

        ticks += 1
        if capture.micIsBluetooth, ticks % 75 == 0 {  // every 5 s
            if headset.look(inUse: capture.micStillNeeded, keep: keepGoing) {
                stop(reason: "Saved: no other app used the headset mic any more, so Kagu let go of it.", offerRest: true)
            }
        }
    }

    private func becomeIdle() {
        state = .idle
        runIdleWaiters()
    }

    /// Recovery ends on its own time: a recording may be running by then, so it only runs the waiters, never sets `state`.
    private func runIdleWaiters() {
        guard state == .idle, !isRecovering else { return }
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0() }
    }

    static let micDenied = "Kagu needs the microphone. Allow it in System Settings, Privacy & Security, Microphone."
    static let micSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    static let screenSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")

    /// The notice is in the library window, so the window comes up when it is closed (a recording started from the menu bar).
    /// An error stays until it is dismissed: it may be read only after a call.
    private func fail(_ text: String, link: URL? = nil) {
        notify(text, expires: false, important: true)
        report = log("error: \(text)")
        messageLink = link
        openMainWindow?()
        CallWatcher.alert("Kagu", text)
    }

    /// A short line at the top of the list; a confirmation goes away by itself.
    /// `important`: an error or an unplanned stop; anything else never replaces one that is on screen (it has a report).
    private func notify(_ text: String, expires: Bool = true, news: Bool = false, busy: Bool = false, important: Bool = false) {
        guard important || report == nil else { _ = log("note held back behind an error: \(text)"); return }
        messageIsBusy = busy
        message = text
        report = nil
        messageLink = nil
        messageIsNews = news
        AccessibilityNotification.Announcement(text).post()
        guard expires, !text.contains("/") else { return }  // a line that names a file stays until it is dismissed
        Task {
            try? await Task.sleep(for: .seconds(12))
            if message == text { dismissMessage() }
        }
    }

    /// Recordings of this run whose save failed, by the name they get, with their call app: the later save still tags them.
    private var unsaved: [String: String?] = [:]

    /// `withRoom`: only files the disk has room to save, so a second try waits until there is some.
    private func recoverLeftovers(withRoom: Bool = false) {
        guard !isRecovering else { return }
        let leftovers = Convert.leftovers(in: folder).filter { $0 != capture?.url && !attempted.contains($0) && (!withRoom || Convert.hasRoom(for: $0)) }  // never the take being saved right now
        guard !leftovers.isEmpty else { return }
        attempted.formUnion(leftovers.filter(Convert.hasRoom))  // a try on a full disk does not count: it comes again once there is room
        isRecovering = true
        let keepRaw = keepRaw
        Task.detached {
            var recovered: URL?
            var failed: URL?
            var notes: [String] = []  // what a recovered recording lacks
            var transcripts: [(m4a: URL, tracks: URL)] = []
            for caf in leftovers {
                let m4a = Convert.finalURL(for: caf)
                // A marker survives a crash inside the conversion; the next try then skips echo
                // removal, so one bad file cannot crash the app on every launch.
                let marker = caf.appendingPathExtension("trying")
                let tries = (try? String(contentsOf: marker, encoding: .utf8)).map { Int($0) ?? 1 } ?? 0
                guard tries < 2 else {  // crashed with and without echo removal: leave it be
                    failed = caf
                    log("recover skipped for \(caf.lastPathComponent): it stopped the app twice")
                    continue
                }
                let retry = tries > 0
                try? FileManager.default.removeItem(at: caf.appendingPathExtension("reserve"))  // the crashed take's reserve: room for this
                try? "\(tries + 1)".write(to: marker, atomically: true, encoding: .utf8)
                do {
                    let tracksFolder = Tracks.folder(stamp: m4a.deletingPathExtension().lastPathComponent)
                    // The sidecar is not a must here: one that fails for good must not cost the recording itself.
                    let tracks = try Convert.run(caf: caf, to: m4a, keepRaw: keepRaw, cancelEcho: !retry, needsSidecar: false, tracksFolder: tracksFolder)
                    if !FileManager.default.fileExists(atPath: Library.sidecarURL(for: m4a).path) { notes.append("Its two sides could not be kept apart for a later transcript.") }
                    if !keepRaw, FileManager.default.fileExists(atPath: Convert.rawURL(for: m4a).path) { notes.append("Not all of it could be read, so the raw audio is kept next to it: \(Convert.rawURL(for: m4a).lastPathComponent).") }
                    try? FileManager.default.removeItem(at: marker)
                    recovered = m4a
                    transcripts.append((m4a, tracks))
                } catch {
                    try? FileManager.default.removeItem(at: marker)  // a plain error, not a crash: keep echo removal next time
                    failed = caf
                    log("recover failed for \(caf.lastPathComponent): \(error)")
                }
            }
            await MainActor.run {
                let before = self.unsaved.count
                for item in transcripts {
                    if case .some(.some(let tag)) = self.unsaved.removeValue(forKey: item.m4a.lastPathComponent) { self.library.setTags([tag], for: item.m4a) }
                    self.finishTracks(m4a: item.m4a, tracks: item.tracks)
                }
                let text = (["Recovered an unfinished recording."] + notes).joined(separator: " ")
                if let recovered {
                    self.lastFile = recovered
                    // The error that said this recording was not saved goes; any other one stays.
                    let old = self.message ?? ""
                    let settled = self.unsaved.count < before && self.unsaved.isEmpty && old.hasPrefix("Could not finish saving")
                        || transcripts.contains { old.contains(".\($0.m4a.deletingPathExtension().lastPathComponent).caf") }  // an earlier try named its hidden file
                    if notes.isEmpty { self.notify(text, news: true, important: settled) } else if failed == nil { self.fail(text) }
                }
                if let failed {
                    self.fail((notes.isEmpty ? "" : text + " ") + "Could not recover an unfinished recording. Its audio is kept in the Recordings folder as the hidden file \(failed.lastPathComponent); in Finder, Shift-Command-Period shows hidden files.",
                              link: failed.deletingLastPathComponent())
                }
                self.isRecovering = false
                self.runIdleWaiters()
            }
        }
    }
}

/// How long saving takes on this Mac: the median of the last five saves, in seconds of saving per second of audio.
enum SaveRate {
    private static let key = "saveRates"
    private static let measured = 80.0 / 3600  // about 80 s per recorded hour on an M4 Pro, until this Mac has its own

    static func median(_ rates: [Double]) -> Double {
        guard !rates.isEmpty else { return measured }
        let sorted = rates.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    /// Nil when there is nothing worth saying: under 20 s, or no audio length to go by (a recovered recording).
    static func estimate(for audio: Double) -> Double? {
        let rates = UserDefaults.standard.array(forKey: key) as? [Double] ?? []
        let seconds = (audio * median(rates)).rounded()
        return audio > 0 && seconds >= 20 ? seconds : nil
    }

    static func record(saving: Double, audio: Double) {
        guard audio > 60 else { return }  // a short test take says little about an hour
        let rates = (UserDefaults.standard.array(forKey: key) as? [Double] ?? []) + [saving / audio]
        UserDefaults.standard.set(Array(rates.suffix(5)), forKey: key)
    }
}

/// KaguWatch, the small helper that opens Kagu when a call starts (a launch agent), so Kagu itself need not stay open.
enum Watch {
    static var service: SMAppService { .agent(plistName: "local.recorder.watch.plist") }
    /// Registered; macOS may still hold it back until it is allowed in Login Items (`needsApproval`).
    static var isOn: Bool { [.enabled, .requiresApproval].contains(service.status) }
    static var needsApproval: Bool { service.status == .requiresApproval }
    /// This launch came from KaguWatch, for a call.
    static let openedForCall = ProcessInfo.processInfo.environment["KAGU_CALL"] != nil

    /// At a plain launch of the copy in Applications: the helper follows "Ask to record when a call starts",
    /// and Kagu itself is no longer a login item (0.2.4 made it one).
    static func setUp() {
        guard installed else { return }
        if SMAppService.mainApp.status != .notRegistered {
            try? SMAppService.mainApp.unregister()
            log("login item off: \(SMAppService.mainApp.status.rawValue)")
        }
        let calls = UserDefaults.standard.object(forKey: "askToRecordCalls") as? Bool ?? true
        if calls != isOn { set(calls) }
        // After an update the helper that runs is still the old one: launchd starts the new one in its place.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if calls, service.status == .enabled, UserDefaults.standard.string(forKey: "watchVersion") != version {
            UserDefaults.standard.set(version, forKey: "watchVersion")
            let restart = Process()
            restart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            restart.arguments = ["kickstart", "-k", "gui/\(getuid())/local.recorder.watch"]
            try? restart.run()
            log("call watch restarted for \(version ?? "?")")
        }
    }

    /// Only the copy in Applications registers the helper: a build elsewhere would leave it pointing there.
    private static var installed: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/") || path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/Applications/")
    }

    static func set(_ on: Bool) {
        guard installed else { return }
        if on { UserDefaults.standard.set(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, forKey: "watchVersion") }
        do {
            if on { try service.register() } else { try service.unregister() }
            log("call watch \(on ? "on" : "off"): \(service.status.rawValue)")
        } catch {
            log("call watch \(on ? "on" : "off") failed: \(error.localizedDescription)")
        }
    }
}
