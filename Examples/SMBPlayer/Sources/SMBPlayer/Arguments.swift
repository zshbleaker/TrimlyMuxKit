import Foundation
import TrimlyMuxKit

/// What the player was asked to do.
struct Arguments {
    var host: String
    var port: UInt16 = 445
    var user: String
    var password: String
    /// `share/folder/name`.
    var path: String
    /// The format of a raw PCM file, `nil` for one that says what it is.
    var pcm: PCMFormat?
    /// Where indexes are kept, `nil` for the user's `Caches`.
    var cacheDirectory: URL?
    /// How long to play at most.
    var seconds = 60.0
    var isMuted = false

    static let usage = """
        usage: SMBPlayer [options] share/folder/file
          --host NAME      the server, else SMB_HOST
          --port NUMBER    else SMB_PORT, else 445
          --user NAME      else SMB_USER, else guest
          --pcm FORMAT     the file is raw PCM: ENCODING,RATE,CHANNELS[,big], with
                           ENCODING one of \(PCMFormat.Encoding.allCases.map(\.rawValue).joined(separator: ", "))
          --cache FOLDER   where to keep the index of the file
          --seconds NUMBER play for this long at most (60)
          --mute           play without sound
        The password is read from SMB_PASSWORD.
        """

    struct Invalid: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Takes what is not on the command line from the environment. The password comes
    /// from there only: a command line can be read by other processes.
    init(_ commandLine: [String], environment: [String: String]) throws {
        var options: [String: String] = [:]
        var paths: [String] = []
        var rest = commandLine[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--mute":
                isMuted = true
            case "--host", "--port", "--user", "--pcm", "--cache", "--seconds":
                guard let value = rest.popFirst() else { throw Invalid(reason: "\(argument) needs a value") }
                options[argument] = value
            case _ where argument.hasPrefix("--"):
                throw Invalid(reason: "unknown option \(argument)")
            default:
                paths.append(argument)
            }
        }
        guard let host = options["--host"] ?? environment["SMB_HOST"] else { throw Invalid(reason: "no host") }
        guard paths.count == 1 else { throw Invalid(reason: "name one file") }
        self.host = host
        path = paths[0]
        user = options["--user"] ?? environment["SMB_USER"] ?? "guest"
        password = environment["SMB_PASSWORD"] ?? ""
        if let text = options["--port"] ?? environment["SMB_PORT"] {
            guard let port = UInt16(text) else { throw Invalid(reason: "not a port: \(text)") }
            self.port = port
        }
        if let text = options["--pcm"] { pcm = try Self.pcmFormat(text) }
        if let text = options["--cache"] { cacheDirectory = URL(filePath: text, directoryHint: .isDirectory) }
        if let text = options["--seconds"] {
            guard let seconds = Double(text), seconds > 0 else { throw Invalid(reason: "not a number of seconds: \(text)") }
            self.seconds = seconds
        }
    }

    static func pcmFormat(_ text: String) throws -> PCMFormat {
        let parts = text.split(separator: ",").map(String.init)
        guard (3...4).contains(parts.count),
              let encoding = PCMFormat.Encoding(rawValue: parts[0]),
              let sampleRate = Int(parts[1]),
              let channels = Int(parts[2]),
              let byteOrder = PCMFormat.ByteOrder(rawValue: parts.count == 4 ? parts[3] : "little")
        else { throw Invalid(reason: "not a PCM format: \(text)") }
        let format = PCMFormat(encoding: encoding, byteOrder: byteOrder, sampleRate: sampleRate, channels: channels)
        try format.validate()
        return format
    }
}
