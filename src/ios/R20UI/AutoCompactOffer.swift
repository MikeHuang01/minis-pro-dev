import Foundation

/// UI-only compaction choices. Runtime policy remains authoritative for the
/// effective threshold; this type only normalizes picker requests and retains
/// legacy values until a new choice is made.
enum AutoCompactOffer {
    static let automatic = 0
    static let foregroundChoices = Array(stride(from: 40, through: 85, by: 5))
    static let backgroundChoices = Array(stride(from: 20, through: 75, by: 5))

    enum Lane {
        case foreground, background

        var offered: [Int] { self == .foreground ? foregroundChoices : backgroundChoices }

        func normalized(_ requested: Int) -> Int {
            switch self {
            case .foreground: return (20...85).contains(requested) || requested == 90 ? requested : automatic
            case .background: return (20...80).contains(requested) ? requested : automatic
            }
        }

        func isLegacy(_ value: Int) -> Bool {
            normalized(value) != automatic && !offered.contains(value)
        }

        func choices(current: Int) -> [Int] {
            isLegacy(current) ? offered + [current] : offered
        }
    }

    static let wait = Lane.foreground
    static let idle = Lane.background
}
