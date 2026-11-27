import ShenxianyunKit
import SwiftUI
import UniformTypeIdentifiers

/// AppShell 持有，页面切换不会重复消费启动刷新，也不会丢失断开刷新。
@MainActor
final class SXYHomeSession: ObservableObject {
    @Published var refreshGeneration = 0
    var refreshedGeneration: Int?
    private var wasConnected = false
    var isolatedImportAttempted = false
    @Published var restriction: AccessRestriction?
    var recoveryTask: Task<Bool, Never>?
    var nextCheck = Date.distantPast
    var retryNotBefore = Date.distantPast
    var failures = 0

    func observe(_ status: String) {
        if status == "connected" { wasConnected = true }
        else if status != "connecting" && status != "disconnecting" && wasConnected {
            wasConnected = false
            refreshGeneration += 1
        }
    }
}

/// 未连接时只展示提取码和启动；配置选项跟随实际隧道状态。
struct ShenxianyunHomeView: View {
    @ObservedObject var vpn: VPNController
    @ObservedObject var profiles: ProfilesViewModel
    @ObservedObject var command: ClashCommandClient
    @ObservedObject var nodes: NodesModel
    let client: ShenxianyunClient
    @ObservedObject var session: SXYHomeSession
    /// 进入上游那套完整界面（节点选择、设置都在里面）。
    let openUpstream: () -> Void
    let openNodes: () -> Void
    @AppStorage("shenxianyun.profile_id", store: UserDefaults(suiteName: ShenxianyunProfile.appGroup))
    private var installedProfileID = ""

    @Environment(\.scenePhase) private var scenePhase
    @State private var previewConnected = false
    @State private var previewNode = "自动选择"
    @State private var showsNodes = false
    @State private var showsImport = false
    @State private var isWorking = false
    @State private var isStarting = false
    @State private var inputCode = ""
    @State private var notice: String?
    @State private var accessCode: String?
    @State private var expiresAt: String?

    private var isConnected: Bool { DevelopmentBootstrap.uiPreview ? previewConnected : vpn.status == "connected" }
    private var isTransitioning: Bool {
        vpn.status == "connecting" || vpn.status == "disconnecting"
    }

    private var hasSelectedExternalSubscription: Bool {
        guard let profile = profiles.profiles.first(where: { $0.id == profiles.activeProfileID }),
              profile.id != installedProfileID, case .url = profile.source else { return false }
        return true
    }

    private var statusText: String {
        if DevelopmentBootstrap.uiPreview { return previewConnected ? "页面预览中" : "已停止" }
        switch vpn.status {
        case "connected": return "运行中"
        case "connecting": return "连接中"
        case "disconnecting": return "断开中"
        default: return "已停止"
        }
    }

