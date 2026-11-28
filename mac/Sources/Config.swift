import CoreFoundation
import Foundation

struct USBDeviceFilter: Hashable, Encodable {
    let vendorID: Int64
    let productID: Int64
    let locationID: String?

    enum CodingKeys: String, CodingKey {
        case vendorID = "vendorId", productID = "productId", locationID = "locationId"
    }

    init(vendorID: Int64, productID: Int64, locationID: String? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.locationID = locationID
    }

    init(_ json: ConfigObject) throws {
        try json.keys("vendorId", "productId", "label", "locationId")
        vendorID = try json.integer("vendorId", range: 1...65535)
        productID = try json.integer("productId", range: 1...65535)
        _ = try json.optional("label", json.string)
        locationID = try json.optional("locationId", json.string)
    }
}

struct MonitorMatch: Encodable {
    let nameContains: String?
    let manufacturerID: String?
    let productID: Int64?

    enum CodingKeys: String, CodingKey { case nameContains, manufacturerID = "manufacturerId", productID = "productId" }

    init(nameContains: String? = nil, manufacturerID: String? = nil, productID: Int64? = nil) {
        self.nameContains = nameContains
        self.manufacturerID = manufacturerID
        self.productID = productID
    }

    init(_ json: ConfigObject) throws {
        try json.keys("nameContains", "manufacturerId", "productId")
        self.init(nameContains: try json.optional("nameContains", json.string),
                  manufacturerID: try json.optional("manufacturerId", json.string),
                  productID: try json.optional("productId") { try json.integer($0) })
    }
}

struct CommandConfig {
    let executable: String
    let args: [String]
    let timeoutMs: Int64

    init(_ json: ConfigObject) throws {
        try json.keys("executable", "args", "timeoutMs")
        executable = try json.string("executable")
        let pattern = #"^(?:/|[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+(?:[\\/]|$))"#
        guard executable.range(of: pattern, options: .regularExpression) != nil else {
            throw json.error("executable must be an absolute path")
        }
        args = try json.optional("args") { key in
            try json.array(key).enumerated().map { index, item in
                guard let arg = item as? String else { throw json.error("args[\(index)] must be a string") }
                return arg
            }
        } ?? []
        timeoutMs = try json.optional("timeoutMs") { try json.integer($0) } ?? 5000
    }
}

struct MonitorAction {
    let input: UInt16?
    let command: CommandConfig?

    init(_ json: ConfigObject) throws {
        try json.keys("input", "command")
        input = try json.optional("input") { UInt16(try json.integer($0, range: 0...65535)) }
        command = try json.optional("command") { try CommandConfig(json.object($0)) }
        guard input != nil || command != nil else { throw json.error("expected input or command") }
    }
}

struct MonitorRule {
    let id: String
    let match: MonitorMatch?
    let vcpCode: UInt8
    let onAttach: MonitorAction?
    let onDetach: MonitorAction?
    let skipIfAlreadyOnTarget: Bool
    let allowBlindWriteWhenReadFails: Bool
    let writeCount: Int

    init(_ json: ConfigObject) throws {
        try json.keys("id", "match", "vcpCode", "onAttach", "onDetach",
                      "skipIfAlreadyOnTarget", "allowBlindWriteWhenReadFails", "writeCount")
        id = try json.string("id")
        guard !id.isEmpty else { throw json.error("id must be non-empty") }
        match = try json.optional("match") { try MonitorMatch(json.object($0)) }
        vcpCode = UInt8(try json.integer("vcpCode", range: 0...255, default: 96))
        onAttach = try json.optional("onAttach") { try MonitorAction(json.object($0)) }
        onDetach = try json.optional("onDetach") { try MonitorAction(json.object($0)) }
        guard onAttach != nil || onDetach != nil else { throw json.error("expected onAttach or onDetach") }
        skipIfAlreadyOnTarget = try json.bool("skipIfAlreadyOnTarget", default: true)
        allowBlindWriteWhenReadFails = try json.bool("allowBlindWriteWhenReadFails", default: true)
        writeCount = Int(try json.integer("writeCount", range: 1...3, default: 1))
    }
}

struct LoggingConfig {
    let file: String?
    let maxBytes: Int
    let maxBackups: Int

    init(_ json: ConfigObject) throws {
        try json.keys("file", "maxBytes", "maxBackups")
        file = try json.optional("file", json.string)
        maxBytes = Int(try json.integer("maxBytes", range: 65536...104857600, default: 2097152))
        maxBackups = Int(try json.integer("maxBackups", range: 0...10, default: 3))
    }
}

struct Timing {
    var switchOnStartupIfConnected = true
    var attachDebounceMs: Int64 = 150
    var detachDebounceMs: Int64 = 350
    var cooldownMs: Int64 = 1000
    var wakeGraceMs: Int64 = 6000
}

struct AppConfig {
    let watchDevices: [USBDeviceFilter]
    let monitors: [MonitorRule]
    let timing: Timing
    let logging: LoggingConfig?

    static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/kvm-display-switch/config.json")
    }

    static func load(from url: URL) throws -> AppConfig {
        try AppConfig(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        let json = try ConfigObject(readConfigJSON(data), path: "$")
        try json.keys("version", "watchDevices", "monitors", "switchOnStartupIfConnected",
                      "attachDebounceMs", "detachDebounceMs", "cooldownMs", "wakeGraceMs", "logging")
        _ = try json.integer("version", range: 1...1)
        watchDevices = try json.objects("watchDevices").map(USBDeviceFilter.init)
        monitors = try json.objects("monitors").map(MonitorRule.init)
        guard Set(monitors.map { Data($0.id.utf8) }).count == monitors.count else {
            throw json.error("monitor ids must be unique")
        }
        timing = try Timing(
            switchOnStartupIfConnected: json.bool("switchOnStartupIfConnected", default: true),
            attachDebounceMs: json.integer("attachDebounceMs", range: 0...10000, default: 150),
            detachDebounceMs: json.integer("detachDebounceMs", range: 0...10000, default: 350),
            cooldownMs: json.integer("cooldownMs", range: 0...60000, default: 1000),
            wakeGraceMs: json.integer("wakeGraceMs", range: 0...60000, default: 6000)
        )
        logging = try json.optional("logging") { try LoggingConfig(json.object($0)) }
    }
}

