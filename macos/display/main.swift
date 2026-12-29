// The lock screen's own displays, drawn as grids of small lights:
//   the battery, under the clock
//   the wave and the blink sign under the camera, while Blink looks for its owner. Blink only says what to show.
// App windows normally sit under the lock screen. These go in a window-server space above it, using private SkyLight
// calls. Recheck after a macOS upgrade.
//   blink-display                  run (the LaunchAgent does this)
//   blink-display --check OUT.png  test the rules, print the current reading, save a picture of every state
// Build and restart: ../build.sh display
import AppKit
import IOKit.ps

// MARK: - Lights

typealias Tint = SIMD3<Double>

/// Colours from left to right. Both displays use the same three sets.
enum Tints {
    static let calm = [Tint(0.16, 0.92, 1.00), Tint(0.36, 0.64, 1.00), Tint(0.82, 0.48, 1.00)]
    static let good = [Tint(0.18, 1.00, 0.52), Tint(0.12, 0.96, 0.74), Tint(0.16, 0.84, 1.00)]
    static let bad = [Tint(1.00, 0.76, 0.18), Tint(1.00, 0.48, 0.18), Tint(1.00, 0.24, 0.34)]
    static let text = Array(repeating: Tint(0.86, 0.96, 1.00), count: 3)
}