    var body: some View {
        ZStack {
            SXYTheme.canvas
            compactLayout
        }
        .sheet(isPresented: $showsImport) {
            ShenxianyunImportView(client: client, onImported: handleImported, onOtherImported: handleOtherImported,
                                  canSelectOther: !isConnected && !isTransitioning)
                .shenxianyunLight()
        }
        .onChange(of: showsImport) { visible in
            if visible {
                session.recoveryTask?.cancel()
            } else {
                session.nextCheck = .distantPast
                Task { _ = await checkRecovery(force: true) }
            }
        }
        .sheet(isPresented: $showsNodes) {
            if DevelopmentBootstrap.uiPreview { previewNodes }
            else { ShenxianyunNodesView(nodes: nodes) }
        }
        .task(id: session.refreshGeneration) { await loadState() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if !showsImport {
                await client.refreshEndpoints()
                _ = await checkRecovery(force: true)
            }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                _ = await checkRecovery()
            }
        }
        .onChange(of: profiles.profiles.map(\.id)) { _ in
            Task { await refreshWhenReady() }
        }
        .onChange(of: profiles.busyProfileID) { value in
            if value == nil { Task { await refreshWhenReady() } }
        }
        .onChange(of: vpn.status) { _ in
            if !isConnected { showsNodes = false }
            if let failure = UserDefaults(suiteName: ShenxianyunProfile.appGroup)?
                .string(forKey: "shenxianyun.connection_error") { notice = failure }
        }
        .shenxianyunLight()
    }

    // MARK: - 两套布局

    /// iPhone、以及 iPad 上分屏/侧拉挤成 compact 宽度时。单列居中。
    private var compactLayout: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 18) {
                    brandColumn(powerSize: min(280, max(192, geometry.size.height * 0.30)))
                    if isConnected { controlColumn }
                }
                .padding(24)
                .frame(maxWidth: geometry.size.width > 700 ? 760 : 560)
                .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 32))
                .background(RoundedRectangle(cornerRadius: 32).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 32).stroke(.white.opacity(0.8)))
                .padding(16)
            }
        }
    }

    /// 左栏 / 上半：品牌、电源键、状态。
    private func brandColumn(powerSize: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
            if !isConnected {
                SXYActionRow(
                    icon: "key.fill",
                    title: accessCode == nil ? "输入提取码" : "切换提取码",
                    trailing: .chevron,
                    action: { showsImport = true })
                    .disabled(isWorking || isStarting || isTransitioning)
                    .padding(.horizontal, 28).padding(.top, 24)
            }
            SXYPowerButton(
                isOn: isConnected,
                isBusy: isTransitioning || (!isConnected && (isWorking || isStarting)),
                diameter: powerSize, action: togglePower)
                .padding(.top, 18)

            if isConnected { statusRow.padding(.top, 10) }
            if accessCode != nil && !hasSelectedExternalSubscription {
                Text(expiresAt.flatMap { $0.isEmpty ? nil : "到期 \($0.prefix(10))" } ?? "到期时间待同步")
                    .font(.system(size: 12))
                    .foregroundStyle(SXYTheme.textMuted)
                    .padding(.top, 10)
            }
            if accessCode != nil || hasSelectedExternalSubscription {
                SXYActionRow(
                    icon: "arrow.clockwise",
                    title: "更新配置",
                    subtitle: hasSelectedExternalSubscription ? "刷新当前第三方订阅" : "刷新当前提取码的配置",
                    isBusy: isWorking, action: updateNodes)
                    .disabled(isWorking || isStarting || isTransitioning)
                    .padding(.horizontal, 28).padding(.top, 12)
            }
            if !isConnected, let restriction = session.restriction, restriction.renewable,
               ShenxianyunProfile.paymentEntryEnabled {
                Button("续费提取码", action: openPayment)
                    .buttonStyle(.bordered).padding(.top, 12)
            }
            if accessCode == nil {
                Text("连接时发送设备状态与累计流量，用于设备和套餐额度校验。")
                    .font(.caption).foregroundStyle(SXYTheme.textMuted)
                    .multilineTextAlignment(.center).padding(.top, 12)
            }

            if let notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(SXYTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
            }
        }
    }

    /// 右栏 / 下半：模式切换与操作项。
    private var controlColumn: some View {
        VStack(spacing: 0) {
            SXYModePicker(
                mode: command.mode,
                isEnabled: command.isConnected,
                select: setMode)
            actions.padding(.top, 16)

        }
        .padding(.horizontal, 20)
    }

    // MARK: - 分块

    private var header: some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(SXYTheme.powerFill)
                .frame(width: 56, height: 56)
                .overlay(
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white))
                .padding(.bottom, 8)

            Text(ShenxianyunProfile.appName)
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(SXYTheme.textSoft)
        }
        .padding(.top, 24)
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            Text(statusText)
                .foregroundStyle(isConnected ? SXYTheme.green : SXYTheme.textMuted)
            Text("·").foregroundStyle(SXYTheme.chevron)
            Text(accessCode == nil ? "未选择" : "提取码已绑定")
                .foregroundStyle(SXYTheme.textMuted)

        }
        .font(.system(size: 12))
    }

    private var actions: some View {
        VStack(spacing: 10) {
            SXYActionRow(
                icon: "point.3.connected.trianglepath.dotted",
                title: "选择节点", trailing: .chevron, action: { showsNodes = true })

            // 购买入口受 profile 开关控制。App Store 审核指南 3.1.3(f) 禁止
            // 「calls to action for purchase outside of the app」，跳转支付页正属此类，
            // 上架时必须关掉。用户从网站买好提取码后直接回来输入即可。
            if ShenxianyunProfile.paymentEntryEnabled {
                SXYActionRow(
                    icon: "creditcard.fill",
                    title: accessCode == nil ? "新购提取码" : "续费提取码",
                    subtitle: accessCode == nil ? "打开购买页面获取提取码" : "在官网延长当前提取码",
                    trailing: .external, action: openPayment)
            }

            SXYActionRow(
                icon: "gearshape.fill",
                title: "设置", trailing: .chevron, action: openUpstream)
        }
    }

    // MARK: - 动作

    private func loadState() async {
        // The upstream settings shell normally loads profiles on appearance; this
        // standalone home must load its own model before refresh or reconnect.
        profiles.load()
        accessCode = await client.savedAccessCode()
        expiresAt = await client.savedActivation()?.expiresAt
        session.restriction = await client.accessRestriction()
        if inputCode.isEmpty { inputCode = accessCode ?? "" }
        #if DEBUG
        // Reproducible headless Simulator QA; enabled only with the loopback guard active.
        if DevelopmentBootstrap.isolated {
            let environment = ProcessInfo.processInfo.environment
            if environment["SXY_TEST_PRESENT_IMPORT"] == "1" { showsImport = true }
            if let code = environment["SXY_TEST_IMPORT_CODE"], !session.isolatedImportAttempted {
                session.isolatedImportAttempted = true
                do {
                    let prepared = try await client.prepareImport(code)
                    try await handleImported(prepared, code)
                } catch {
                    notice = (error as? ShenxianyunError)?.userMessage
                        ?? (error as? LocalizedError)?.errorDescription ?? "隔离导入失败"
                }
            }
        }
        #endif
        await refreshWhenReady()
        #if DEBUG
        if DevelopmentBootstrap.isolated,
           ProcessInfo.processInfo.environment["SXY_TEST_SCREEN"] == "nodes" {
            showsNodes = true
        }
        #endif
    }

    @MainActor
    private func refreshWhenReady() async {
        let savedCode = await client.savedAccessCode()
        let generation = session.refreshGeneration
        guard !Task.isCancelled, !isWorking, !isStarting,
              session.refreshedGeneration != generation,
              !showsImport, savedCode != nil else { return }
        guard profiles.busyProfileID == nil,
              profiles.activeProfileID == installedProfileID,
              profiles.profiles.contains(where: { $0.id == installedProfileID }) else { return }
        session.refreshedGeneration = generation
        _ = await checkRecovery(force: true)
    }

    private func togglePower() {
        if DevelopmentBootstrap.uiPreview {
            guard accessCode != nil else { showsImport = true; return }
            previewConnected.toggle()
            notice = nil
            return
        }
        // A background subscription save must never disable the user's stop.
        if isConnected {
            guard !isTransitioning else { return }
            Task { await vpn.stop() }
            return
        }
        guard !isWorking, !isStarting, !isTransitioning else { return }
        if let selected = profiles.profiles.first(where: { $0.id == profiles.activeProfileID }),
           selected.id != installedProfileID, selected.id != LocalDefaultProfileProvisioner.profileID {
            isStarting = true
            Task { @MainActor in
                defer { isStarting = false }
                notice = await profiles.connectFromHome(selected) ? nil : "当前配置无法连接，请检查订阅或节点"
            }
            return
        }
        guard accessCode != nil else { showsImport = true; return }
        isStarting = true
        Task { @MainActor in
            defer { isStarting = false }
            notice = nil
            if isWorking, let pending = session.recoveryTask { _ = await pending.value }
            if isConnected { await vpn.stop(); return }
            let code = inputCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { notice = "请输入提取码"; return }
            do {
                if code != accessCode || !profiles.profiles.contains(where: { $0.id == installedProfileID }) {
                    let prepared = try await client.prepareImport(code)
                    try await handleImported(prepared, code)
                }
                guard let profile = profiles.profiles.first(where: { $0.id == installedProfileID }) else {
                    notice = "订阅配置不可用，请重新输入提取码"; return
                }
                guard await profiles.selectAndWait(profile) else {
                    notice = "当前配置无法加载，请更新配置后重试"
                    return
                }
                if !(await client.canConnectUsingSavedConfiguration()) {
                    guard await checkRecovery(force: true, starting: true) else { return }
                }
                if await profiles.connectFromHome(profile) {
                    session.nextCheck = .distantPast
                    Task { _ = await checkRecovery() }
                } else {
                    notice = "连接未成功，请检查网络或系统 VPN 授权后重试"
                }
            } catch {
                notice = (error as? ShenxianyunError)?.userMessage
                    ?? (error as? LocalizedError)?.errorDescription ?? "启动失败，请重试"
            }
        }
    }

    @MainActor
    private func handleImported(_ outcome: ShenxianyunClient.ImportOutcome, _ code: String) async throws {
        if let pending = session.recoveryTask { _ = await pending.value }
        guard !isWorking, profiles.busyProfileID == nil else { throw SXYImportError.busy }
        isWorking = true
        defer { isWorking = false }
        // Never replace the device credential under a live tunnel/counter.
        guard !isConnected && !isTransitioning else { throw SXYImportError.stopFirst }
        let created = try await profiles.quickCreate(.link(outcome.subscriptionURL.absoluteString), preservingRouting: true)
        guard let profile = profiles.profiles.first(where: { $0.id == created.id }),
              await profiles.selectAndWait(profile), !Task.isCancelled else {
            throw SXYImportError.installFailed
        }
        await client.commitImport(outcome, code: code)
        installedProfileID = created.id
        accessCode = await client.savedAccessCode()
        inputCode = accessCode ?? ""
        session.refreshedGeneration = session.refreshGeneration
        switch outcome {
        case let .managed(activation): expiresAt = activation.expiresAt
        case let .plain(_, status): expiresAt = status.expireTime
        }
        UserDefaults(suiteName: ShenxianyunProfile.appGroup)?.removeObject(forKey: "shenxianyun.connection_error")
        session.restriction = nil
        session.retryNotBefore = .distantPast
        session.nextCheck = .distantPast
        notice = nil
    }

    @MainActor
    private func handleOtherImported(_ url: URL, _ select: Bool) async throws {
        guard !DevelopmentBootstrap.isolated, !isWorking, profiles.busyProfileID == nil else {
            throw SXYOtherImportError.busy
        }
        guard !select || (!isConnected && !isTransitioning) else { throw SXYOtherImportError.stopFirst }
        isWorking = true
        defer { isWorking = false }
        let previousID = profiles.activeProfileID
        let created = try await profiles.quickCreate(.link(url.absoluteString), preservingRouting: true, selectFirst: false)
        if select {
            guard !isConnected, !isTransitioning,
                  let profile = profiles.profiles.first(where: { $0.id == created.id }) else {
                throw SXYOtherImportError.saved
            }
            guard await profiles.selectAndWait(profile), await profiles.connectFromHome(profile) else {
                if let previous = profiles.profiles.first(where: { $0.id == previousID }) {
                    _ = await profiles.selectAndWait(previous)
                }
                throw SXYOtherImportError.saved
            }
        }
        notice = select ? "已连接第三方订阅" : "已保存，可在设置中切换配置"
    }

    private func updateNodes() {
        guard !isWorking, !isStarting, !showsImport, !isTransitioning else { return }
        guard profiles.activeProfileID == installedProfileID else {
            guard let active = profiles.profiles.first(where: { $0.id == profiles.activeProfileID }),
                  case .url = active.source else {
                notice = "请选择要更新的订阅"
                return
            }
            isWorking = true
            Task { @MainActor in
                defer { isWorking = false }
                let outcome = await profiles.syncAwaitingLibrary(active)
                switch outcome {
                case .changed: notice = "第三方订阅已更新"
                case .unchanged: notice = "第三方订阅已是最新"
                case .failed: notice = "更新失败，已保留原配置"
                case nil: notice = "已提交更新，可在设置中查看结果"
                }
            }
            return
        }
        Task { @MainActor in
            notice = nil
            let success = await checkRecovery(force: true, manual: true)
            if success, notice == nil { notice = "配置已更新" }
            else if !success, notice == nil { notice = "更新失败，已保留原配置，请稍后重试" }
        }
    }

    @MainActor
    private func checkRecovery(force: Bool = false, starting: Bool = false, manual: Bool = false) async -> Bool {
        if let pending = session.recoveryTask { return await pending.value }
        guard !showsImport, !isWorking, (!isStarting || starting), profiles.busyProfileID == nil,
              accessCode != nil, profiles.activeProfileID == installedProfileID else { return false }
        guard Date() >= session.retryNotBefore else {
            if starting || manual { notice = "服务器繁忙，请稍后再试" }
            return false
        }
        if !force && Date() < session.nextCheck { return session.restriction == nil }
        let profileID = installedProfileID
        session.nextCheck = Date().addingTimeInterval(30)
        let task = Task { @MainActor in
            defer { session.recoveryTask = nil }
            do {
                let snapshot = try await client.checkSubscriptionState()
                guard (!isStarting || starting), await client.isCurrent(snapshot), installedProfileID == profileID,
                      let profile = profiles.profiles.first(where: { $0.id == profileID }),
                      profiles.activeProfileID == profileID else { return false }
                if snapshot.needsRefresh || force {
                    // Keep the original managed source and UID; never exchange a
                    // new credential to bypass revocation or file migration.
                    guard case let .url(source) = profile.source, let original = URL(string: source),
                          let download = await client.subscriptionDownloadURL(original: original) else {
                        notice = "当前配置已手动更改，未覆盖本地订阅"; return false
                    }
                    isWorking = true
                    let location = original == download ? nil : (original: original, replacement: download)
                    let outcome = await profiles.syncAwaitingLibrary(profile, subscriptionLocation: location)
                    isWorking = false
                    guard await client.isCurrent(snapshot), installedProfileID == profileID else { return false }
                    guard let outcome else { notice = "更新尚未完成，已保留当前配置"; throw SXYImportError.installFailed }
                    if case .failed = outcome { notice = "更新失败，已保留原配置，请稍后重试"; throw SXYImportError.installFailed }
                    if manual, outcome == .unchanged { notice = "配置已是最新" }
                }
                try await client.acknowledgeSubscriptionState(snapshot)
                session.restriction = nil
                expiresAt = snapshot.record.expiresAt
                session.failures = 0
                session.nextCheck = Date().addingTimeInterval(Double.random(in: 24...36))
                if !manual { notice = nil }
                UserDefaults(suiteName: ShenxianyunProfile.appGroup)?.removeObject(forKey: "shenxianyun.connection_error")
                return true
            } catch is CancellationError {
                return false
            } catch {
                session.restriction = await client.accessRestriction()
                session.failures = min(4, session.failures + 1)
                let delay = min(300.0, 30 * pow(2, Double(session.failures - 1)))
                session.nextCheck = Date().addingTimeInterval(delay)
                if let apiError = error as? ShenxianyunError, case let .rateLimited(seconds) = apiError {
                    session.retryNotBefore = Date().addingTimeInterval(min(3600, max(1, seconds)))
                    session.nextCheck = max(session.nextCheck, session.retryNotBefore)
                }
                if session.restriction != nil, isConnected, profiles.activeProfileID == profileID { await vpn.stop() }
                if starting || manual || session.restriction != nil {
                    notice = (error as? ShenxianyunError)?.userMessage ?? "更新失败，已保留原配置"
                }
                return false
            }
        }
        session.recoveryTask = task
        return await task.value
    }

    /// 模式切换直接下到内核。失败时把原因显示出来——静默失败会让用户
    /// 以为切过去了，实际流量还走着旧模式。
    private func setMode(_ mode: String) {
        if DevelopmentBootstrap.uiPreview { notice = "页面预览未改变真实代理模式"; return }
        guard command.mode.lowercased() != mode else { return }
        Task {
            let ok = await command.setMode(mode)
            if !ok {
                notice = command.lastError.isEmpty
                    ? "模式切换失败，请稍后重试" : command.lastError
            } else {
                notice = nil
            }
        }
    }

    private var previewNodes: some View {
        SXYPreviewNodesView(selection: $previewNode)
    }

    private func openPayment() {
        Task {
            let url = await (accessCode == nil
                ? client.purchaseURL() : client.renewURL())
            await UIApplication.shared.open(url)
        }
    }
}

