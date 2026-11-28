import Foundation
import IOKit

struct ExternalDisplay {
    let metadata: DisplayMetadata
    let service: IOAVService?
}

struct DisplayMetadata {
    var name: String?
    var manufacturer: String?
    var productID: Int64?
    var serial: UInt64?

    func serialText(show: Bool) -> String {
        serial.map { show ? String($0) : "****" } ?? "unknown"
    }

    func matches(_ selector: MonitorMatch?) -> Bool {
        guard let selector else { return true }
        if let expected = selector.nameContains {
            guard let name, expected.isEmpty || name.range(of: expected, options: .caseInsensitive) != nil else { return false }
        }
        if let expected = selector.manufacturerID, manufacturer?.caseInsensitiveCompare(expected) != .orderedSame {
            return false
        }
        return selector.productID.map { $0 == productID } ?? true
    }
}

extension MonitorMatch {
    init(_ metadata: DisplayMetadata) {
        self.init(nameContains: metadata.name, manufacturerID: metadata.manufacturer, productID: metadata.productID)
    }

    static func uniqueSetupMatches(in displays: [DisplayMetadata]) -> [MonitorMatch?] {
        displays.map { display in
            let match = MonitorMatch(display)
            return displays.filter { $0.matches(match) }.count == 1 ? match : nil
        }
    }
}

