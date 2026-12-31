// Blink: looks for the owner when the locked screen wakes, and types the login password for them.
//   blink               open the setup window
//   blink --background  only watch the lock screen (the LaunchAgent does this)
//   blink --check       test the match and blink rules
//   open -n Blink.app --args --camera-check   test that the camera goes off again; the result is in the log
import AppKit
import AVFoundation
import SwiftUI

enum Settings {
    /// Looser than this and strangers start to pass: about 1 in 47,000 at 0.30 on 1,028 public photos of 79 people.
    static let loosest = 0.30
    static var on: Bool {
        get { UserDefaults.standard.object(forKey: "on") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "on") }
    }
    /// Keep the camera on for a while after locking and after every touch. Without it, every look starts with a wait of 1.7 seconds.
    static var ready: Bool {
        get { UserDefaults.standard.object(forKey: "ready") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ready") }
    }
    /// Seconds without a touch until the camera is switched off. The next touch starts it again, together with the screen.
    /// `defaults write cc.tovex.blink wait 30` changes it.
    static var wait: Double { UserDefaults.standard.object(forKey: "wait") as? Double ?? 20 }
    /// Seconds after locking until the screen is switched off, which takes 0.7 seconds more.
    /// `defaults write cc.tovex.blink dark 3` changes it; 5 or more leaves it to macOS.
    static var dark: Double { UserDefaults.standard.object(forKey: "dark") as? Double ?? 2 }
    /// How close a face must be. `defaults write cc.tovex.blink limit 0.2` makes it stricter. It can never be looser than `loosest`.
    static var limit: Double {
        let chosen = UserDefaults.standard.double(forKey: "limit")
        return chosen > 0 ? min(chosen, loosest) : 0.25  // the closest lookalikes in the test photos were 0.28 apart
    }
}

