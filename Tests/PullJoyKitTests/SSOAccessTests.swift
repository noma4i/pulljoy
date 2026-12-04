import Foundation
import PullJoyCore
import Testing

@testable import PullJoyKit

private let acme = SSOOrganization(id: 101, login: "acme")
private let authorizeURL = "https://github.com/orgs/acme/sso?authorization_request=abc"

private func organizations(_ list: [(Int, String)]) throws -> RESTResponse {
    RESTResponse(body: try encode(.array(list.map { ["id": .integer(Int64($0.0)), "login": .string($0.1)] })))
}

private func partialResults(_ ids: String) -> RESTResponse {
    RESTResponse(headers: ["x-github-sso": "partial-results; organizations=\(ids)"], body: Data("[]".utf8))
}

/// Finds nothing in any search, the way GitHub answers for an organization behind SSO.
private func emptySearchClient(_ rest: @escaping FakeGraphQLClient.RESTAnswer) -> FakeGraphQLClient {
    FakeGraphQLClient({ _ in searchResult([]) }, rest: rest)
}

@Suite struct SSOHeaderTests {
    @Test func readsTheOrganizationsLeftOut() {
        #expect(SSOHeader("partial-results; organizations=101") == .partialResults([101]))
        #expect(SSOHeader("partial-results; organizations=101,202") == .partialResults([101, 202]))
    }

    @Test func readsWhereToAuthorize() throws {
        #expect(SSOHeader("required; url=\(authorizeURL)") == .required(try #require(URL(string: authorizeURL))))
    }

    @Test func refusesALinkThatLeavesGitHub() {
        #expect(SSOHeader("required; url=https://github.com.example.org/sso") == nil)
        #expect(SSOHeader("required; url=http://github.com/orgs/acme/sso") == nil)
    }

