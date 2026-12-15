import Foundation
import os

/// App-wide log: goes to the unified system log (Console.app, subsystem "app.unison")
/// and to an in-memory ring the UI can show.
public final class Log: @unchecked Sendable {
    public enum Level: String, Sendable { case debug, info, warning, error }
    public struct Entry: Identifiable, Sendable {
        public let id: Int
        public let date: Date
        public let level: Level
        public let category: String
        public let message: String
    }

    public static let shared = Log()
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID = 0
    private var loggers: [String: Logger] = [:]
    public var echoToStdout = false
    public var onEntry: ((Entry) -> Void)?

    public func log(_ level: Level, _ category: String, _ message: String) {
        lock.lock()
        let logger = loggers[category] ?? Logger(subsystem: "app.unison", category: category)
        loggers[category] = logger
        let e = Entry(id: nextID, date: Date(), level: level, category: category, message: message)
        nextID += 1
        entries.append(e)
        if entries.count > 1000 { entries.removeFirst(entries.count - 1000) }
        let cb = onEntry
        lock.unlock()
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        if echoToStdout { print("[\(level.rawValue)] \(category): \(message)") }
        cb?(e)
    }

    public func snapshot() -> [Entry] { lock.lock(); defer { lock.unlock() }; return entries }
}

func logInfo(_ c: String, _ m: String) { Log.shared.log(.info, c, m) }
func logWarn(_ c: String, _ m: String) { Log.shared.log(.warning, c, m) }
func logError(_ c: String, _ m: String) { Log.shared.log(.error, c, m) }
func logDebug(_ c: String, _ m: String) { Log.shared.log(.debug, c, m) }
