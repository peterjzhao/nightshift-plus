// nightshift-plus: keeps going where Night Shift stops. While Night Shift is on, it takes out
// all blue, then slowly deepens to red-orange and dims the screen, and eases back out
// before Night Shift ends.
//
// How: macOS's own Color Filters (Accessibility > Display > Color Tint), driven through the
// private MediaAccessibility prefs, plus the built-in display's brightness (DisplayServices).
// Both go through Apple's display pipeline, the same one Night Shift uses. (The gamma-table API
// that f.lux uses is broken on M5 Macs running macOS 26, Apple FB22273730, and a screen overlay
// misbehaved here, so neither is used.)
//
// Turning Color Filters off in System Settings counts as "off for tonight". Stopping the helper
// (launchctl bootout) puts the filters and brightness back the way they were.

import AppKit
import CoreGraphics
import Darwin
import Foundation

// MARK: - Files

let agentLabel = "com.user.nightshiftplus"
let supportDir = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/Application Support/NightShiftPlus")
let configURL = supportDir.appendingPathComponent("config.json")
let stateURL = supportDir.appendingPathComponent("state.json")
let reloadNotification = Notification.Name("com.user.nightshiftplus.reload")

func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(type, from: data)
}

func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
    try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: url, options: .atomic)
}

func log(_ message: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    print("\(stamp) \(message)")
    fflush(stdout)
}

// MARK: - Settings (written by the command line, read by the helper)

struct Config: Codable {
    /// Share of green left at the deepest point. 0 is pure red, 100 is just "no blue".
    var greenPercent = 15.0
    /// How much to dim the screen by at the deepest point. 0 turns dimming off.
    var dimPercent = 50.0
    /// Time after Night Shift starts to reach the deepest point.
    var rampInMinutes = 120.0
    /// Time before Night Shift ends over which everything eases back out.
    var rampOutMinutes = 60.0
    var pausedUntil: Date?
    var previewUntil: Date?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        greenPercent = try c.decodeIfPresent(Double.self, forKey: .greenPercent) ?? d.greenPercent
        dimPercent = try c.decodeIfPresent(Double.self, forKey: .dimPercent) ?? d.dimPercent
        rampInMinutes = try c.decodeIfPresent(Double.self, forKey: .rampInMinutes) ?? d.rampInMinutes
        rampOutMinutes = try c.decodeIfPresent(Double.self, forKey: .rampOutMinutes) ?? d.rampOutMinutes
        pausedUntil = try c.decodeIfPresent(Date.self, forKey: .pausedUntil)
        previewUntil = try c.decodeIfPresent(Date.self, forKey: .previewUntil)
    }

    var greenEnd: Double { min(1, max(0, greenPercent / 100)) }
    var dimEnd: Double { min(0.9, max(0, dimPercent / 100)) }
    var rampIn: TimeInterval { max(1, rampInMinutes) * 60 }
    var rampOut: TimeInterval { max(1, rampOutMinutes) * 60 }
}

func loadConfig() -> Config { readJSON(Config.self, from: configURL) ?? Config() }

func saveConfig(_ config: Config) throws {
    try writeJSON(config, to: configURL)
    DistributedNotificationCenter.default().postNotificationName(
        reloadNotification, object: nil, userInfo: nil, deliverImmediately: true)
}

// MARK: - Night Shift (private CoreBrightness API, read-only)

struct NightShift {
    var active = false
    var mode: Int32 = 0  // 0 off, 1 sunset to sunrise, 2 custom schedule
    var start = DateComponents(hour: 23, minute: 0)
    var end = DateComponents(hour: 5, minute: 0)
    var kelvin = 2700.0
}

