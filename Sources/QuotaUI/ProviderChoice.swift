import QuotaCore
import QuotaFeatures
import SwiftUI

public struct ProviderChoice: View {
    @Binding private var selection: ProviderID?

    private let providers: [ProviderID]
    private let name: (ProviderID) -> String

    public init(selection: Binding<ProviderID?>, providers: [ProviderID], name: @escaping (ProviderID) -> String) {
        _selection = selection
        self.providers = providers
        self.name = name
    }

    public var body: some View {
        Picker("여러 서비스의 파일이 있습니다", selection: $selection) {
            Text("서비스 선택").tag(nil as ProviderID?)
            ForEach(providers, id: \.self) { provider in
                Text(name(provider)).tag(provider as ProviderID?)
            }
        }
    }
}
