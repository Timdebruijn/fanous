// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

fileprivate typealias PatchError = JSONPatch.PatchError

/// A JSON document. Numbers are `Double`; whole numbers within ±2^53 encode without a fractional part, a non-finite
/// number as null.
public enum JSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// As synthesised, except that two NaN numbers are equal: a NaN in `live` is then not a change on every update.
    public static func == (a: JSONValue, b: JSONValue) -> Bool {
        switch (a, b) {
        case (.null, .null): true
        case let (.bool(x), .bool(y)): x == y
        case let (.number(x), .number(y)): x == y || (x.isNaN && y.isNaN)
        case let (.string(x), .string(y)): x == y
        case let (.array(x), .array(y)): x == y
        case let (.object(x), .object(y)): x == y
        default: false
        }
    }

    /// A document from the network (a WebSocket message, a REST body), a project file or `settings.json` (read before a
    /// machine setting is written back into it), refused when its arrays and objects nest deeper than `depthLimit`.
    /// Decoding recurses once per level, and on a connection's queue (a 512 KB GCD thread) about 300 levels overflowed the
    /// stack in a debug build, before authentication (B332). `JSONDecoder` itself refused 600 levels but not 300.
    public static func network(_ data: Data) throws -> JSONValue {
        var depth = 0, inString = false, escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                guard depth <= depthLimit else {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "nested deeper than \(depthLimit)"))
                }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            default: break
            }
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .number(Double(v))
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else if let v = try? c.decode([String: JSONValue].self) {
            self = .object(v)
        } else if c.decodeNil() {
            self = .null
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v):
            if !v.isFinite {
                try c.encodeNil()  // JSON has no NaN or infinity; JSONEncoder would throw for the whole document (B316)
            } else if v.rounded() == v, abs(v) <= 9_007_199_254_740_992 {  // 2^53
                try c.encode(Int64(v))
            } else {
                try c.encode(v)
            }
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

/// Lets `["message": "slot \(n)"]` build a `.string`.
extension JSONValue: ExpressibleByStringInterpolation {
    public init(stringInterpolation: DefaultStringInterpolation) {
        self = .string(String(stringInterpolation: stringInterpolation))
    }
}

// MARK: - Accessors

extension JSONValue {
    public var object: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public var array: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var string: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var double: Double? {
        if case .number(let v) = self { return v }
        return nil
    }

    /// The number as an `Int`, only if it is a whole number that fits.
    public var int: Int? {
        if case .number(let v) = self { return Int(exactly: v) }
        return nil
    }

    public var bool: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        object?[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard let a = array, a.indices.contains(index) else { return nil }
        return a[index]
    }

    /// The value at `pointer`, or nil if the path does not resolve. A present JSON `null` is `.null`, not nil.
    public subscript(pointer: JSONPointer) -> JSONValue? {
        var current = self
        for token in pointer.tokens {
            switch current {
            case .object(let o):
                guard let next = o[token] else { return nil }
                current = next
            case .array(let a):
                guard let i = JSONPointer.arrayIndex(token), i < a.count else { return nil }
                current = a[i]
            default:
                return nil
            }
        }
        return current
    }
}

// MARK: - Editing

extension JSONValue {
    /// Writes `value` at `pointer`. Missing object members along the path are created as empty objects (arrays are
    /// never created or extended implicitly). An existing array element is replaced; the token `-` appends.
    /// Throws without modifying `self`.
    public mutating func set(_ value: JSONValue, at pointer: JSONPointer) throws {
        try perform(.set(value), at: pointer)
    }

    /// Removes the object member or array element at `pointer`. Throws without modifying `self`.
    public mutating func remove(at pointer: JSONPointer) throws {
        try perform(.remove, at: pointer)
    }

    enum Edit {
        case add(JSONValue)  // RFC 6902 add: object member set/replaced, array element inserted or appended
        case replace(JSONValue)  // target must exist
        case set(JSONValue)  // like add, but replaces an array element and creates missing intermediate objects
        case remove  // target must exist
    }

    /// How deep a document may nest, the root counting as 1: far over the engine's own (a mask point of a slice in a
    /// mapping preset is 11 deep in the project). Every write checks it (`perform`), so a client cannot build a deeper
    /// document through a path (`project.set` under `/ui`, `output.set`, `timecode.set`) or a value: past about 170
    /// levels encoding the document (autosave, a version, the patch broadcast) overflowed a 512 KB GCD thread's stack
    /// and took the engine down, in a release build (B332). `network(_:)` refuses deeper input before decoding it, a
    /// project file too (`ProjectDocument.load`).
    public static let depthLimit = 64

    /// Whether `self` nests deeper than `limit` levels (a scalar is 0, `[]` and `{}` are 1). Stops at the limit, so it
    /// recurses at most `limit + 1` deep whatever the document.
    public func nests(deeperThan limit: Int) -> Bool {
        switch self {
        case .array(let a): limit < 1 || a.contains { $0.nests(deeperThan: limit - 1) }
        case .object(let o): limit < 1 || o.values.contains { $0.nests(deeperThan: limit - 1) }
        default: false
        }
    }

