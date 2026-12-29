// Everything that touches the lock screen, the lid and the login password.
import AppKit
import IOKit.pwr_mgt
import OpenDirectory
import Security

/// True while this Mac shows this user's lock screen.
func isLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?["CGSSessionScreenIsLocked"] as? Bool == true && session?["kCGSSessionOnConsoleKey"] as? Bool == true
}

/// Types the password and Return. Does nothing unless the lock screen is up at this moment, so the password
/// can never land in another app. Returns whether it typed.
func typeAtLockScreen(_ password: String, clearFirst: Bool) -> Bool {
    let source = CGEventSource(stateID: .hidSystemState)
    func press(_ key: CGKeyCode, _ text: ArraySlice<UniChar> = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = []  // ignore a held Shift or Caps Lock
            if !text.isEmpty { event?.keyboardSetUnicodeString(stringLength: text.count, unicodeString: Array(text)) }
            event?.post(tap: .cghidEventTap)
        }
    }
    guard isLocked() else { return false }
    if clearFirst { for _ in 0..<40 { press(51) } }  // Delete, because something was already typed in the box
    let letters = Array(password.utf16)
    for start in stride(from: 0, to: letters.count, by: 20) { press(49, letters[start..<min(start + 20, letters.count)]) }  // 20 is the most one event carries
    press(36)  // Return
    return true
}

/// Lights up the screen, because a light touch on the trackpad does not always do that.
func lightScreen() {
    var id = IOPMAssertionID(0)
    IOPMAssertionDeclareUserActivity("Blink is looking" as CFString, kIOPMUserActiveLocal, &id)
}

/// Keeps the screen on for as long as it exists. macOS switches it off 5 seconds after locking unless something asks for it.
final class ScreenHold {
    private var id = IOPMAssertionID(0)
    init() { IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Blink is looking" as CFString, &id) }
    deinit { IOPMAssertionRelease(id) }
}

/// Seconds since anyone touched the keyboard, trackpad or mouse.
func untouchedFor() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }

/// Tells a new touch from the one that locked the Mac, and from the hand that is just leaving.
struct Touch {
    private var armed = false
    /// Call a few times a second. True means that someone has just touched the Mac after it was left alone.
    mutating func isNew(untouchedFor idle: Double, dark: Bool) -> Bool {
        if idle > (dark ? 1 : 3) { armed = true }
        guard armed, idle < 1 else { return false }
        armed = false
        return true
    }
}

/// Switches the screen off. macOS does that by itself 5 seconds after locking.
func darkenScreen() {
    let pmset = Process()
    pmset.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    pmset.arguments = ["displaysleepnow"]
    try? pmset.run()
}

func isDark() -> Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }

/// Says when the lid opens or closes. Opening is reported about 1.5 seconds before the screen is on.
final class Lid {
    private static let power = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    static var isOpen: Bool { IORegistryEntryCreateCFProperty(power, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool != true }

    private let onMove: (Bool) -> Void
    private var notifier: io_object_t = 0
    private(set) var works = false

    init(_ onMove: @escaping (Bool) -> Void) {
        self.onMove = onMove
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        works = IOServiceAddInterestNotification(port, Self.power, kIOGeneralInterest, { me, _, message, detail in
            guard message == 0xE003_4100 else { return }  // kIOPMMessageClamshellStateChange; bit 0 of the detail means closed
            Unmanaged<Lid>.fromOpaque(me!).takeUnretainedValue().onMove(UInt(bitPattern: detail) & 1 == 0)
        }, Unmanaged.passUnretained(self).toOpaque(), &notifier) == KERN_SUCCESS
    }
}

/// Asks macOS whether this is the user's login password.
func passwordIsRight(_ password: String) -> Bool {
    guard !password.isEmpty, let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
          let user = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil) else { return false }
    return (try? user.verifyPassword(password)) != nil
}

/// The owner's face and password, together in one Keychain item. macOS lets only the exact build that made it read it,
/// so after an update the owner has to allow the new build once.
/// Keeping them together means nobody can swap in another face without knowing the password.
enum Vault {
    private static let blink = "cc.tovex.blink", faceUnlock = "local.face-unlock"  // the app's name until 29 December 2026
    private static func item(_ name: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: name, kSecAttrAccount: NSUserName()] }

    static func save(_ owner: Owner) -> Bool {
        guard let data = try? JSONEncoder().encode(owner) else { return false }
        SecItemDelete(item(blink) as CFDictionary)
        return SecItemAdd(item(blink).merging([kSecAttrLabel: "Blink", kSecValueData: data]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> Owner? { load(blink) }
    private static func load(_ name: String) -> Owner? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item(name).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Owner.self, from: data)
    }

    /// True also when the item belongs to an older build and cannot be read.
    static var exists: Bool {
        [blink, faceUnlock].contains { SecItemCopyMatching(item($0).merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, nil) == errSecSuccess }
    }

    /// After an update: macOS asks the owner for the login password in its own dialog. If they allow it, the entry is saved
    /// again as this build's own, so nobody is asked at the lock screen. Waits for the dialog, so not on the main thread.
    static func takeOver() -> Bool {
        SecKeychainSetUserInteractionAllowed(true)
        defer { SecKeychainSetUserInteractionAllowed(false) }
        guard let owner = load() ?? load(faceUnlock), save(owner), load() != nil else { return false }
        SecItemDelete(item(faceUnlock) as CFDictionary)  // not before the scans are safe under the new name
        return true
    }

    static func delete() { for name in [blink, faceUnlock] { SecItemDelete(item(name) as CFDictionary) } }
}
