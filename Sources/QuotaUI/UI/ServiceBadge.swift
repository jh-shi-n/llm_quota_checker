import QuotaCore
import SwiftUI

/// Shared by the account detail header and menu bar summary.
struct ServiceBadge: View {
    let provider: ProviderID
    var body: some View {
        Text(provider.displayName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(serviceTint))
            .fixedSize()
            .accessibilityLabel("사용 중인 서비스: \(provider.displayName)")
    }

    private var serviceTint: Color {
        switch provider.capabilities.badgeTint {
        case .white: .white
        case .orange: .orange
        case .blue: Color(red: 0.56, green: 0.78, blue: 1)
        }
    }
}
