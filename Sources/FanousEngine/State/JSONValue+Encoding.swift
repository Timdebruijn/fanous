// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore

extension JSONValue {
    /// Any `Encodable` as a document tree, through `JSONEncoder` and back: not for large values built every tick (the DMX
    /// snapshot at 16 layers took about 40 ms this way, B24; `LiveSnapshot.json` is its direct builder).
    public init<T: Encodable>(encoding value: T) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
    }

    /// The tree as a `Decodable` model: the inverse of `init(encoding:)`, dates included.
    public func decoded<T: Decodable>(as type: T.Type) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: JSONEncoder().encode(self))
    }

    /// The encoder of the JSON text on the wire (WebSocket messages, REST bodies): sorted keys, slashes not escaped.
    static let wireEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// One-line JSON text with `wireEncoder`; "{}" if it does not encode, which a `JSONValue` always does since B316
    /// (a non-finite number as null).
    static func encodeCompact(_ value: JSONValue) -> String {
        String(decoding: (try? wireEncoder.encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
