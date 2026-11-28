import Foundation
import IOKit

struct ExternalDisplay {
    let index: Int
    let registryID: UInt64
    let location: String
    let productName: String?
    let manufacturerID: String?
    let productID: Int?
    let serialNumber: Int?
    let transport: String?
    let avService: IOAVService
}

struct VCPReadResult {
    let code: UInt8
    let resultCode: UInt8
    let vcpType: UInt8
    let currentValue: UInt16
    let maxValue: UInt16
    let checksumValid: Bool
    let rawBytes: [UInt8]
}

final class DDCClient {
    static let ddcChipAddress: UInt32 = 0x37
    static let ddcWriteOffset: UInt32 = 0x51
    static let ddcReadOffset: UInt32 = 0x00

    static let vcpBrightness: UInt8 = 0x10
    static let vcpInputSource: UInt8 = 0x60

    static func listExternalDisplays() -> [ExternalDisplay] {
        var results: [ExternalDisplay] = []
        guard let matching = IOServiceMatching("DCPAVServiceProxy") else {
            return results
        }

        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return results
        }
        defer { IOObjectRelease(iterator) }

        var idx = 0
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            let location = readStringProperty(service, key: "Location") ?? "Unknown"
            if location != "External" {
                continue
            }

            guard let avService = IOAVServiceCreateWithService(kCFAllocatorDefault, service)?.takeRetainedValue() else {
                continue
            }

