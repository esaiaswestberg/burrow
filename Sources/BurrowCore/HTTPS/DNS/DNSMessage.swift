/// Just enough of the DNS wire format (RFC 1035) for Burrow's local server:
/// read a one-question query, and write an answer, an empty answer or an error.
struct DNSQuery: Equatable {
    var id: UInt16
    var flags: UInt16
    /// Lowercased, without a trailing dot.
    var name: String
    var type: UInt16
    var qclass: UInt16
    /// The question section as received, echoed in the response.
    var question: [UInt8]

    enum RecordType {
        static let a: UInt16 = 1
        static let aaaa: UInt16 = 28
    }

    enum ResponseCode: UInt16 {
        case noError = 0, formatError = 1, serverFailure = 2, nameError = 3, notImplemented = 4, refused = 5
    }

    /// nil for anything that isn't a plain query with exactly one question.
    static func parse(_ bytes: [UInt8]) -> DNSQuery? {
        guard bytes.count >= 12 else { return nil }
        func u16(_ offset: Int) -> UInt16 { UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]) }
        let flags = u16(2)
        let isResponse = flags & 0x8000 != 0
        let opcode = (flags >> 11) & 0xF
        guard !isResponse, opcode == 0, u16(4) == 1 else { return nil }

        var offset = 12
        var labels: [String] = []
        while true {
            guard offset < bytes.count else { return nil }
            let length = Int(bytes[offset])
            offset += 1
            if length == 0 { break }
            // Queries don't compress their single name; refuse pointers and oddities.
            guard length <= 63, offset + length <= bytes.count else { return nil }
            labels.append(String(decoding: bytes[offset..<offset + length], as: UTF8.self))
            offset += length
        }
        guard offset + 4 <= bytes.count else { return nil }
        let type = u16(offset)
        let qclass = u16(offset + 2)
        offset += 4
        return DNSQuery(id: u16(0), flags: flags, name: labels.joined(separator: ".").lowercased(),
                        type: type, qclass: qclass, question: Array(bytes[12..<offset]))
    }

    /// A response with these address records (A: 4 bytes, AAAA: 16 bytes);
    /// none is an empty answer ("this name exists but has no such record").
    func answer(_ addresses: [[UInt8]], ttl: UInt32 = 5) -> [UInt8] {
        var out = header(code: .noError, answers: addresses.count, authoritative: true)
        out += question
        for address in addresses {
            out += [0xC0, 0x0C] // The name: a pointer to the question's.
            out += Self.bytes(type) + Self.bytes(qclass)
            out += [UInt8(ttl >> 24), UInt8(ttl >> 16 & 0xFF), UInt8(ttl >> 8 & 0xFF), UInt8(ttl & 0xFF)]
            out += Self.bytes(UInt16(address.count)) + address
        }
        return out
    }

    func error(_ code: ResponseCode) -> [UInt8] {
        header(code: code, answers: 0, authoritative: false) + question
    }

    private func header(code: ResponseCode, answers: Int, authoritative: Bool) -> [UInt8] {
        // QR, the query's opcode and RD, RA (Burrow forwards what it doesn't own), the code.
        var responseFlags: UInt16 = 0x8000 | (flags & 0x7900) | 0x0080 | code.rawValue
        if authoritative { responseFlags |= 0x0400 }
        return Self.bytes(id) + Self.bytes(responseFlags) + Self.bytes(1) + Self.bytes(UInt16(answers))
            + Self.bytes(0) + Self.bytes(0)
    }

    static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }

    static let loopbackV4: [UInt8] = [127, 0, 0, 1]
    static let loopbackV6: [UInt8] = Array(repeating: 0, count: 15) + [1]
}