/// Isolated synthetic data; this view never calls the proxy runtime.
private struct SXYPreviewNodesView: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var completed = 0
    @State private var testTask: Task<Void, Never>?
    private let names = ["自动选择", "香港测试 A", "香港测试 B", "日本测试 C"]
        + (1...36).map { "演示节点 \($0)" }

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                VStack(spacing: 8) {
                    HStack {
                        Button("测试连通性（演示）") {
                            completed = 0
                            testTask = Task { @MainActor in
                                for _ in names {
                                    do { try await Task.sleep(nanoseconds: 180_000_000) }
                                    catch { return }
                                    guard !Task.isCancelled else { return }
                                    completed += 1
                                }
                                testTask = nil
                            }
                        }.buttonStyle(.bordered).disabled(testTask != nil)
                        Spacer()
                        if testTask != nil {
                            Button("取消") { cancelTest() }.buttonStyle(.bordered)
                        }
                    }
                    if testTask != nil || completed > 0 {
                        ProgressView(value: Double(completed), total: Double(names.count))
                        Text("演示进度 \(completed) / \(names.count)").font(.caption)
                    }
                    Text("演示节点 · 不进行真实连接或测速").font(.caption)
                }
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(names, id: \.self) { name in
                            Button { selection = name } label: {
                                VStack(spacing: 8) {
                                    Text(name).font(.headline)
                                    Text(selection == name ? "已选择" : "点击选择").font(.caption)
                                }.frame(maxWidth: .infinity, minHeight: 92)
                                    .background(selection == name ? SXYTheme.purple.opacity(0.18) : Color.white.opacity(0.4))
                                    .clipShape(RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(20).navigationTitle("选择节点")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.navigationViewStyle(.stack).shenxianyunLight()
            .onDisappear { cancelTest() }
    }

    private func cancelTest() {
        testTask?.cancel()
        testTask = nil
    }
}

private enum SXYImportError: LocalizedError {
    case busy, stopFirst, installFailed
    var errorDescription: String? {
        switch self {
        case .busy: return "当前配置操作尚未完成，请稍后重试"
        case .stopFirst: return "请先断开连接，再切换提取码"
        case .installFailed: return "订阅未能安装或设为当前配置，原提取码已保留"
        }
    }
}

enum SXYOtherImportError: LocalizedError {
    case busy, stopFirst, saved
    var errorDescription: String? {
        switch self {
        case .busy: return "当前配置操作尚未完成，请稍后重试"
        case .stopFirst: return "请先断开连接，再使用第三方订阅"
        case .saved: return "订阅已保存，可在设置中选择。"
        }
    }
}

/// A deliberately small maintenance surface. Upstream feature implementations
/// remain intact for merges; its broad navigation is not reachable from Home.
struct ShenxianyunMaintenanceView: View {
    @ObservedObject var vpn: VPNController
    @ObservedObject var profiles: ProfilesViewModel
    @ObservedObject var command: ClashCommandClient
    @Environment(\.dismiss) private var dismiss
    @State private var closeConnections = NodeSwitchSettings.autoCloseOnSwitch()
    @State private var link = ""
    @State private var importingFile = false
    @State private var busy = false
    @State private var message: String?
    private var stopped: Bool { !["connected", "connecting", "disconnecting"].contains(vpn.status) }

    var body: some View {
        NavigationView {
            Form {
                Section("连接") {
                    Text(vpn.status == "connected" ? "运行中" : "已停止")
                    if !stopped {
                        Button("断开连接") { Task { await vpn.stop() } }
                    }
                }
                Section("配置维护") {
                    Text("点击已有配置可选择并启动。这里的本机配置不会替换已绑定的提取码。")
                    if !stopped { Text("先断开连接，再导入或切换本机配置。") }
                    ForEach(profiles.profiles) { profile in
                        Button {
                            run {
                                guard await profiles.selectAndWait(profile) else { return false }
                                return await profiles.connectFromHome(profile)
                            }
                        } label: {
                            HStack {
                                Text(profile.label)
                                Spacer()
                                if profiles.activeProfileID == profile.id { Image(systemName: "checkmark") }
                            }
                        }.disabled(!stopped || busy || profiles.busyProfileID != nil)
                    }
                    TextField("订阅链接", text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("导入链接") {
                        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
                              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                            message = "请输入有效的订阅链接"; return
                        }
                        run { _ = try await profiles.quickCreate(.link(url.absoluteString), preservingRouting: true); return true }
                    }.disabled(!stopped || busy || profiles.busyProfileID != nil)
                    Button("导入配置文件") { importingFile = true }
                        .disabled(!stopped || busy || profiles.busyProfileID != nil)
                }
                Section("基础设置") {
                    Toggle("切换节点时关闭旧连接", isOn: $closeConnections)
                        .onChange(of: closeConnections) { NodeSwitchSettings.setAutoCloseOnSwitch($0) }
                    Text(command.isConnected ? "核心连接正常" : "核心尚未连接")
                    Text("版本 " + ShenxianyunProfile.appVersion)
                }
                if let message { Section { Text(message) } }
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard stopped, !busy, profiles.busyProfileID == nil else { return }
            do {
                guard let file = try result.get().first else { return }
                let permitted = file.startAccessingSecurityScopedResource()
                defer { if permitted { file.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: file)
                let name = file.lastPathComponent
                run { _ = try await profiles.quickCreate(.document(fileName: name, data: data), preservingRouting: true); return true }
            } catch { message = "文件未能导入，原配置已保留" }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Bool) {
        if DevelopmentBootstrap.uiPreview { message = "页面预览不导入真实配置，也不启动 VPN"; return }
        guard stopped, !busy, profiles.busyProfileID == nil else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { message = try await operation() ? "操作完成" : "操作未完成，原配置已保留" }
            catch { message = "操作失败，原配置已保留，请重试" }
        }
    }
}