/// Adds a line to ~/Library/Logs/blink.log. Never the password or a picture.
func note(_ text: String) {
    let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/blink.log")
    var lines = (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").suffix(500).map(String.init) ?? []
    let time = DateFormatter()
    time.dateFormat = "yyyy-MM-dd HH:mm:ss"
    lines.append(time.string(from: Date()) + "  " + text)
    try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
}

/// What keeps Blink from working, or nil if nothing does.
func findProblem() -> String? {
    if !FaceReader.works { return "this macOS no longer has the face matching this app needs" }
    if AVCaptureDevice.authorizationStatus(for: .video) != .authorized { return "the camera is not allowed" }
    if !AXIsProcessTrusted() { return "typing is not allowed (Accessibility)" }
    if Vault.load() == nil { return Vault.exists ? "the app was updated, and the owner has not allowed the new version yet" : "no face is set up" }
    return nil
}

/// The wave under the camera. The display (macos/display) draws it, so its look can change without
/// touching this app: after every change here, macOS asks the owner for the login password once.
final class Wave {
    enum Mood: Equatable { case looking, blink, welcome, sorry(String) }
    private var mood: Mood?

    func show() {
        mood = nil
        set(.looking)
    }
    func set(_ new: Mood) {
        guard new != mood else { return }  // a blink is asked for again with every picture
        mood = new
        switch new {
        case .looking: tell("looking", "Looking for you")
        case .blink: tell("blink", "Blink to unlock")
        case .welcome: tell("welcome", "Unlocking")
        case .sorry(let why): tell("sorry", why)
        }
    }
    func hide(after wait: Double = 0) { tell("hide", after: wait) }

    private func tell(_ mood: String, _ text: String = "", after wait: Double = 0) {
        DistributedNotificationCenter.default().postNotificationName(.init("cc.tovex.blink.show"), object: nil,
                                                                     userInfo: ["mood": mood, "text": text, "after": wait], deliverImmediately: true)
    }
}

/// Watches the lock screen. When someone comes back, it looks for the owner and types their password.
final class Watcher: NSObject {
    /// One look through the camera, 10 seconds at most.
    private struct Look { let id: Int, password: String, keys: UInt32, began: Date, hold: ScreenHold; var judge: Judge }

    var onLock: () -> Void = {}, onOldPassword: () -> Void = {}
    private var camera = FaceCamera()
    private let wave = Wave()
    private var lid: Lid?
    private var ticker: Timer?  // runs only while locked
    private var alert: NSObjectProtocol?  // while locked, keeps macOS from slowing this app down, or it could miss a touch
    private var look: Look?, looks = 0
    private var fails = 0, touch = Touch(), typedAt: Date?, refused = false, keysAtLock: UInt32 = 0
    private var wokeAt = Date.distantPast, openedAt = Date.distantPast, problem: String?, reconnects = 0
    private var darkening: Timer?, darkenedAt = Date.distantPast

    func start() {
        let center = DistributedNotificationCenter.default(), workspace = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(locked), name: .init("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(unlocked), name: .init("com.apple.screenIsUnlocked"), object: nil, suspensionBehavior: .deliverImmediately)
        workspace.addObserver(self, selector: #selector(lit), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sleeps), name: NSWorkspace.willSleepNotification, object: nil)
        lid = Lid { [weak self] open in
            guard let self = self else { return }
            if open { self.openedAt = Date(); self.woke() } else { self.settle() }
        }
        note("started: \(findProblem() ?? "ready"), lid \(lid?.works == true ? "watched" : "NOT watched")")
        if isLocked() { locked() }
    }

    @objc private func locked() {
        onLock()
        (fails, touch, typedAt, keysAtLock, reconnects) = (0, Touch(), nil, keysPressed(), 0)
        problem = findProblem()
        if let problem = problem { note("locked, but I cannot look: \(problem)") }
        alert = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for a touch")
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        DispatchQueue.global().async { FaceReader.warmUp() }
        settle()
        darkening?.invalidate()
        if wokeAt.timeIntervalSinceNow > -10 {
            begin()  // after a longer sleep, macOS locks only once the lid is open again
        } else if Settings.dark < 5 {
            darkening = Timer.scheduledTimer(withTimeInterval: Settings.dark, repeats: false) { [weak self] _ in self?.darken() }
        }
    }

    /// Not while it is looking, or when the owner has already started typing their password.
    private func darken() {
        guard ticker != nil, look == nil, keysPressed() == keysAtLock, !isDark() else { return }
        darkenedAt = Date()
        darkenScreen()
    }

    @objc private func unlocked() {
        var story: String?
        if let typed = typedAt {
            story = String(format: "unlocked %.1f s later", -typed.timeIntervalSinceNow)
        } else if let now = look {
            story = String(format: "unlocked another way after %.1f s of looking (%@)", -now.began.timeIntervalSinceNow, now.judge.numbers)
        }
        wave.hide(after: typedAt == nil ? 0 : 0.5)
        ticker?.invalidate()
        (ticker, alert, typedAt, look, wokeAt) = (nil, nil, nil, nil, .distantPast)
        settle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard self.ticker == nil else { return }  // locked again already
            if self.camera.isOn { note((story.map { $0 + ", " } ?? "") + "camera STILL ON after unlocking") } else if let story = story { note(story + ", camera off") }
        }
        guard refused else { return }
        refused = false
        DispatchQueue.global().async {
            guard let owner = Vault.load(), !passwordIsRight(owner.password) else { return }
            Vault.delete()
            note("the login password has changed, so the saved one was deleted: set up Blink again")
            DispatchQueue.main.async { self.onOldPassword() }
        }
    }

    /// The lid opened, or the Mac or its screen woke up. This early, the camera warms up while the lid is still moving.
    @objc private func woke() {
        wokeAt = Date()
        if ticker != nil { begin() }
    }

    /// The screen came on. Someone pressed a button, unless it is only the hand that was still moving when the screen went off.
    @objc private func lit() {
        if darkenedAt.timeIntervalSinceNow < -1 { woke() }
    }

    /// A connection to the camera may not survive sleep, so a new one is made afterwards.
    @objc private func sleeps() {
        look = nil
        wave.hide()
        camera.stop()
        camera = FaceCamera()
    }

    /// Between looks, the camera stays on only while the Mac is locked and someone touched it a moment ago.
    private func settle() {
        guard look == nil else { return }
        if ticker != nil, typedAt == nil, fails < 3, problem == nil, Settings.on, Settings.ready, untouchedFor() < Settings.wait, Lid.isOpen { camera.on() } else { camera.stop() }
    }

    private func keysPressed() -> UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) }

    /// True once the user starts typing at the lock screen. The app then keeps out of the way: if it unlocked the Mac
    /// halfway, the rest of a hand-typed password could land in whatever app is in front.
    private var typingByHand: Bool { look.map { keysPressed() &- $0.keys >= 2 } ?? false }

    private func tick() {
        let touched = touch.isNew(untouchedFor: untouchedFor(), dark: isDark())
        if let typed = typedAt {
            guard typed.timeIntervalSinceNow < -5 else { return }
            note("typed the password but the Mac is still locked: stopping until it is unlocked by hand")
            wave.set(.sorry("Password not accepted"))
            wave.hide(after: 2)
            (typedAt, refused, fails) = (nil, true, 3)
        } else if reconnects < 3, Lid.isOpen, let silence = camera.silence(firstWithin: openedAt.timeIntervalSinceNow > -10 ? 5 : 3) {
            reconnects += 1
            note("\(silence): connecting to the camera again")
            let looking = look != nil
            look = nil
            camera.stop()
            camera = FaceCamera()
            if looking { begin() } else { settle() }
        } else if let now = look {
            if typingByHand {
                end()
                wave.hide()
                note("stopped looking, because you started typing")
            } else if now.began.timeIntervalSinceNow < -10 {
                if now.judge.sawSomeone {
                    fails += 1
                    wave.set(.sorry(now.judge.reason))
                }
                end()
                wave.hide(after: now.judge.sawSomeone ? 1.8 : 0)
                note("\(now.judge.reason) (\(now.judge.numbers)), failed tries: \(fails) of 3")
            }
        } else if touched {
            reconnects = 0
            begin()
        } else if untouchedFor() >= Settings.wait, camera.isOn {
            settle()
        }
    }

    /// Someone touched the trackpad, pressed a key, or opened the lid.
    private func begin() {
        guard ticker != nil, look == nil, typedAt == nil, fails < 3, problem == nil, Settings.on, Lid.isOpen, let owner = Vault.load() else { return }
        looks += 1
        let id = looks
        var judge = Judge(owner: owner, limit: Settings.limit)  // from here on it belongs to the camera's queue
        let on = camera.start { [weak self] reader, image, time in
            let phase = judge.look(at: image, with: reader, time), now = judge
            DispatchQueue.main.async { self?.saw(phase, now, id) }
        }
        guard on else { note("the camera is not available yet"); return }
        look = Look(id: id, password: owner.password, keys: keysPressed(), began: Date(), hold: ScreenHold(), judge: judge)
        lightScreen()
        wave.show()
    }

    private func saw(_ phase: Judge.Phase, _ judge: Judge, _ id: Int) {
        guard look?.id == id else { return }  // a late picture from a look that has ended
        look?.judge = judge
        if phase == .blink { wave.set(.blink) }
        guard phase == .owner, let now = look, !typingByHand else { return }
        // Clear the box only if something was typed since the Mac was locked, because clearing takes time and can be seen.
        guard typeAtLockScreen(now.password, clearFirst: keysPressed() != keysAtLock) else { end(); wave.hide(); return }
        typedAt = Date()
        end()
        wave.set(.welcome)
        let took = -now.began.timeIntervalSinceNow
        note(String(format: "recognised you after %.1f s, face known after %.1f s, %.0f pictures a second (%@), and typed the password",
                    took, judge.knownAfter ?? -1, Double(judge.faces) / took, judge.numbers))
    }

    private func end() {
        guard look != nil else { return }
        look = nil
        camera.rest()
        settle()
    }
}

