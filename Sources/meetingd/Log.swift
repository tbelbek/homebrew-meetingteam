import Foundation

enum Log {
    /// Off for --selftest so test lines don't land in the real log.
    static var toFile = true
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/meetingteam.log")
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func line(_ s: String) {
        let l = "[\(fmt.string(from: Date()))] \(s)\n"
        let data = Data(l.utf8)
        FileHandle.standardOutput.write(data)
        guard toFile else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}