private func readConfigJSON(_ data: Data) throws -> Any {
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
        throw AppError("config must be UTF-8 JSON")
    }
    let bytes = Array(text.utf8)
    // 配置中的数值字段全为整数。在 Foundation 转换数值、折叠重复键之前核查原文。
    var stack: [Set<Data>?] = []
    var cursor = 0
    var previous: UInt8 = 0
    func whitespace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }
    while cursor < bytes.count {
        let byte = bytes[cursor]
        cursor += 1
        if whitespace(byte) { continue }
        switch byte {
        case 123: stack.append([])
        case 91: stack.append(nil)
        case 125, 93:
            guard previous != 44 else { throw AppError("JSON contains a trailing comma") }
            _ = stack.popLast()
        case 34:
            let start = cursor - 1
            while cursor < bytes.count {
                let character = bytes[cursor]
                cursor += 1
                if character == 92 { cursor += 1 }
                else if character == 34 { break }
            }
            while cursor < bytes.count && whitespace(bytes[cursor]) { cursor += 1 }
            if cursor < bytes.count && bytes[cursor] == 58, !stack.isEmpty,
               let key = try JSONSerialization.jsonObject(with: Data(bytes[start..<cursor]), options: .fragmentsAllowed) as? String {
                let index = stack.count - 1
                guard stack[index]?.insert(Data(key.utf8)).inserted == true else {
                    throw AppError("JSON contains duplicate key '\(key)'")
                }
            }
        case 45, 48...57:
            let start = cursor - 1
            while cursor < bytes.count, !whitespace(bytes[cursor]), ![44, 93, 125].contains(bytes[cursor]) {
                cursor += 1
            }
            let number = String(decoding: bytes[start..<cursor], as: UTF8.self)
            guard number.range(of: #"^-?(0|[1-9][0-9]*)\z"#, options: .regularExpression) != nil else {
                throw AppError("JSON numbers in config must use integer syntax")
            }
            guard Int64(number) != nil else { throw AppError("JSON integer is outside the signed 64-bit range") }
        default: break
        }
        previous = byte
    }
    return try JSONSerialization.jsonObject(with: data)
}

struct AppError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ConfigObject {
    private let values: [String: Any]
    private let path: String

    init(_ value: Any?, path: String) throws {
        guard let values = value as? [String: Any] else { throw AppError("\(path): expected an object") }
        self.values = values
        self.path = path
    }

    func error(_ message: String) -> AppError { AppError("\(path): \(message)") }

    func keys(_ allowed: String...) throws {
        if let unknown = values.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw error("unknown key '\(unknown)'")
        }
    }

    func optional<T>(_ key: String, _ read: (String) throws -> T) throws -> T? {
        guard values[key] != nil else { return nil }
        return try read(key)
    }

    func object(_ key: String) throws -> ConfigObject {
        try ConfigObject(values[key], path: "\(path).\(key)")
    }

    func array(_ key: String) throws -> [Any] {
        guard let array = values[key] as? [Any] else { throw error("\(key) must be an array") }
        return array
    }

    func objects(_ key: String) throws -> [ConfigObject] {
        let items = try array(key)
        guard !items.isEmpty else { throw error("\(key) must be non-empty") }
        return try items.enumerated().map { try ConfigObject($0.element, path: "\(path).\(key)[\($0.offset)]") }
    }

    func string(_ key: String) throws -> String {
        guard let value = values[key] as? String else { throw error("\(key) must be a string") }
        return value
    }

    func bool(_ key: String, default fallback: Bool) throws -> Bool {
        guard let value = values[key] else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw error("\(key) must be a boolean")
        }
        return number.boolValue
    }

    func integer(_ key: String, range: ClosedRange<Int64> = Int64.min...Int64.max,
                 default fallback: Int64? = nil) throws -> Int64 {
        if values[key] == nil, let fallback { return fallback }
        guard let number = values[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int64(number.stringValue), range.contains(integer) else {
            throw error("\(key) must be an integer in \(range)")
        }
        return integer
    }
}

func parseInputCode(_ raw: String) -> UInt16? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch value {
    case "dp1": return 0x0F
    case "dp2": return 0x10
    case "hdmi1": return 0x11
    case "hdmi2": return 0x12
    case "usbc", "usb-c": return 0x1B
    default: return parseNumber(value)
    }
}

func parseNumber(_ value: String) -> UInt16? {
    let value = value.lowercased()
    let hex = value.hasPrefix("0x")
    let digits = hex ? value.dropFirst(2) : value[...]
    guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) || (hex && (97...102).contains($0)) }) else {
        return nil
    }
    return UInt16(digits, radix: hex ? 16 : 10)
}

func inputLabel(_ value: UInt16) -> String? {
    [15: "dp1", 16: "dp2", 17: "hdmi1", 18: "hdmi2", 27: "usbc"][value]
}

func formatInputCode(_ value: UInt16) -> String {
    let hex = String(format: "0x%02X", value)
    if let name = inputLabel(value) { return "\(value) (\(hex), \(name))" }
    return "\(value) (\(hex))"
}
