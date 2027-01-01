import AppKit
import Calls
import UserNotifications

/// Whether a recording of a Bluetooth mic ends: no other app uses the mic any more, and holding it keeps the headset in
/// call mode. One free look says little (a lobby, a mic picker, a reconnect), so it takes `limit` in a row, one every 5 s.
struct HeadsetHold {
    /// 25 to 30 s: the "Call ended" notice comes after 10 to 15 s, and Keep Recording needs time to be read and clicked.
    static let limit = 6
    private var wasInUse = false
    private(set) var freeLooks = 0

    /// True when the recording ends now.
    mutating func look(inUse: Bool, keep: Bool) -> Bool {
        if inUse { wasInUse = true; freeLooks = 0 } else if wasInUse { freeLooks += 1 }
        return freeLooks >= Self.limit && !keep
    }
}

/// When Kagu asks to record a call: once, and once more after a device, the audio stream, the headset or sleep stopped the recording. It never starts again by itself.
struct CallOffer {
    enum Ask { case call, rest }
    private var asked = false
    private var stoppedEarly = false
    private var asleep = false

    mutating func callStarted(sameCall: Bool) { if !sameCall { self = CallOffer() } }
    mutating func recording() { asked = true; stoppedEarly = false }
    mutating func earlyStop() { stoppedEarly = true }
    /// Going to sleep the call app can still hold the mic: a question now would be used up with nobody there to see it.
    /// A new call clears this too: after a sleep that was called off no wake may come, and Kagu must not stay quiet.
    mutating func sleep() { asleep = true }
    mutating func wake() { asleep = false }

    /// `onMic`: the call app holds a mic right now, so a call that is just ending uses up no question.
    mutating func next(onMic: Bool, idle: Bool) -> Ask? {
        guard onMic, idle, !asleep, !asked || stoppedEarly else { return nil }
        defer { asked = true; stoppedEarly = false }
        return stoppedEarly ? .rest : .call
    }
}

/// Notices a call (an app that asks, see `Calls.asks`, holding a mic for 4 s) and asks to record it.
/// When the call ends during a recording it asks to stop, and stops and saves by itself 2 minutes later.
/// A recording that began 5 minutes or more before the call is of something else (people in a room): it goes on.
@MainActor
final class CallWatcher: NSObject, UNUserNotificationCenterDelegate {
    /// The name of an app as `Calls.app` gives it, as the banner, the recording's tag and Settings show it ("Zoom", "Google Chrome").
    static func name(_ app: String) -> String {
        guard app.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { return app }
        return url.deletingPathExtension().lastPathComponent
    }

    private unowned let model: Recorder
    private var timer: Timer?
    /// The app of the call going on: set once an app held a mic for 4 s, cleared after 10 s without.
    private var call: String?
    /// An app holds a mic, a call is on, or one ended under a minute ago
    /// (one back by then is the same call, see `endedAt`): Kagu stays open meanwhile.
    var isInCall: Bool { seenSince != nil || call != nil || endedAt.map { Date().timeIntervalSince($0) < 60 } == true }
    private var seenSince: Date?
    /// When the app of the last call took the mic.
    private var callSince = Date.distantPast
    private var goneSince: Date?
    /// When the last call ended: one back within a minute (a mute, a dropped line) is the same call, not asked again.
    private var endedAt: Date?
    private var offer = CallOffer()
    /// `started` of a recording that ran during a call.
    private var recordingInCall: Date?
    private var autoStop: Task<Void, Never>?

    nonisolated private static let startID = "call-start", endID = "call-end"

    /// Record is often pressed a little before joining; much earlier, the recording is not of this call.
    nonisolated static func isOfCall(recordingFrom started: Date, callFrom call: Date) -> Bool { call.timeIntervalSince(started) < 300 }

    init(model: Recorder) {
        self.model = model
    }

