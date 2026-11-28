import Foundation

struct USBDeviceFilter: Codable, Equatable {
    let vendorID: Int
    let productID: Int
    let label: String

    var hexID: String {
        String(format: "0x%04X:0x%04X", vendorID, productID)
    }
}

struct AppConfig: Codable {
    var displayNameMatch: String?
    var selfInput: UInt16
    var otherInput: UInt16
    var switchOnAttach: Bool
    var switchOnDetach: Bool
    var switchOnStartupIfConnected: Bool
    var skipIfAlreadyOnTarget: Bool
    var attachDebounceMs: Int
    var detachDebounceMs: Int
    var cooldownMs: Int
    var writeCount: Int
    var watchDevices: [USBDeviceFilter]

    static var defaultConfigURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("kvm-display-switch", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    static func load(from url: URL) throws -> AppConfig {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(AppConfig.self, from: data)
    }

    func save(to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

func parseInputCode(_ raw: String) -> UInt16? {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch lower {
    case "dp1", "displayport1": return 0x0F
    case "dp2", "displayport2": return 0x10
    case "hdmi1": return 0x11
    case "hdmi2": return 0x12
    case "usbc", "usb-c", "typec": return 0x1B
    default:
        if lower.hasPrefix("0x") {
            return UInt16(lower.dropFirst(2), radix: 16)
        }
        return UInt16(lower, radix: 10)
    }
}

func formatInputCode(_ value: UInt16) -> String {
    let hex = String(format: "0x%02X", value)
    let name: String
    switch value {
    case 0x0F: name = "DP1"
    case 0x10: name = "DP2"
    case 0x11: name = "HDMI1"
    case 0x12: name = "HDMI2"
    case 0x1B: name = "USB-C"
    default: name = "Custom"
    }
    return "\(value) (\(hex), \(name))"
}
