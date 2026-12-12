import Foundation

struct StructuredDifference: Identifiable, Equatable, Sendable {
    let path: String
    let before: String?
    let after: String?
    var id: String { path }

    static func supports(_ path: String) -> Bool {
        ["json", "yaml", "yml"].contains((path as NSString).pathExtension.lowercased())
    }

    static func compare(before: String, after: String, oldPath: String, newPath: String) -> [Self]? {
        guard supports(oldPath), supports(newPath),
              let a = fields(before, path: oldPath), let b = fields(after, path: newPath) else { return nil }
        return Set(a.keys).union(b.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { path in
            a[path] == b[path] ? nil : Self(path: path, before: a[path], after: b[path])
        }
    }

    private static func fields(_ text: String, path: String) -> [String: String]? {
        guard !text.isEmpty else { return nil }
        let root: Any
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) {
            root = json
        } else {
            guard !path.lowercased().hasSuffix(".json"), var yaml = try? YAMLBlockParser(text),
                  let value = try? yaml.parse() else { return nil }
            root = value
        }
        var fields: [String: String] = [:]
        func visit(_ value: Any, at path: String, depth: Int) throws {
            guard depth <= 48, fields.count < 20_000, path.utf8.count <= 2_048 else { throw ParseError.unsupported }
            if let object = value as? [String: Any], !object.isEmpty {
                for (key, item) in object {
                    let suffix = !key.isEmpty && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                        ? "." + key : "[" + String(reflecting: key) + "]"
                    try visit(item, at: path + suffix, depth: depth + 1)
                }
            } else if let array = value as? [Any], !array.isEmpty {
                for (index, item) in array.enumerated() { try visit(item, at: path + "[\(index)]", depth: depth + 1) }
            } else {
                let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
                fields[path] = String(decoding: data, as: UTF8.self)
            }
        }
        do { try visit(root, at: "$", depth: 0) } catch { return nil }
        return fields
    }
}

private enum ParseError: Error { case unsupported }

/// YAML block maps, lists and one-line scalars. Never guess the values of references, tags or multiline strings.
/// More complex documents stay in the text view.
private struct YAMLBlockParser {
    private struct Line {
        let indent: Int
        let text: String
        var isItem: Bool { text == "-" || text.hasPrefix("- ") }
    }
    private var lines: [Line] = []
    private var index = 0

    init(_ text: String) throws {
        for raw in text.split(separator: "\n") {
            let indent = raw.prefix { $0 == " " }.count
            let trimmed = raw.dropFirst(indent).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed == "---", lines.isEmpty { continue }
            guard !raw.contains("\t"), trimmed != "---", trimmed != "...", lines.count < 20_000 else { throw ParseError.unsupported }
            let line = Line(indent: indent, text: trimmed)
            if line.isItem, trimmed.count > 1 {
                let value = trimmed.dropFirst().drop(while: { $0 == " " })
                if Self.mapping(String(value)) != nil {
                    lines.append(Line(indent: indent, text: "-"))
                    lines.append(Line(indent: indent + trimmed.count - value.count, text: String(value)))
                    continue
                }
            }
            lines.append(line)
        }
    }

    mutating func parse() throws -> Any {
        guard !lines.isEmpty else { throw ParseError.unsupported }
        let result = try block(indent: lines[0].indent, depth: 0)
        guard index == lines.count else { throw ParseError.unsupported }
        return result
    }

    private mutating func block(indent: Int, depth: Int) throws -> Any {
        guard depth <= 48 else { throw ParseError.unsupported }
        let isList = lines[index].isItem
        var map: [String: Any] = [:]
        var array: [Any] = []
        while index < lines.count, lines[index].indent == indent {
            let line = lines[index]
            guard line.isItem == isList else { throw ParseError.unsupported }
            index += 1
            let key: String
            let raw: String
            if isList {
                key = ""
                raw = String(line.text.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else {
                guard let pair = Self.mapping(line.text), map[pair.key] == nil else { throw ParseError.unsupported }
                key = pair.key
                raw = pair.value
            }
            let value: Any
            if raw.isEmpty || raw.hasPrefix("#") {
                if index < lines.count, lines[index].indent > indent {
                    value = try block(indent: lines[index].indent, depth: depth + 1)
                } else { value = NSNull() }
            } else { value = try Self.scalar(raw) }
            if isList { array.append(value) } else { map[key] = value }
        }
        if isList { return array }
        return map
    }

    private static func mapping(_ text: String) -> (key: String, value: String)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let after = text[text.index(after: colon)...]
        let key = text[..<colon].trimmingCharacters(in: .whitespaces)
        guard after.isEmpty || after.hasPrefix(" "), !key.isEmpty,
              key.allSatisfy({ $0.isLetter || $0.isNumber || "_-.".contains($0) }) else { return nil }
        return (key, after.trimmingCharacters(in: .whitespaces))
    }

    private static func scalar(_ source: String) throws -> Any {
        if let object = try? JSONSerialization.jsonObject(with: Data(source.utf8), options: [.fragmentsAllowed]) { return object }
        guard let start = source.first, !"&*!|>{[\"%@".contains(start) else { throw ParseError.unsupported }
        if start == "'" {
            guard source.count > 1, source.last == "'" else { throw ParseError.unsupported }
            return source.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        let value = source.components(separatedBy: " #")[0].trimmingCharacters(in: .whitespaces)
        guard !value.contains(": "), !value.hasSuffix(":") else { throw ParseError.unsupported }
        if value == "~" || value.lowercased() == "null" { return NSNull() }
        if value.lowercased() == "true" { return true }
        if value.lowercased() == "false" { return false }
        if let number = try? JSONSerialization.jsonObject(with: Data(value.utf8), options: [.fragmentsAllowed]) as? NSNumber { return number }
        return value
    }
}
