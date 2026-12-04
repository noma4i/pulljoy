import Foundation
import Observation
import PullJoyCore
import PullJoyKit

/// Sends the user through an organization's single sign-on in the browser.
@MainActor
@Observable
final class SSOSignIn {
    private(set) var error: String?
    @ObservationIgnored private let inbox: Inbox
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Nothing reports back from the browser, so the popup checks on these when it opens.
    @ObservationIgnored private var requested: Set<Int> = []

    init(inbox: Inbox) {
        self.inbox = inbox
    }

    var isAwaited: Bool {
        inbox.snapshot.ssoOrganizations.contains { requested.contains($0.id) }
    }

    func authorize(_ organization: SSOOrganization, openURL: @escaping (String) -> Bool) {
        guard task == nil else { return }
        error = nil
        task = Task {
            defer { task = nil }
            do {
                if let url = try await inbox.ssoAuthorizationURL(for: organization) {
                    if openURL(url.absoluteString) {
                        requested.insert(organization.id)
                    } else {
                        error = "Couldn't open the browser"
                    }
                } else {
                    await inbox.refresh()
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = describeError(error)
            }
        }
    }

    func reset() {
        task?.cancel()
        requested = []
        error = nil
    }
}