/// The setup window's state.
final class Model: ObservableObject {
    enum Phase: Equatable { case home, password, checking, face(Double), blinks(Int), trying }
    @Published var phase = Phase.home
    @Published var message = ""
    @Published var password = ""
    @Published var hasCamera = false
    @Published var canType = false
    @Published var scans: [Scan] = []
    @Published var isOld = false  // saved by the version before this one, so macOS does not let this one read them yet
    @Published var on = Settings.on { didSet { Settings.on = on } }
    @Published var ready = Settings.ready { didSet { Settings.ready = ready } }
    let camera = FaceCamera()
    private let wave = Wave()
    private var timeout: Timer?, latest: Judge?, asking = false, number = 0  // which scan is being taken, from 0
    var isSetUp: Bool { !scans.isEmpty }

    func refresh() {
        hasCamera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        canType = AXIsProcessTrusted()
    }

    func load() {
        scans = Vault.load()?.scans ?? []
        isOld = scans.isEmpty && Vault.exists
    }

    /// Adds a scan, or takes one again. Always asks for the login password first, so nobody else can add a face.
    func take(_ number: Int) { (self.number, phase, message) = (number, .password, "") }

    func allowCamera() {
        // macOS asks once. After a "no" it can only be changed in System Preferences.
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async { self.refresh() } }
        } else { openPrivacy("Privacy_Camera") }
    }

    func allowTyping() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        openPrivacy("Privacy_Accessibility")
    }

    private func openPrivacy(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    func checkPassword() {
        let typed = password
        (phase, message) = (.checking, "")
        DispatchQueue.global().async {
            let right = passwordIsRight(typed)
            DispatchQueue.main.async {
                guard self.phase == .checking else { return }
                if right { self.scan(typed) } else { (self.phase, self.password, self.message) = (.password, "", "That is not this Mac's login password.") }
            }
        }
    }

    private func scan(_ typed: String) {
        var scan = Enrolment()  // belongs to the camera's queue
        phase = .face(0)
        begin(for: 60, whenOver: { self.finish("I could not see three blinks. Try again with more light, closer to the camera or without glasses.") }) { reader, image, _ in
            let reading = reader.read(image) { _ in scan.wantsPrint }
            if let reading = reading { scan.add(reading) }
            if scan.misfit { reader.forget() }
            let now = scan
            DispatchQueue.main.async { self.scanned(now, sawFace: reading != nil, typed) }
        }
    }

    private func scanned(_ scan: Enrolment, sawFace: Bool, _ typed: String) {
        switch phase { case .face, .blinks: break; default: return }  // a late picture
        let hint = sawFace ? "" : "I can't see your face. Move closer or add light."
        if message != hint { message = hint }
        switch scan.step {
        case .face(let share): phase = .face(share)
        case .blinks(let count): if phase != .blinks(count) { phase = .blinks(count) }
        case .done: finish(keep(Scan(print: scan.print, closedBelow: scan.closedBelow, date: Date()), typed))
        }
    }

    /// Saves the new scan next to the others. Returns what to tell the owner.
    private func keep(_ new: Scan, _ typed: String) -> String {
        var owner = Vault.load() ?? Owner(password: typed, scans: [])
        guard let apart = owner.add(new, at: number) else {
            note("scan \(number + 1) not saved: too different from the first one")
            return "This scan was too different from your first one, so I did not save it. Usually it is too dark, and a scan in the dark could let other people in. Please try again with a little more light."
        }
        owner.password = typed
        let saved = Vault.save(owner)
        load()
        note(saved ? String(format: "scan %d saved, %.2f from the first one, %d in all", number + 1, apart, scans.count) : "could not save to the Keychain")
        return saved ? "Scan \(number + 1) is saved. Try it below, then lock your Mac and look at it." : "I could not save this in your Keychain. Please try again."
    }

    func tryIt() {
        guard let owner = Vault.load() else { (scans, message) = ([], "Please scan your face first."); return }
        var judge = Judge(owner: owner, limit: Settings.limit)  // belongs to the camera's queue
        (phase, message, latest) = (.trying, "", judge)
        begin(for: 10, whenOver: {
            let reason = self.latest?.reason ?? ""
            note("tried it: \(reason) (\(self.latest?.numbers ?? ""))")
            self.wave.set(.sorry(reason))
            self.finish(reason + ".", waveFor: 1.8)
        }) { reader, image, time in
            let seen = judge.look(at: image, with: reader, time), now = judge
            DispatchQueue.main.async { self.tried(seen, now) }
        }
        if phase == .trying { wave.show() }
    }

    private func tried(_ seen: Judge.Phase, _ judge: Judge) {
        guard phase == .trying else { return }  // a late picture
        latest = judge
        if seen == .blink { wave.set(.blink) }
        guard seen == .owner else { return }
        note("tried it: recognised (\(judge.numbers))")
        wave.set(.welcome)
        finish("That's you. At the lock screen, this would have unlocked your Mac.", waveFor: 1)
    }

    /// After an update: macOS asks for the login password once, and the saved face moves to this version.
    func takeOver() {
        guard !asking else { return }
        asking = true
        message = "macOS is asking for your login password. Type it there and click Always Allow."
        DispatchQueue.global().async {
            let moved = Vault.takeOver()
            DispatchQueue.main.async {
                self.asking = false
                if moved { self.load() } else { self.isOld = false }
                self.message = moved ? "Ready again, with the scans you saved before." : "macOS did not allow it. Please click Add and scan your face again."
                note(moved ? "the saved face moved to this version" : "the saved face could not be moved to this version")
            }
        }
    }

    func deleteAll() {
        Vault.delete()
        (scans, message) = ([], "Your face and password are deleted from this Mac.")
    }

    private func begin(for seconds: Double, whenOver: @escaping () -> Void, _ onPicture: @escaping (FaceReader, CVPixelBuffer, Double) -> Void) {
        guard camera.start(preview: true, onPicture) else { finish("The camera is not available."); return }
        timeout = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in whenOver() }
    }

    /// Back to the first page: camera off, typed password forgotten.
    func finish(_ text: String, waveFor seconds: Double = 0) {
        timeout?.invalidate()
        camera.stop()
        if phase == .trying { wave.hide(after: seconds) }
        (phase, password, message) = (.home, "", text)
    }
}

