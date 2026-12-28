import AppKit
import BatteryHistory
import Charts
import Combine
import Diagnostics
import HIDPPKit
import SwiftUI
import UserNotifications

@main
@MainActor
enum BoltBatteryApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        // NSApplication keeps a weak delegate; retain it for the entire event loop.
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let settings = AppSettings()
    private lazy var model = BatteryModel()
    private lazy var supportExport = SupportExportController(model: model, settings: settings)
    private lazy var settingsMenu = SettingsMenuController(settings: settings)
    private lazy var lowBatteryNotifier = LowBatteryNotifier(settings: settings)
    private var configuringNotifications = false
    private var statusItem: NSStatusItem?
    private lazy var historyPanel = HistoryPanel(content: HistoryPanelView(model: model, openSettings: { [weak self] in
        self?.showSettings()
    }))
    private var subscription: AnyCancellable?
    private var settingsSubscriptions: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        settingsMenu.onCopyDiagnostics = { [weak self] in self?.supportExport.copyDiagnostics() }
        settingsMenu.onExportHistory = { [weak self] in self?.supportExport.exportHistory() }
        UNUserNotificationCenter.current().delegate = self
        DiagnosticFile.shared.setEnabled(settings.fileLogging)
        DiagnosticLogger(category: "app").info("Application started")
        MouseIcon.dumpPreviewIfRequested()
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggleHistoryPanel(_:))
        self.statusItem = statusItem

        // objectWillChange는 값이 바뀌기 직전에 오므로 다음 런루프 턴에 읽는다.
        subscription = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateButton() }
        }
        settings.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateButton() }
        }.store(in: &settingsSubscriptions)
        settings.$fileLogging.dropFirst().sink { enabled in
            DiagnosticFile.shared.setEnabled(enabled)
            DiagnosticLogger(category: "app").info("File logging \(enabled ? "enabled" : "disabled")")
        }.store(in: &settingsSubscriptions)
        settings.$theme.sink { [weak self] theme in
            NSApp.appearance = theme.appearance
            self?.historyPanel.appearance = theme.appearance
        }.store(in: &settingsSubscriptions)
        model.$devices.sink { [weak self] devices in
            Task { await self?.lowBatteryNotifier.process(devices) }
        }.store(in: &settingsSubscriptions)
        updateButton()

        // 메뉴바 버튼이 여는 화면을 같은 경로로 캡처할 수 있게 한다.
        if CommandLine.arguments.contains("--debug-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { statusItem.button?.performClick(nil) }
        }
    }

    @objc private func toggleHistoryPanel(_ button: NSStatusBarButton) {
        if historyPanel.isVisible {
            historyPanel.orderOut(nil)
            return
        }
        model.refreshNow()
        historyPanel.show(below: button)
    }

    private func updateButton() {
        guard let button = statusItem?.button else { return }
        button.image = settings.displayMode == .percentOnly ? nil : MouseIcon.image(for: model.primary)
        button.title = settings.displayMode == .iconOnly ? "" :
            (settings.displayMode == .iconAndPercent ? " " : "") + MenuBarIcon.title(for: model.primary)
        button.setAccessibilityLabel("Bolt Battery · \(MenuBarIcon.title(for: model.primary))")
    }

    private func showSettings() {
        historyPanel.orderOut(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self, let statusItem = self.statusItem, let button = statusItem.button else { return }
            let menu = self.settingsMenu.makeMenu(
                launchAtLogin: self.model.launchAtLogin,
                onLaunchAtLogin: { [weak self] in
                    guard let self else { return }
                    self.model.setLaunchAtLogin(!self.model.launchAtLogin)
                },
                onRefresh: self.model.refreshNow,
                onClear: self.model.clearHistory,
                onNotificationThreshold: { [weak self] in self?.configureNotifications($0) }
            )
            menu.delegate = self
            statusItem.menu = menu
            button.performClick(nil)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        statusItem?.menu = nil
    }

    private func configureNotifications(_ threshold: Int) {
        guard !configuringNotifications else { return }
        configuringNotifications = true
        Task {
            defer { configuringNotifications = false }
            do {
                guard try await lowBatteryNotifier.configure(threshold) else {
                    showNotificationError("시스템 설정 > 알림 > Bolt Battery에서 알림을 허용해 주세요.")
                    return
                }
                await lowBatteryNotifier.process(model.devices)
            } catch {
                showNotificationError(error.localizedDescription)
            }
        }
    }

    private func showNotificationError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "배터리 알림을 켤 수 없습니다"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLogger(category: "app").info("Application stopped")
        DiagnosticFile.shared.flush()
    }
}