/// 5 by 7 lights for each character: the character, then five columns from left to right with the top light in the lowest bit.
let font: [Character: [UInt8]] = {
    let table = """
    03E5149453E 100427F4000 24261514946 32141454B31 41814127F10 52745454539 63C4A494930 70171090503 83649494936 9064949291E
    A7E1111117E B7F49494936 C3E41414122 D7F4141221C E7F49494941 F7F09090901 G3E4149497A H7F0808087F I00417F4100 J2040413F01
    K7F08142241 L7F40404040 M7F020C027F N7F0408107F O3E4141413E P7F09090906 Q3E4151215E R7F09192946 S4649494931 T01017F0101
    U3F4040403F V1F2040201F W3F4038403F X6314081463 Y0708700807 Z6151494543 %2313086462 ⚡086C3E1B08 '0005030000 .0060600000
    """
    return Dictionary(uniqueKeysWithValues: table.split(whereSeparator: \.isWhitespace).map { entry in
        let digits = Array(entry.dropFirst())
        return (entry.first!, stride(from: 0, to: 10, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    })
}()

/// A grid of round lights. They light up fast and fade slowly, so whatever moves leaves a short trail.
struct Lights {
    let columns: Int, rows: Int, pitch: CGFloat
    private var wanted: [Double]
    private(set) var shown: [Double]

    init(columns: Int, rows: Int, pitch: CGFloat) {
        (self.columns, self.rows, self.pitch) = (columns, rows, pitch)
        wanted = Array(repeating: 0, count: columns * rows)
        shown = wanted
    }

    mutating func light(_ x: Int, _ y: Int, _ brightness: Double) {
        guard (0..<columns).contains(x), (0..<rows).contains(y) else { return }
        wanted[y * columns + x] = max(wanted[y * columns + x], min(brightness, 1))
    }

    mutating func write(_ text: String, x: Int, _ brightness: Double = 1) {
        for (i, character) in text.enumerated() {
            for (dx, column) in (font[character] ?? []).enumerated() {
                for y in 0..<7 where column >> y & 1 == 1 { light(x + i * 6 + dx, y, brightness) }
            }
        }
    }
    static func width(_ text: String) -> Int { max(0, text.count * 6 - 1) }

    /// The same grid with every light just visible, to paint once behind the moving ones.
    var unlit: Lights {
        var all = self
        all.shown = all.shown.map { _ in 0.1 }
        return all
    }

    /// Moves every light towards what was asked for since the last step.
    mutating func step(_ dt: Double) {
        let rise = 1 - exp(-dt / 0.02), fall = 1 - exp(-dt / 0.09)
        for i in shown.indices {
            shown[i] += (wanted[i] - shown[i]) * (wanted[i] > shown[i] ? rise : fall)
            wanted[i] = 0
        }
    }

    /// `corner` is the top-left one. Only big lights have a glow around them.
    func draw(in c: CGContext, corner: CGPoint, tints: [Tint], glow: Bool = false) {
        for y in 0..<rows {
            for x in 0..<columns {
                let b = shown[y * columns + x]
                guard b > 0.02 else { continue }
                let along = Double(x) / Double(columns - 1) * 2, left = min(Int(along), 1)
                let tint = tints[left] + (tints[left + 1] - tints[left]) * (along - Double(left))
                func dot(_ size: CGFloat, _ t: Tint, _ alpha: Double) {
                    c.setFillColor(red: t.x, green: t.y, blue: t.z, alpha: alpha)
                    c.fillEllipse(in: CGRect(x: corner.x + (CGFloat(x) + 0.5) * pitch - size / 2, y: corner.y - (CGFloat(y) + 0.5) * pitch - size / 2, width: size, height: size))
                }
                if b > 0.35, glow { dot(pitch * 2.6, tint, 0.07 * b); dot(pitch * 1.6, tint, 0.13 * b) }  // the glow around a bright light
                dot(pitch * (0.46 + 0.3 * CGFloat(b)), tint + (Tint(1, 1, 1) - tint) * (0.62 * b * b * b), b)
            }
        }
    }
}

/// A black panel of lights in a window of its own, redrawn many times a second while it runs.
class Display: NSObject, CALayerDelegate {
    let panel: NSPanel, body = CALayer(), size: CGSize
    private let lights = CALayer(), behind = CALayer(), rate: Double
    private var timer: Timer?, last = 0.0, awake: NSObjectProtocol?
    private(set) var clock = 0.0
    private var ranAt = 0.0, frames = 0, longest = 0.0
    /// How smoothly it has moved since it started running, for the log.
    var smoothness: String { String(format: "%.1f s, %.0f frames a second, longest wait %.0f ms", clock - ranAt, Double(frames) / max(clock - ranAt, 0.1), longest * 1000) }
    /// macOS setting "Reduce motion": the displays then change, but do not move.
    var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(size: CGSize, margin: CGFloat, rate: Double) {
        (self.size, self.rate) = (size, rate)
        let whole = CGRect(x: 0, y: 0, width: size.width + 2 * margin, height: size.height + margin)
        panel = NSPanel(contentRect: whole, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        let view = NSView(frame: whole), root = CALayer()
        view.layer = root
        view.wantsLayer = true
        panel.contentView = view
        body.frame = CGRect(x: margin, y: margin, width: size.width, height: size.height)
        body.backgroundColor = .black
        body.cornerRadius = 20
        body.cornerCurve = .continuous
        root.addSublayer(body)
        for layer in [behind, lights] {
            layer.frame = body.bounds
            layer.contentsScale = 2
            layer.delegate = self
            body.addSublayer(layer)
        }
        behind.setNeedsDisplay()
    }

    /// Works out the lights for this moment. `draw` then paints them.
    func compose(_ now: Double) {}
    func step(_ dt: Double) {}
    func paint(in c: CGContext) {}
    func paintBehind(in c: CGContext) {}

    func advance(_ dt: Double) {
        clock += dt
        compose(clock)
        step(dt)
        lights.setNeedsDisplay()
    }
    func draw(_ layer: CALayer, in c: CGContext) { if layer === lights { paint(in: c) } else { paintBehind(in: c) } }
    func action(for _: CALayer, forKey _: String) -> CAAction? { NSNull() }  // no cross-fade between frames

    func run() {
        guard timer == nil else { return }
        (last, ranAt, frames, longest) = (CACurrentMediaTime(), clock, 0, 0)
        let new = Timer(timeInterval: 1 / rate, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let now = CACurrentMediaTime(), gap = now - self.last
            (self.last, self.frames) = (now, self.frames + 1)
            if self.clock - self.ranAt > 0.3 { self.longest = max(self.longest, gap) }  // not while the window is still being set up
            self.advance(min(gap, 0.1))
        }
        new.tolerance = 0
        RunLoop.main.add(new, forMode: .common)
        timer = new
        // Without this, macOS may slow the timer down, because it thinks that nobody sees this program.
        awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "moving picture")
    }
    func pause() {
        timer?.invalidate()
        timer = nil
        if let awake = awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
    }
}

/// 0 below `a`, 1 above `b`, smooth in between.
func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t) }
/// Easing: starts fast and lands softly.
func ease(_ t: Double) -> Double { let x = min(max(t, 0), 1); return 1 - pow(1 - x, 3) }

