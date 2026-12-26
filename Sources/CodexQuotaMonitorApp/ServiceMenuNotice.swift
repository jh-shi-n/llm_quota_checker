import QuotaInfrastructure
import QuotaUI
import SwiftUI

struct ServiceMenuNotice: View {
    let version: String
    let respond: (AppUpdateNoticeAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("새 버전 \(version)", systemImage: "arrow.down.circle")
                .font(.headline)
            HStack {
                Button(AppUpdateNoticeAction.skip.title) { respond(.skip) }
                Spacer()
                Button(AppUpdateNoticeAction.later.title) { respond(.later) }
                Button(AppUpdateNoticeAction.open.title) { respond(.open) }
                    .buttonStyle(.appPrimary)
            }
            .buttonStyle(.appAction)
        }
        .padding(16)
        .frame(width: 340)
    }
}