final class NightShiftReader {
    private typealias StatusFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> Bool
    private typealias FloatFn = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<Float>) -> Bool

    private let client: NSObject
    private let statusSel = NSSelectorFromString("getBlueLightStatus:")
    private let cctSel = NSSelectorFromString("getCCT:")
    private let getStatus: StatusFn
    private let getCCT: FloatFn

    init?() {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil,
              let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type else { return nil }
        client = cls.init()
        guard client.responds(to: statusSel), client.responds(to: cctSel) else { return nil }
        getStatus = unsafeBitCast(client.method(for: statusSel), to: StatusFn.self)
        getCCT = unsafeBitCast(client.method(for: cctSel), to: FloatFn.self)
    }

    func read() -> NightShift? {
        // Status struct: BOOL active, enabled, sunSchedulePermitted; int mode;
        // {{int hour, minute} from, {int hour, minute} to}; uint64 disableFlags; BOOL available.
        // "active" only means a schedule is set (it stays 1 all day); "enabled" is on-right-now.
        var raw = [UInt8](repeating: 0, count: 64)
        let ok = raw.withUnsafeMutableBytes { getStatus(client, statusSel, $0.baseAddress!) }
        guard ok else { return nil }
        func int32(_ offset: Int) -> Int {
            Int(raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int32.self) })
        }
        var ns = NightShift()
        ns.active = raw[1] != 0
        ns.mode = Int32(int32(4))
        ns.start = DateComponents(hour: int32(8), minute: int32(12))
        ns.end = DateComponents(hour: int32(16), minute: int32(20))
        var cct: Float = 0
        if getCCT(client, cctSel, &cct), cct > 1000 { ns.kelvin = Double(cct) }
        return ns
    }
}

// MARK: - Color Filters (private MediaAccessibility prefs)

struct FilterSettings: Codable, Equatable {
    var enabled: Bool
    var type: Int
    var hue: Double
    var intensity: Double
}

enum ColorFilters {
    private static let colorCategory = 1
    private static let colorTintType = 16
    private static let lib = dlopen("/System/Library/Frameworks/MediaAccessibility.framework/MediaAccessibility", RTLD_NOW)

    private static func fn<T>(_ name: String, _: T.Type) -> T {
        guard let lib, let sym = dlsym(lib, name) else { fatalError("MediaAccessibility is missing \(name)") }
        return unsafeBitCast(sym, to: T.self)
    }

    private static let getEnabled = fn("MADisplayFilterPrefGetCategoryEnabled", (@convention(c) (Int) -> Bool).self)
    private static let setEnabled = fn("MADisplayFilterPrefSetCategoryEnabled", (@convention(c) (Int, Bool) -> Void).self)
    private static let getType = fn("MADisplayFilterPrefGetType", (@convention(c) (Int) -> Int).self)
    private static let setType = fn("MADisplayFilterPrefSetType", (@convention(c) (Int, Int) -> Void).self)
    private static let getHue = fn("MADisplayFilterPrefGetSingleColorHue", (@convention(c) () -> Double).self)
    private static let setHue = fn("MADisplayFilterPrefSetSingleColorHue", (@convention(c) (Double) -> Void).self)
    private static let getIntensity = fn("MADisplayFilterPrefGetSingleColorIntensity", (@convention(c) () -> Double).self)
    private static let setIntensity = fn("MADisplayFilterPrefSetSingleColorIntensity", (@convention(c) (Double) -> Void).self)

    static func read() -> FilterSettings {
        FilterSettings(enabled: getEnabled(colorCategory), type: getType(colorCategory),
                       hue: getHue(), intensity: getIntensity())
    }

    static func write(_ s: FilterSettings) {
        setHue(s.hue)
        setIntensity(s.intensity)
        setType(colorCategory, s.type)
        setEnabled(colorCategory, s.enabled)
        refreshDisplay()
    }

    /// The setters only save prefs; this is what makes the display pick them up. A display that
    /// is off (sleep, or a background wake at night) can miss it, so the helper sends it again
    /// after wakes and every few minutes.
    static func refreshDisplay() {
        CFPreferencesAppSynchronize("com.apple.mediaaccessibility" as CFString)
        _ = notifyPost("com.apple.mediaaccessibility.displayFilterSettingsChanged")
    }

    /// True for a Color Tint the helper itself would set: settings like these are never saved
    /// as "the user's own", so a lost state file can't leave the tint stuck on.
    static func looksLikeOurs(_ s: FilterSettings) -> Bool {
        s.enabled && s.type == colorTintType && s.hue <= 1.0 / 6 + 0.001
    }