struct Row: View {
    let done: Bool, title: String, detail: String, button: String?, action: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.title3)
                .foregroundColor(done ? .green : .secondary).accessibilityLabel(done ? "Done" : "Not done yet")
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundColor(.secondary)
            }
            Spacer()
            if let button = button { Button(button, action: action).accessibilityLabel("\(button): \(title)") }
        }
    }
}

struct Preview: NSViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer?
    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        layer?.videoGravity = .resizeAspectFill
        layer?.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))  // like a mirror
        view.layer = layer
        view.wantsLayer = true
        return view
    }
    func updateNSView(_: NSView, context _: Context) {}
}

struct SetupView: View {
    @ObservedObject var model: Model
    private let everySecond = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.phase {
            case .home: home
            case .password, .checking: password
            case .face(let share):
                cameraPage("Look at the camera and slowly turn your head a little each way.")
                ProgressView(value: share).accessibilityLabel("Face scan")
            case .blinks(let count): cameraPage("Now blink slowly, 3 times. Seen so far: \(count)")
            case .trying: cameraPage("Look at the camera and blink.")
            }
            if !model.message.isEmpty { Text(model.message).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(24).frame(width: 440)
        .onAppear { model.refresh() }
        .onReceive(everySecond) { _ in model.refresh() }
    }