    func start() {
        model.onEarlyStop = { [weak self] in self?.offer.earlyStop() }
        guard Bundle.main.bundleIdentifier != nil else { return }  // UNUserNotificationCenter needs an app bundle
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.startID, actions: [
                UNNotificationAction(identifier: "record", title: "Record"),
                UNNotificationAction(identifier: "later", title: "Not Now"),
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.endID, actions: [
                UNNotificationAction(identifier: "stop", title: "Stop Now"),
                UNNotificationAction(identifier: "keep", title: "Keep Recording"),
            ], intentIdentifiers: []),
        ])
        let power = NSWorkspace.shared.notificationCenter
        power.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.offer.sleep() } }
        power.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.offer.wake() } }
        // ponytail: polls every 2 s (a few property reads); a CoreAudio listener per process if it ever shows up in a profile.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard UserDefaults.standard.object(forKey: "askToRecordCalls") as? Bool ?? true else {
            seenSince = nil
            if call != nil { call = nil; autoStop?.cancel(); remove(Self.startID, Self.endID) }
            return
        }
        let users = micUsers().compactMap(Calls.app)
        users.forEach(Calls.saw)
        let app = users.first(where: Calls.asks).map(Self.name)
        let now = Date()
        if app != nil { goneSince = nil; seenSince = seenSince ?? now } else { seenSince = nil; goneSince = goneSince ?? now }

        if call == nil, let app, let seenSince, now.timeIntervalSince(seenSince) >= 4 {
            call = app
            callSince = seenSince
            offer.callStarted(sameCall: endedAt.map { now.timeIntervalSince($0) < 60 } ?? false)
            autoStop?.cancel()
            remove(Self.endID)
            log("call started in \(app)")
        }
        if call != nil, app == nil, let goneSince, now.timeIntervalSince(goneSince) >= 10 {
            log("call ended")
            call = nil
            endedAt = now
            remove(Self.startID)
            ended()
        }
        if model.state == .recording { offer.recording() }
        if let call {
            if model.state == .recording, let started = model.started {
                if Self.isOfCall(recordingFrom: started, callFrom: callSince) { recordingInCall = started }
                model.callApp = call
            }
            if let ask = offer.next(onMic: app != nil, idle: model.state == .idle) {
                post(Self.startID, title: "Call in \(call)", body: ask == .call ? "Record it with Kagu?" : "Kagu has stopped recording this call. Record the rest?")
            }
        }
        if model.state != .recording, autoStop != nil {
            autoStop?.cancel()
            autoStop = nil
            remove(Self.endID)
        }
        if model.state != .idle { remove(Self.startID) }
    }

    private func ended() {
        guard model.state == .recording, let started = model.started, !model.keepGoing else { return }
        guard recordingInCall == started else {
            guard !Self.isOfCall(recordingFrom: started, callFrom: callSince) else { return }
            model.keepGoing = true  // also holds the headset stop
            return post(Self.endID, title: "Call ended", body: "Kagu keeps recording, because you started it well before this call.")
        }
        post(Self.endID, title: "Call ended", body: model.headset.freeLooks > 0
            ? "Kagu saves the recording in about 15 seconds and lets go of the headset mic."
            : "Kagu stops and saves the recording in 2 minutes.")
        autoStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, !Task.isCancelled, self.call == nil, self.model.started == started, !self.model.keepGoing else { return }
            log("calls: stopping, the call ended 2 minutes ago")
            self.model.stop(reason: "Saved: the call ended 2 minutes ago.")
        }
    }

    private func post(_ id: String, title: String, body: String) {
        // Asks once; later calls return the stored answer. Here, not at launch, so turning the switch on later also asks.
        Self.deliver(id, title: title, body: body, category: id, started: model.started?.timeIntervalSinceReferenceDate)
    }

    /// Posts after the answer: a notice added while macOS still asks for the permission is refused, and a call is asked about once.
    nonisolated private static func deliver(_ id: String, title: String, body: String, category: String = "", started: Double? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable granted, _ in
            guard granted else {
                log("notice \(id): notifications not allowed")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.categoryIdentifier = category
            if let started { content.userInfo = ["started": started] }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { @Sendable error in log("notice \(id) posted\(error.map { ", failed: \($0.localizedDescription)" } ?? "")") }
        }
    }

    /// Something that needs the owner while Kagu's windows are behind another app (a call in full screen):
    /// a recording that stopped by itself, a warning, an error. In front, the notice in the window is enough.
    static func alert(_ title: String, _ body: String) {
        guard Bundle.main.bundleIdentifier != nil, !NSApp.isActive else { return }
        log("notice: \(title)")
        deliver(UUID().uuidString, title: title, body: body)
    }

    private func remove(_ ids: String...) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]  // also while Kagu is in front
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let content = response.notification.request.content
        let started = (content.userInfo["started"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:))
        let isStart = content.categoryIdentifier == Self.startID
        await MainActor.run { self.answer(action, isStart: isStart, started: started) }
    }

    /// A clicked start banner records, as its Record button does, while the call is still on. An answer to an end banner only acts on the recording it was about.
    private func answer(_ action: String, isStart: Bool, started: Date?) {
        if isStart, action == "record" || action == UNNotificationDefaultActionIdentifier, model.state == .idle, call != nil {
            Task { await model.start() }
            return
        }
        guard !isStart, let started, model.started == started else { return }
        if action == "stop" { model.stop() }
        if action == "keep" {
            model.keepGoing = true
            autoStop?.cancel()
            autoStop = nil
        }
    }
}
