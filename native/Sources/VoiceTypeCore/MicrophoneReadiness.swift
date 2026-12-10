import Foundation

/// The check that has to pass before Voice Type takes a dictation, ported from the readiness
/// loop in voice-type.py's hotkey_worker and microphone_readiness.py.
///
/// The preferred microphone (the Yeti) goes first. If it isn't connected and someone's at the
/// screen, the system default is used straight away, and the Yeti is picked up when it
/// appears. If it's there but gives no audio, it gets 30 seconds to come good before the
/// system default gets a go. Whichever one it is gets a 0.35 s probe, which has to deliver
/// real samples: after a wake Core Audio can open a device that only ever delivers zeros, and
/// dictating into that loses the words.
///
/// Python waited the 30 seconds for a Yeti that wasn't connected too, in case it was slow to
/// appear after a wake. Away from the desk that held every start and wake back for the full
/// 30 seconds (31 times in the log on 9 December 2026, and the Yeti turned up in none).
///
/// With the screen off or locked the system default isn't opened at all, however long that
/// lasts. A Mac with its lid shut wakes every quarter of an hour or so, and the laptop's
/// microphone then gives no samples or hangs Core Audio (6 and 8 December 2026), which costs
/// a restart each time. Until 10 December 2026 the check only held off for 30 seconds, which
/// most of those wakes are shorter than, but not all: two in one evening ran the full 30
/// seconds and went on to open it. Nobody can dictate then anyway, and the default is tried
/// within a second of the screen coming back. A press of the dictation key ends the wait
/// too, in case the screen is ever read wrongly. Only the system default is held back: a
/// microphone chosen by name is still looked for, and checked if it's there.
public enum ReadinessTiming {
    public static let preferredWaitSeconds = 30.0
    public static let probeSeconds = 0.35
    public static let retrySeconds = 1.0
    /// After a wake or a broken stream, how long a microphone that's there but delivers
    /// nothing (silence, no samples, a start that fails) is retried before the process
    /// restarts for a fresh Core Audio, as Python did at every wake. Longer than the Yeti's
    /// 30 s, so the system default still gets a go first.
    public static let deadMicrophoneSeconds = 45.0
}

public struct ProbeResult: Equatable, Sendable {
    public var ready: Bool
    public var device: InputDevice
    public var reason: String

    public init(ready: Bool, device: InputDevice, reason: String = "") {
        self.ready = ready
        self.device = device
        self.reason = reason
    }

    /// Why a probe's samples don't count as a live microphone, or nil if they do.
    public static func rejection(for samples: [Float]) -> String? {
        guard !samples.isEmpty else { return "no samples" }
        let levels = AudioLevels(samples: samples)
        if levels.rms <= 0.000001 && levels.peak <= 0.00001 { return "digital silence" }
        return nil
    }
}

public protocol MicrophoneProbing: AnyObject, Sendable {
    /// Opens the device for `selection` for about `seconds`, then closes it. Throws
    /// MicrophoneUnavailable when the device can't be resolved, and CoreAudioHang when one of
    /// its Core Audio calls didn't return in time (the stream is then abandoned, never touched).
    func probe(_ selection: MicrophoneSelection, seconds: Double) throws -> ProbeResult
}

public struct ReadinessOutcome: Equatable, Sendable {
    /// What recordings should use: the preferred microphone by name when it passed, or the
    /// system default, looked up again at each key-down.
    public var selection: MicrophoneSelection
    public var device: InputDevice
    /// The system default was chosen because the preferred microphone wasn't connected. It
    /// may have appeared since, so whoever takes this result looks once more.
    public var preferredWasMissing = false
}

public enum ReadinessResult: Equatable, Sendable {
    case ready(ReadinessOutcome)
    case cancelled
    /// A probe's Core Audio call hung. Its thread may hold the HAL's lock, so trying again in
    /// this process could hang too: restart.
    case coreAudioHung(String)
    /// A microphone was there but delivered nothing usable for `deadMicrophoneSeconds`.
    case gaveUp(String)
}

public final class MicrophoneReadiness: @unchecked Sendable {
    private let probe: MicrophoneProbing
    private let now: () -> Double
    private let sleep: (Double) -> Void
    private let log: (String) -> Void
    /// A display is on and the screen isn't locked, so someone could be waiting to dictate.
    /// While it's false the system default microphone is left alone.
    private let screenInUse: () -> Bool

    public init(probe: MicrophoneProbing, now: @escaping () -> Double, sleep: @escaping (Double) -> Void, log: @escaping (String) -> Void,
                screenInUse: @escaping () -> Bool = { true }) {
        self.probe = probe
        self.now = now
        self.sleep = sleep
        self.log = log
        self.screenInUse = screenInUse
    }

    /// The preferred microphone while it's within its grace period, then the system default.
    /// `elapsed` is how long it has been there without giving audio.
    public static func candidate(preferred: String, elapsed: Double, wait: Double = ReadinessTiming.preferredWaitSeconds) -> String? {
        let name = PythonText.strip(preferred)
        return !name.isEmpty && elapsed < wait ? name : nil
    }

    public static func initialMessage(preferred: String) -> String {
        let name = PythonText.strip(preferred)
        return name.isEmpty ? "Checking the default microphone..." : "Checking for \(name)..."
    }

    /// Shown while the system default microphone is being left alone because nobody's at the
    /// screen. `restart` looks for it, to tell this wait from a start that's stuck.
    public static let waitingForScreenMessage = "Waiting for the screen to be unlocked..."

    private enum Attempt {
        case ready(ProbeResult)
        case hung(String)
        /// Not connected. Plugging it in is the fix, so it never counts as dead.
        case missing(String)
        /// There, but it gave nothing usable or Core Audio wouldn't open it.
        case dead(String)
    }

