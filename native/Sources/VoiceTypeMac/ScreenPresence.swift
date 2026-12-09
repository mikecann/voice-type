import CoreGraphics
import Foundation

/// Whether someone could be at the Mac: a display is on and the screen isn't locked. With the
/// lid shut, macOS still wakes every quarter of an hour or so, and the laptop's microphone
/// then gives no samples or hangs Core Audio, so the microphone check leaves it alone until
/// someone's there. Safe to call from any thread.
enum ScreenPresence {
    static func isInUse() -> Bool {
        let display = CGMainDisplayID()
        // No display at all reads as "not asleep", so that's ruled out first.
        guard display != kCGNullDirectDisplay, CGDisplayIsActive(display) != 0, CGDisplayIsAsleep(display) == 0 else { return false }
        // No session to ask means no screen to be at.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        // Another user has the screen (fast user switching).
        guard (session[kCGSessionOnConsoleKey as String] as? Bool) == true else { return false }
        // The key is only there while the screen is locked.
        return (session["CGSSessionScreenIsLocked"] as? Bool) != true
    }
}
