import os

/// Unified-log channels, all under the app's bundle identifier so Console can filter on it.
enum Log {
    static let subsystem = "dev.filelibrary.crates"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