    /// macOS's out-of-the-box Color Filter settings (off).
    static let systemDefault = FilterSettings(enabled: false, type: 1, hue: 1.0, intensity: 0.4)

    // notify_post (libSystem) isn't visible to Swift, so look it up.
    private static let notifyPost = unsafeBitCast(
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "notify_post"),  // RTLD_DEFAULT
        to: (@convention(c) (UnsafePointer<CChar>) -> UInt32).self)

    /// Color Tint settings whose effect is a plain per-channel multiply of (1, green, blue).
    /// The tint is lerp(identity, hue color, intensity), with hues between red and yellow
    /// giving (1, 6*hue, 0). macOS won't go below 25% intensity, so the very start of the
    /// blue fade-out is either off or that 25% step.
    static func tint(green: Double, blue: Double) -> FilterSettings? {
        if blue >= 0.875 && green >= 0.99 { return nil }
        let intensity = min(1, max(0.25, 1 - blue))
        let floor = 1 - intensity  // the blue that's left at this intensity
        let hue = min(1.0 / 6, max(0, (green - floor) / (6 * intensity)))
        return FilterSettings(enabled: true, type: colorTintType, hue: hue, intensity: intensity)
    }
}

// MARK: - Built-in display brightness (private DisplayServices)

enum Backlight {
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32)? =
        lib.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self) }
    private static let setFn: (@convention(c) (CGDirectDisplayID, Float) -> Int32)? =
        lib.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: (@convention(c) (CGDirectDisplayID, Float) -> Int32).self) }

    static var builtIn: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func get() -> Double? {
        guard let getFn, let display = builtIn else { return nil }
        var value: Float = 0
        return getFn(display, &value) == 0 ? Double(value) : nil
    }

    static func set(_ value: Double) {
        guard let setFn, let display = builtIn else { return }
        _ = setFn(display, Float(min(1, max(0.02, value))))
    }
}

// MARK: - The night curve

func smoothstep(_ x: Double) -> Double {
    let t = min(1, max(0, x))
    return t * t * (3 - 2 * t)
}

/// What the screen should look like: channel multipliers and the share of brightness kept.
struct Look: Equatable {
    var green = 1.0
    var blue = 1.0
    var keep = 1.0
}

struct Plan {
    /// Identifies the stretch this look belongs to (a night, or a preview). Nil means "leave the screen alone".
    var session: Date?
    var look = Look()
    var progress = 0.0
    var why: String
}

/// The deepest look, `depth` of the way there (0 to 1), with green eased in gamma space so the
/// steps look even all the way down to pure red.
func nightLook(depth p: Double, blueGone b: Double, config: Config) -> Look {
    let encodedGreen = 1 - p * (1 - pow(config.greenEnd, 1 / 2.2))
    return Look(green: pow(encodedGreen, 2.2), blue: 1 - b, keep: 1 - config.dimEnd * p)
}

let blueFade: TimeInterval = 10 * 60

func makePlan(now: Date, ns: NightShift?, config: Config) -> Plan {
    if let until = config.previewUntil, until > now {
        return Plan(session: until, look: nightLook(depth: 1, blueGone: 1, config: config), progress: 1, why: "previewing")
    }
    guard let ns else { return Plan(why: "can't read Night Shift") }
    if let until = config.pausedUntil, until > now { return Plan(why: "paused until \(clock(until))") }
    guard ns.active else { return Plan(why: "Night Shift is off") }

    let cal = Calendar.current
    guard let start = cal.nextDate(after: now, matching: ns.start, matchingPolicy: .nextTime, direction: .backward),
          let end = cal.nextDate(after: start, matching: ns.end, matchingPolicy: .nextTime),
          now < end else { return Plan(why: "outside Night Shift's schedule") }

    let sinceStart = now.timeIntervalSince(start), untilEnd = end.timeIntervalSince(now)
    let depth = smoothstep(min(sinceStart / config.rampIn, untilEnd / config.rampOut))
    let blueGone = smoothstep(min(sinceStart / blueFade, untilEnd / blueFade))
    return Plan(session: start, look: nightLook(depth: depth, blueGone: blueGone, config: config), progress: depth,
                why: "following Night Shift")
}

