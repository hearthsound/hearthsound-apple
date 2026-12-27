// SPDX-License-Identifier: MPL-2.0
// HSLog: the package logger, unified logging in the app and an injectable sink in tests.
import os

/// A log severity level.
package enum HSLogLevel: Sendable {
    /// Verbose diagnostics, such as one line per HTTP request.
    case debug
    /// Important events.
    case info
    /// Failures.
    case error
}

/// The package log: an injectable sink in tests, unified logging in the app.
package struct HSLog: Sendable {
    /// A log sink receiving the level and the formatted message.
    package typealias Sink = @Sendable (HSLogLevel, String) -> Void

    private let sink: Sink

    private static let osLogger = Logger(subsystem: "app.hearthsound.Hearthsound", category: "app")

    /// Creates a log writing to a custom sink.
    ///
    /// - Parameter sink: Receives every logged level and message.
    package init(sink: @escaping Sink) {
        self.sink = sink
    }

    /// The log the app uses.
    package static let live = HSLog { level, message in
        switch level {
        case .debug:
            osLogger.debug("\(message, privacy: .public)")
        case .info:
            osLogger.info("\(message, privacy: .public)")
        case .error:
            osLogger.error("\(message, privacy: .public)")
        }
    }

    /// Logs a debug message.
    package func debug(_ message: String) {
        sink(.debug, message)
    }

    /// Logs an informational message.
    package func info(_ message: String) {
        sink(.info, message)
    }

    /// Logs an error message.
    package func error(_ message: String) {
        sink(.error, message)
    }
}
