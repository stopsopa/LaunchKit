import Foundation

/// A plist-compatible value that keeps dictionary key order (so config.yaml round-trips cleanly).
public enum Value: Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([Value])
    case dict([Pair])

    public struct Pair: Equatable {
        public var key: String
        public var value: Value
        public init(_ key: String, _ value: Value) {
            self.key = key
            self.value = value
        }
    }

    public var typeName: String {
        switch self {
        case .string: return "string"
        case .int: return "integer"
        case .double: return "number"
        case .bool: return "boolean"
        case .array: return "list"
        case .dict: return "mapping"
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var stringArray: [String]? {
        guard case .array(let items) = self else { return nil }
        var out: [String] = []
        for item in items {
            guard let s = item.stringValue else { return nil }
            out.append(s)
        }
        return out
    }

    /// Expands a leading `~` in every string, at any depth. launchd never does this itself.
    public func expandingTilde(home: String) -> Value {
        switch self {
        case .string(let s): return .string(Value.expandTilde(s, home: home))
        case .array(let items): return .array(items.map { $0.expandingTilde(home: home) })
        case .dict(let pairs): return .dict(pairs.map { Pair($0.key, $0.value.expandingTilde(home: home)) })
        default: return self
        }
    }

    public static func expandTilde(_ s: String, home: String) -> String {
        if s == "~" { return home }
        if s.hasPrefix("~/") { return home + s.dropFirst(1) }
        return s
    }

    /// Foundation object suitable for PropertyListSerialization.
    public var plistObject: Any {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .array(let items): return items.map { $0.plistObject }
        case .dict(let pairs):
            var d: [String: Any] = [:]
            for p in pairs { d[p.key] = p.value.plistObject }
            return d
        }
    }
}
