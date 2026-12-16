#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import CloudKit
import Combine
import Network
import SwiftData
import SwiftUI

func cloudText(_ chinese: String, _ english: String) -> String {
    let raw = UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? ""
    return (AppLanguage(rawValue: raw) ?? .system).text(english: english, chinese: chinese)
}

@MainActor
struct LibrarySyncObserver: ViewModifier {
    let paused: Bool
    #if os(macOS)
    // Also pause for nested sheets (such as version history) that take key focus.
    @Environment(\.controlActiveState) private var windowState
    #endif
    @Environment(\.scenePhase) private var phase
    @Environment(\.modelContext) private var context
    @ObservedObject private var sync = LibrarySync.shared
    @ObservedObject private var backups = LibraryBackups.shared
    @StateObject private var connection = SetupNetwork()
    #if OFFLINE_APP
    @ObservedObject private var permission = Lab.shared
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        let active = phase == .active && windowState == .key && !paused
        #else
        let active = phase == .active && !paused
        #endif
        // Cancel a stale request on disconnect. When connectivity returns,
        // run the same checkpointed merge immediately rather than waiting 45s.
        #if OFFLINE_APP
        let online = active && connection.available == true && permission.started
        #else
        let online = active && connection.available == true
        #endif
        let syncOnline = online && sync.enabled
        let backupOnline = online && backups.automatic
        #if REOPEN_LAB && OFFLINE_APP
        let approveMerge: () -> Void = {
            guard permission.showMerge else { return }
            permission.showMerge = false
            guard !sync.busy, connection.available == true else { return }
            Lab.approveMerge(context)
        }
        #endif
        VStack(spacing: 0) {
            #if os(macOS)
            content
            #endif
            if sync.restoreBlocked, let message = sync.message {
                Label(message,systemImage:"lock.shield").font(.callout)
                    .fixedSize(horizontal:false,vertical:true).padding(12)
                    .frame(maxWidth:.infinity,alignment:.leading).background(.regularMaterial)
            }
            #if !os(macOS)
            content
            #endif
        }
            .onAppear { backups.prepare(context) }
            #if REOPEN_LAB && OFFLINE_APP
            .confirmCloudSync(isPresented: $permission.showMerge, enable: approveMerge)
            .onChange(of: permission.showMerge, initial: true) { _, showing in
                if showing { Lab.log("alert.presented") }
            }
            .onChange(of: permission.confirmSignal) { _, confirmed in
                guard confirmed else { return }
                approveMerge()
                permission.confirmSignal = false
            }
            #endif
            #if OFFLINE_APP
            .onAppear { Lab.enter(context) }
            .onChange(of: phase, initial: true) { _, value in Lab.log("scene.\(value)") }
            #endif
            .onChange(of: connection.available, initial: true) { _, value in sync.networkChanged(value) }
            .task(id: syncOnline) {
                guard syncOnline else { return }
                await sync.observe(context)
            }
            .task(id: backupOnline) {
                guard backupOnline else { return }
                await backups.observe(context)
            }
            .task(id: online) {
                if online { await backups.observeAvailability(context) }
            }
    }
}

@MainActor
private final class SetupNetwork: ObservableObject {
    @Published private(set) var available: Bool?
    #if OFFLINE_APP
    init() { available = true }
    #else
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.available = available }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
    #endif
}

// This label describes the user's preference, not the result of an operation.
func automaticBackupStatus(_ automatic: Bool) -> String {
    automatic ? cloudText("自动备份已开启", "Automatic Backup Is On")
              : cloudText("自动备份已关闭", "Automatic Backup Is Off")
}

@MainActor
private func backupIssue(_ backups: LibraryBackups) -> String? {
    var issues: [String] = []
    if backups.unconfirmed {
        issues.append(backups.manualResult ?? cloudText("备份尚未确认，请重新验证。", "Backup unconfirmed. Verify again."))
    } else if backups.manualFailed, let result = backups.manualResult {
        issues.append(result)
    }
    if !backups.accountReady, let issue = backups.accountIssue, !issues.contains(issue) { issues.append(issue) }
    if let error = backups.error, !issues.contains(error) { issues.append(error) }
    return issues.isEmpty ? nil : issues.joined(separator: "\n")
}

@MainActor
struct CloudBackupButton: View {
    @ObservedObject private var sync = LibrarySync.shared
    @ObservedObject private var backups = LibraryBackups.shared
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Binding var presented: Bool
    let source: UIView
    #else
    var sidebar = false
    @State private var presented = false
    @State private var history = false
    @State private var comparison = false
    @State private var returnToComparison = false
    @State private var pendingHistory = false
    @State private var pendingComparison = false
    #endif
    @AccessibilityFocusState private var focused: Bool
    @State private var readFailure: String?

