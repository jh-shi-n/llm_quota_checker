import QuotaCore
import QuotaFeatures
// 목적: 제공자별 공식 토큰 사용량과 당일 보완값의 잔디·주간 차트 표시
// 이용처: 계정 상세의 유일한 토큰 사용량 영역
// 사용방법: 계정 저장소와 차트 옵션 전달; 제목 옆 도움말에 집계 기준·조회 상태 표시
import Charts
import SwiftUI

/// 저장된 차트 설정 변경을 즉시 반영하는 계정 그래프 호스트
struct AccountTokenUsagePreferencesView: View {
    let account: AccountSnapshot
    @ObservedObject var preferences: PreferencesStore
    var body: some View {
        AccountTokenUsageView(account: account, store: preferences.services.tokens, options: preferences.tokenUsageOptions)
    }
}

/// 잔디·날짜별 상세 및 주간 막대·선그래프의 제공자별 토큰 표시
struct AccountTokenUsageView: View {
    let account: AccountSnapshot
    @ObservedObject var store: AccountTokenUsageStore
    var options = TokenUsageOptions()
    @State private var selectedDate: Date?
    @State private var weekOffset = 0
    @State private var isUsageHelpPresented = false

    private var snapshot: AccountTokenUsage? { store.snapshot(for: account) }
    private var localToday: TokenUsageSnapshot? { store.folderTodaySnapshot(for: account) }
    private var model: AccountUsageCalendar {
        AccountUsageCalendar(snapshot: snapshot,
                             now: store.displayDate(for: account), months: options.retentionMonths)
    }
    private var week: [AccountUsageCalendar.Day] { model.week(offset: weekOffset) }

    static func emptyLocalMessage(unclassified: Int64?) -> String {
        if let unclassified {
            return unclassified > 0 ? "로그인 확인 구간 밖의 기록만 있습니다." : "이 로그인으로 확인한 토큰 기록이 없습니다."
        }
        return "로컬 토큰 기록 없음"
    }