    private func attempt(_ selection: MicrophoneSelection) -> Attempt {
        do {
            let result = try probe.probe(selection, seconds: ReadinessTiming.probeSeconds)
            return result.ready ? .ready(result) : .dead("\(result.device.name): \(result.reason)")
        } catch let hang as CoreAudioHang {
            return .hung(hang.localizedDescription)
        } catch let missing as MicrophoneUnavailable {
            return .missing(missing.localizedDescription)
        } catch {
            // The device is there but Core Audio won't open it, which Python's
            // audio_recovery also took as needing a fresh process.
            return .dead(error.localizedDescription)
        }
    }

    /// Blocks until a microphone passes, reporting status messages as it goes, or `cancelled`
    /// turns true. With `giveUpAfter`, a microphone that's present but keeps failing its probe
    /// for that long ends the wait (`gaveUp`); with nil it waits as long as it takes, as
    /// Python's startup did. A missing microphone never counts towards it: plugging it in is
    /// the fix, not a restart.
    ///
    /// `keyPressed` says the dictation key has been pressed during this check. Until the
    /// screen has been seen in use, that counts as someone being there whatever the screen
    /// says, so a wrong reading of it can hold dictation back only until the first press.
    /// Once the screen has been seen in use its reading is taken as right, and a press from
    /// before it was locked doesn't keep the default open afterwards.
    public func run(preferred: String, giveUpAfter: Double? = nil, report: (String) -> Void, cancelled: () -> Bool,
                    keyPressed: () -> Bool = { false }) -> ReadinessResult {
        let name = PythonText.strip(preferred)
        var lastFailure: String?
        var missingAnnounced = false
        var holdAnnounced = false
        var screenSeenInUse = false
        /// Since when the preferred microphone has been there without giving audio.
        var preferredSilentSince: Double?
        /// It had its grace period and stayed silent, so this run stops trying it.
        var preferredGivenUp = false
        var deadSince: Double?
        report(Self.initialMessage(preferred: name))
        while !cancelled() {
            var selection = MicrophoneSelection.systemDefault
            var result: Attempt?
            var preferredMissing = false
            var graceLeft: Double?
            if let since = preferredSilentSince, !preferredGivenUp, Self.candidate(preferred: name, elapsed: now() - since) == nil {
                // Before opening it again, not after: one more probe of a microphone that's
                // had its time could hang and restart the app with the default never tried.
                log("Preferred microphone '\(name)' was not ready after \(Int(ReadinessTiming.preferredWaitSeconds))s; trying the system default microphone.")
                preferredGivenUp = true
            }
            if !name.isEmpty && !preferredGivenUp {
                selection = .named(name)
                let preferredResult = attempt(selection)
                switch preferredResult {
                case .ready, .hung:
                    result = preferredResult
                case .missing:
                    preferredSilentSince = nil
                    preferredMissing = true
                case .dead:
                    let since = preferredSilentSince ?? now()
                    preferredSilentSince = since
                    result = preferredResult
                    graceLeft = ReadinessTiming.preferredWaitSeconds - (now() - since)
                }
            }
            let settled: Attempt
            if let result {
                settled = result
            } else {
                // A check that was cancelled while it looked for the preferred microphone
                // opens nothing more: a hang in a probe nobody wants would still restart the app.
                if selection != .systemDefault && cancelled() { return .cancelled }
                let inUse = screenInUse()
                if inUse { screenSeenInUse = true }
                if !inUse && (screenSeenInUse || !keyPressed()) {
                    // Nobody's there to dictate, so the default isn't opened. Nothing is
                    // failing meanwhile either: whatever the preferred microphone did before
                    // this mustn't count against the default once it does get its go.
                    deadSince = nil
                    lastFailure = nil
                    if !holdAnnounced {
                        log("The screen is off or locked; leaving the system default microphone alone until it isn't.")
                        holdAnnounced = true
                    }
                    report(Self.waitingForScreenMessage)
                    sleep(ReadinessTiming.retrySeconds)
                    continue
                }
                holdAnnounced = false
                if preferredMissing && !missingAnnounced {
                    log("Preferred microphone '\(name)' isn't connected; using the system default microphone until it is.")
                    missingAnnounced = true
                }
                selection = .systemDefault
                settled = attempt(selection)
            }

            let failure: String
            switch settled {
            case let .ready(probed):
                log("Microphone ready: '\(probed.device.name)'.")
                return .ready(ReadinessOutcome(selection: selection, device: probed.device,
                                               preferredWasMissing: selection == .systemDefault && preferredMissing))
            case let .hung(what):
                log("Microphone check: \(what); Voice Type will restart.")
                return .coreAudioHung(what)
            case let .missing(what):
                failure = what
                deadSince = nil
            case let .dead(what):
                failure = what
                deadSince = deadSince ?? now()
            }
            if failure != lastFailure {
                log("Microphone not ready (\(failure)); Voice Type will not accept dictation yet.")
                lastFailure = failure
            }
            // Never while the preferred microphone is having its grace period: the default
            // isn't being tried meanwhile, so it may have come good, and it gets its go first.
            if graceLeft == nil, let giveUpAfter, let deadSince, now() - deadSince >= giveUpAfter {
                log("Microphone still not delivering audio after \(Int(giveUpAfter))s (\(failure)).")
                return .gaveUp(failure)
            }
            if let graceLeft {
                report("Waiting for \(name)... (\(max(1, Int(graceLeft)))s)")
            } else {
                report("Waiting for the default microphone...")
            }
            sleep(ReadinessTiming.retrySeconds)
        }
        return .cancelled
    }
}
