// LinkCleaner.swift
//
// What: removes tracking junk from copied links (PRD X2 "clean links"), e.g.
//   https://example.com/post?id=7&utm_source=twitter&fbclid=IwAR0…
//   → https://example.com/post?id=7
// Why:  cleaner links to share, and less tracking. Only well-known tracking
//       parameters are removed, so links keep working.
// When: as you copy a link, if "Clean tracking from copied links" is on in Settings.

import Foundation

enum LinkCleaner {
    /// Removed from every link.
    static let trackingParameters: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid",
        "li_fat_id", "igshid", "igsh", "mc_cid", "mc_eid", "_hsenc", "_hsmi", "mkt_tok",
        "vero_id", "oly_anon_id", "oly_enc_id", "rb_clickid", "s_cid", "ref_src", "ref_url",
    ]

    /// Removed only on these sites, where they are share-tracking IDs.
    /// (Elsewhere a parameter called "si" might matter.)
    static let siteSpecificParameters: [String: Set<String>] = [
        "youtube.com": ["si", "pp"],
        "youtu.be": ["si"],
        "open.spotify.com": ["si"],
        "instagram.com": ["utm_source", "igsh"],
    ]

    /// The cleaned link, or nil if there was nothing to remove.
    static func clean(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty
        else { return nil }

        let host = (components.host ?? "").lowercased()
        let siteParams = siteSpecificParameters.first { host == $0.key || host.hasSuffix("." + $0.key) }?.value ?? []

        let kept = items.filter { item in
            let name = item.name.lowercased()
            return !(name.hasPrefix("utm_") || trackingParameters.contains(name) || siteParams.contains(name))
        }
        guard kept.count < items.count else { return nil }
        components.queryItems = kept.isEmpty ? nil : kept
        return components.url
    }

    /// Cleans text that is exactly one web link (surrounding spaces allowed).
    /// Returns nil for anything else, or when nothing needed removing.
    static func cleanText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ClipReader.isWebURL(trimmed), let url = URL(string: trimmed), let cleaned = clean(url) else { return nil }
        return cleaned.absoluteString
    }
}
