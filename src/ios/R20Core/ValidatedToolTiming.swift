import Foundation
import CoreFoundation

/// Numeric values arriving from JSON or restored preferences must never be
/// converted to an integer or multiplied by a clock scale before validation.
/// A thrown error belongs to the original tool call; it must not launch work.
enum ValidatedToolTimingError: Error, Equatable, LocalizedError, Sendable {
    case invalidType
    case notFinite
    case negative
    case outOfRange

    var errorDescription: String? {
        switch self {
        case .invalidType: return "Timing value must be a number, not a boolean or string."
        case .notFinite: return "Timing value must be finite."
        case .negative: return "Timing value cannot be negative."
        case .outOfRange: return "Timing value is outside the supported range."
        }
    }
}

enum ValidatedToolTiming {
    static let maximumDelaySeconds: TimeInterval = 3600
    static let minimumTimeoutSeconds: TimeInterval = 1
    static let maximumTimeoutSeconds: TimeInterval = 3600
    static let defaultTimeoutSeconds: TimeInterval = 120
    static let nanosecondsPerSecond: Double = 1_000_000_000

    private static func numeric(_ raw: Any) throws -> Double {
        // JSON booleans bridge to NSNumber. Check Bool first so `true` never
        // silently becomes a one-second timeout or a one-second delay.
        if let number = raw as? NSNumber {
            // On Darwin/Windows, JSON true and integer NSNumber(1) both bridge
            // to Swift Bool. Check the CF type identity, not objCType "c":
            // that type also describes legitimate Int8 numbers.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                throw ValidatedToolTimingError.invalidType
            }
            let value = number.doubleValue
            guard value.isFinite else { throw ValidatedToolTimingError.notFinite }
            return value
        }
        if let value = raw as? Double {
            guard value.isFinite else { throw ValidatedToolTimingError.notFinite }
            return value
        }
        if let value = raw as? Float {
            guard value.isFinite else { throw ValidatedToolTimingError.notFinite }
            return Double(value)
        }
        if let value = raw as? Int { return Double(value) }
        if let value = raw as? Int64 { return Double(value) }
        if let value = raw as? UInt64 { return Double(value) }
        throw ValidatedToolTimingError.invalidType
    }

    /// Missing delay means immediate. Explicit zero is also immediate; a
    /// fractional value such as 0.25 is preserved and never truncated to zero.
    static func delaySeconds(from raw: Any?) throws -> TimeInterval {
        guard let raw else { return 0 }
        let value = try numeric(raw)
        if value < 0 { throw ValidatedToolTimingError.negative }
        guard value <= maximumDelaySeconds else { throw ValidatedToolTimingError.outOfRange }
        return value
    }

    static func delayNanoseconds(from raw: Any?) throws -> UInt64 {
        let seconds = try delaySeconds(from: raw)
        let ticks = (seconds * nanosecondsPerSecond).rounded(.towardZero)
        guard ticks.isFinite, ticks >= 0, ticks < Double(UInt64.max) else {
            throw ValidatedToolTimingError.outOfRange
        }
        return UInt64(ticks)
    }

    /// Only a missing timeout uses the default. Explicit null, bool, strings,
    /// NaN/infinity, negative, zero and out-of-range values are rejected.
    static func timeoutSeconds(
        from raw: Any?,
        default defaultValue: TimeInterval = ValidatedToolTiming.defaultTimeoutSeconds,
        range: ClosedRange<TimeInterval> = minimumTimeoutSeconds...maximumTimeoutSeconds
    ) throws -> TimeInterval {
        guard let raw else {
            guard defaultValue.isFinite, range.contains(defaultValue) else {
                throw ValidatedToolTimingError.outOfRange
            }
            return defaultValue
        }
        let value = try numeric(raw)
        if value < 0 { throw ValidatedToolTimingError.negative }
        guard range.contains(value) else { throw ValidatedToolTimingError.outOfRange }
        return value
    }

    static func timeoutNanoseconds(
        from raw: Any?,
        default defaultValue: TimeInterval = ValidatedToolTiming.defaultTimeoutSeconds,
        range: ClosedRange<TimeInterval> = minimumTimeoutSeconds...maximumTimeoutSeconds
    ) throws -> UInt64 {
        let seconds = try timeoutSeconds(from: raw, default: defaultValue, range: range)
        let ticks = (seconds * nanosecondsPerSecond).rounded(.towardZero)
        guard ticks.isFinite, ticks >= 0, ticks < Double(UInt64.max) else {
            throw ValidatedToolTimingError.outOfRange
        }
        return UInt64(ticks)
    }
}