// MARK: - The battery

struct Battery: Equatable { var percent: Int, status: String, charging: Bool, stuck: Bool }

func parse(_ d: [String: Any]) -> Battery {
    let charging = d[kIOPSIsChargingKey] as? Bool ?? false, plugged = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
    let full = d[kIOPSIsChargedKey] as? Bool == true, cap = d[kIOPSMaxCapacityKey] as? Int ?? 100
    func time(_ key: String, _ suffix: String) -> String? {
        guard let m = d[key] as? Int, m > 0 else { return nil }  // -1 while macOS is still estimating
        return (m < 60 ? "\(m)M" : "\(m / 60)H \(m % 60)M") + suffix
    }
    let status: String
    if charging { status = "⚡ " + (time(kIOPSTimeToFullChargeKey, " TO FULL") ?? "CHARGING") }
    else if !plugged { status = time(kIOPSTimeToEmptyKey, " LEFT") ?? "ON BATTERY" }
    else { status = full ? "FULLY CHARGED" : "NOT CHARGING" }
    let percent = cap > 0 ? (d[kIOPSCurrentCapacityKey] as? Int ?? 0) * 100 / cap : 0
    return Battery(percent: min(100, percent), status: status, charging: charging, stuck: plugged && !charging && !full)
}

func readBattery() -> Battery? {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
    return sources
        .compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        .first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
        .map(parse)
}

/// The percentage, and a wave that is alive as far as the battery is full.
final class BatteryDisplay: Display {
    private var grid = Lights(columns: 47, rows: 7, pitch: 4), line = Lights(columns: 125, rows: 7, pitch: 1.5)
    var battery = Battery(percent: 0, status: "", charging: false, stuck: false) {
        didSet { panel.contentView?.setAccessibilityLabel("Battery \(battery.percent) percent, \(battery.status.replacingOccurrences(of: "⚡ ", with: "").lowercased())") }
    }
    private var began = 0.0
    /// The columns of the wave. It starts right after the number.
    var gauge: Range<Int> { Lights.width("\(battery.percent)") + 8..<47 }
    private var tints: [Tint] { battery.charging || battery.status == "FULLY CHARGED" ? Tints.good : battery.stuck || battery.percent <= 20 ? Tints.bad : Tints.calm }

    init() {
        super.init(size: CGSize(width: 216, height: 77), margin: 0, rate: 30)
        panel.contentView?.setAccessibilityElement(true)
        panel.contentView?.setAccessibilityRole(.staticText)
    }

    /// How many columns of the wave are alive.
    var litColumns: Int { gauge.filter { x in (0..<7).contains { grid.shown[$0 * grid.columns + x] > ($0 == 3 ? 0.3 : 0.1) } }.count }

    /// Counts up from zero again, for when the screen comes on.
    func restart() { began = clock }

