import Foundation

/// A tick always uses the current membership and order from NSWorkspace.
/// Cache only the projection for custom rules, never enforcement decisions.
/// The identity must represent a process lifetime, not just its reusable PID.
struct RuleAppInventory<Identity: Hashable> {
    typealias Row = [String: String]
    private struct Entry {
        let row: Row?
        let expires: ContinuousClock.Instant
    }
    private var previous: [Identity: Entry] = [:]

    mutating func snapshot(_ apps: [Identity], now: ContinuousClock.Instant = .now,
                           resolve: (Identity) -> Row?) -> [Row] {
        var current: [Identity: Entry] = [:]
        current.reserveCapacity(apps.count)
        var rows: [Row] = []
        for app in apps {
            let entry: Entry
            if let cached = previous[app], now < cached.expires {
                entry = cached
            } else {
                entry = Entry(row: resolve(app), expires: now.advanced(by: .seconds(10)))
            }
            current[app] = entry
            if let row = entry.row { rows.append(row) }
        }
        previous = current
        return rows
    }

    mutating func invalidate(_ app: Identity) {
        previous.removeValue(forKey: app)
    }
}
