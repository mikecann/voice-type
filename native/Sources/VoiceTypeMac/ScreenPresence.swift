import CoreGraphics
import Foundation

/// Whether someone could be at the Mac: a display is on and the screen isn't locked. With the
/// lid shut, macOS still wakes every quarter of an hour or so, and the laptop's microphone
/// then gives no samples or hangs Core Audio, so the microphone check leaves it alone until
/// someone's there. Safe to call from any thread.
enum ScreenPresence {
    static func isInUse() -> Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return false }
        // No session to ask means no screen to be at.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        // The key is only there while the screen is locked.
        return (session["CGSSessionScreenIsLocked"] as? Bool) != true
    }
}