    override func compose(_ now: Double) {
        let grown = still ? 1 : ease((now - began) / 0.8), level = Double(battery.percent) / 100 * grown
        let number = "\(Int((level * 100).rounded()))", end = Lights.width("\(battery.percent)")
        grid.write(number, x: end - Lights.width(number))
        grid.write("%", x: end + 1, 0.42)
        line.write(battery.status, x: 0, 0.9)

        let time = still ? 0 : now, speed = battery.charging ? 1.1 : battery.stuck ? 0 : 0.35, count = Double(gauge.count)
        let spark = battery.charging && !still ? (now / 1.4).truncatingRemainder(dividingBy: 1) * (level * count + 8) - 4 : -99  // the charge coming in
        for column in gauge {
            let x = Double(column - gauge.lowerBound), filled: Double = min(max(level * count - x, 0), 1)
            let turn: Double = 2 * .pi * (x / 11 - time * speed), tall: Double = 2.7 + 0.5 * sin(x * 0.5 + time * 1.3)
            let height: Double = abs(tall * sin(turn)), near: Double = exp(-pow((x - spark) / 1.8, 2))
            for y in 0..<7 {
                let from = abs(Double(y) - 3), edge: Double = pow(max(1 - abs(from - height), 0), 0.6), inside: Double = from < height ? 0.42 : 0
                grid.light(column, y, filled * max(edge * 0.9, inside, near * (from < height + 0.5 ? 1 : 0)) + (y == 3 ? 0.14 : 0))
            }
        }
    }
    override func step(_ dt: Double) { grid.step(dt); line.step(dt) }
    override func paint(in c: CGContext) {
        grid.draw(in: c, corner: CGPoint(x: 14, y: size.height - 14), tints: tints, glow: true)
        line.draw(in: c, corner: CGPoint(x: 14, y: size.height - 52.5), tints: Tints.text)
    }
    override func paintBehind(in c: CGContext) { grid.unlit.draw(in: c, corner: CGPoint(x: 14, y: size.height - 14), tints: Tints.text) }
}

// MARK: - The wave under the camera

final class WaveDisplay: Display {
    enum Mood: String, CaseIterable { case looking, blink, welcome, sorry }
    private var grid = Lights(columns: 49, rows: 11, pitch: 4), line = Lights(columns: 131, rows: 7, pitch: 1.5)
    private(set) var mood: Mood?
    private var text = "", began = 0.0, tints = Tints.calm

