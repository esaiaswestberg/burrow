/// A coding key for arbitrary string keys (sorted dictionaries, error paths).
struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(_ string: String) {
        self.stringValue = string
        self.intValue = nil
    }

    init?(stringValue: String) { self.init(stringValue) }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

/// Records whether decoding had to invent ids for entries that had none, so the
/// store can write them back and keep them stable across launches.
final class GeneratedIDTracker: @unchecked Sendable {
    // Only touched synchronously during a single decode call.
    var count = 0

    static let userInfoKey = CodingUserInfoKey(rawValue: "burrow.generatedIDTracker")!
}

extension KeyedDecodingContainer {
    func decodeEntityID(forKey key: Key, decoder: any Decoder) throws -> EntityID {
        if let id = try decodeIfPresent(EntityID.self, forKey: key) {
            return id
        }
        (decoder.userInfo[GeneratedIDTracker.userInfoKey] as? GeneratedIDTracker)?.count += 1
        return .generate()
    }
}
