import Foundation

func writePlist(_ arguments: [String]) throws {
    var options = CLIOptions(arguments)
    guard let label = try options.option("--label"), let binary = try options.option("--binary"),
          let config = try options.option("--config"), let output = try options.option("--output") else {
        throw AppError("write-plist requires --label, --binary, --config, and --output")
    }
    try options.requireEmpty()
    let plist: [String: Any] = [
        "Label": label,
        "ProgramArguments": [URL(fileURLWithPath: binary).path, "daemon", "--config", URL(fileURLWithPath: config).path],
        "RunAtLoad": true,
        "LimitLoadToSessionType": "Aqua"
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    let url = URL(fileURLWithPath: output)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
}

func showLogs(_ options: CLIOptions, configURL: URL) throws {
    var options = options
    let rawLines = try options.option("--lines") ?? "40"
    try options.requireEmpty()
    guard let lines = Int(rawLines), lines > 0 else { throw AppError("--lines must be a positive integer") }
    let config = try AppConfig.load(from: configURL)
    guard let url = RotatingLogger.logURL(settings: config.logging, configURL: configURL) else {
        throw AppError("Set logging.file in the configuration and restart the daemon.")
    }
    let stream = try FileHandle(forReadingFrom: url)
    defer { try? stream.close() }
    let end = try stream.seekToEnd()
    var offset = end
    var remaining = lines
    let chunkSize = 8192
    scan: while offset > 0 {
        let length = Int(min(offset, UInt64(chunkSize)))
        offset -= UInt64(length)
        try stream.seek(toOffset: offset)
        guard let data = try stream.read(upToCount: length) else { break }
        // 文件末尾的换行属于最后一行。
        for index in data.indices.reversed() where data[index] == 10 && offset + UInt64(index) + 1 != end {
            remaining -= 1
            if remaining == 0 { offset += UInt64(index) + 1; break scan }
        }
    }
    try stream.seek(toOffset: offset)
    var bytes = end - offset
    while bytes > 0, let data = try stream.read(upToCount: Int(min(bytes, UInt64(chunkSize)))), !data.isEmpty {
        try FileHandle.standardOutput.write(contentsOf: data)
        bytes -= UInt64(data.count)
    }
}