    private var failure: String? {
        if let issue = backupIssue(backups) { return issue }
        return sync.failed ? SyncReadout(sync).spoken : nil
    }
    private var cloudIcon: String {
        !presented && failure != nil && failure != readFailure ? "exclamationmark.icloud" : "icloud"
    }

    private var spokenStatus: String {
        let syncStatus = SyncReadout(sync).spoken
        var values = [syncStatus, automaticBackupStatus(backups.automatic)]
        if let failure, failure != syncStatus { values.append(failure) }
        if backups.accountReady, let date = backups.verifiedAt {
            values.append(cloudText("上次成功备份：", "Last successful backup: ") + date.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
        }
        return values.joined(separator: " · ")
    }

    var body: some View {
        Button {
            presented.toggle()
        } label: {
            #if os(iOS)
            Image(systemName: cloudIcon).frame(width: 28, height: 28)
                .background(CloudAnchor(source: source).allowsHitTesting(false))
            #else
            if sidebar {
                Label("iCloud", systemImage: cloudIcon).labelStyle(.titleAndIcon).fixedSize()
            } else {
                Label(cloudText("iCloud 备份", "iCloud Backup"), systemImage: cloudIcon).labelStyle(.iconOnly)
            }
            #endif
        }
        #if OFFLINE_APP
        .onReceive(NotificationCenter.default.publisher(for:Notification.Name("local.panel"))) { _ in
            #if os(macOS)
            guard sidebar else { return }
            #endif
            presented = true
        }
        #endif
        .accessibilityIdentifier("library.backup")
        #if os(iOS)
        .labelStyle(.iconOnly)
        #endif
        .accessibilityLabel(cloudText("iCloud 同步与备份", "iCloud Sync and Backup"))
        .accessibilityValue(spokenStatus)
        .help(cloudText("iCloud 同步与备份", "iCloud Sync and Backup"))
        .accessibilityFocused($focused)
        .onChange(of: failure) { _, value in readFailure = presented ? value : nil }
        .onChange(of: presented) { _, visible in if visible { readFailure = failure } }
        #if os(iOS)
        .onChange(of: presented) { _, visible in if !visible { focused = true } }
        #else
        .popover(isPresented: $presented, attachmentAnchor: .rect(.bounds), arrowEdge: sidebar ? .bottom : .top) {
            BackupPanel(returnToComparison: $returnToComparison, showHistory: {
                pendingHistory = true
                presented = false
            }, showComparison: {
                pendingComparison = true
                presented = false
            })
            .frame(width: 324)
            .fixedSize(horizontal: false, vertical: true)
            .onDisappear {
                if pendingHistory {
                    pendingHistory = false
                    history = true
                } else if pendingComparison {
                    pendingComparison = false
                    comparison = true
                } else { focused = true }
            }
        }
        .sheet(isPresented: $comparison, onDismiss: {
            if !LibrarySync.shared.visibleDifferences.isEmpty {
                returnToComparison = true
                presented = true
            } else { focused = true }
        }) { CloudComparisonSheet() }
        #if !OFFLINE_APP
        .sheet(isPresented: $history, onDismiss: { focused = true }) { BackupHistorySheet() }
        #endif
        #endif
    }
}

private func cloudInk(_ scheme: ColorScheme, _ light: Int, _ night: Int) -> Color {
    let n = scheme == .dark ? night : light
    return Color(red: Double(n >> 16)/255, green: Double((n >> 8) & 255)/255, blue: Double(n & 255)/255)
}

private var automaticBackupExplanation: String {
    cloudText("提示词有变化时，自动备份到 iCloud，保留最近 7 份。", "Back up changes to iCloud automatically. Keep the last 7 backups.")
}

#if os(iOS)
@MainActor
struct AutomaticBackupOffer: View {
    @ScaledMetric(relativeTo: .body) private var closeSize: CGFloat = 14
    @ScaledMetric(relativeTo: .body) private var firstLine: CGFloat = 21
    let showFeedback: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.modelContext) private var context
    @ObservedObject private var backups = LibraryBackups.shared

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(automaticBackupExplanation)
                    .font(.body).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 16)
                Button {
                    backups.setAutomatic(true, in: context)
                    showFeedback()
                } label: {
                    Text(cloudText("开启自动备份", "Turn On Automatic Backup"))
                        .font(.body.weight(.semibold)).multilineTextAlignment(.leading)
                        .foregroundStyle(cloudInk(scheme, 0x0065C7, 0x79BCFF))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("backup.offer.enable")
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { backups.dismissOffer() } label: {
                Image(systemName: "xmark").font(.system(size: closeSize, weight: .medium))
                    .foregroundStyle(cloudInk(scheme, 0x5E626B, 0xB9BDC6)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .padding(.top, max(0, 16 + firstLine / 2 - 22))
            .accessibilityLabel(cloudText("关闭提示", "Dismiss Tip"))
            .accessibilityHint(cloudText("不会更改备份设置。", "Doesn’t change backup settings."))
            .accessibilityIdentifier("backup.offer.dismiss")
        }
        .buttonStyle(.borderless)
        .padding(.leading, 16).padding(.trailing, 1).padding(.bottom, 4)
        .background(cloudInk(scheme, 0xEEF5FD, 0x142334), in: .rect(cornerRadius: 20))
    }
}

