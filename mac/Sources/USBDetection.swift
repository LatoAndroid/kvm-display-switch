import Foundation

struct USBDetectionResult: Encodable {
    let watchDevices: [USBDeviceFilter]
    let warnings: [String]
}

enum USBDetection {
    struct Instance: Hashable {
        let vendorID, productID: Int64
        let locationID: String?

        init(_ device: USBDevice) {
            vendorID = device.vendorID
            productID = device.productID
            locationID = device.locationID?.lowercased()
        }
    }

    static func missing(from baseline: [USBDevice], in snapshot: [USBDevice]) -> Set<Instance> {
        let counts = Dictionary(grouping: snapshot, by: Instance.init).mapValues(\.count)
        return Set(Dictionary(grouping: baseline, by: Instance.init).compactMap { instance, devices in
            devices.count > counts[instance, default: 0] ? instance : nil
        })
    }

    static func recommend(baseline: [USBDevice], away: [USBDevice], returned: [USBDevice]) -> USBDetectionResult {
        let moved = missing(from: baseline, in: away).subtracting(missing(from: baseline, in: returned))
        var candidates: [(filter: USBDeviceFilter, rank: Int)] = []
        var warnings: [String] = []
        let devices = baseline.filter { moved.contains(Instance($0)) }
        let hubFallback = devices.allSatisfy { $0.isHub == true }
        for device in devices {
            guard (1...65535).contains(device.vendorID), (1...65535).contains(device.productID) else { continue }
            let pair = USBDeviceFilter(vendorID: device.vendorID, productID: device.productID)
            var filter = pair
            if away.contains(where: { $0.matches(pair) }) {
                let location = device.locationID
                let scoped = USBDeviceFilter(vendorID: pair.vendorID, productID: pair.productID, locationID: location)
                guard location != nil, baseline.filter({ $0.matches(scoped) }).count == 1,
                      returned.filter({ $0.matches(scoped) }).count == 1,
                      !away.contains(where: { $0.matches(scoped) }) else {
                    let warning = "USB \(device.usbIDs) has another matching device that stays connected. No unique port could be verified."
                    if !warnings.contains(warning) { warnings.append(warning) }
                    continue
                }
                filter = scoped
            }
            candidates.append((filter, device.isHub.map { $0 ? 2 : 0 } ?? 1))
        }
        let ordered = candidates.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
        var seen: Set<USBDeviceFilter> = []
        let filters = ordered.compactMap { item -> USBDeviceFilter? in
            let candidate = item.element
            guard candidate.rank < 2 || hubFallback, seen.insert(candidate.filter).inserted else { return nil }
            return candidate.filter
        }
        guard replays(filters, baseline: baseline, away: away, returned: returned) else {
            if !filters.isEmpty { warnings.append("The USB choices did not pass the switch test.") }
            return USBDetectionResult(watchDevices: [], warnings: warnings)
        }
        return USBDetectionResult(watchDevices: filters, warnings: warnings)
    }

    static func replays(_ filters: [USBDeviceFilter], baseline: [USBDevice], away: [USBDevice],
                        returned: [USBDevice]) -> Bool {
        func present(_ devices: [USBDevice]) -> Bool {
            devices.contains { device in filters.contains(where: device.matches) }
        }
        return present(baseline) && !present(away) && present(returned)
    }

    static func capture(baseline: [USBDevice], seconds: Int, filter: USBDeviceFilter? = nil,
                        snapshot: () throws -> [USBDevice] = USBInventory.snapshot,
                        now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                        pause: () -> Void = { Thread.sleep(forTimeInterval: 0.25) })
        -> (away: [USBDevice], returned: [USBDevice])? {
        let watched = filter.map { filter in baseline.filter { $0.matches(filter) } } ?? baseline
        let deadline = now() + Double(seconds)
        var previous: Set<Instance> = []
        var away: [USBDevice]?
        var returnedCount = 0
        while now() < deadline {
            if let current = try? snapshot(), now() < deadline {
                let missing = missing(from: watched, in: current)
                let absent = filter.map { filter in !current.contains(where: { $0.matches(filter) }) } ?? !missing.isEmpty
                if let away {
                    if filter == nil ? previous.isDisjoint(with: missing) : !absent { returnedCount += 1 }
                    else { returnedCount = 0 }
                    if returnedCount == 2 { return (away, current) }
                } else {
                    if absent && !missing.isEmpty && missing == previous { away = current }
                    previous = absent ? missing : []
                }
            }
            pause()
        }
        return nil
    }
}