    init() {
        super.init(size: CGSize(width: 236, height: 92), margin: 20, rate: 60)
        body.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]  // flush with the top edge, as if it grew out of the camera
    }

    func set(_ new: Mood, _ words: String) {
        guard new != mood || words != text else { return }
        if mood == nil { (grid, line, tints) = (Lights(columns: 49, rows: 11, pitch: 4), Lights(columns: 131, rows: 7, pitch: 1.5), Tints.calm) }
        (mood, text, began) = (new, words.uppercased(), clock)
    }
    func clear() { mood = nil }

    override func compose(_ now: Double) {
        guard let mood = mood else { return }
        let t = now - began, time = still ? 0.4 : now, middle = 5.0, center = 24.0
        /// Lights one column between two heights over the middle row: bright edges and a glow between them.
        func band(_ x: Int, _ a: Double, _ b: Double, edge: Double, inside: Double) {
            for y in 0..<11 {
                let height = middle - Double(y), near: Double = pow(max(1 - abs(height - a), 1 - abs(height - b), 0), 0.6)
                grid.light(x, y, max(near * edge, height < max(a, b) && height > min(a, b) ? inside : 0))
            }
        }
        for x in 0..<49 {
            let u = Double(x) / 48, hill = pow(sin(.pi * u), 0.8)
            switch mood {
            case .looking:  // two waves that wind around each other, and a bright spot that sweeps along them
                let grown: Double = still ? 1 : ease(t / 0.5), breath: Double = 0.74 + 0.26 * sin(time * 2.1 + u * 4)
                let tall: Double = 4.9 * hill * grown * breath, turn: Double = 2 * .pi * (1.75 * u - 0.9 * time)
                let sweep: Double = 0.5 - 0.5 * cos(time * 2.7), spot: Double = exp(-pow((u - sweep) * 8, 2))
                band(x, tall * sin(turn), tall * sin(turn + .pi + 0.45 * sin(time)), edge: 0.8 + 0.2 * spot, inside: 0.13 + 0.45 * spot)
            case .blink:  // two blocks of light that open and shut, like a robot blinking
                let beat: Double = t.truncatingRemainder(dividingBy: 1.5), dip: Double = min(smooth(0.65, 0.75, beat), 1 - smooth(0.83, 1.0, beat))
                let shut: Double = still ? 0 : max(1 - smooth(0.05, 0.25, t), dip)  // they start shut, where the wave was
                let tall: Double = 4.5 - 4 * shut, wide: Double = 3.5 + 1 * shut, round: Double = min(2.4, tall)
                let side: Double = abs(abs(Double(x) - center) - 8)
                for y in 0..<11 {
                    let up: Double = abs(Double(y) - middle), corner: Double = hypot(max(side - wide + round, 0), max(up - tall + round, 0)) - round
                    grid.light(x, y, min(max(0.5 - corner, 0), 1))
                }
            case .welcome:  // a tick, drawn from left to right, and a ring that runs outwards
                let ink = still ? 1 : ease(t / 0.4), corners = [CGPoint(x: 17, y: 5.4), CGPoint(x: 21.5, y: 9.4), CGPoint(x: 31, y: 0.6)]
                for y in 0..<11 {
                    var near = 9.0
                    for (a, b, from, share) in [(corners[0], corners[1], 0.0, 0.32), (corners[1], corners[2], 0.32, 0.68)] where ink > from {
                        let end = min(1, (ink - from) / share), v = CGPoint(x: b.x - a.x, y: b.y - a.y)
                        let s = min(max((Double(x) - a.x) * v.x + (Double(y) - a.y) * v.y, 0) / (v.x * v.x + v.y * v.y), end)
                        near = min(near, hypot(Double(x) - a.x - s * v.x, Double(y) - a.y - s * v.y))
                    }
                    let far: Double = hypot(Double(x) - center, (Double(y) - middle) * 1.6)
                    let ring: Double = still ? 0 : exp(-pow((far - t * 55) / 2.2, 2)) * max(0, 1 - t / 0.6)
                    grid.light(x, y, max(min(1, 1.55 - near), ring * 0.8))
                }
            case .sorry:  // the signal breaks up and goes flat
                let tick: Double = still ? 0 : (now * 24).rounded(.down)
                let noise: Double = sin(Double(x) * 12.99 + tick * 78.23) * 43758.5453
                let jump: Double = (noise - noise.rounded(.down) - 0.5) * 9 * hill * exp(-t / 0.3)
                band(x, jump, -jump * 0.6, edge: 0.95, inside: 0.3)
                grid.light(x, 5, 0.55 + 0.35 * sin(now * 6))
            }
        }
        // New words come out of a jumble of letters.
        let jumble: [Character] = Array("XKZ0H8NW5AE3"), beat = Int(now * 28)
        var words = ""
        for (i, letter) in text.enumerated() {
            let ready: Bool = still || letter == " " || t > 0.1 + 0.022 * Double(i)
            words.append(ready ? letter : jumble[(beat + i * 5) % jumble.count])
        }
        line.write(words, x: (131 - Lights.width(text)) / 2, 0.95)
        let goal = mood == .looking ? Tints.calm : mood == .sorry ? Tints.bad : Tints.good
        for i in 0..<3 { tints[i] += (goal[i] - tints[i]) * 0.16 }
    }
    override func step(_ dt: Double) { grid.step(dt); line.step(dt) }
    override func paint(in c: CGContext) {
        grid.draw(in: c, corner: CGPoint(x: 20, y: size.height - 11), tints: tints, glow: true)
        line.draw(in: c, corner: CGPoint(x: 19.75, y: size.height - 66), tints: Tints.text)
    }
    override func paintBehind(in c: CGContext) { grid.unlit.draw(in: c, corner: CGPoint(x: 20, y: size.height - 11), tints: Tints.text) }
}