private struct CloudAnchor: UIViewRepresentable {
    let source: UIView
    func makeUIView(context: Context) -> UIView { source }
    func updateUIView(_ view: UIView, context: Context) {}
}
private struct CloudCard: Shape {
    let arrow: CGFloat?
    func path(in rect: CGRect) -> Path {
        guard let arrow else { return RoundedRectangle(cornerRadius: 28).path(in: rect) }
        let body = RoundedRectangle(cornerRadius: 28).path(in: rect.inset(by: UIEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)))
        let tip = Path { path in
            path.move(to: CGPoint(x: arrow - 12, y: 9))
            path.addLine(to: CGPoint(x: arrow, y: 0))
            path.addLine(to: CGPoint(x: arrow + 12, y: 9))
            path.closeSubpath()
        }
        return body.union(tip)
    }
}

// A toolbar popover morphs over the source button on vertical toolbars.
// Locate the card relative to the actual button instead of assuming a top bar.
struct CloudOverlay: ViewModifier {
    @Binding var presented: Bool
    let source: UIView
    @State private var history = false
    @State private var comparison = false
    @State private var returnToComparison = false
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Resolve the live toolbar frame even when opened by the inline offer. During
    // toolbar reconstruction the source can be detached or temporarily at (0, 0).
    private func buttonFrame(in geo: GeometryProxy) -> CGRect {
        let origin = geo.frame(in: .global).origin
        let top = max(0, (source.window?.safeAreaInsets.top ?? geo.safeAreaInsets.top) - origin.y)
        if let window = source.window, !source.bounds.isEmpty {
            let frame = source.convert(source.bounds, to: window)
                .offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: -8, dy: -9)
            if frame.midY >= top + 10, frame.midY < geo.size.height, frame.midX > 0, frame.midX < geo.size.width {
                return frame
            }
        }
        return CGRect(x: geo.size.width - 120, y: top, width: 44, height: 44)
    }

    func body(content: Content) -> some View {
        content.accessibilityHidden(presented).overlay {
            GeometryReader { geo in
                let button = buttonFrame(in: geo)
                let side = button.midY > geo.safeAreaInsets.top + 85 && (button.midX > geo.size.width - 80 || button.midX < 80)
                let left = side && button.midX < 80
                let minX = left ? button.maxX + 12 : 16
                let maxX = side && !left ? button.minX - 12 : geo.size.width - 16
                let width = min(370, max(1, maxX - minX))
                let x = left ? minX : maxX - width
                let y = max(0, side ? min(geo.size.height - 170, button.midY - 70) : button.maxY + 8)
                let arrow: CGFloat? = side ? nil : min(width - 38, max(38, button.midX - x))
                let pivot = UnitPoint(x: (button.midX - x) / width, y: side ? 0.5 : 0)
                ZStack(alignment: .topLeading) {
                    if presented {
                        Color.clear.contentShape(Rectangle()).onTapGesture { presented = false }.accessibilityHidden(true)
                        ViewThatFits(in: .vertical) {
                            panel(arrow: arrow).fixedSize(horizontal: false, vertical: true)
                            ScrollView { panel(arrow: arrow) }
                        }
                        .frame(width: width, alignment: .top)
                        .frame(maxHeight: max(1, geo.size.height - y - 16), alignment: .top)
                        .accessibilityAction(.escape) { presented = false }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.84, anchor: pivot).combined(with: .opacity))
                        .offset(x: x, y: y)
                        .zIndex(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onChange(of: geo.size.width) { _, _ in if !history && !comparison { presented = false } }
                .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.2), value: presented)
            }
            .allowsHitTesting(presented)

        }
        #if !OFFLINE_APP
        .sheet(isPresented: $history) { BackupHistorySheet() }
        #endif
        .sheet(isPresented: $comparison, onDismiss: {
            if !LibrarySync.shared.visibleDifferences.isEmpty { returnToComparison = true }
            else { presented = false }
        }) { CloudComparisonSheet() }
    }
    private func panel(arrow: CGFloat?) -> some View {
        let shape = CloudCard(arrow: arrow)
        return BackupPanel(returnToComparison: $returnToComparison, showHistory: { history = true }, showComparison: { comparison = true })
        .padding(.top, arrow == nil ? 0 : 8)
        .background {
            if opaque { shape.fill(Color(uiColor: .systemBackground)) }
            else if #available(iOS 26, *) { Color.clear.glassEffect(.regular, in: shape) }
            else { shape.fill(.regularMaterial) }
        }.clipShape(shape).shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }
}
#endif