    @Test func isNilForAnythingElse() {
        #expect(SSOHeader("") == nil)
        #expect(SSOHeader("partial-results") == nil)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SSOFetchTests {
    @Test func namesTheOrganizationWhosePullRequestsTheSearchSilentlyLeftOut() async throws {
        let client = emptySearchClient { path in
            path.hasPrefix("user/teams") ? partialResults("101") : try organizations([(7, "beta"), (101, "acme")])
        }
        let result = try await fetchPullRequests(client, myLogin: "vlad")
        #expect(result.prs.isEmpty)
        #expect(result.ssoOrgs == [acme])
    }

    @Test func asksForNamesOnlyWhenSomethingWasLeftOut() async throws {
        let client = emptySearchClient { _ in RESTResponse(body: Data("[]".utf8)) }
        let result = try await fetchPullRequests(client, myLogin: "vlad")
        #expect(result.ssoOrgs == [])
        #expect(client.paths.count == 1)
    }

    @Test func looksForTheNameOnLaterPages() async throws {
        let client = emptySearchClient { path in
            if path.hasPrefix("user/teams") { return partialResults("101") }
            guard path.hasSuffix("&page=1") else { return try organizations([(101, "acme")]) }
            var first = try organizations([(7, "beta")])
            first.headers["link"] = "<https://api.github.com/user/orgs?per_page=100&page=2>; rel=\"next\""
            return first
        }
        #expect(try await fetchPullRequests(client, myLogin: "vlad").ssoOrgs == [acme])
    }

    @Test func stillReportsAnOrganizationGitHubDoesNotName() async throws {
        let client = emptySearchClient { path in
            path.hasPrefix("user/teams") ? partialResults("101") : try organizations([])
        }
        #expect(try await fetchPullRequests(client, myLogin: "vlad").ssoOrgs == [SSOOrganization(id: 101, login: "organization 101")])
    }

    @Test func keepsThePullRequestsWhenTheCheckFails() async throws {
        let client = FakeGraphQLClient(
            { call in call.kind == .search ? searchResult(["PR_1"]) : detailsResult([detailNode("PR_1")]) },
            rest: { _ in throw httpError(502) })
        let result = try await fetchPullRequests(client, myLogin: "vlad")
        #expect(result.prs.map(\.id) == ["PR_1"])
        #expect(result.ssoOrgs == nil)
    }

    @Test func failsOnADeadToken() async {
        let client = emptySearchClient { _ in throw httpError(401) }
        await #expect(throws: httpError(401)) { try await fetchPullRequests(client, myLogin: "vlad") }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SSOInboxTests {
    let defaults = TestDefaults()

    private func makeInbox(_ fetch: FakeFetch, client: any GitHubClient = DummyClient()) -> Inbox {
        Inbox(store: defaults.makeStore(), client: client, fetchPRs: fetch.closure, fetchLogin: { _ in "vlad" })
    }

    @Test func tellsTheWindowAndAgentsWhichOrganizationIsMissing() async {
        let inbox = makeInbox(FakeFetch([.success(FetchedPullRequests(prs: [], ssoOrgs: [acme]))]))
        await inbox.refresh()
        #expect(inbox.snapshot.status == .ready)
        #expect(inbox.snapshot.ssoOrganizations == [acme])
        #expect(describeInbox(inbox.snapshot, includeWaiting: false).notice == "acme needs SSO sign-in")
    }

    @Test func remembersTheOrganizationWhenALaterCheckFailsAndForgetsItOnceAuthorized() async {
        let inbox = makeInbox(
            FakeFetch([
                .success(FetchedPullRequests(prs: [], ssoOrgs: [acme])),
                .success(FetchedPullRequests(prs: [], ssoOrgs: nil)),
                .success(FetchedPullRequests(prs: [], ssoOrgs: [])),
            ]))
        await inbox.refresh()
        await inbox.refresh()
        #expect(inbox.snapshot.ssoOrganizations == [acme])
        #expect(inbox.snapshot.errorMessage == "acme needs SSO sign-in")
        await inbox.refresh()
        #expect(inbox.snapshot.ssoOrganizations.isEmpty)
        #expect(inbox.snapshot.errorMessage == nil)
    }

    @Test func doesNotCallTheListCompleteWhenTheFirstCheckFails() async {
        let inbox = makeInbox(FakeFetch([.success(FetchedPullRequests(prs: [], ssoOrgs: nil))]))
        await inbox.refresh()
        #expect(inbox.snapshot.status == .ready)
        #expect(InboxHealth(inbox.snapshot) == .partial("PullJoy couldn't check SSO access"))
    }

    @Test func signsOutWhenTheTokenTurnsOutDeadWhileAskingForTheLink() async {
        let inbox = makeInbox(FakeFetch(), client: emptySearchClient { _ in throw httpError(401) })
        let signOuts = Counter()
        inbox.onAuthError = { signOuts.increment() }
        await #expect(throws: CancellationError.self) { try await inbox.ssoAuthorizationURL(for: acme) }
        #expect(signOuts.count == 1)
    }

    @Test func getsTheLinkThatAuthorizesThisToken() async throws {
        let client = emptySearchClient { path in
            #expect(path == "organizations/101")
            throw httpError(403, headers: ["x-github-sso": "required; url=\(authorizeURL)"])
        }
        let url = try await makeInbox(FakeFetch(), client: client).ssoAuthorizationURL(for: acme)
        #expect(url?.absoluteString == authorizeURL)
    }

    @Test func hasNoLinkWhenTheTokenAlreadyHasAccess() async throws {
        let client = emptySearchClient { _ in RESTResponse(body: Data("{}".utf8)) }
        #expect(try await makeInbox(FakeFetch(), client: client).ssoAuthorizationURL(for: acme) == nil)
    }

    @Test func reportsARefusalThatIsNotAboutSSO() async {
        let client = emptySearchClient { _ in throw httpError(403, "Forbidden") }
        let inbox = makeInbox(FakeFetch(), client: client)
        await #expect(throws: httpError(403, "Forbidden")) { try await inbox.ssoAuthorizationURL(for: acme) }
    }
}
