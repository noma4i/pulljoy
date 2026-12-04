import Foundation

/// Union of org names, deduplicated and sorted so the warning copy is stable.
public func mergeOrgs(_ lists: [String]...) -> [String] {
    mergeOrgs(lists)
}

public func mergeOrgs(_ lists: [[String]]) -> [String] {
    Array(Set(lists.flatMap { $0 })).sorted()
}

/// Why the list is, or may be, incomplete: organizations that block OAuth apps, ones that want single
/// sign-on first, and a sign-on check that got no answer.
public func describeMissingOrgs(restricted: [String], sso: [String], ssoChecked: Bool = true) -> String? {
    let reasons = [
        joinNames(restricted).map { "\($0) \(restricted.count == 1 ? "hasn't" : "haven't") approved PullJoy" },
        joinNames(sso).map { "\($0) \(sso.count == 1 ? "needs" : "need") SSO sign-in" },
        ssoChecked || !sso.isEmpty ? nil : "PullJoy couldn't check SSO access",
    ].compactMap { $0 }
    return reasons.isEmpty ? nil : reasons.joined(separator: ", ")
}

private func joinNames(_ names: [String]) -> String? {
    guard let last = names.last else { return nil }
    return names.count == 1 ? last : "\(names.dropLast().joined(separator: ", ")) and \(last)"
}