@MainActor
private struct BackupPanel: View {
    @Binding var returnToComparison: Bool
    let showHistory: () -> Void
    let showComparison: () -> Void
    #if OFFLINE_APP
    var body: some View { LabPanel() }
    #else
    @AccessibilityFocusState private var rowFocused: Bool
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @StateObject private var network = SetupNetwork()
    @ObservedObject private var backups = LibraryBackups.shared
    @Query private var prompts: [Prompt]
    @State private var submitted = false
    @State private var confirmSync = false
    @ObservedObject private var sync = LibrarySync.shared
    #if os(iOS)
    private let phone = true
    @ScaledMetric(relativeTo: .title3) private var primary = 17.0
    @ScaledMetric(relativeTo: .subheadline) private var secondary = 14.0
    @ScaledMetric(relativeTo: .subheadline) private var detailSize = 15.0
    @ScaledMetric(relativeTo: .body) private var actionSize = 15.0
    #else
    private let phone = false
    private let primary = 17.0, secondary = 14.0, detailSize = 15.0, actionSize = 13.0
    #endif
    private func ink(_ light: Int, _ night: Int) -> Color { cloudInk(scheme, light, night) }
    private var auxiliary: Color { ink(0x5E626B, 0xB9BDC6) }
    private var blue: Color { ink(0x0065C7, 0x79BCFF) }
    private var unavailable: Bool { !backups.accountReady || network.available == false }
    private var inactive: Bool {
        (prompts.isEmpty && !backups.unconfirmed) || network.available == false || backups.busy || backups.checkingInitial || submitted ||
        (!backups.accountReady && backups.accountIssue == nil && backups.error == nil)
    }
    private func timestamp(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = locale
        let cal = Calendar.current
        f.setLocalizedDateFormatFromTemplate("HHmm")
        let time = f.string(from: date)
        if cal.isDateInToday(date) { return cloudText("今天 ", "Today ") + time }
        if cal.isDateInYesterday(date) { return cloudText("昨天 ", "Yesterday ") + time }
        f.setLocalizedDateFormatFromTemplate(cal.isDate(date, equalTo: .now, toGranularity: .year) ? "MMMd" : "yMMMd")
        return f.string(from: date) + " " + time
    }
    private var status: SyncReadout { SyncReadout(sync) }

    private var syncStatus: String {
        if status.summary != nil { return cloudText("有差异", "Differences") }
        switch sync.phase {
        case .off: return cloudText("已关闭", "Off")
        case .synced: return cloudText("已同步", "Synced")
        default: return status.title
        }
    }