enum MenuBarIcon {
    static func title(for device: DeviceStatus?) -> String {
        guard let battery = device?.battery else { return "--" }
        return "\(battery.percent)%"
    }
}

struct HistoryPanelView: View {
    @ObservedObject var model: BatteryModel
    let openSettings: () -> Void
    @State private var range: HistoryRange = .daily

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                DeviceSection(model: model)
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("설정")
            }
            Divider()
            rangeSelector
            chartPanel
            if let error = model.launchAtLoginError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 330)
    }

    @ViewBuilder
    private var rangeSelector: some View {
        let picker = Picker("범위", selection: $range) {
            ForEach(HistoryRange.allCases) { Text(Self.title(for: $0)).tag($0) }
        }
        .labelsHidden()

        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            picker.pickerStyle(.tabs)
        } else {
            picker.pickerStyle(.segmented)
        }
        #else
        picker.pickerStyle(.segmented)
        #endif
    }

    private var chartPanel: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return HistoryChart(points: model.chartPoints(range), range: range)
            .frame(height: 150)
            .padding(10)
            .background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .overlay { shape.fill(.primary.opacity(0.035)) }
            }
            .overlay {
                shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.45))
                    .allowsHitTesting(false)
            }
    }

    static func title(for range: HistoryRange) -> String {
        switch range {
        case .hourly: "시간별"
        case .daily: "일간"
        case .weekly: "주간"
        }
    }
}

struct DeviceSection: View {
    @ObservedObject var model: BatteryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.receiverState {
            case .noReceiver:
                Text("Bolt 리시버가 연결되지 않았습니다").foregroundStyle(.secondary)
            case .openFailed(let reason, let needsInputMonitoring):
                Text("리시버를 열 수 없습니다 (\(reason))").foregroundStyle(.secondary)
                HStack {
                    if needsInputMonitoring {
                        Button("입력 모니터링 권한 허용…") { model.requestInputMonitoring() }
                    }
                    Button("다시 시도") { model.retryReceivers() }
                }
            case .ready:
                if model.displayDevices.isEmpty {
                    Text("장치를 찾는 중입니다. 마우스를 움직여 주세요.").foregroundStyle(.secondary)
                }
            }
            ForEach(model.displayDevices) { device in
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.headline)
                        .frame(minHeight: 28)
                    (Text(Self.percent(for: device)).monospacedDigit().foregroundColor(.primary)
                        + Text(" · " + Self.detail(for: device)).foregroundColor(.secondary))
                        .font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func percent(for device: DeviceStatus) -> String {
        guard let battery = device.battery else { return "--" }
        return "\(battery.isApproximate ? "약 " : "")\(battery.percent)%\(battery.isCharging ? " ⚡︎" : "")"
    }

    static func detail(for device: DeviceStatus) -> String {
        let seen = device.lastUpdated.map { $0.formatted(date: .omitted, time: .shortened) } ?? "없음"
        return device.isReachable ? "마지막 확인 \(seen)" : "응답 없음, 마지막 확인 \(seen)"
    }
}

struct HistoryChart: View {
    let points: [ChartPoint]
    let range: HistoryRange

