import Foundation
import os

/// Where the library writes what it does.
///
/// The text of a message holds sizes, durations, codecs and error codes, and names a
/// source by a short random identifier, never by its name or path. So it is safe to
/// keep and to send along with a bug report. A handler of your own also gets the name
/// of the source, apart from the text:
///
/// ```swift
/// let log = MuxLog { message in
///     logger.info("\(message.sourceName ?? "-", privacy: .private): \(message.text, privacy: .public)")
/// }
/// let cache = MuxMovieCache(store: store, log: log)
/// ```
public struct MuxLog: Sendable {
    /// How much a message matters.
    public enum Level: Hashable, Sendable, Comparable {
        case debug
        case info
        case warning
        case error
    }

    /// One thing the library has to say.
    public struct Message: Sendable {
        public let level: Level
        /// What happened. It never holds a path or a file name.
        public let text: String
        /// The ``MuxSource/name`` of the source that the message is about, `nil` if it
        /// is about none. This may be a file name.
        public let sourceName: String?
    }

    /// Messages below this level are dropped before they are built.
    public var minimumLevel: Level
    private let handler: (@Sendable (Message) -> Void)?

    /// Passes messages to `handler`, which may be called on any thread and must
    /// return quickly.
    public init(minimumLevel: Level = .info, handler: @escaping @Sendable (Message) -> Void) {
        self.minimumLevel = minimumLevel
        self.handler = handler
    }

    private init() {
        minimumLevel = .error
        handler = nil
    }

    /// The unified logging system, subsystem `TrimlyMuxKit`. Warnings are written at
    /// the default level. The name of the source is left out.
    public static let system: MuxLog = {
        let logger = Logger(subsystem: "TrimlyMuxKit", category: "mux")
        return MuxLog { message in
            let type: OSLogType = switch message.level {
            case .debug: .debug
            case .info: .info
            case .warning: .default
            case .error: .error
            }
            // Public: see the type's promise about what the text holds.
            logger.log(level: type, "\(message.text, privacy: .public)")
        }
    }()

    /// Writes nothing.
    public static let disabled = MuxLog()

    func log(_ level: Level, _ source: MuxSource? = nil, _ text: @autoclosure () -> String) {
        guard let handler, level >= minimumLevel else { return }
        let prefix = source.map { "[\($0.logID)] " } ?? ""
        handler(Message(level: level, text: prefix + text(), sourceName: source?.name))
    }

    /// `error` without what may hold a path: the description of an error that a
    /// reader or a store throws often names the file.
    static func describe(_ error: any Error) -> String {
        if let error = error as? MuxError { return String(describing: error) }
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