func registryProperty(_ entry: io_registry_entry_t, _ name: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

enum DisplayPipeline {
    static func key(controller: String, endpoints: [String]) -> String? {
        guard controller.range(of: #"^dcpext[0-9]+\z"#, options: .regularExpression) != nil else { return nil }
        let key = "disp" + controller.dropFirst(3)
        let namedKeys = endpoints.compactMap { name -> String? in
            let prefix = String(name.prefix(while: { $0 != ":" }))
            return prefix.range(of: #"^dispext[0-9]+\z"#, options: .regularExpression) == nil ? nil : prefix
        }
        // 如有端点名称，其管线编号必须与控制器一致。
        return namedKeys.allSatisfy { $0 == key } ? key : nil
    }

    static func siblingIndex(for key: String, among siblings: [String?],
                             parent: String?, grandparent: String? = nil) -> Int? {
        guard parent == "arm-io" || grandparent == "arm-io" else { return nil }
        let matches = siblings.indices.filter { siblings[$0] == key }
        return matches.count == 1 ? matches[0] : nil
    }
}

enum DDCClient {
    static let inputCode: UInt8 = 0x60
    private static let address: UInt32 = 0x37
    private static let writeOffset: UInt32 = 0x51

    static func displays() throws -> [ExternalDisplay] {
        guard let matching = IOServiceMatching("DCPAVServiceProxy") else { throw AppError("cannot match display services") }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            throw AppError("cannot enumerate display services")
        }
        defer { IOObjectRelease(iterator) }
        var displays: [ExternalDisplay] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard registryProperty(service, "Location") as? String == "External" else { continue }
            let av = IOAVServiceCreateWithService(kCFAllocatorDefault, service)?.takeRetainedValue()
            displays.append(ExternalDisplay(metadata: metadata(for: service), service: av))
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw AppError("display topology changed during enumeration") }
        return displays
    }

    static func select(_ selector: MonitorMatch?) throws -> ExternalDisplay {
        let matches = try displays().filter { $0.metadata.matches(selector) }
        guard matches.count == 1 else {
            throw AppError(matches.isEmpty ? "no external display matches the selector" : "display selector is ambiguous")
        }
        return matches[0]
    }

    static func getVCP(_ display: ExternalDisplay, code: UInt8, current: () -> Bool = { true }) throws -> UInt16 {
        for attempt in 0..<5 {
            if let packet = try exchange(display, request: [0x82, 0x01, code], size: 12, delay: 45_000, current: current),
               let value = try parseVCP(packet, code: code) { return value }
            if attempt < 4 { usleep(40_000) }
        }
        throw AppError(String(format: "no valid DDC/CI reply for VCP 0x%02X", code))
    }

    static func parseVCP(_ packet: [UInt8], code: UInt8) throws -> UInt16? {
        guard packet.count >= 11, packet[0] == 0x6E, packet[1] == 0x88, packet[2] == 0x02,
              packet[4] == code, packet[..<10].reduce(0x50, ^) == packet[10] else { return nil }
        guard packet[3] == 0 else {
            throw AppError(String(format: "monitor rejected VCP 0x%02X (result 0x%02X)", code, packet[3]))
        }
        return word(packet[8], packet[9])
    }

    static func setVCP(_ display: ExternalDisplay, code: UInt8, value: UInt16, count: Int = 1,
                       current: () -> Bool = { true }, begin: () -> Bool = { true }) throws {
        guard let service = display.service else { throw AppError("cannot open external display service") }
        let packet: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
        for _ in 0..<count {
            var sent = false
            for attempt in 0..<3 {
                try requireCurrent(current)
                try requireCurrent(begin)
                if write(service, packet) {
                    sent = true
                    break
                }
                if attempt < 2 { usleep(25_000) }
            }
            guard sent else { throw AppError("DDC/CI write failed") }
            usleep(50_000)
        }
    }

    static func getCapabilities(_ display: ExternalDisplay, maxBytes: Int = 2048) throws -> String {
        try readCapabilities(maxBytes: maxBytes) { offset in
            let request: [UInt8] = [0x83, 0xF3, UInt8(offset >> 8), UInt8(truncatingIfNeeded: offset)]
            for attempt in 0..<5 {
                if let packet = try exchange(display, request: request, size: 38, delay: 55_000, current: { true }),
                   let chunk = parseCapabilities(packet, offset: offset) { return chunk }
                if attempt < 4 { usleep(40_000) }
            }
            throw AppError("invalid DDC/CI capabilities reply at offset \(offset)")
        }
    }

    static func readCapabilities(maxBytes: Int, chunk: (UInt16) throws -> [UInt8]) throws -> String {
        guard (0...Int(UInt16.max)).contains(maxBytes) else { throw AppError("invalid capabilities byte limit") }
        var bytes: [UInt8] = []
        while true {
            let next = try chunk(UInt16(bytes.count))
            if next.isEmpty { return String(decoding: bytes, as: UTF8.self) }
            guard next.count <= maxBytes - bytes.count else { throw AppError("DDC/CI capabilities exceed byte limit") }
            bytes.append(contentsOf: next)
        }
    }

    static func parseCapabilities(_ packet: [UInt8], offset: UInt16) -> [UInt8]? {
        guard packet.count >= 6, packet[0] == 0x6E, packet[1] & 0x80 != 0, packet[2] == 0xE3,
              word(packet[3], packet[4]) == offset else { return nil }
        let length = Int(packet[1] & 0x7F)
        let checksum = length + 2
        guard length >= 3, checksum < packet.count, packet[..<checksum].reduce(0x50, ^) == packet[checksum] else {
            return nil
        }
        return Array(packet[5..<checksum])
    }

    private static func word(_ high: UInt8, _ low: UInt8) -> UInt16 {
        (UInt16(high) << 8) | UInt16(low)
    }

    private static func exchange(_ display: ExternalDisplay, request: [UInt8], size: Int, delay: useconds_t,
                                 current: () -> Bool) throws -> [UInt8]? {
        try requireCurrent(current)
        guard let service = display.service else { throw AppError("cannot open external display service") }
        guard write(service, request) else { usleep(35_000); return nil }
        usleep(delay)
        try requireCurrent(current)
        var response = [UInt8](repeating: 0, count: size)
        let result = response.withUnsafeMutableBytes {
            IOAVServiceReadI2C(service, address, 0, $0.baseAddress, UInt32($0.count))
        }
        return result == KERN_SUCCESS ? response : nil
    }

    private static func write(_ service: IOAVService, _ payload: [UInt8]) -> Bool {
        var packet = payload + [payload.reduce(0x6E ^ 0x51, ^)]
        return packet.withUnsafeMutableBytes {
            IOAVServiceWriteI2C(service, address, writeOffset, $0.baseAddress, UInt32($0.count))
        } == KERN_SUCCESS
    }

    private static func readMetadata(_ entry: io_registry_entry_t) -> DisplayMetadata? {
        guard let attributes = registryProperty(entry, "DisplayAttributes") as? [String: Any],
              let product = attributes["ProductAttributes"] as? [String: Any] else { return nil }
        return DisplayMetadata(name: product["ProductName"] as? String, manufacturer: product["ManufacturerID"] as? String,
                               productID: (product["ProductID"] as? NSNumber)?.int64Value,
                               serial: (product["SerialNumber"] as? NSNumber)?.uint64Value)
    }

    private static func metadata(for service: io_service_t) -> DisplayMetadata {
        var node = service
        IOObjectRetain(node)
        defer { IOObjectRelease(node) }
        var endpoints: [String] = []
        while IOObjectConformsTo(node, "IOPCIDevice") == 0 && IOObjectConformsTo(node, "IOPlatformExpertDevice") == 0 {
            let name = registryName(node)
            if let name, name.hasPrefix("dcpext") {
                guard let key = DisplayPipeline.key(controller: name, endpoints: endpoints),
                      let metadata = pipelineMetadata(controller: node, service: service, key: key) else { break }
                return metadata
            }
            if name == "arm-io" { break }
            if let name { endpoints.append(name) }
            if let epic = registryProperty(node, "EPICName") as? String { endpoints.append(epic) }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(node)
            node = parent
        }
        return DisplayMetadata()
    }

    private static func registryName(_ entry: io_registry_entry_t) -> String? {
        var name = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &name) == KERN_SUCCESS else { return nil }
        return String(cString: name)
    }

    private static func pipelineMetadata(controller: io_registry_entry_t, service: io_service_t,
                                         key: String) -> DisplayMetadata? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(controller, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        // IOService 平面可能在 arm-io 和这一组兄弟节点之间插入驱动层。
        let parentName = registryName(parent)
        var grandparentName: String?
        var grandparent: io_registry_entry_t = 0
        if IORegistryEntryGetParentEntry(parent, kIOServicePlane, &grandparent) == KERN_SUCCESS {
            grandparentName = registryName(grandparent)
            IOObjectRelease(grandparent)
        }
        guard let siblings = children(of: parent, recursive: false) else { return nil }
        defer { siblings.forEach { IOObjectRelease($0) } }
        guard let index = DisplayPipeline.siblingIndex(for: key, among: siblings.map(registryName),
                                                       parent: parentName, grandparent: grandparentName),
              let controllerChildren = children(of: controller, recursive: true) else { return nil }
        defer { controllerChildren.forEach { IOObjectRelease($0) } }
        // 只接受 arm-io 下同编号的兄弟节点，以及两侧各自唯一的服务与 framebuffer。
        let services = controllerChildren.filter { IOObjectConformsTo($0, "DCPAVServiceProxy") != 0 }
        guard services.count == 1, IOObjectIsEqualTo(services[0], service) != 0,
              let descendants = children(of: siblings[index], recursive: true) else { return nil }
        defer { descendants.forEach { IOObjectRelease($0) } }
        let framebuffers = descendants.filter { IOObjectConformsTo($0, "IOMobileFramebufferShim") != 0 }
        return framebuffers.count == 1 ? readMetadata(framebuffers[0]) : nil
    }

    private static func children(of root: io_registry_entry_t, recursive: Bool) -> [io_registry_entry_t]? {
        var iterator: io_iterator_t = 0
        let options = recursive ? IOOptionBits(kIORegistryIterateRecursively) : 0
        guard IORegistryEntryCreateIterator(root, kIOServicePlane, options, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var children: [io_registry_entry_t] = []
        while case let child = IOIteratorNext(iterator), child != 0 {
            children.append(child)
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            children.forEach { IOObjectRelease($0) }
            return nil
        }
        return children
    }
}
