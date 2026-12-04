import Foundation

/// Runs one GraphQL query and hands back the response's `data`, as JSON.
public protocol GraphQLClient: Sendable {
    func execute(_ query: String, variables: [String: JSONValue]) async throws -> Data
}

public struct RESTResponse: Sendable {
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data

    public init(headers: [String: String] = [:], body: Data) {
        self.headers = headers
        self.body = body
    }
}

/// Reads one REST path, such as `user/teams?per_page=1`. A non-2xx answer throws `GitHubError.http`.
public protocol RESTClient: Sendable {
    func get(_ path: String) async throws -> RESTResponse
}

public typealias GitHubClient = GraphQLClient & RESTClient

public struct URLSessionGraphQLClient: GitHubClient {
    public static let endpoint = URL(string: "https://api.github.com/graphql")!

    private let token: String
    private let session: URLSession

    public init(token: String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    public func execute(_ query: String, variables: [String: JSONValue]) async throws -> Data {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["query": JSONValue.string(query), "variables": .object(variables)])
        let (http, data) = try await send(request)
        return try Self.interpret(status: http.statusCode, headers: http.allHeaderFields, body: data)
    }

    public func get(_ path: String) async throws -> RESTResponse {
        guard let url = URL(string: "https://api.github.com/\(path)") else {
            throw GitHubError.malformed("Not a GitHub API path: \(path)")
        }
        // GitHub lets REST answers be cached for a minute, which would hide a sign-on that just happened.
        let (http, data) = try await send(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        guard (200..<300).contains(http.statusCode) else {
            throw Self.httpError(status: http.statusCode, headers: http.allHeaderFields, body: data)
        }
        return RESTResponse(headers: Self.lowercased(http.allHeaderFields), body: data)
    }

    private func send(_ unsigned: URLRequest) async throws -> (HTTPURLResponse, Data) {
        var request = unsigned
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PullJoy", forHTTPHeaderField: "User-Agent")
        // GitHub terminates a query after ten seconds; anything slower than
        // this is the network, not GitHub thinking.
        request.timeoutInterval = 30

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // A cancelled fetch is not a network failure: wrapped as one it
            // would read as transient and be asked again.
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw GitHubError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw GitHubError.malformed("GitHub sent back something that isn't an HTTP response")
        }
        return (http, data)
    }

    private static func lowercased(_ headers: [AnyHashable: Any]) -> [String: String] {
        var lowered: [String: String] = [:]
        for (key, value) in headers {
            if let key = key as? String { lowered[key.lowercased()] = "\(value)" }
        }
        return lowered
    }

    private static func httpError(status: Int, headers: [AnyHashable: Any], body: Data) -> GitHubError {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let message = (json?["message"] as? String) ?? String(bytes: body, encoding: .utf8) ?? ""
        return .http(status: status, message: message, headers: lowercased(headers))
    }

    /// Split out so the error handling can be tested without a network.
    static func interpret(status: Int, headers: [AnyHashable: Any], body: Data) throws -> Data {
        guard (200..<300).contains(status) else { throw httpError(status: status, headers: headers, body: body) }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw GitHubError.malformed("GitHub answered with something that isn't JSON")
        }

        let payload = json["data"].flatMap { $0 is NSNull ? nil : $0 }
        let payloadData = try payload.map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }

        if let errors = json["errors"] as? [[String: Any]], !errors.isEmpty {
            let messages = errors.map { ($0["message"] as? String) ?? "Unknown GraphQL error" }
            throw GitHubError.graphql(messages: messages, partialData: payloadData)
        }
        guard let payloadData else { throw GitHubError.malformed("GitHub answered without any data") }
        return payloadData
    }
}