    private var summary: some View {
        let state = status
        let title = Text(cloudText("iCloud 同步", "iCloud Sync")).font(.system(size: primary, weight: .semibold))
        let value = Text(syncStatus).font(.system(size: detailSize)).foregroundStyle(sync.failed ? Color.primary : auxiliary)
        return VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) { title.fixedSize(); Spacer(minLength: 0); value.fixedSize() }
                VStack(alignment: .leading, spacing: 5) { title; value }
            }
            if let summary = state.summary { Text(summary) }
            if let detail = state.detail { Text(detail) }
        }
        .font(.system(size: detailSize)).foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .accessibilityElement(children: .combine)
        .onChange(of: state.spoken) { _, value in AccessibilityNotification.Announcement(value).post() }
    }

    private var retrySync: Bool {
        sync.failed || sync.phase == .paused || sync.phase == .account || sync.phase == .storage
    }

    private var retryBackup: Bool { backups.unconfirmed || backups.manualFailed || backups.error != nil }
    private var backupAction: String {
        if backups.unconfirmed { return cloudText("重新验证备份", "Verify Backup Again") }
        return retryBackup ? cloudText("重试备份", "Retry Backup") : cloudText("立即备份", "Back Up Now")
    }

    private var backupResult: String? {
        guard !submitted, !backups.busy else { return nil }
        if let issue = backupIssue(backups) { return issue }
        // A saved outcome can outlive the data it describes. Keep the historical
        // date below, but only repeat success or reuse for a matching receipt.
        guard network.available != false, backups.accountReady, !backups.checkingInitial,
              !prompts.isEmpty, let result = backups.manualResult, backups.verifiedAt != nil else { return nil }
        guard backups.matchesVerifiedLibrary(context) else {
            return cloudText("尚未确认当前内容与上次备份一致。", "Current content hasn’t been verified against the last backup.")
        }
        return result
    }

    @ViewBuilder private var automaticRow: some View {
        let title = Text(automaticBackupStatus(backups.automatic)).font(.system(size: detailSize))
        if !backups.automatic && !unavailable && !backups.busy && !submitted && !backups.checkingInitial && !retryBackup && !retrySync && status.summary == nil {
            let enable = Button {
                backups.setAutomatic(true, in: context)
            } label: {
                Text(cloudText("开启自动备份", "Turn On Automatic Backup"))
                    .font(.system(size: actionSize, weight: .medium)).foregroundStyle(blue)
                    .frame(minHeight: phone ? 44 : 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("backup.enable")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { title.fixedSize(); Spacer(minLength: 0); enable.fixedSize() }
                VStack(alignment: .leading, spacing: 0) { title; enable }
            }
        } else {
            title
        }
    }

    @ViewBuilder private func backupStatus(_ result: String?) -> some View {
        if submitted || backups.busy {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text((backups.busy ? backups.message : nil) ?? (backups.unconfirmed ? cloudText("正在验证备份…", "Verifying backup…") : cloudText("正在备份…", "Backing up…")))
                    .fontWeight(.semibold)
            }
        } else if let result {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if retryBackup || !backups.accountReady {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                }
                Text(result).font(.system(size: detailSize)).foregroundStyle(.primary)
            }
            if network.available == false {
                Text(cloudText("请联网后重试。", "Reconnect and try again."))
            }
        } else if network.available == false {
            Text(cloudText("联网后可备份。", "Reconnect to back up."))
        } else if !backups.accountReady {
            ProgressView(cloudText("正在检查 iCloud 账户…", "Checking iCloud account…")).controlSize(.small)
        } else if backups.checkingInitial {
            ProgressView(cloudText("正在检查备份…", "Checking backups…")).controlSize(.small)
        } else if prompts.isEmpty {
            Text(cloudText("添加提示词后可备份。", "Add a prompt to back up."))
        } else if backups.verifiedAt == nil {
            Text(cloudText("尚无已确认的备份", "No confirmed backup yet"))
        }
        if backups.accountReady, let date = backups.verifiedAt {
            Text(cloudText("上次成功备份：", "Last successful backup: ") + timestamp(date))
                .font(.system(size: secondary)).monospacedDigit().foregroundStyle(auxiliary)
        }
    }
    private func action(_ title: String, primary: Bool, disabled: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).font(.system(size: actionSize, weight: .medium)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: phone ? 44 : 34)
                .foregroundStyle(primary ? ink(0xFFFFFF, 0x061528) : Color.primary)
                .background(primary ? blue : ink(0xE9EDF3, 0x373940), in: Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.48 : 1)
    }
    @ViewBuilder private var buttons: some View {
        action(cloudText("从备份恢复", "Restore from Backup"), primary: false, disabled: unavailable || backups.busy || submitted, perform: showHistory)
            .accessibilityIdentifier("backup.history")
        action(backupAction, primary: true, disabled: inactive) {
            guard !inactive else { return }
            let verify = backups.unconfirmed
            submitted = true
            Task {
                if verify { await backups.verifyPending(in: context) }
                else { await backups.run(context) }
                submitted = false
            }
        }
    }
    var body: some View {
        let result = backupResult
        VStack(spacing: 0) {
            summary
            if retrySync {
                Button {
                    if sync.enabled { sync.syncNow(context) }
                    else { confirmSync = true }
                } label: {
                    Text(cloudText("重试同步", "Retry Sync"))
                        .font(.system(size: actionSize, weight: .medium)).foregroundStyle(blue)
                        .frame(maxWidth: .infinity, minHeight: phone ? 44 : 34, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(sync.busy || network.available == false)
                .accessibilityIdentifier("backup.retrySync")
            }
            if status.summary != nil {
                Divider().padding(.top, 12)
                Button(action: showComparison) {
                    HStack {
                        Text(status.title).font(.callout)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }.foregroundStyle(blue).frame(minHeight: 48).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).accessibilityIdentifier("backup.compare")
                    .accessibilityFocused($rowFocused)
                    .onChange(of: returnToComparison, initial: true) { _, returning in
                        if returning { rowFocused = true; returnToComparison = false }
                    }
                Divider()
            } else {
                Divider().padding(.top, 12)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(cloudText("iCloud 备份", "iCloud Backup"))
                    .font(.system(size: primary, weight: .semibold))
                automaticRow
                backupStatus(result)
            }
                .padding(.top, 13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.system(size: detailSize)).foregroundStyle(.primary)
                .onChange(of: result) { _, result in
                    if let result { AccessibilityNotification.Announcement(result).post() }
                }
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: phone ? 8 : 10) { buttons }
                    .frame(minWidth: actionSize * (cloudText("中", "en") == "中" ? 12.8 : 18.8))
                VStack(spacing: 10) { buttons }
            }.padding(.top, 12)
        }
        .padding(.horizontal, phone ? 18 : 20).padding(.vertical, 18)
        .confirmCloudSync(isPresented: $confirmSync) {
            guard network.available == true, !sync.busy else { return }
            sync.enable(context)
        }
        #if os(iOS)
        .background(opaque ? Color(uiColor: .systemBackground) : .clear)
        #else
        .background(opaque ? Color(nsColor: .windowBackgroundColor) : .clear)
        #endif
    }
    #endif
}