            var regID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &regID)

            let meta = findDisplayMetadata(startingFrom: service)
            results.append(ExternalDisplay(
                index: idx,
                registryID: regID,
                location: location,
                productName: meta.productName,
                manufacturerID: meta.manufacturerID,
                productID: meta.productID,
                serialNumber: meta.serialNumber,
                transport: meta.transport,
                avService: avService
            ))
            idx += 1
        }

        return results
    }

    static func findTargetDisplay(nameMatch: String?) -> ExternalDisplay? {
        let displays = listExternalDisplays()
        guard !displays.isEmpty else { return nil }
        if let nameMatch = nameMatch, !nameMatch.isEmpty {
            let needle = nameMatch.lowercased()
            if let matched = displays.first(where: {
                ($0.productName?.lowercased().contains(needle) ?? false) ||
                ($0.manufacturerID?.lowercased().contains(needle) ?? false)
            }) {
                return matched
            }
        }
        return displays.first
    }

    static func getVCP(display: ExternalDisplay, code: UInt8, retries: Int = 5) -> VCPReadResult? {
        var req: [UInt8] = [0x82, 0x01, code, 0x00]
        req[3] = writeChecksum(payload: Array(req[0..<3]))

        var lastValid: VCPReadResult? = nil

        for attempt in 0..<retries {
            let wkr = req.withUnsafeMutableBytes { buf in
                IOAVServiceWriteI2C(display.avService, ddcChipAddress, ddcWriteOffset, buf.baseAddress, UInt32(buf.count))
            }
            if wkr != KERN_SUCCESS {
                usleep(30_000)
                continue
            }

            usleep(45_000)

            var resp = [UInt8](repeating: 0, count: 12)
            let rkr = resp.withUnsafeMutableBytes { buf in
                IOAVServiceReadI2C(display.avService, ddcChipAddress, ddcReadOffset, buf.baseAddress, UInt32(buf.count))
            }
            if rkr != KERN_SUCCESS {
                usleep(30_000)
                continue
            }

            if resp[0] == 0x6E && resp[2] == 0x02 && resp[4] == code {
                var xorCheck: UInt8 = 0x50
                for i in 0..<10 {
                    xorCheck ^= resp[i]
                }
                let checksumOK = (xorCheck == resp[10])
                let maxVal = (UInt16(resp[6]) << 8) | UInt16(resp[7])
                let curVal = (UInt16(resp[8]) << 8) | UInt16(resp[9])
                let parsed = VCPReadResult(
                    code: resp[4],
                    resultCode: resp[3],
                    vcpType: resp[5],
                    currentValue: curVal,
                    maxValue: maxVal,
                    checksumValid: checksumOK,
                    rawBytes: resp
                )
                if checksumOK {
                    return parsed
                }
                lastValid = parsed
            }

            if attempt < retries - 1 {
                usleep(35_000)
            }
        }

        return lastValid
    }

    static func setVCP(display: ExternalDisplay, code: UInt8, value: UInt16, writeCount: Int = 2, retries: Int = 3) -> Bool {
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var packet: [UInt8] = [0x84, 0x03, code, hi, lo, 0x00]
        packet[5] = writeChecksum(payload: Array(packet[0..<5]))

        let totalWrites = max(1, writeCount)
        var succeededWrites = 0

        for _ in 0..<totalWrites {
            var writeOK = false
            for _ in 0..<retries {
                let kr = packet.withUnsafeMutableBytes { buf in
                    IOAVServiceWriteI2C(display.avService, ddcChipAddress, ddcWriteOffset, buf.baseAddress, UInt32(buf.count))
                }
                if kr == KERN_SUCCESS {
                    writeOK = true
                    break
                }
                usleep(20_000)
            }
            if writeOK {
                succeededWrites += 1
            }
            usleep(15_000)
        }

        return succeededWrites > 0
    }

    static func getCapabilities(display: ExternalDisplay, maxBytes: Int = 2048) -> String? {
        var collected: [UInt8] = []
        var offset: UInt16 = 0

        while Int(offset) < maxBytes {
            var req: [UInt8] = [
                0x83,
                0xF3,
                UInt8((offset >> 8) & 0xFF),
                UInt8(offset & 0xFF),
                0x00
            ]
            req[4] = writeChecksum(payload: Array(req[0..<4]))

            var chunk: [UInt8]? = nil
            var reachedEnd = false

            for _ in 0..<5 {
                let wkr = req.withUnsafeMutableBytes { buf in
                    IOAVServiceWriteI2C(display.avService, ddcChipAddress, ddcWriteOffset, buf.baseAddress, UInt32(buf.count))
                }
                if wkr != KERN_SUCCESS {
                    usleep(30_000)
                    continue
                }

                usleep(55_000)

                var resp = [UInt8](repeating: 0, count: 38)
                let rkr = resp.withUnsafeMutableBytes { buf in
                    IOAVServiceReadI2C(display.avService, ddcChipAddress, ddcReadOffset, buf.baseAddress, UInt32(buf.count))
                }
                if rkr != KERN_SUCCESS {
                    usleep(30_000)
                    continue
                }

                guard resp[0] == 0x6E, (resp[1] & 0x80) != 0, resp[2] == 0xE3 else {
                    usleep(35_000)
                    continue
                }

                let len = Int(resp[1] & 0x7F)
                if len < 3 || (len + 2) >= resp.count {
                    usleep(35_000)
                    continue
                }

                let respOffset = (UInt16(resp[3]) << 8) | UInt16(resp[4])
                if respOffset != offset {
                    usleep(35_000)
                    continue
                }

                let dataLen = len - 3
                if dataLen == 0 {
                    reachedEnd = true
                    break
                }

                var xorCheck: UInt8 = 0x50
                for i in 0..<(len + 2) {
                    xorCheck ^= resp[i]
                }
                if xorCheck != resp[len + 2] {
                    usleep(35_000)
                    continue
                }

                chunk = Array(resp[5..<(5 + dataLen)])
                break
            }

            if reachedEnd {
                break
            }
            guard let bytes = chunk, !bytes.isEmpty else {
                break
            }
            collected.append(contentsOf: bytes)
            offset = UInt16(collected.count)
        }

        guard !collected.isEmpty else { return nil }
        return String(bytes: collected, encoding: .ascii) ?? String(decoding: collected, as: UTF8.self)
    }

    private static func writeChecksum(payload: [UInt8]) -> UInt8 {
        // DDC/CI write checksum: 0x6E (slave write addr) ^ 0x51 (source addr) ^ payload bytes
        var chk: UInt8 = 0x6E ^ 0x51
        for b in payload {
            chk ^= b
        }
        return chk
    }

    private static func readStringProperty(_ entry: io_registry_entry_t, key: String) -> String? {
        guard let cfVal = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return cfVal as? String
    }

    private struct DisplayMeta {
        var productName: String?
        var manufacturerID: String?
        var productID: Int?
        var serialNumber: Int?
        var transport: String?
    }

    private static func findDisplayMetadata(startingFrom service: io_service_t) -> DisplayMeta {
        // Walk up to find the parent dispext/arm-io controller, then inspect nearby IOMobileFramebuffer nodes
        var current: io_registry_entry_t = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<8 {
            if let meta = extractDisplayAttributes(from: current) {
                return meta
            }
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) != KERN_SUCCESS {
                break
            }
            // Check children of this parent in case IOMobileFramebufferShim is a sibling branch
            if let siblingMeta = searchSubtreeForDisplayAttributes(root: parent, maxDepth: 4) {
                IOObjectRelease(parent)
                return siblingMeta
            }
            IOObjectRelease(current)
            current = parent
        }

        // Fallback: check any IOMobileFramebufferShim with DisplayAttributes
        return findFirstFramebufferMetadata() ?? DisplayMeta()
    }

    private static func searchSubtreeForDisplayAttributes(root: io_registry_entry_t, maxDepth: Int) -> DisplayMeta? {
        if let meta = extractDisplayAttributes(from: root) {
            return meta
        }
        guard maxDepth > 0 else { return nil }

        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, kIOServicePlane, &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        while true {
            let child = IOIteratorNext(iter)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            if let meta = searchSubtreeForDisplayAttributes(root: child, maxDepth: maxDepth - 1) {
                return meta
            }
        }
        return nil
    }

    private static func findFirstFramebufferMetadata() -> DisplayMeta? {
        guard let matching = IOServiceMatching("IOMobileFramebuffer") else { return nil }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        while true {
            let svc = IOIteratorNext(iter)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }
            if let meta = extractDisplayAttributes(from: svc) {
                return meta
            }
        }
        return nil
    }

    private static func extractDisplayAttributes(from entry: io_registry_entry_t) -> DisplayMeta? {
        guard let attrsCF = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let attrs = attrsCF as? [String: Any],
              let prod = attrs["ProductAttributes"] as? [String: Any] else {
            return nil
        }

        var transportStr: String? = nil
        if let transportCF = IORegistryEntryCreateCFProperty(entry, "Transport" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
           let transport = transportCF as? [String: Any] {
            let up = transport["Upstream"] as? String ?? "?"
            let down = transport["Downstream"] as? String ?? "?"
            transportStr = "\(up)->\(down)"
        }

        return DisplayMeta(
            productName: prod["ProductName"] as? String,
            manufacturerID: prod["ManufacturerID"] as? String,
            productID: prod["ProductID"] as? Int,
            serialNumber: prod["SerialNumber"] as? Int,
            transport: transportStr
        )
    }
}
