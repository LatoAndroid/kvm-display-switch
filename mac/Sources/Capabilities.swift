import Foundation

struct CapabilitiesResult {
    let status: String
    var inputs: [UInt16] = []
    var error: String? = nil

    static func parse(_ text: String) -> Self {
        let tokens = text.replacingOccurrences(of: "(", with: " ( ")
            .replacingOccurrences(of: ")", with: " ) ").split(whereSeparator: \.isWhitespace)
        let root = tokens.first == "(" ? 1 : 0
        var index = root
        var depth = root
        var inVcp = false
        var sawInputList = false
        var inputs: [UInt16] = []
        var seen: Set<UInt16> = []
        while index < tokens.count && depth >= root {
            let token = tokens[index].lowercased()
            let opens = index + 1 < tokens.count && tokens[index + 1] == "("
            if depth == root && token == "vcp" && opens {
                inVcp = true
                sawInputList = false
            } else if depth == root + 1 && inVcp && token == "60" && opens {
                sawInputList = true
                index += 2
                let start = index
                while index < tokens.count && tokens[index] != ")" {
                    let value = tokens[index]
                    guard value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                          let code = UInt16(value, radix: 16) else { return malformed }
                    if seen.insert(code).inserted { inputs.append(code) }
                    index += 1
                }
                guard index < tokens.count && index > start else { return malformed }
            } else if token == "(" {
                depth += 1
            } else if token == ")" {
                depth -= 1
                if depth == root { inVcp = false }
            }
            index += 1
        }
        if inVcp && sawInputList { return malformed }
        return Self(status: inputs.isEmpty ? "unsupported" : "ok", inputs: inputs)
    }

    private static let malformed = Self(status: "malformed", error: "The monitor returned an invalid VCP 0x60 input list.")
}
