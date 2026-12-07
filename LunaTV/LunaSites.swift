import Foundation

/// Which sites are Luna, and where the app starts. Luna sends luna.amazon.com to your regional site by IP;
/// LUNA_HOST in Local.xcconfig (e.g. luna.amazon.de) pins one instead. Only these hosts get the native bridge.
enum LunaSites {
    /// Luna's regional domains and the Amazon sign-in domains beside them. Add a country's TLD here when Luna launches there.
    static let tlds = ["com", "co.uk", "de", "ca", "fr", "it", "es", "nl"]

    static func isLuna(_ host: String) -> Bool { tlds.contains { host == "luna.amazon." + $0 } }
    static func isAmazon(_ host: String) -> Bool { tlds.contains { host == "amazon." + $0 || host.hasSuffix(".amazon." + $0) } }

    /// The pinned host, if LUNA_HOST names a known Luna site.
    static let pinned: String? = {
        let host = (Bundle.main.object(forInfoDictionaryKey: "LunaHost") as? String ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if host.isEmpty { return nil }
        guard isLuna(host) else { Log.write("LUNA_HOST \(host) isn't a known Luna site; following Luna's redirect"); return nil }
        return host
    }()

    /// ?g=s stops Luna redirecting a pinned site to the one for your IP.
    static var start: URL { URL(string: pinned.map { "https://\($0)/?g=s" } ?? "https://luna.amazon.com/")! }

    /// Same rules for the page scripts, which only use them to decide what to do; native still checks every message.
    static var pageScript: String {
        let alt = tlds.map { $0.replacingOccurrences(of: ".", with: "\\.") }.joined(separator: "|")
        return "window.__lunaSites = Object.freeze({ luna: /^luna\\.amazon\\.(\(alt))$/, amazon: /(^|\\.)amazon\\.(\(alt))$/ });"
    }
}