    var body: some View {
        if points.isEmpty {
            Text("기록 없음")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let now = Date()
            let domain = range.domain(now: now)
            Chart {
                ForEach(points.filter(\.isCharging)) { point in
                    RectangleMark(
                        xStart: .value("충전 시작", max(domain.lowerBound, point.time)),
                        xEnd: .value("충전 끝", min(domain.upperBound, Self.intervalEnd(for: point.time, range: range))),
                        yStart: .value("최소", 0), yEnd: .value("최대", 100)
                    )
                    .foregroundStyle(Color.green.opacity(0.16))
                }
                if let unit = range.bucket {
                    ForEach(points) { point in
                        BarMark(x: .value("시각", point.time, unit: unit), y: .value("배터리", point.percent))
                            .foregroundStyle(Color.accentColor.gradient)
                    }
                } else {
                    lineSegments
                }
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: 0...100)
            .chartPlotStyle { plot in plot.clipped() }
            .chartOverlay { proxy in
                ChartHoverOverlay(proxy: proxy, points: points, range: range)
            }
            .chartYAxis { AxisMarks(values: [0, 50, 100]) }
            .chartXAxis {
                if let ticks = range.axisTicks(now: now) {
                    AxisMarks(values: ticks) { axisMark($0, domain: domain) }
                } else {
                    AxisMarks(values: .automatic(desiredCount: 4)) { axisMark($0, domain: domain) }
                }
            }
        }
    }

    @AxisMarkBuilder
    private func axisMark(_ value: AxisValue, domain: ClosedRange<Date>) -> some AxisMark {
        let edge = domain.upperBound.timeIntervalSince(domain.lowerBound) / 8
        if let date = value.as(Date.self), domain.contains(date) {
            AxisGridLine()
            AxisValueLabel(centered: false, anchor: date > domain.upperBound.addingTimeInterval(-edge) ? .topTrailing :
                date < domain.lowerBound.addingTimeInterval(edge) ? .topLeading : .top) {
                Text(Self.axisLabel(for: date, range: range))
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }

    @ChartContentBuilder
    private var lineSegments: some ChartContent {
        ForEach(ChartSegment.split(points)) { segment in
            ForEach(segment.points) { point in
                AreaMark(x: .value("시각", point.time), y: .value("배터리", point.percent),
                         series: .value("기록 구간", segment.id))
                    .foregroundStyle(.linearGradient(colors: [Color.accentColor.opacity(0.35), .clear], startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.linear)
                LineMark(x: .value("시각", point.time), y: .value("배터리", point.percent),
                         series: .value("기록 구간", segment.id))
                    .foregroundStyle(Color.accentColor)
                    .interpolationMethod(.linear)
                if segment.points.count == 1 {
                    PointMark(x: .value("시각", point.time), y: .value("배터리", point.percent))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    static func intervalEnd(for date: Date, range: HistoryRange) -> Date {
        guard let unit = range.bucket else { return date.addingTimeInterval(BatteryHistory.recordingInterval) }
        return Calendar.current.date(byAdding: unit, value: 1, to: date) ?? date
    }

    /// 폴링 간격은 tolerance를 포함하면 10분 구간보다 길어(`BatteryModel.pollInterval` + `pollTolerance`) 정상 응답 중에도 구간 하나를 건너뛴다.
    /// 시간별 차트는 한 구간 누락까지 이어 그리고 그보다 긴 공백만 기록 없음으로 본다.
    static func connects(_ before: Date, _ after: Date) -> Bool {
        after.timeIntervalSince(before) <= 2 * BatteryHistory.recordingInterval
    }

    static func axisLabel(for date: Date, range: HistoryRange, timeZone: TimeZone = .current) -> String {
        switch range {
        case .hourly:
            date.formatted(Date.VerbatimFormatStyle(
                format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                timeZone: timeZone, calendar: Calendar(identifier: .gregorian)))
        case .daily, .weekly: date.formatted(.dateTime.month(.abbreviated).day())
        }
    }
}