    // ponytail: rebuilds (copies) each container on the path; fine for small documents, in-place mutation if not.
    mutating func perform(_ edit: Edit, at path: JSONPointer) throws {
        switch edit {
        case .add(let v), .replace(let v), .set(let v):
            // the value lands at depth `tokens.count` (the root is level 1 and holds depth-1 values)
            let room = Self.depthLimit - path.tokens.count
            guard room >= 0, !v.nests(deeperThan: room) else { throw PatchError.tooDeep(path) }
        case .remove: break
        }
        guard let last = path.tokens.last else {
            switch edit {
            case .add(let v), .replace(let v), .set(let v): self = v
            case .remove: throw PatchError.unsupportedOperation("remove at the document root")
            }
            return
        }
        let createMissing: Bool
        if case .set = edit { createMissing = true } else { createMissing = false }
        self = try edited(edit, walking: path.tokens.dropLast(), to: last, path: path, createMissing: createMissing)
    }

    private func edited(
        _ edit: Edit, walking tokens: ArraySlice<String>, to last: String, path: JSONPointer, createMissing: Bool
    ) throws -> JSONValue {
        guard let token = tokens.first else { return try applying(edit, token: last, path: path) }
        let rest = tokens.dropFirst()
        switch self {
        case .object(var o):
            let child: JSONValue
            if let existing = o[token] {
                child = existing
            } else if createMissing {
                child = .object([:])
            } else {
                throw PatchError.missingPath(path)
            }
            o[token] = try child.edited(edit, walking: rest, to: last, path: path, createMissing: createMissing)
            return .object(o)
        case .array(var a):
            let i = try Self.existingIndex(token, count: a.count, path: path)
            a[i] = try a[i].edited(edit, walking: rest, to: last, path: path, createMissing: createMissing)
            return .array(a)
        default:
            throw PatchError.notAContainer(path)
        }
    }

    /// `self` is the parent container; applies `edit` to its child `token`.
    private func applying(_ edit: Edit, token: String, path: JSONPointer) throws -> JSONValue {
        switch self {
        case .object(var o):
            switch edit {
            case .add(let v), .set(let v):
                o[token] = v
            case .replace(let v):
                guard o.keys.contains(token) else { throw PatchError.missingPath(path) }
                o[token] = v
            case .remove:
                guard o.keys.contains(token) else { throw PatchError.missingPath(path) }
                o.removeValue(forKey: token)
            }
            return .object(o)
        case .array(var a):
            switch edit {
            case .add(let v):
                if token == "-" {
                    a.append(v)
                } else {
                    guard let i = JSONPointer.arrayIndex(token), i <= a.count else { throw PatchError.invalidIndex(path) }
                    a.insert(v, at: i)
                }
            case .set(let v):
                if token == "-" {
                    a.append(v)
                } else {
                    a[try Self.existingIndex(token, count: a.count, path: path)] = v
                }
            case .replace(let v):
                a[try Self.existingIndex(token, count: a.count, path: path)] = v
            case .remove:
                a.remove(at: try Self.existingIndex(token, count: a.count, path: path))
            }
            return .array(a)
        default:
            throw PatchError.notAContainer(path)
        }
    }

    /// Index of an existing element: malformed (or `-`) is `invalidIndex`, well-formed but out of range `missingPath`.
    private static func existingIndex(_ token: String, count: Int, path: JSONPointer) throws -> Int {
        guard let i = JSONPointer.arrayIndex(token) else { throw PatchError.invalidIndex(path) }
        guard i < count else { throw PatchError.missingPath(path) }
        return i
    }
}

// MARK: - JSON Pointer (RFC 6901)

public struct JSONPointer: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public enum ParseError: Error, Equatable {
        case missingLeadingSlash
        case invalidEscape
    }

    /// Unescaped reference tokens; empty for the root (whole document).
    public let tokens: [String]

    public init(tokens: [String]) {
        self.tokens = tokens
    }

    /// Parses `""` (root) or `"/a/b"`. `~1` is `/`, `~0` is `~`; any other `~` sequence is an error.
    /// Note: `JSONPointer("/x")` with a string *literal* argument calls `init(stringLiteral:)` (which traps on
    /// invalid input), not this initializer. Pass a `String` variable to get the throwing parse.
    public init(_ string: String) throws {
        let scalars = string.unicodeScalars
        guard let first = scalars.first else {
            tokens = []
            return
        }
        guard first == "/" else { throw ParseError.missingLeadingSlash }
        tokens = try scalars.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(Self.unescape)
    }

    /// For literals in code; an invalid literal is a programmer error.
    public init(stringLiteral value: String) {
        do { try self.init(value) } catch { preconditionFailure("Invalid JSON pointer literal: \(value)") }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let string = try c.decode(String.self)
        do {
            try self.init(string)
        } catch {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid JSON pointer: \(string)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }

    public var description: String {
        tokens.map { "/" + Self.escape($0) }.joined()
    }

    public func appending(_ token: String) -> JSONPointer {
        JSONPointer(tokens: tokens + [token])
    }

    /// A decimal array index without leading zeros (RFC 6901 §4). `-` and anything else is nil.
    static func arrayIndex(_ token: String) -> Int? {
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard token == "0" || token.utf8.first != 0x30 else { return nil }
        return Int(token)
    }

    private static func unescape(_ token: Substring.UnicodeScalarView) throws -> String {
        var out = String.UnicodeScalarView()
        var it = token.makeIterator()
        while let c = it.next() {
            guard c == "~" else {
                out.append(c)
                continue
            }
            switch it.next() {
            case "0"?: out.append("~")
            case "1"?: out.append("/")
            default: throw ParseError.invalidEscape
            }
        }
        return String(out)
    }

    /// `.literal`: without it, a `~` or `/` followed by a combining mark is not replaced.
    private static func escape(_ token: String) -> String {
        token.replacingOccurrences(of: "~", with: "~0", options: .literal)
            .replacingOccurrences(of: "/", with: "~1", options: .literal)
    }
}