private extension View {
    func confirmCloudSync(isPresented: Binding<Bool>, enable: @escaping () -> Void) -> some View {
        alert(cloudText("开启 iCloud 同步？", "Turn On iCloud Sync?"), isPresented: isPresented) {
            Button(cloudText("开启并合并", "Turn On and Merge")) {
                enable()
            }
            Button(cloudText("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(cloudText("先在本机备份，再将整个资料库与 iCloud 合并。", "Back up on this device, then merge your entire library with iCloud."))
        }
    }
}

@MainActor
private struct SyncReadout {
    var icon = "icloud"
    var title: String
    var detail: String?
    var summary: String?
    var progress = false
    var spoken: String { [title, detail, summary].compactMap { $0 }.joined(separator: " · ") }

    init(_ sync: LibrarySync) {
        let phase = sync.phase
        switch phase {
        case .off:
            icon = "icloud.slash"
            title = cloudText("同步已关闭", "Sync Is Off")
            if sync.failed { detail = sync.message }
        case .checking, .pending, .differences:
            progress = phase == .checking
            title = cloudText("正在同步…", "Syncing…")
        case .synced:
            icon = "checkmark.icloud"
            title = cloudText("已与 iCloud 同步", "Synced with iCloud")
        case .offline:
            icon = "icloud.slash"
            title = cloudText("等待联网", "Waiting for Connection")
            detail = cloudText("联网后自动继续同步。", "Sync resumes automatically when you reconnect.")
        case .account, .storage, .paused:
            icon = "exclamationmark.icloud"
            switch phase {
            case .account:
                title = sync.enabled ? cloudText("请检查同步账户", "Check Sync Account") : cloudText("同步未开启", "Sync Is Off")
                detail = sync.confirmedOwnerMismatch
                    ? cloudText("请切回原 Apple 账户后继续同步。", "Switch back to your original Apple Account to continue syncing.")
                    : cloudText("请检查 iCloud 登录状态。", "Check your iCloud sign-in.")
            case .storage:
                title = cloudText("同步空间不足", "Not Enough Storage to Sync")
                detail = cloudText("请检查本机和 iCloud 可用空间，腾出空间后重试同步。", "Check device and iCloud storage. Free up space and retry sync.")
            default:
                title = cloudText("同步未完成", "Sync Incomplete")
                detail = sync.message ?? cloudText("请稍后重试同步。", "Retry sync later.")
            }
        }
        guard let first = sync.visibleDifferences.first else { return }
        let count = sync.visibleDifferences.count
        if phase != .differences && phase != .synced { detail = [title, detail].compactMap { $0 }.joined(separator: " · ") }
        title = cloudText("查看差异", "Compare Versions")
        icon = "doc.on.doc"
        progress = false
        summary = count > 1 ? cloudText("有 \(count) 条提示词存在不同版本", "\(count) prompts have different versions") : first.reason
    }
}

@MainActor
struct CloudBackupSettings: View {
    @Environment(\.modelContext) private var context
    @ObservedObject private var backups = LibraryBackups.shared
    @State private var history = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { backups.automatic },
                set: { backups.setAutomatic($0, in: context) }
            )) {
                Label(cloudText("iCloud 自动备份", "Automatic iCloud Backup"), systemImage: "icloud")
            }
            .toggleStyle(.switch)
            .disabled(backups.busy || (!backups.automatic && !backups.accountReady))
            BackupInfo()
            #if !OFFLINE_APP
            #if os(iOS)
            NavigationLink { BackupHistory() } label: {
                Label(cloudText("从备份恢复", "Restore from Backup"), systemImage: "clock.arrow.circlepath")
            }.disabled(backups.busy).accessibilityIdentifier("settings.restore")
            #else
            RestoreButton { history = true }
            #endif
            SavedDraftButton()
            #endif
        } footer: {
            Text(automaticBackupExplanation)
        }
        #if os(macOS) && !OFFLINE_APP
        .sheet(isPresented: $history) { BackupHistorySheet() }
        #endif
    }
}

@MainActor
private struct BackupInfo: View {
    @StateObject private var network = SetupNetwork()
    @ObservedObject private var backups = LibraryBackups.shared

    var body: some View {
        if !backups.busy, let issue = backupIssue(backups) {
            Text(issue).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        } else if network.available == false {
            Text(backups.automatic ? cloudText("联网后会自动备份。", "Backup will start when you’re back online.") : cloudText("当前离线。", "You’re offline.")).foregroundStyle(.secondary)
        } else if !backups.accountReady {
            ProgressView(cloudText("正在检查 iCloud 账户…", "Checking iCloud account…")).controlSize(.small)
        } else if backups.busy || backups.checkingInitial {
            ProgressView((backups.busy ? backups.message : nil) ?? cloudText("正在检查 iCloud 备份…", "Checking for iCloud backups…")).controlSize(.small)
        }
        if backups.accountReady, let date = backups.verifiedAt {
            LabeledContent(cloudText("上次成功备份", "Last successful backup")) {
                Text(date, format: .dateTime.month().day().hour().minute().second())
            }
        }
    }
}

