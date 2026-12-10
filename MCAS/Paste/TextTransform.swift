// TextTransform.swift
//
// What: ways to change text right before pasting it (PRD "paste transforms" +
//       X3 "dev transforms"): UPPERCASE, lowercase, Title Case, trimmed, JSON
//       pretty/minified, Base64 and URL encode/decode, JSON string, Markdown link.
// Where: right-click an item → Transform ▸ …
// Why:  saves a trip through a website or a terminal for everyday conversions.
//       Your saved item never changes; only what gets pasted does.

import Foundation

enum TextTransform: String, CaseIterable, Identifiable {
    case uppercase
    case lowercase
    case titleCase
    case trimmed
    case jsonPretty
    case jsonMinified
    case jsonString
    case base64Encode
    case base64Decode
    case urlEncode
    case urlDecode
    case markdownLink

    var id: String { rawValue }

    var title: String {
        switch self {
        case .uppercase: return "UPPERCASE"
        case .lowercase: return "lowercase"
        case .titleCase: return "Title Case"
        case .trimmed: return "Trim Spaces and Blank Lines"
        case .jsonPretty: return "JSON: Pretty-Print"
        case .jsonMinified: return "JSON: Minify"
        case .jsonString: return "As a JSON String (escaped)"
        case .base64Encode: return "Base64: Encode"
        case .base64Decode: return "Base64: Decode"
        case .urlEncode: return "URL: Encode"
        case .urlDecode: return "URL: Decode"
        case .markdownLink: return "As a Markdown Link"
        }
    }

    /// The transformed text, or nil if this transform doesn't fit the text
    /// (for example invalid JSON, or Base64 that doesn't decode to text).
    func apply(_ text: String) -> String? {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .uppercase:
            return text.uppercased()
        case .lowercase:
            return text.lowercased()
        case .titleCase:
            return text.capitalized
        case .trimmed:
            // Trim each line's trailing spaces, then the whole text's ends.
            let lines = text.components(separatedBy: .newlines).map {
                $0.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            }
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        case .jsonPretty:
            return Self.reformatJSON(trimmedText, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        case .jsonMinified:
            return Self.reformatJSON(trimmedText, options: [.withoutEscapingSlashes])
        case .jsonString:
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            guard let data = try? encoder.encode(text) else { return nil }
            return String(data: data, encoding: .utf8)
        case .base64Encode:
            return Data(text.utf8).base64EncodedString()
        case .base64Decode:
            return Self.decodeBase64(trimmedText)
        case .urlEncode:
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            return text.addingPercentEncoding(withAllowedCharacters: allowed)
        case .urlDecode:
            return text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        case .markdownLink:
            guard ClipReader.isWebURL(trimmedText), let url = URL(string: trimmedText), let host = url.host() else { return nil }
            let name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            return "[\(name)](\(trimmedText))"
        }
    }

    /// The transforms worth offering for this text, judged cheaply from the
    /// (possibly shortened) preview. Each is checked again on the full text.
    static func suggestions(for preview: String) -> [TextTransform] {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let looksLikeJSON = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
        let looksLikeBase64 = trimmed.count >= 8 && trimmed.range(of: #"^[A-Za-z0-9+/=_\-\s]+$"#, options: .regularExpression) != nil
        return allCases.filter { transform in
            switch transform {
            case .jsonPretty, .jsonMinified: return looksLikeJSON
            case .base64Decode: return looksLikeBase64
            case .urlDecode: return trimmed.contains("%")
            case .markdownLink: return ClipReader.isWebURL(trimmed)
            default: return true
            }
        }
    }

    // MARK: - Helpers

    private static func reformatJSON(_ text: String, options: JSONSerialization.WritingOptions) -> String? {
        guard text.hasPrefix("{") || text.hasPrefix("["),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: options)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Accepts standard and URL-safe Base64, with or without "=" padding.
    /// Returns nil unless the result is readable text.
    private static func decodeBase64(_ text: String) -> String? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .filter { !$0.isWhitespace }
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .utf8) else { return nil }
        // Reject binary that happens to be valid UTF-8 (control characters).
        let controls = decoded.unicodeScalars.filter { $0.properties.generalCategory == .control && !"\n\r\t".unicodeScalars.contains($0) }
        return controls.isEmpty ? decoded : nil
    }
}