func clock(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateStyle = .none
    f.timeStyle = .short
    return f.string(from: date)
}

func clock(_ c: DateComponents) -> String {
    clock(Calendar.current.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: c.hour, minute: c.minute)) ?? Date())
}

// MARK: - Helper state (survives restarts so nothing gets saved twice or left behind)

struct State: Codable {
    var session: Date?
    /// The user's own Color Filter settings, noted while the helper is idle during the day.
    var userFilters: FilterSettings?
    /// What to put back when the current session ends.
    var savedFilters: FilterSettings?
    var appliedFilters: FilterSettings?
    /// Set when Color Filters was switched off in System Settings: hands off until the next night.
    var filtersOverridden = false
    /// Brightness the night is dimming from, the last value set, and the share kept at that point.
    var startBrightness: Double?
    var lastBrightness: Double?
    var lastKeep: Double?
}

// MARK: - Background helper

final class Daemon {
    let reader = NightShiftReader()
    var state = readJSON(State.self, from: stateURL) ?? State()
    var lastSummary = ""
    var signalSources: [DispatchSourceSignal] = []
    var lastTick = Date()
    var lastRefresh = Date()
    var firstTick = true
    /// Testing only: NIGHTSHIFT_PLUS_TEST_NOW=<ISO 8601 date> runs as if it were that time,
    /// with Night Shift on.
    let testClock: TimeInterval? = ProcessInfo.processInfo.environment["NIGHTSHIFT_PLUS_TEST_NOW"]
        .flatMap { ISO8601DateFormatter().date(from: $0) }.map { $0.timeIntervalSinceNow }
    var now: Date { Date().addingTimeInterval(testClock ?? 0) }

    func start() {
        log("starting (\(reader == nil ? "Night Shift unreadable" : "Night Shift found"))")
        if testClock != nil { log("TEST CLOCK: acting as if it were \(now) with Night Shift on") }
        tick()
        refreshSoon()  // right after login the display may not be listening yet
        let timer = Timer(timeInterval: 10, repeats: true) { [unowned self] _ in tick() }
        RunLoop.main.add(timer, forMode: .common)
        DistributedNotificationCenter.default().addObserver(
            forName: reloadNotification, object: nil, queue: .main) { [unowned self] _ in tick() }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [unowned self] _ in woke() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [unowned self] _ in woke() }

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [unowned self] in
                log("stopping; putting the screen back")
                endSession()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    /// After sleep, a screen wake or an unlock: catch up with the clock and re-send the current
    /// look, since a display that was off can miss changes made in the meantime.
    func woke() {
        tick()
        refreshSoon()
    }

