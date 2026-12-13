import SwiftUI
import QuotaCore

public struct ProviderChoice: View {
    @Binding private var selection: ProviderID?

    public init(selection: Binding<ProviderID?>) { _selection = selection }

    public var body: some View {
        Picker("두 서비스의 파일이 있습니다", selection: $selection) {
            Text("서비스 선택").tag(nil as ProviderID?)
            Text("Codex").tag(ProviderID.codex as ProviderID?)
            Text("Claude").tag(ProviderID.claude as ProviderID?)
        }
    }
}