// MARK: - Showing them on the lock screen

/// A window-server space above the lock screen. Levels: 300 = lock screen, 400 = notifications shown over it.
final class LockSpace {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Create = @convention(c) (Int32, Int, CFDictionary?) -> UInt64
    private typealias SetLevel = @convention(c) (Int32, UInt64, Int32) -> Void
    private typealias Spaces = @convention(c) (Int32, CFArray) -> Void
    private typealias Destroy = @convention(c) (Int32, UInt64) -> Void
    private typealias Add = @convention(c) (Int32, UInt64, CFArray, Int32) -> Void

    private static let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static func call<T>(_ name: String, as _: T.Type) -> T {
        guard let p = dlsym(lib, name) else {
            FileHandle.standardError.write(Data("blink-display: this macOS has no \(name), cannot draw on the lock screen\n".utf8))
            exit(0)  // a clean exit, so launchd does not keep restarting it
        }
        return unsafeBitCast(p, to: T.self)
    }
    private let cid: Int32, id: UInt64

    init() {
        cid = Self.call("SLSMainConnectionID", as: Connection.self)()
        id = Self.call("SLSSpaceCreate", as: Create.self)(cid, 1, nil)
        Self.call("SLSSpaceSetAbsoluteLevel", as: SetLevel.self)(cid, id, 400)
        Self.call("SLSShowSpaces", as: Spaces.self)(cid, [id] as CFArray)
    }
    func add(_ window: NSWindow) {
        Self.call("SLSSpaceAddWindowsAndRemoveFromSpaces", as: Add.self)(cid, id, [window.windowNumber] as CFArray, 7)
    }
    deinit {
        Self.call("SLSHideSpaces", as: Spaces.self)(cid, [id] as CFArray)
        Self.call("SLSSpaceDestroy", as: Destroy.self)(cid, id)
    }
}

/// Right under the lock screen's clock, which macOS 12 puts 20 points from the right edge and 22 points deep.
func batteryOrigin(_ size: CGSize, on screen: CGRect) -> CGPoint { CGPoint(x: screen.maxX - 20 - size.width, y: screen.maxY - 34 - size.height) }

final class Controller: NSObject, NSApplicationDelegate {
    private let battery = BatteryDisplay(), wave = WaveDisplay()
    private var space: LockSpace?  // exists only while the screen is locked or the wave is up
    private var locked = false, leaving: DispatchWorkItem?