    func refreshSoon() {
        for delay in [2.0, 10.0, 30.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [unowned self] in
                ColorFilters.refreshDisplay()
                lastRefresh = Date()
            }
        }
    }

    func tick() {
        autoreleasepool {
            let realNow = Date()
            if realNow.timeIntervalSince(lastTick) > 30 {
                log("caught up after sleep")
                refreshSoon()
            }
            lastTick = realNow
            if realNow.timeIntervalSince(lastRefresh) > 300 {  // safety net for anything missed
                ColorFilters.refreshDisplay()
                lastRefresh = realNow
            }

            var ns = reader?.read()
            if testClock != nil { ns?.active = true }
            let plan = makePlan(now: now, ns: ns, config: loadConfig())
            report(plan)
            defer { firstTick = false }
            guard let session = plan.session else {
                endSession()
                if firstTick { clearLeftoverTint() }
                noteUserFilters()
                return
            }
            if state.session != session {
                endSession()
                beginSession(session)
            }
            applyFilters(plan.look)
            applyBrightness(plan.look.keep)
            saveState()
        }
    }

    /// At startup outside the night: if the tint is on but there's no record of it (state lost
    /// along with a dead battery), it's a leftover, so put the user's settings back. Only checked
    /// once, so a tint someone sets by hand during the day is left alone.
    func clearLeftoverTint() {
        guard ColorFilters.looksLikeOurs(ColorFilters.read()) else { return }
        log("found a leftover tint with no record of it; putting Color Filters back")
        ColorFilters.write(state.userFilters ?? ColorFilters.systemDefault)
        refreshSoon()
    }

    /// While idle, remember the user's own Color Filter settings so they can always be put back.
    func noteUserFilters() {
        let current = ColorFilters.read()
        guard !ColorFilters.looksLikeOurs(current), current != state.userFilters else { return }
        state.userFilters = current
        saveState()
    }

    func beginSession(_ session: Date) {
        state.session = session
        if state.savedFilters == nil {
            // If the tint is somehow already on (e.g. state lost in a crash), it isn't the user's.
            let current = ColorFilters.read()
            state.savedFilters = ColorFilters.looksLikeOurs(current)
                ? (state.userFilters ?? ColorFilters.systemDefault) : current
        }
        state.appliedFilters = nil
        state.filtersOverridden = false
        state.startBrightness = nil
        state.lastBrightness = nil
        state.lastKeep = nil
        log("taking over Color Filters (saved: \(state.savedFilters!))")
    }

    /// Puts the user's Color Filters and brightness back. Safe to call when nothing is active.
    func endSession() {
        guard state.session != nil || state.savedFilters != nil else { return }
        if let saved = state.savedFilters {
            ColorFilters.write(saved)
            refreshSoon()
        }
        if let start = state.startBrightness, let last = state.lastBrightness,
           let now = Backlight.get(), abs(now - last) <= 0.02 {
            Backlight.set(start)
        }
        log("handed Color Filters and brightness back")
        let user = state.userFilters
        state = State()
        state.userFilters = user
        saveState()
    }

    func applyFilters(_ look: Look) {
        guard !state.filtersOverridden, let saved = state.savedFilters else { return }
        let current = ColorFilters.read()
        if state.appliedFilters?.enabled == true && !current.enabled {
            log("Color Filters was switched off in System Settings; leaving it off tonight")
            state.filtersOverridden = true
            return
        }
        let want = ColorFilters.tint(green: look.green, blue: look.blue) ?? saved
        if let applied = state.appliedFilters, applied.enabled == want.enabled, applied.type == want.type,
           abs(applied.hue - want.hue) < 0.0015, abs(applied.intensity - want.intensity) < 0.005,
           current.enabled == applied.enabled {
            return  // close enough; tiny steps are batched so the display isn't poked every tick
        }
        ColorFilters.write(want)
        state.appliedFilters = want
    }

    func applyBrightness(_ keep: Double) {
        guard let now = Backlight.get() else { return }
        if state.startBrightness == nil {
            guard keep < 0.999 else { return }
            state.startBrightness = now
        } else if let last = state.lastBrightness, let lastKeep = state.lastKeep, abs(now - last) > 0.02 {
            // Changed by hand (or by macOS): follow it, and keep dimming relative to the new level.
            state.startBrightness = min(1, now / max(0.1, lastKeep))
            log(String(format: "brightness changed to %.2f outside the helper; dimming from there", now))
        }
        let want = state.startBrightness! * keep
        if abs(want - now) >= 0.003 {
            Backlight.set(want)
            state.lastBrightness = want
        } else {
            state.lastBrightness = now
        }
        state.lastKeep = keep
    }

    func saveState() {
        do { try writeJSON(state, to: stateURL) } catch { log("couldn't save state: \(error)") }
    }

    func report(_ plan: Plan) {
        var summary = plan.why
        if plan.session != nil {
            summary += String(format: ": %.0f%% of the way", (plan.progress * 10).rounded() * 10)
        }
        if summary != lastSummary {
            log(summary)
            lastSummary = summary
        }
    }
}

var daemon: Daemon?

// MARK: - Command line

func agentRunning() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["print", "gui/\(getuid())/\(agentLabel)"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return p.terminationStatus == 0 && out.contains("state = running")
}

func nextEnd(after now: Date, ns: NightShift?) -> Date {
    let end = ns?.end ?? DateComponents(hour: 5, minute: 0)
    return Calendar.current.nextDate(after: now, matching: end, matchingPolicy: .nextTime) ?? now.addingTimeInterval(12 * 3600)
}

