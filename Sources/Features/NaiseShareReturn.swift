import Foundation

/// Another app opened NAISE+ again. A return is only logged as evidence: it never counts as
/// proof that the video reached an editor.
@MainActor
enum NaiseShareReturn {
    /// Set when Facebook is opened for a Story. Facebook coming straight back means it refused.
    static var storyOpenedAt: Date?
    static let storyRefused = Notification.Name("NaiseShareReturn.storyRefused")
    /// The object is the message to show.
    static let tikTokFailed = Notification.Name("NaiseShareReturn.tikTokFailed")

    static func handle(_ url: URL) {
        NaiseShareReport.add(summary(of: url))
        if url.scheme?.lowercased() == "fb\(NaiseShareDestination.metaAppID)" {
            if isRefusal(openedAt: storyOpenedAt, now: Date()) {
                NaiseShareReport.add("Facebook came back without opening Story")
                NotificationCenter.default.post(name: storyRefused, object: nil)
            }
            storyOpenedAt = nil
        }
        NaiseTikTokShare.handle(url)
    }

    /// Nobody can edit and post a Story in a few seconds, so a later return is not a refusal.
    nonisolated static func isRefusal(openedAt: Date?, now: Date) -> Bool {
        guard let openedAt else { return false }
        return (0...10).contains(now.timeIntervalSince(openedAt))
    }

    /// Field names, plus the values of status and error fields. Other values can be private.
    nonisolated static func summary(of url: URL) -> String {
        var items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let fragment = url.fragment {
            items += URLComponents(string: "x://x?\(fragment)")?.queryItems ?? []
        }
        let status = items.filter {
            let name = $0.name.lowercased()
            return name.contains("err") || name == "share_state" || name == "cancel"
        }.map { "\($0.name)=\(($0.value ?? "").prefix(160))" }
        let link = "\(url.scheme ?? "?")://\(url.host ?? "")"
        return "Returned by \(link), fields: \(items.isEmpty ? "none" : items.map(\.name).joined(separator: ", "))"
            + (status.isEmpty ? "" : ". " + status.joined(separator: ", "))
    }
}
