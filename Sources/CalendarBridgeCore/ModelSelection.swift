import Foundation

public enum ModelFamily {
    public static let names = ["astra", "sol", "terra", "luna"]
    public static let defaults = ["astra": "gpt-6-astra", "sol": "gpt-6.1-sol", "terra": "gpt-6.1-terra", "luna": "gpt-6-luna"]

    // Read Codex's account catalog only; never run a classifier or fetch on each task.
    public static func latest(_ family: String, fallback: String, catalogPath: String?) -> String {
        func version(_ slug: String) -> [Int]? {
            guard let range = slug.range(of: "^gpt-[0-9]+(?:\\.[0-9]+)*-" + family + "$", options: .regularExpression) else { return nil }
            return slug[range].dropFirst(4).dropLast(family.count + 1).split(separator: ".").compactMap { Int($0) }
        }
        guard let base = version(fallback), let catalogPath,
              let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: catalogPath)) else { return fallback }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 2_000_001), data.count <= 2_000_000,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return fallback }
        var chosen = fallback, newest = base
        for model in catalog.models where model.visibility == "list" {
            guard let candidate = version(model.slug) else { continue }
            let count = max(candidate.count, newest.count)
            let lhs = candidate + Array(repeating: 0, count: count - candidate.count)
            let rhs = newest + Array(repeating: 0, count: count - newest.count)
            if rhs.lexicographicallyPrecedes(lhs) { chosen = model.slug; newest = candidate }
        }
        return chosen
    }
    private struct Catalog: Decodable { let models: [Model] }
    private struct Model: Decodable { let slug: String; let visibility: String? }
}

enum ModelDirective {
    static func parse(_ text: String) throws -> (model: String?, text: String) {
        var requested: [String] = []
        // Explicit fields may appear anywhere, including after a sentence in the title.
        let fields = try NSRegularExpression(pattern: "(?i)(?:模型|model)\\s*[:：]\\s*([a-z0-9._-]+)")
        let source = text as NSString
        let matches = fields.matches(in: text, range: NSRange(location: 0, length: source.length))
        for match in matches { requested.append(source.substring(with: match.range(at: 1)).lowercased()) }
        let cleaned = fields.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: source.length), withTemplate: "")
        // Loose family codes: `Sol 写报告`, `用 ASTRA 调研`, `[Terra]`, or a standalone notes line.
        // ASCII boundaries prevent matching solar/lunatic/model IDs or file-like identifiers.
        let codes = try NSRegularExpression(pattern: "(?i)(?<![a-z0-9_.-])(astra|sol|terra|luna)(?![a-z0-9_.-])")
        let body = cleaned as NSString
        for match in codes.matches(in: cleaned, range: NSRange(location: 0, length: body.length)) {
            requested.append(body.substring(with: match.range(at: 1)).lowercased())
        }
        let explicit = requested.filter { !["auto", "自动"].contains($0) }
        let unique = Set(explicit.isEmpty ? requested : explicit)
        guard unique.count <= 1 else { throw BridgeError.invalid("发现多个不同的模型代号，请保留一个：Astra、Sol、Terra、Luna。") }
        return (unique.first, cleaned.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
