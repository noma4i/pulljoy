import PullJoyCore
import PullJoyKit
import SwiftUI

struct SSOBanner: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.snapshot.ssoOrganizations) { organization in
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(Color.warning)
                    Text(verbatim: describeMissingOrgs(restricted: [], sso: [organization.login]) ?? organization.login)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Authorize") { model.sso.authorize(organization, openURL: model.openURL) }
                        .controlSize(.small)
                        .help("Opens GitHub to let PullJoy see this organization's pull requests")
                }
            }
            if let error = model.sso.error {
                Text(verbatim: error)
                    .foregroundStyle(Color.deletions)
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Accent.warning.tint)
    }
}