    /// 집계 기준과 하단에서 분리한 조회 상태·오류 안내 구성
    private var usageHelp: String {
        if account.provider.capabilities.usesCurrentLogin {
            return "이 Mac의 Antigravity CLI 기록을 사용합니다.\n\(account.provider.displayName) 사용량을 UTC 날짜별로 합산합니다.\n캐시와 추론 토큰은 한 번만 계산합니다.\n웹과 다른 기기의 기록은 제외합니다.\nClaude와 GPT 사용량도 제외합니다.\nCLI 기록에는 계정 정보가 없습니다.\n로그인이 같은 두 확인 시점 사이의 기록만 추정합니다.\n첫 확인 전, 재시작 또는 15분 초과 공백은 미분류입니다."
                + (store.hasFailed(for: account) ? "\n로컬 집계에 실패했습니다.\n로그인 상태와 기록을 확인하세요." : "")
        }
        if account.provider.capabilities.tokenUsage == .localFolder {
            return "연결한 Claude 폴더의 로컬 기록을 사용합니다.\n웹과 다른 기기의 사용량은 제외합니다.\n계정 전체의 서버 통계도 제외합니다.\n로그인하면 같은 계정의 확인 구간만 추정합니다. 확인 전·재시작·15분 초과 공백은 미분류입니다.\n일별 통계는 UTC 날짜로 해석하므로 기기 시간대와 다를 수 있습니다.\n계정 미연결 시 폴더 전체에 이전 로그인 기록이 포함될 수 있습니다."
                + (store.hasFailed(for: account) ? "\n로컬 집계에 실패했습니다.\n마지막 정상 결과가 있으면 유지합니다." : "")
        }
        var lines = [
            "서버가 사용량을 0으로 보고하면 0을 표시합니다.\n오늘 값이 없으면 폴더 합계를 따로 표시합니다.",
            "폴더 합계에는 이전 계정의 기록이 포함될 수 있어 계정 차트와 합계에서 제외합니다.",
            "날짜 기준은 UTC입니다.\n기록이 없는 날은 0과 구분합니다."
        ]
        if let localToday {
            lines.append("로컬 조회 \(AccountDashboardFormatting.dateText(localToday.generatedAt, dateStyle: .short, timeStyle: .short))")
        } else if model.day(at: nil).tokens == nil {
            lines.append(store.isLoading(for: account) ? "오늘의 로컬 사용량을 불러오는 중입니다." : "오늘의 로컬 사용량을 확인하지 못했습니다.")
        }
        if snapshot?.days == nil {
            lines.append("서버에서 일별 내역을 제공하지 않았습니다.")
        } else if snapshot?.days?.isEmpty == true {
            lines.append("서버가 반환한 일별 내역이 없습니다.")
        }
        if store.hasFailed(for: account) {
            lines.append(snapshot == nil ? "서버 사용량을 확인하지 못했습니다.\nCLI 버전과 로그인 방식을 확인하세요." : "서버 갱신 실패 · 마지막 정상 결과 표시 중")
        }
        if let error = store.persistenceError { lines.append(error) }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(account.provider.capabilities.tokenUsage == .localFolder ? "로컬 토큰 사용량" : "계정 토큰 사용량")
                    .font(.headline.weight(.semibold))
                Button { isUsageHelpPresented.toggle() } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.appIcon)
                .help(usageHelp)
                .accessibilityIdentifier("account-token-usage-info-button")
                .accessibilityLabel("토큰 사용량 안내")
                .accessibilityValue(usageHelp)
                .popover(isPresented: $isUsageHelpPresented, arrowEdge: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("토큰 사용량 안내")
                                .font(.headline)
                            Text(usageHelp)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                    .frame(width: 320, height: 360)
                }
                if !options.weeklyChartEnabled { Text("(최근 24주)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if account.provider.capabilities.usesCurrentLogin {
                    Text("이 Mac · UTC").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if snapshot != nil || localToday != nil {
                if account.status == .offline, let date = snapshot?.fetchedAt ?? localToday?.generatedAt {
                    Text("마지막 조회 \(AccountDashboardFormatting.dateText(date, dateStyle: .short, timeStyle: .short))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let localToday {
                    Text("오늘 폴더 합계 \(AccountDashboardFormatting.tokenCountText(localToday.today.totalTokens)) 토큰 · 계정 구분 불가")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if options.weeklyChartEnabled { weeklyChart } else { heatmap }
                HStack(spacing: 18) {
                    metric(account.provider.capabilities.tokenUsage == .localFolder ? "기록 합계 토큰" : "누적 토큰", snapshot?.lifetimeTokens)
                    metric(account.provider.capabilities.tokenUsage == .localFolder ? "기록 일 최대 토큰" : "일 최대 토큰", snapshot?.peakDailyTokens)
                }
                if let unclassified = snapshot?.unclassifiedTokens {
                    Text("로그인 확인 구간 기준 추정 · 미분류 \(unclassified.formatted()) 토큰은 합계에서 제외")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if snapshot?.source == .claudeLocal, account.email == nil {
                    Text("계정 미연결 · 폴더 전체 기록").font(.caption2).foregroundStyle(.secondary)
                }
                if snapshot?.isPartial == true {
                    Text("일부 기록을 읽지 못해 확인된 토큰만 합산했습니다.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if account.provider.capabilities.tokenUsage == .localFolder && snapshot?.days?.isEmpty != false {
                    Text(Self.emptyLocalMessage(unclassified: snapshot?.unclassifiedTokens))
                        .font(.caption2).foregroundStyle(.secondary)
                } else if account.provider.capabilities.tokenUsage == .localFolder, let snapshot {
                    Text("로컬 집계 \(AccountDashboardFormatting.dateText(snapshot.fetchedAt, dateStyle: .short, timeStyle: .short))")
                    .font(.caption2).foregroundStyle(.secondary)
                }
            } else if account.status == .offline {
                Text("저장된 토큰 사용량이 없습니다.\n연결되면 다시 조회합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if account.provider.capabilities.usesCurrentLogin && account.email == nil {
                Text("로그인을 확인하면 로컬 토큰 기록을 표시합니다.").font(.caption).foregroundStyle(.secondary)
            } else if store.hasFailed(for: account) && account.provider.capabilities.usesCurrentLogin {
                Text("로컬 토큰 기록을 읽지 못했습니다.\n로그인 상태를 확인한 뒤 새로고침하세요.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(store.isLoading(for: account) ? "계정 토큰 사용량을 불러오는 중…" : "우상단 새로고침을 눌러 계정 토큰 사용량을 확인하세요.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .leading)
            }
        }
        .environment(\.calendar, AccountUsageCalendar.calendar)
        .environment(\.timeZone, AccountUsageCalendar.calendar.timeZone)
        .task(id: "\(account.id)-\(account.configurationGeneration)-\(account.email ?? "")") {
            await store.refresh(for: account)?.value
        }
        .onChange(of: "\(account.id)-\(account.configurationGeneration)-\(account.email ?? "")") { _, _ in
            selectedDate = nil
            weekOffset = 0
            isUsageHelpPresented = false
        }
        .onDisappear { isUsageHelpPresented = false }
        .onChange(of: options) { _, _ in selectedDate = nil; weekOffset = 0 }
    }

    private var heatmap: some View {
        let days = model.heatmap
        let levels = TokenContributionIntensity.levels(for: days.compactMap(\.tokens))
        return ContributionColumnsLayout {
            GeometryReader { geometry in
                let width = max(1, (geometry.size.width - 19) / 24)
                let row = max(1, (geometry.size.height - 53) / 7)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 6) {
                        VStack(spacing: 3) {
                            Color.clear.frame(width: 13, height: 13)
                            ForEach(0..<7, id: \.self) { index in
                                let weekday = AccountUsageCalendar.calendar.component(.weekday, from: days[index].date) - 1
                                Text(["일", "월", "화", "수", "목", "금", "토"][weekday])
                                    .font(.caption2).foregroundStyle(.secondary).frame(width: 13, height: row)
                            }
                        }
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(0..<24, id: \.self) { column in
                                let month = AccountUsageCalendar.calendar.component(.month, from: days[column * 7].date)
                                let previous = AccountUsageCalendar.calendar.component(.month, from: days[max(0, column - 1) * 7].date)
                                let showMonth = column == 0
                                    ? month == AccountUsageCalendar.calendar.component(.month, from: days[7].date)
                                    : month != previous
                                VStack(spacing: 3) {
                                    Text(showMonth ? "\(month)월" : "")
                                        .font(.caption2).foregroundStyle(.secondary)
                                        .fixedSize().frame(width: width, height: 13, alignment: .leading)
                                    ForEach(0..<7, id: \.self) { index in
                                        cell(days[column * 7 + index], levels: levels, size: min(row, max(1, width - 2)))
                                            .frame(height: row)
                                    }
                                }.frame(width: width)
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).stroke(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 0.5, dash: [2]))
                            .frame(width: 10, height: 10)
                        Text("미제공").font(.caption2).foregroundStyle(.secondary)
                        Text("적음").font(.caption2).foregroundStyle(.secondary)
                        ForEach(TokenContributionIntensity.allCases, id: \.rawValue) { level in
                            RoundedRectangle(cornerRadius: 2).fill(TokenContributionGrid.color(for: level)).frame(width: 10, height: 10)
                        }
                        Text("많음").font(.caption2).foregroundStyle(.secondary)
                    }.frame(height: 11)
                }
            }
            detail(model.day(at: selectedDate)).frame(minHeight: 145)
        }
    }

    /// 잔디 색상·미제공 구분 및 마지막으로 가리킨 날짜 유지
    private func cell(_ day: AccountUsageCalendar.Day, levels: [Int64: TokenContributionIntensity], size: CGFloat) -> some View {
        Button { selectedDate = day.date } label: {
            RoundedRectangle(cornerRadius: 2)
                .fill(day.tokens.map { TokenContributionGrid.color(for: levels[$0] ?? .none) } ?? Color.clear)
                .overlay {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.white.opacity(day.tokens == nil ? 0.25 : 0.12),
                                style: StrokeStyle(lineWidth: 0.5, dash: day.tokens == nil ? [2] : []))
                }.frame(width: size, height: size)
        }
        .buttonStyle(.appGraphic)
        .help("\(AccountUsageCalendar.label(day.date)) · \(value(day))")
        .accessibilityLabel("\(AccountUsageCalendar.label(day.date)) · \(value(day))")
        .onHover { hovering in
            if hovering { selectedDate = day.date }
        }
    }

    private var weeklyChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { moveWeek(-1) } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.appIcon).disabled(weekOffset <= model.minimumWeekOffset).accessibilityLabel("이전 주")
                Text("\(AccountUsageCalendar.label(week[0].date)) – \(AccountUsageCalendar.label(week[6].date))")
                    .font(.caption).monospacedDigit()
                Button { moveWeek(1) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.appIcon).disabled(weekOffset >= 0).accessibilityLabel("다음 주")
                Spacer()
                let known = week.compactMap(\.tokens)
                Text(known.isEmpty ? "주간 내역 미제공" : "제공된 \(known.count)일 합계 \(AccountDashboardFormatting.tokenCountText(known.reduce(0, TokenUsageArithmetic.saturatingAdd)))")
                    .font(.caption.weight(.semibold))
            }
            Chart {
                ForEach(week) { day in
                    if let tokens = day.tokens {
                        if options.chartStyle == .bar {
                            BarMark(x: .value("날짜", day.date, unit: .day), y: .value("토큰", tokens))
                                .foregroundStyle(Color.accentColor)
                                .annotation(position: .top, spacing: 6,
                                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                    if let selectedDate, model.day(at: selectedDate).date == day.date {
                                        tooltip(day)
                                    }
                                }
                        } else {
                            LineMark(x: .value("날짜", day.date, unit: .day), y: .value("토큰", tokens), series: .value("연속 구간", day.segment))
                                .interpolationMethod(.linear).foregroundStyle(Color.accentColor)
                            PointMark(x: .value("날짜", day.date, unit: .day), y: .value("토큰", tokens))
                                .foregroundStyle(Color.accentColor)
                                .annotation(position: .top, spacing: 6,
                                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                    if let selectedDate, model.day(at: selectedDate).date == day.date {
                                        tooltip(day)
                                    }
                                }
                        }
                    }
                }
            }
            .chartXScale(domain: week[0].date.addingTimeInterval(-43_200)...week[6].date.addingTimeInterval(43_200))
            .chartYScale(domain: 0...max(5, Double(week.compactMap(\.tokens).max() ?? 0)))
            .chartXAxis { AxisMarks(values: week.map(\.date)) { item in
                AxisValueLabel { if let date = item.as(Date.self) { Text("\(AccountUsageCalendar.calendar.component(.day, from: date))일") } }
            } }
            .chartYAxis { AxisMarks { item in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let tokens = item.as(Int64.self) {
                        Text(AccountDashboardFormatting.tokenCountText(tokens))
                    }
                }
            } }
            .chartXSelection(value: $selectedDate)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case let .active(location):
                            if let frame = proxy.plotFrame {
                                let bounds = geometry[frame]
                                selectedDate = bounds.contains(location) ? proxy.value(atX: location.x - bounds.minX, as: Date.self) : nil
                            }
                        case .ended: selectedDate = nil
                        }
                    }
                }
            }
            .frame(height: 145)
        }
    }

    /// 선택한 막대·점에 인접한 날짜와 토큰량 표시
    private func tooltip(_ day: AccountUsageCalendar.Day) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(AccountUsageCalendar.label(day.date)).foregroundStyle(.secondary)
            Text(value(day)).fontWeight(.semibold)
        }
        .font(.caption).monospacedDigit().fixedSize()
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
    }

    /// 날짜 선택의 계정 합계만 표시; 입력·출력·캐시·세션 추정 제외
    private func detail(_ day: AccountUsageCalendar.Day) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AccountUsageCalendar.label(day.date)).font(.caption.weight(.semibold))
            Text("사용 토큰 합계").font(.caption).foregroundStyle(.secondary)
            Text(value(day)).font(.callout.monospacedDigit())
            Text(account.provider.capabilities.tokenUsage == .localFolder
                 ? (day.tokens == nil ? "저장된 기록 없음." : "사용량 (로컬 기록)")
                 : (day.tokens == nil ? "저장된 기록 없음" : "사용량 (서버 제공)"))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.18), lineWidth: 0.5) }
    }

    /// 미제공·미래 날짜와 실제 0 토큰의 표시 구분
    private func value(_ day: AccountUsageCalendar.Day) -> String {
        day.tokens.map { "\(AccountDashboardFormatting.tokenCountText($0)) 토큰" } ?? (day.isFuture ? "예정 날짜" : "미제공")
    }

    /// 서버 요약의 선택적 토큰 수치 표시
    private func metric(_ title: String, _ value: Int64?) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Text(value.map(AccountDashboardFormatting.tokenCountText) ?? "미제공").monospacedDigit()
                .help(value.map { "\(AccountDashboardFormatting.numberText($0)) 토큰" } ?? "미제공")
        }.font(.caption)
    }

    /// 설정 범위 내 주간 이동과 선택 날짜 초기화
    private func moveWeek(_ direction: Int) {
        weekOffset = min(0, max(model.minimumWeekOffset, weekOffset + direction))
        selectedDate = nil
    }
}
