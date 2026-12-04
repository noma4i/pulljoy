import Foundation
import PullJoyCore

/// GitHub's `X-GitHub-SSO` header, which says what single sign-on kept from this token.
enum SSOHeader: Equatable {
    /// The answer leaves out these organizations, by id.
    case partialResults([Int])
    /// The answer was refused; this page authorizes the token that asked.
    case required(URL)

    init?(_ value: String) {
        if let ids = Self.parameter("organizations", of: "partial-results", in: value) {
            self = .partialResults(ids.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        } else if let link = Self.parameter("url", of: "required", in: value),
            let url = URL(string: link), url.scheme == "https", url.host() == "github.com"
        {
            self = .required(url)
        } else {
            return nil
        }
    }

    private static func parameter(_ name: String, of kind: String, in value: String) -> String? {
        let parts = value.split(separator: ";", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts[0] == kind, parts[1].hasPrefix("\(name)=") else { return nil }
        return String(parts[1].dropFirst(name.count + 1))
    }
}

/// Organizations whose pull requests this token cannot see until it is
/// authorized through their single sign-on. A GraphQL search leaves them out
/// without a word; only REST lists admit to it, in a header.
func fetchSSOOrganizations(_ client: any RESTClient) async throws -> [SSOOrganization] {
    let teams = try await retryTransient { try await client.get("user/teams?per_page=1") }
    guard case .partialResults(let ids)? = teams.headers["x-github-sso"].flatMap(SSOHeader.init), !ids.isEmpty else { return [] }

    struct Organization: Decodable {
        var id: Int
        var login: String
    }
    var logins: [Int: String] = [:]
    var page = 1
    while !ids.allSatisfy({ logins[$0] != nil }) {
        let path = "user/orgs?per_page=100&page=\(page)"
        let answer = try await retryTransient { try await client.get(path) }
        let organizations = try JSONDecoder().decode([Organization].self, from: answer.body)
        for organization in organizations { logins[organization.id] = organization.login }
        guard answer.headers["link"]?.contains("rel=\"next\"") == true else { break }
        page += 1
    }
    return ids.map { SSOOrganization(id: $0, login: logins[$0] ?? "organization \($0)") }.sorted { $0.login < $1.login }
}

/// The page that authorizes this token for the organization, or nil when it already has access.
func fetchSSOAuthorizationURL(_ client: any RESTClient, organizationID: Int) async throws -> URL? {
    do {
        _ = try await client.get("organizations/\(organizationID)")
        return nil
    } catch GitHubError.http(let status, let message, let headers) {
        guard case .required(let url)? = headers["x-github-sso"].flatMap(SSOHeader.init) else {
            throw GitHubError.http(status: status, message: message, headers: headers)
        }
        return url
    }
}