#if !OFFLINE_APP
@MainActor
private struct RestoreButton: View {
    let action: () -> Void
    @ObservedObject private var backups = LibraryBackups.shared

    var body: some View {
        Button(action: action) {
            Label(cloudText("从备份恢复", "Restore from Backup"), systemImage: "clock.arrow.circlepath")
        }
        .disabled(backups.busy)
    }
}

@MainActor
private struct BackupHistorySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            BackupHistory()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(cloudText("关闭", "Close")) { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 430)
        #endif
    }
}

@MainActor
private struct BackupHistory: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @ObservedObject private var backups = LibraryBackups.shared
    @ObservedObject private var sync = LibrarySync.shared
    @State private var loading = true
    @State private var preview: RestorePreview?
    @State private var restored: Int?
    @State private var accountGeneration = 0
    @State private var failedPreview: (id: String, error: String)?

    private struct RestorePreview {
        let item: CloudSnapshot
        let missing: Int
        let syncNotice: String?
    }

    var body: some View {
        Form {
            if let restored {
                Text(cloudText("已恢复 \(restored) 条提示词。", restored == 1 ? "Restored 1 prompt." : "Restored \(restored) prompts."))
                doneButton
            } else {
                versions
            }
        }
        .formStyle(.grouped)
        .navigationTitle(cloudText("从备份恢复", "Restore from Backup"))
        .navigationDestination(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            Form {
                if let preview { previewRows(preview) }
            }
            .formStyle(.grouped)
            .navigationTitle(cloudText("恢复预览", "Restore Preview"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: backups.versions.map(\.id)) { _, ids in
            if let selected = preview?.item.id, !ids.contains(selected) { preview = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged).receive(on: DispatchQueue.main)) { _ in
            accountGeneration += 1
            preview = nil
            restored = nil
            dismiss()
        }
        .task { await refresh() }
    }

    // Keep the rest of a successfully loaded list usable after one preview fails.
    // An inventory/account failure must not reveal cached entries instead.
    private var previewFailureID: String? {
        guard let failedPreview, backups.accountReady, failedPreview.error == backups.error,
              backups.versions.contains(where: { $0.id == failedPreview.id }) else { return nil }
        return failedPreview.id
    }

    @ViewBuilder private var versions: some View {
        if loading || backups.busy {
            ProgressView(cloudText("正在读取备份…", "Loading backups…"))
        } else if let error = backups.error, previewFailureID == nil {
            Text(error)
            Button(cloudText("重试", "Retry")) { Task { await refresh() } }
        } else if backups.versions.isEmpty {
            Text(cloudText("暂无备份", "No Backups Yet")).foregroundStyle(.secondary)
        } else {
            ForEach(backups.versions.sorted { $0.date > $1.date }, id: \.id) { item in
                Button {
                    let generation = accountGeneration
                    Task {
                        guard let missing = await backups.preview(item, in: context),
                              generation == accountGeneration,
                              let fetched = backups.versions.first(where: { $0.id == item.id }) else {
                            if generation == accountGeneration, let error = backups.error {
                                failedPreview = (item.id, error)
                            }
                            return
                        }
                        failedPreview = nil
                        preview = RestorePreview(item: fetched, missing: missing, syncNotice: backups.message)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.date, format: .dateTime.year().month().day().hour().minute().second())
                            if item.count >= 0 {
                                Text(cloudText("\(item.count) 条提示词", item.count == 1 ? "1 prompt" : "\(item.count) prompts"))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                Text(cloudText("数量未知，点按重新读取。", "Count unavailable. Tap to read again."))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            if previewFailureID == item.id, let error = backups.error {
                                Text(error).font(.subheadline).foregroundStyle(.primary)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("backup.snapshot.\(item.id)")
            }
            if previewFailureID != nil {
                Button(cloudText("刷新备份列表", "Refresh Backups")) { Task { await refresh() } }
            }
        }
    }

    @ViewBuilder private func previewRows(_ result: RestorePreview) -> some View {
        let count = result.missing
        Section {
            LabeledContent(cloudText("备份时间", "Backup")) {
                Text(result.item.date, format: .dateTime.year().month().day().hour().minute().second())
            }
            if result.item.count >= 0 {
                LabeledContent(cloudText("备份中的提示词", "Prompts in backup"), value: result.item.count.formatted())
                if result.syncNotice == nil {
                    LabeledContent(cloudText("资料库中已有", "Already in library"), value: max(0, result.item.count - count).formatted())
                }
            }
            LabeledContent(cloudText("可恢复", "Available to restore"), value: count.formatted()).fontWeight(.medium)
            if let notice = result.syncNotice { Text(notice) }
        } footer: {
            if count == 0 && result.syncNotice == nil {
                Text(cloudText("资料库中已有这些提示词，无需恢复。", "All prompts in this backup are already in your library."))
            } else if count > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cloudText("只补回当前资料库中缺少的提示词，不会覆盖已有内容。", "Only missing prompts will be restored. Existing prompts won’t change."))
                    if sync.enabled {
                        Text(cloudText("恢复的提示词也会同步到其他设备。", "Restored prompts will sync to your other devices."))
                    }
                }
            }
        }
        if count == 0 {
            Button(cloudText("返回备份列表", "Back to Backups")) { preview = nil }
        } else {
            if backups.busy {
                ProgressView(cloudText("正在恢复…", "Restoring…"))
            } else {
                if let error = backups.error { Text(error).foregroundStyle(.primary) }
                Button(cloudText("恢复 \(count) 条提示词", count == 1 ? "Restore 1 Prompt" : "Restore \(count) Prompts")) {
                    Task {
                        guard backups.versions.contains(where: { $0.id == result.item.id }) else { return }
                        if let actual = await backups.restore(result.item, in: context) {
                            restored = actual
                            preview = nil
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                Button(cloudText("取消", "Cancel"), role: .cancel) { preview = nil }
            }
        }
    }

    private var doneButton: some View {
        Button(cloudText("完成", "Done")) { dismiss() }
    }

    private func refresh() async {
        loading = true
        failedPreview = nil
        await backups.refresh()
        loading = false
    }
}
#endif

@MainActor
struct CloudControls: View {
    @StateObject private var network = SetupNetwork()
    @Environment(\.modelContext) private var context
    @ObservedObject private var sync = LibrarySync.shared
    @State private var showHelp = false
    @State private var comparison = false
    @State private var confirmEnable = false
    @State private var confirmDisable = false

    private var explanation: String {
        cloudText(
            "使用私人 iCloud 在登录同一 Apple 账户的设备间同步提示词库。首次合并前会先在本机备份。变量默认值、最近复制记录和 API 密钥不参与同步。",
            "Sync your prompt library through private iCloud storage across devices using the same Apple Account. A local backup is created before the first merge. Variable defaults, recent copy history and API keys stay on this device."
        )
    }

    var body: some View {
        #if os(macOS)
        CloudBackupSettings()
        #endif

        Section {
            HStack(spacing: 10) {
                let status = SyncReadout(sync)
                if status.progress { ProgressView().controlSize(.small) }
                else { Image(systemName: status.icon).foregroundStyle(.secondary).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 4) {
                    if status.summary != nil {
                        Button(status.title) { comparison = true }.buttonStyle(.borderless)
                    } else { Text(status.title) }
                    if let summary = status.summary { Text(summary) }
                    if let detail = status.detail { Text(detail) }
                    if !sync.enabled && network.available == false {
                        Text(cloudText("请联网后开启同步。", "Connect to the internet to turn on sync."))
                    }
                }.foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if sync.enabled {
                    Button(sync.failed ? cloudText("重试同步", "Retry Sync") : cloudText("立即同步", "Sync Now")) { sync.syncNow(context) }
                        .buttonStyle(.borderless).disabled(sync.busy).fixedSize()
                } else {
                    Button(sync.failed ? cloudText("重试同步", "Retry Sync") : cloudText("开启同步", "Turn On Sync")) { confirmEnable = true }
                        .buttonStyle(.borderless).disabled(sync.busy || network.available != true).fixedSize()
                }
            }
            if sync.enabled {
                Button(cloudText("关闭同步", "Turn Off Sync")) { confirmDisable = true }
            }
        } header: {
            HStack(spacing: 0) {
                Text(cloudText("iCloud 提示词同步", "iCloud Prompt Sync")).textCase(nil)
                Button { showHelp.toggle() } label: {
                    Image(systemName: "info.circle").font(.system(size: 17, weight: .regular))
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 30, height: 24)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.sync.info")
                .accessibilityLabel(showHelp ? cloudText("收起同步说明", "Hide sync info") : cloudText("查看同步说明", "About iCloud Sync"))
                .accessibilityValue(showHelp ? cloudText("已展开", "Expanded") : cloudText("已收起", "Collapsed"))
            }
        } footer: {
            if showHelp { Text(explanation).fixedSize(horizontal: false, vertical: true) }
        }
        .sheet(isPresented: $comparison) { CloudComparisonSheet() }
        .confirmCloudSync(isPresented: $confirmEnable) {
            guard network.available == true, !sync.busy else { return }
            sync.enable(context)
        }
        .alert(cloudText("在此设备上关闭同步？", "Turn Off Sync on This Device?"), isPresented: $confirmDisable) {
            Button(cloudText("关闭同步", "Turn Off Sync")) { sync.disable() }
            Button(cloudText("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(cloudText("本机提示词库将保留。此设备上的更改将不再同步到 iCloud。", "Your local prompt library will be kept. Changes on this device will no longer sync to iCloud."))
        }
    }
}
#endif