    @ViewBuilder private var home: some View {
        let complete = model.hasCamera && model.canType && model.isSetUp
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
            Text("Unlock this Mac by looking at it and blinking. Touch ID and your password keep working.").fixedSize(horizontal: false, vertical: true)
        }
        Row(done: model.hasCamera, title: "Camera", detail: "To see your face", button: model.hasCamera ? nil : "Allow", action: model.allowCamera)
        Row(done: model.canType, title: "Accessibility", detail: "To type your password at the lock screen", button: model.canType ? nil : "Allow", action: model.allowTyping)
        ForEach(0..<Owner.mostScans, id: \.self, content: scan)
        Divider()
        Toggle("Unlock with my face", isOn: $model.on).disabled(!complete)
        VStack(alignment: .leading, spacing: 1) {
            Toggle("Keep the camera ready for \(Int(Settings.wait)) seconds after locking", isOn: $model.ready).disabled(!complete || !model.on)
            Text("Faster if you come right back. Later, a touch starts it.").font(.callout).foregroundColor(.secondary).padding(.leading, 20)
        }
        HStack {
            Button("Try it", action: model.tryIt).disabled(!model.hasCamera || !model.isSetUp)
            Spacer()
            Button("Delete my face and password", role: .destructive, action: model.deleteAll).disabled(!model.isSetUp)
        }
    }

    private func scan(_ i: Int) -> some View {
        let saved = i < model.scans.count, old = model.isOld && i == 0, next = i == model.scans.count && !model.isOld
        let hint = ["Take this one in good light", "For example in dim light", "For example with glasses"][i]
        let detail = saved ? model.scans[i].date.map { "Saved " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "Saved" : old ? "Saved by the version before this one" : hint
        return Row(done: saved, title: "Face scan \(i + 1)", detail: detail, button: old ? "Allow" : !model.hasCamera ? nil : saved ? "Scan again" : next ? "Add" : nil) {
            if old { model.takeOver() } else { model.take(i) }
        }
    }

    @ViewBuilder private var password: some View {
        Text(model.isSetUp ? "Type this Mac's login password, so that nobody else can add a face." : "Type this Mac's login password. It is saved in your Keychain, where only Blink can read it.").fixedSize(horizontal: false, vertical: true)
        SecureField("Login password", text: $model.password).onSubmit(model.checkPassword).disabled(model.phase == .checking)
        HStack {
            Button("Cancel") { model.finish("") }.keyboardShortcut(.cancelAction)
            Spacer()
            Button("Next", action: model.checkPassword).keyboardShortcut(.defaultAction).disabled(model.password.isEmpty || model.phase == .checking)
        }
    }

    @ViewBuilder private func cameraPage(_ instruction: String) -> some View {
        Text(instruction).font(.headline).fixedSize(horizontal: false, vertical: true)
        Preview(layer: model.camera.preview).frame(height: 220).cornerRadius(10).accessibilityLabel("Camera picture")
        Button("Cancel") { model.finish("") }.keyboardShortcut(.cancelAction)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let watcher = Watcher(), model = Model()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_: Notification) {
        watcher.onLock = { [model] in if model.phase != .home { model.finish("") } }
        watcher.onOldPassword = { [weak self] in
            self?.show()
            self?.model.message = "Your login password has changed. Please set up your face and password again."
        }
        watcher.start()
        if Vault.exists, Vault.load() == nil {
            show()
            model.message = "Click every Allow you see above, and type your login password when macOS asks. Your scans stay."
        } else if !CommandLine.arguments.contains("--background") { show() }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool { show(); return false }
    func windowWillClose(_: Notification) { model.finish("") }

    private func show() {
        model.load()
        if window == nil {
            let new = NSWindow(contentViewController: NSHostingController(rootView: SetupView(model: model)))
            new.title = "Blink"
            new.styleMask = [.titled, .closable]
            new.isReleasedWhenClosed = false
            new.delegate = self
            new.center()
            window = new
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

func check() {
    func expect(_ holds: Bool, _ rule: String) {
        if !holds { print("BROKEN: \(rule)"); exit(1) }
    }
    /// A face at distance `d` from the owner's.
    func face(_ d: Double, _ openness: Double = 0.3, x: Double = 0.3) -> FaceReading {
        let along = 1 - d, across = (1 - along * along).squareRoot()
        return FaceReading(print: [Float(along), Float(d > 0.5 ? -across : across)], openness: openness, box: CGRect(x: x, y: 0.3, width: 0.3, height: 0.5))
    }
    /// Like the camera: 30 pictures a second, and the face is described only when the judge asks.
    let one = Scan(print: [1, 0], closedBelow: 0.2, date: nil), dimmer = Scan(print: face(0.3).print!, closedBelow: 0.12, date: nil)
    func passes(_ pictures: [FaceReading], every step: Double = 1.0 / 30, scans: [Scan]? = nil) -> Bool {
        var judge = Judge(owner: Owner(password: "", scans: scans ?? [one]), limit: 0.25)
        for (i, var picture) in pictures.enumerated() {
            if !judge.wantsPrint(picture.openness) { picture.print = nil }
            if judge.add(picture, at: Double(i) * step) == .owner { return true }
        }
        return false
    }
    func many(_ n: Int, _ r: FaceReading) -> [FaceReading] { Array(repeating: r, count: n) }
    let open = many(10, face(0.1)), shut = many(4, face(0.15, 0.1)), other = many(10, face(0.6)), otherShut = many(4, face(0.6, 0.1))
    expect(passes(open + shut + open), "the owner, with a blink, must get in")
    expect(passes(open + many(2, face(0.15, 0.1)) + open), "a quick blink of two pictures is enough")
    expect(passes(other + open + shut + open), "the owner, after someone else walked past")
    expect(!passes(many(300, face(0.1))), "a photo that never blinks")
    expect(!passes(open + many(1, face(0.15, 0.1)) + open), "a flicker of one picture is not a blink")
    let away = (0..<20).map { face(0.1, 0.3 - 0.0075 * Double($0)) }  // eyes look narrower and narrower, down to half
    expect(!passes(open + away + away.reversed() + open), "a photo tilted away and back is not a blink")
    expect(!passes(many(150, face(0.15, 0.1)) + open), "asleep, eyes closed")
    expect(!passes(open + many(60, face(0.15, 0.1)) + open), "eyes closed for 2 seconds is not a blink")
    expect(!passes(other + otherShut + other), "someone else, blinking")
    expect(!passes(open + otherShut + open), "someone else blinking between two views of the owner's photo")
    expect(!passes(open + many(4, face(0.6)) + otherShut + many(4, face(0.6)) + open), "someone else taking over between two checks")
    expect(!passes(open + many(4, face(0.15, 0.1, x: 0)) + open), "the face jumped to another place during the blink")
    expect(!passes(open + shut + open, every: 0.5), "too few pictures to follow one face")
    expect(distance([1, 0], [1, 0, 0]) == 2, "faces that cannot be compared never match")
    let dimOpen = many(10, face(0.45)), dimShut = many(4, face(0.45, 0.08))  // 0.45 from the first scan, but close to the dimmer one
    expect(!passes(dimOpen + dimShut + dimOpen), "in dim light, one scan is not enough")
    expect(passes(dimOpen + dimShut + dimOpen, scans: [one, dimmer]), "in dim light, the owner gets in with a scan for it")
    expect(passes(open + shut + open, scans: [dimmer, one]), "with more scans, the closest one counts, also for how closed eyes look")
    expect(!passes(dimOpen + many(4, face(0.45, 0.15)) + dimOpen, scans: [one, dimmer]), "eyes that are not closed for the scan that fits")
    expect(!passes(other + otherShut + other, scans: [one, dimmer, dimmer]), "someone else, with three scans saved")
    let before = Data(#"{"password":"p","print":[1,0],"closedBelow":0.2}"#.utf8), kept = try? JSONDecoder().decode(Owner.self, from: before)
    expect(kept?.password == "p" && kept?.scans.count == 1 && kept?.scans[0].print == [1, 0] && kept?.scans[0].closedBelow == 0.2, "the scan of an older version is read")
    var owner = Owner(password: "p", scans: [one])
    expect(owner.add(Scan(print: face(0.4).print!, closedBelow: 0.2, date: nil), at: 1) == nil && owner.scans.count == 1, "a scan that is too different, as in the dark, is refused")
    expect(owner.add(dimmer, at: 1) != nil && owner.add(one, at: 2) != nil && owner.scans.count == 3, "three scans can be saved")
    expect(owner.add(Scan(print: face(0.6).print!, closedBelow: 0.2, date: nil), at: 2) == nil && owner.scans[2].print == [1, 0], "a refused scan leaves the old one as it was")
    expect(owner.add(dimmer, at: 2) != nil && owner.scans.count == 3 && owner.scans[2].print == dimmer.print, "a scan can be taken again")
    let copy = (try? JSONEncoder().encode(owner)).flatMap { try? JSONDecoder().decode(Owner.self, from: $0) }
    expect(copy?.scans.map(\.print) == owner.scans.map(\.print) && copy?.password == "p", "three scans are saved and read back")
    /// When a look would start. Here the screen goes off 2.5 s after locking; `touches` are seconds after locking.
    func looks(_ touches: [Double]) -> [Double] {
        var touch = Touch(), started: [Double] = []
        for t in stride(from: 0.0, to: 30, by: 0.25) {
            let last = ([0] + touches).filter { $0 <= t }.max()!
            if touch.isNew(untouchedFor: t - last, dark: t > 2.5) { started.append(t) }
        }
        return started
    }
    expect(looks([]).isEmpty, "locked and left alone: do not look")
    expect(looks([0.5, 1, 1.5]).isEmpty, "a hand still moving after locking is not a touch")
    expect(looks([2.25, 2.75]).isEmpty, "a hand still moving when the screen goes off is not a touch")
    expect(looks([10]) == [10], "a touch in the dark starts a look at once")
    expect(looks([5, 20]) == [5, 20], "each new touch starts a new look")
    var scan = Enrolment()
    func show(_ pictures: [FaceReading]) { for var r in pictures { if !scan.wantsPrint { r.print = nil }; scan.add(r) } }
    show(many(10, face(0.6)) + many(Enrolment.pictures + 1, face(0.1)))  // the first of these restarts the scan
    expect(scan.step == .blinks(0) && distance(scan.print, face(0.1).print!) < 0.01, "someone else at the start is dropped from the scan")
    show(shut + open + shut + open + shut + open)
    expect(scan.step == .done && scan.closedBelow > 0.15 && scan.closedBelow < 0.25, "three blinks finish the scan")
    for kind in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_32BGRA] {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kind, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        CVPixelBufferLockBaseAddress(made!, [])
        let mixed = kind == kCVPixelFormatType_422YpCbCr8, planar = CVPixelBufferGetPlaneCount(made!) > 0  // 51 is a fifth of full brightness
        let bytes = (planar ? CVPixelBufferGetBaseAddressOfPlane(made!, 0) : CVPixelBufferGetBaseAddress(made!))!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<64 * (planar ? CVPixelBufferGetBytesPerRowOfPlane(made!, 0) : CVPixelBufferGetBytesPerRow(made!)) { bytes[i] = planar || kind == kCVPixelFormatType_32BGRA || (i % 2 == 1) == mixed ? 51 : 200 }
        let same = plain(made!)
        expect(same.map { CVPixelBufferGetIOSurface($0) == nil && abs(brightness($0) - 0.2) < 0.001 } == true, "Vision gets the same picture, out of reach of the graphics chip")
        CVPixelBufferUnlockBaseAddress(made!, [])
        expect(abs(brightness(made!) - 0.2) < 0.001, "the brightness of a picture, in every format a camera may use")
    }
    expect(isLocked() || !typeAtLockScreen("test", clearFirst: false), "nothing is typed unless the screen is locked")
    expect(FaceReader.works, "this macOS has no face matching")
    print("all rules hold")
}

/// The camera must be off within half a second of stop(). It once stayed on, because "off" was queued behind the pictures.
/// Also shows how long the first picture takes from cold, and when the camera is kept ready.
func cameraCheck() {
    let camera = FaceCamera(), guardian = NSLock()
    for ready in [false, true] {
        var count = 0, first: Date?
        if ready { camera.on(); RunLoop.main.run(until: Date() + 3) }
        let began = Date(), on = camera.start(preview: !ready) { reader, image, _ in
            _ = reader.read(image) { _ in true }  // the slowest case
            guardian.lock(); count += 1; first = first ?? Date(); guardian.unlock()
        }
        guard on else { note("camera check: no camera, or no permission"); return }
        RunLoop.main.run(until: Date() + 3.5)
        camera.stop()
        let asked = Date()
        while camera.isOn, asked.timeIntervalSinceNow > -10 { RunLoop.main.run(until: Date() + 0.02) }
        let took = -asked.timeIntervalSinceNow
        guardian.lock()
        note(String(format: "camera check, %@: first picture read after %.2f s, then %.0f a second, off after %.2f s: %@", ready ? "kept ready" : "from cold",
                    first?.timeIntervalSince(began) ?? -1, first.map { Double(count) / asked.timeIntervalSince($0) } ?? 0, took, took < 0.5 && count > 0 ? "ok" : "BROKEN"))
        guardian.unlock()
    }
}

if CommandLine.arguments.contains("--check") { check(); exit(0) }
if CommandLine.arguments.contains("--camera-check") { cameraCheck(); exit(0) }
SecKeychainSetUserInteractionAllowed(false)  // fail quietly instead of asking for a password over the lock screen
let app = NSApplication.shared, delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