func percent(_ x: Double) -> String { String(format: "%.0f%%", x * 100) }

func printStatus() {
    let config = loadConfig()
    let ns = NightShiftReader()?.read()
    let plan = makePlan(now: Date(), ns: ns, config: config)
    let state = readJSON(State.self, from: stateURL) ?? State()
    if let ns {
        let schedule = ns.mode == 0 ? "no schedule" : "schedule \(clock(ns.start)) to \(clock(ns.end))"
        print("Night Shift   \(ns.active ? "on" : "off"), \(schedule)")
    } else {
        print("Night Shift   couldn't be read")
    }
    if plan.session != nil {
        print("Extra         \(percent(plan.progress)) of the way")
        print("Now           blue \(percent(plan.look.blue))   green \(percent(plan.look.green))   brightness \(percent(plan.look.keep)) of normal")
    } else {
        print("Extra         \(plan.why)")
    }
    print(String(format: "Deepest       green %.0f%%, dimmed %.0f%%, reached %.0f min after Night Shift starts, eases out over its last %.0f min",
                 config.greenPercent, config.dimPercent, config.rampInMinutes, config.rampOutMinutes))
    if state.filtersOverridden { print("Note          Color Filters was switched off in System Settings, so it stays off tonight") }
    print("Helper        \(agentRunning() ? "running" : "NOT running (run install.sh)")")
}

func usage() {
    print("""
    nightshift-plus: keeps going where Night Shift stops. Takes out blue, then slowly deepens
    to red-orange and dims the screen, following Night Shift's schedule.

      status                 what it's doing now
      off                    stop for tonight (until Night Shift's next end time)
      on                     resume (also cancels a preview)
      preview [seconds]      show the deepest point right now (default 10s)
      set green <0-100>      green left at the deepest point (default 15; 0 is pure red, 100 is just no blue)
      set dim <0-90>         how much to dim by at the deepest point (default 50; 0 turns dimming off)
      set ramp-in <minutes>  time after Night Shift starts to reach the deepest point (default 120)
      set ramp-out <minutes> time before Night Shift ends to ease back out (default 60)
      run                    the background helper itself (started by launchd)

    Switching Color Filters off in System Settings also stops it for tonight.
    Settings: \(configURL.path)
    Log:      ~/Library/Logs/nightshift-plus.log
    """)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func update(_ change: (inout Config) -> Void) {
    var config = loadConfig()
    change(&config)
    do { try saveConfig(config) } catch { fail("couldn't save settings: \(error)") }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "run":
    daemon = Daemon()
    daemon!.start()
    RunLoop.main.run()
case "status", nil:
    printStatus()
case "off":
    let until = nextEnd(after: Date(), ns: NightShiftReader()?.read())
    update { $0.pausedUntil = until; $0.previewUntil = nil }
    print("Off until \(clock(until)). Night Shift itself is unchanged.")
case "on":
    update { $0.pausedUntil = nil; $0.previewUntil = nil }
    print("On.")
case "preview":
    let seconds = args.count > 1 ? Double(args[1]) ?? 10 : 10
    update { $0.previewUntil = Date().addingTimeInterval(seconds) }
    print(String(format: "Showing the deepest point for %.0f seconds.", seconds))
case "set":
    guard args.count == 3, let value = Double(args[2]) else { fail("usage: nightshift-plus set green|dim|ramp-in|ramp-out <number>") }
    switch args[1] {
    case "green":
        guard (0...100).contains(value) else { fail("green must be 0 to 100") }
        update { $0.greenPercent = value }
    case "dim":
        guard (0...90).contains(value) else { fail("dim must be 0 to 90") }
        update { $0.dimPercent = value }
    case "ramp-in": update { $0.rampInMinutes = max(1, value) }
    case "ramp-out": update { $0.rampOutMinutes = max(1, value) }
    default: fail("unknown setting \(args[1]); use green, dim, ramp-in or ramp-out")
    }
    printStatus()
case "help", "-h", "--help":
    usage()
default:
    usage()
    exit(1)
}