    func applicationDidFinishLaunching(_: Notification) {
        let far = DistributedNotificationCenter.default(), workspace = NSWorkspace.shared.notificationCenter
        for (name, action) in [("com.apple.screenIsLocked", #selector(lock)), ("com.apple.screenIsUnlocked", #selector(unlock)), ("cc.tovex.blink.show", #selector(show(_:)))] {
            far.addObserver(self, selector: action, name: .init(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
        workspace.addObserver(self, selector: #selector(lit), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(dark), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let me = Unmanaged.passUnretained(self).toOpaque()
        let source = IOPSNotificationCreateRunLoopSource({ Unmanaged<Controller>.fromOpaque($0!).takeUnretainedValue().read() }, me).takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        if session?["CGSSessionScreenIsLocked"] as? Bool == true { lock() }
    }

    /// Returns false on a Mac without a battery.
    @discardableResult private func read() -> Bool {
        guard let now = readBattery() else { return false }
        battery.battery = now
        return true
    }

    @objc private func lock() {
        locked = true
        space = space ?? LockSpace()
        place()
        if read() {
            battery.panel.orderFrontRegardless()
            space?.add(battery.panel)
        }
        if CGDisplayIsAsleep(CGMainDisplayID()) == 0 { lit() }
    }
    @objc private func unlock() {
        locked = false
        battery.panel.orderOut(nil)
        battery.pause()
        if wave.mood == nil, leaving == nil { space = nil }
    }
    @objc private func lit() {
        guard locked else { return }
        read()
        battery.restart()
        battery.run()
    }
    @objc private func dark() { battery.pause() }  // nothing moves while the screen is off

    @objc private func place() {
        guard let main = NSScreen.screens.first else { return }
        battery.panel.setFrameOrigin(batteryOrigin(battery.size, on: main.frame))
        let builtIn = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { CGDisplayIsBuiltin($0) != 0 } ?? false }
        let top = (builtIn ?? main).frame
        wave.panel.setFrameOrigin(CGPoint(x: top.midX - wave.panel.frame.width / 2, y: top.maxY - wave.panel.frame.height))
    }

    /// Blink says what to show: "looking", "blink", "welcome" or "sorry" with some words, or "hide" after some seconds.
    @objc private func show(_ message: Notification) {
        let name = message.userInfo?["mood"] as? String ?? "", words = message.userInfo?["text"] as? String ?? ""
        guard let mood = WaveDisplay.Mood(rawValue: name) else { hide(after: message.userInfo?["after"] as? Double ?? 0); return }
        if wave.mood == nil {
            place()
            space = space ?? LockSpace()
            wave.panel.orderFrontRegardless()
            space?.add(wave.panel)
            wave.run()
            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            (slide.fromValue, slide.toValue, slide.stiffness, slide.damping) = (wave.size.height + 6, 0, 240, 25)
            slide.duration = slide.settlingDuration
            wave.body.removeAnimation(forKey: "leave")
            wave.body.add(slide, forKey: "arrive")
        }
        wave.set(mood, words)
        if mood == .sorry, !wave.still {
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            (shake.values, shake.duration) = ([0, -9, 8, -6, 4, 0], 0.45)
            wave.body.add(shake, forKey: "shake")
        }
        hide(after: 15)  // in case Blink stops without saying so; it never looks for longer than 10 seconds
    }

    private func hide(after wait: Double) {
        guard wave.mood != nil else { return }
        leaving?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.wave.clear()
            let leave = CABasicAnimation(keyPath: "transform.translation.y")
            (leave.toValue, leave.duration, leave.fillMode, leave.isRemovedOnCompletion) = (self.wave.size.height + 6, 0.25, .forwards, false)
            leave.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.wave.body.add(leave, forKey: "leave")
            let gone = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.leaving = nil
                guard self.wave.mood == nil else { return }  // back again already
                self.wave.panel.orderOut(nil)
                self.wave.pause()
                if !self.locked { self.space = nil }
                FileHandle.standardError.write(Data("wave: \(self.wave.smoothness)\n".utf8))
            }
            self.leaving = gone
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: gone)
        }
        leaving = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
}

// MARK: - The self-test

func check(_ out: String) throws {
    let ac = kIOPSACPowerValue, off = kIOPSBatteryPowerValue
    let cases: [([String: Any], String)] = [
        ([kIOPSCurrentCapacityKey: 69, kIOPSPowerSourceStateKey: ac, kIOPSIsChargingKey: true, kIOPSTimeToFullChargeKey: 130], "⚡ 2H 10M TO FULL"),
        ([kIOPSCurrentCapacityKey: 46, kIOPSPowerSourceStateKey: ac, kIOPSIsChargingKey: true, kIOPSTimeToFullChargeKey: -1], "⚡ CHARGING"),
        ([kIOPSCurrentCapacityKey: 100, kIOPSPowerSourceStateKey: ac, kIOPSIsChargedKey: true], "FULLY CHARGED"),
        ([kIOPSCurrentCapacityKey: 80, kIOPSPowerSourceStateKey: off, kIOPSTimeToEmptyKey: 215], "3H 35M LEFT"),
        ([kIOPSCurrentCapacityKey: 57, kIOPSPowerSourceStateKey: off, kIOPSTimeToEmptyKey: -1], "ON BATTERY"),
        ([kIOPSCurrentCapacityKey: 22, kIOPSPowerSourceStateKey: ac, kIOPSIsChargingKey: false], "NOT CHARGING"),
        ([kIOPSCurrentCapacityKey: 9, kIOPSPowerSourceStateKey: off, kIOPSTimeToEmptyKey: 18], "18M LEFT"),
    ]
    func expect(_ holds: Bool, _ rule: String) { if !holds { print("BROKEN: \(rule)"); exit(1) } }
    func fits(_ words: String, _ columns: Int) { expect(words.allSatisfy { $0 == " " || font[$0] != nil } && Lights.width(words) <= columns, "\(words) cannot be written in \(columns) columns") }
    for (d, want) in cases { let got = parse(d).status; expect(got == want, "\(got) is not \(want)"); fits(want, 125) }
    fits("⚡ 88H 88M TO FULL", 125)
    let says: [(WaveDisplay.Mood, String, [Double])] = [("looking", "Looking for you"), ("blink", "Blink to unlock"), ("welcome", "Unlocking"), ("sorry", "No face seen"), ("sorry", "Face not recognised"), ("sorry", "No blink seen"), ("sorry", "Password not accepted")]
        .map { (WaveDisplay.Mood(rawValue: $0.0)!, $0.1, $0.0 == "blink" ? [0.12, 0.5, 0.8] : [0.12, 0.3, 1]) }
    for (_, words, _) in says { fits(words.uppercased(), 131) }
    let desk = CGRect(x: 0, y: 0, width: 1792, height: 1120), at = batteryOrigin(CGSize(width: 216, height: 77), on: desk)
    expect(at.x + 216 == 1772 && at.y + 77 < 1120 - 22, "the battery must be under the clock, in line with its right edge")
    let now = readBattery()

    func picture(_ d: Display) -> CGImage {
        let c = CGContext(data: nil, width: Int(d.panel.frame.width * 2), height: Int(d.panel.frame.height * 2), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x: 2, y: 2)
        d.body.sublayers?.forEach { $0.displayIfNeeded() }
        d.panel.contentView!.layer!.render(in: c)
        return c.makeImage()!
    }
    var pictures: [[CGImage]] = [[], [], []]
    for (i, battery) in ([now].compactMap { $0 } + cases.map { parse($0.0) }).enumerated() {
        let display = BatteryDisplay()
        display.battery = battery
        for _ in 0..<50 { display.advance(1.0 / 30) }
        let lit = display.litColumns, want = Double(battery.percent) / 100 * Double(display.gauge.count)
        expect(abs(Double(lit) - want) <= 1, "\(battery.percent)% lights \(lit) columns")
        pictures[i / 3].append(picture(display))
    }
    for (mood, words, times) in says {
        let display = WaveDisplay()
        var row: [CGImage] = []
        if mood != .looking { display.set(.looking, "Looking for you"); for _ in 0..<60 { display.advance(1.0 / 60) } }
        display.set(mood, words)
        for i in 1...61 {
            display.advance(1.0 / 60)
            if times.contains(where: { Int($0 * 60) == i }) { row.append(picture(display)) }
        }
        pictures.append(row)
    }
    let (w, h) = (3 * 580, pictures.map { ($0.first?.height ?? 0) + 24 }.reduce(24, +))
    let sheet = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    sheet.setFillColor(red: 0.30, green: 0.36, blue: 0.47, alpha: 1)
    sheet.fill(CGRect(x: 0, y: 0, width: w, height: h))
    var y = h - 24
    for row in pictures where !row.isEmpty {
        y -= row[0].height
        for (i, image) in row.enumerated() { sheet.draw(image, in: CGRect(x: 14 + i * 574, y: y, width: image.width, height: image.height)) }
        y -= 24
    }
    try NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("all rules hold; now: " + (now.map { "\($0.percent)%, \($0.status)" } ?? "no battery"))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check" {
    try check(CommandLine.arguments[2])
    exit(0)
}
let controller = Controller()
app.delegate = controller
app.run()
