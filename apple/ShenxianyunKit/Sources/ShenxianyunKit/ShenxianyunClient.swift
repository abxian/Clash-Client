import Foundation
import CryptoKit

/// 神仙云后端的统一入口。UI 与 Network Extension 都只跟它打交道。
///
/// 它把七个契约串成三条对外可用的流程：
///
/// 1. **导入提取码** → `importAccessCode` → 拿到订阅地址（普通或受管）
/// 2. **拉订阅** → `subscriptionURL` → 交给 Hako 的 `BoxService.Start/Reload`
/// 3. **上报** → `heartbeat` / `reportTraffic` / `reportOffline`
public actor ShenxianyunClient {
    private let transport: APITransport
    private let state: ShenxianyunState
    private let bootstrapAPI: URL
    private let platform: String
    private static let alternateAPI = URL(string: "https://sxy-api.52nm.de:5443")!
    private static let distributionURLs = [
        URL(string: "https://domains.52nm.de:5443/v1/shenxianyun.json")!,
        URL(string: "https://raw.githubusercontent.com/abxian/domain-config/main/manifests/shenxianyun.json")!,
    ]
    private static let discoveryURLs = [
        URL(string: "https://sxy.52nm.de:5443/endpoints.json")!,
        URL(string: "https://raw.githubusercontent.com/abxian/shenxianyun-config/main/endpoints.json")!,
    ]

    public init(
        http: ShenxianyunHTTPClient = URLSession.shared,
        store: ShenxianyunStore,
        bootstrapAPI: URL = DevelopmentBootstrap.api,
        platform: String = ShenxianyunProfile.platform
    ) {
        self.transport = APITransport(http: http, platform: platform)
        self.state = ShenxianyunState(store: store)
        self.bootstrapAPI = bootstrapAPI
        self.platform = platform
    }

    // MARK: - 契约 A：地址发现

    /// 当前该用哪些 API 地址。顺序：缓存 > 引导地址。
    private func currentBases() -> [URL] {
        // Keep the compiled bootstrap as a recovery path when all cached endpoints die.
        // Isolated QA must never consume a production cache or an earlier fixture port.
        if DevelopmentBootstrap.isolated { return [bootstrapAPI] }
        var bases = (state.cachedEndpoints?.apiBases ?? []).filter(Self.secureBase)
        if !bases.contains(bootstrapAPI) { bases.append(bootstrapAPI) }
        if !bases.contains(Self.alternateAPI) { bases.append(Self.alternateAPI) }
        return bases
    }

    /// 拉一次 `/api/endpoints` 并缓存。**失败不抛**——地址发现只是优化，
    /// 拿不到就继续用缓存或引导地址，不能因此把整个导入流程挡住。
    @discardableResult
    public func refreshEndpoints() async -> ShenxianyunEndpoints? {
        let discovery = APITransport(http: transport.http, timeout: 5, platform: platform)
        if !DevelopmentBootstrap.isolated,
           let endpoints = await Self.readDiscovery(Self.distributionURLs, using: discovery), !Task.isCancelled {
            state.cachedEndpoints = endpoints
            return endpoints
        }
        if let response = try? await discovery.sendWithFailover(
            bases: currentBases(), path: "/api/endpoints"
        ), let endpoints = Self.decodeDiscovery(response), !Task.isCancelled {
            state.cachedEndpoints = endpoints
            return endpoints
        }
        guard !DevelopmentBootstrap.isolated, !Task.isCancelled else { return nil }
        guard let replacement = await Self.readDiscovery(Self.discoveryURLs, using: discovery),
              !Task.isCancelled else { return nil }
        state.cachedEndpoints = replacement
        return replacement
    }

    private static func readDiscovery(_ urls: [URL], using discovery: APITransport) async -> ShenxianyunEndpoints? {
        await withTaskGroup(of: ShenxianyunEndpoints?.self) { group in
            for url in urls {
                group.addTask {
                    guard let response = try? await discovery.send(base: url, path: url.path) else { return nil }
                    return Self.decodeDiscovery(response)
                }
            }
            for await endpoints in group {
                if let endpoints {
                    group.cancelAll()
                    return endpoints
                }
            }
            return nil
        }
    }

    private static func secureBase(_ url: URL) -> Bool {
        url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil
    }

    private static func decodeDiscovery(_ response: RawResponse) -> ShenxianyunEndpoints? {
        guard (200..<300).contains(response.status),
              let value = try? JSONDecoder().decode(ShenxianyunEndpoints.self, from: response.body)
        else { return nil }
        if DevelopmentBootstrap.isolated { return value }
        guard value.apiBases.contains(where: secureBase), secureBase(value.subBase) else { return nil }
        return value
    }

    public func endpoints() -> ShenxianyunEndpoints {
        state.cachedEndpoints ?? .bootstrap(bootstrapAPI)
    }

    // MARK: - 契约 B/C/D：导入提取码

    /// 导入结果：要么是普通订阅地址，要么是受管订阅（且已顺带拿到设备凭据）。
    public enum ImportOutcome: Sendable {
        /// 兼容模式：直接用 `/sub/<code>`。此时**没有**设备凭据，不能上报遥测。
        case plain(subscriptionURL: URL, status: AccessCodeStatus)
        /// 全保护模式：走完 ticket 链路，拿到受管订阅与设备凭据。
        case managed(ShenxianyunActivation)

        public var subscriptionURL: URL {
            switch self {
            case let .plain(url, _): return url
            case let .managed(activation): return activation.subscriptionURL
            }
        }
    }

    /// 输入提取码，走完校验 → 取订阅地址的全过程。
    ///
    /// **总是优先尝试 ticket 链路**，而不是只在 `protected_mode` 为真时才走。
    /// 原因：ticket 换来的 `device_token` 是遥测的唯一来源，兼容模式下也拿得到
    /// （后端 2026-07-26 的止血提交明确允许 `target=shenxianyun` 在兼容模式下申请 ticket）。
    /// 只有 ticket 确实不可用时才退回普通订阅——那种情况下没有遥测，属于降级。
    public func importAccessCode(_ code: String) async throws -> ImportOutcome {
        let prepared = try await prepareImport(code)
        commitImport(prepared, code: code)
        return prepared
    }

    /// UI first installs and selects the configuration; credentials become active only afterwards.
    public func prepareImport(_ code: String) async throws -> ImportOutcome {
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShenxianyunError.invalidResponse("empty access code")
        }
        await refreshEndpoints()
        let bases = currentBases()

        let status = try await transport.verify(code: code, bases: bases)
        guard status.officialImportEnabled else {
            throw ShenxianyunError.server(ShenxianyunServerError(
                statusCode: 403, message: "官方客户端导入当前未开放，请联系客服"))
        }

        do {
            let ticket = try await transport.issueImportTicket(code: code, bases: bases)
            let activation = try await transport.exchangeImportTicket(
                ticket: ticket, clientID: state.clientID(), platform: platform, bases: bases)
            return .managed(activation)
        } catch {
            // 全保护模式下没有退路：普通订阅会被后端 426 拒绝，必须把真实原因报上去。
            guard !status.isProtected,
                  let apiError = error as? ShenxianyunError,
                  case let .server(server) = apiError,
                  [404, 501].contains(server.statusCode) else { throw error }
            return .plain(subscriptionURL: subscriptionURL(for: code), status: status)
        }
    }

    public func commitImport(_ outcome: ImportOutcome, code: String) {
        state.recovery = nil
        state.restriction = nil
        state.accessCode = code
        switch outcome {
        case let .managed(activation): state.activation = activation
        case .plain: state.activation = nil
        }
    }

    /// 契约 C：普通订阅地址。
    ///
    /// **是 `/sub/<code>`，不是 `/singbox/<code>`。**
    /// 后者是服务端把 Clash 转成 sing-box 的有损产物：只映射 6 种协议，
    /// 且丢弃后台配置的代理分组与路由规则。Hako 是 mihomo，直接吃 Clash 原文。
    public func subscriptionURL(for code: String) -> URL {
        let base = state.cachedEndpoints?.subBase ?? bootstrapAPI
        return base.appendingPathComponent("sub").appendingPathComponent(code)
    }

    /// 当前该用的订阅地址：激活过就用受管地址，否则用普通地址。
    public func activeSubscriptionURL() -> URL? {
        if let activation = state.activation { return activation.subscriptionURL }
        guard let code = state.accessCode else { return nil }
        return subscriptionURL(for: code)
    }

    /// Resolve a verified installed subscription without editing its stored source.
    public func subscriptionDownloadURL(original: URL) -> URL? {
        if DevelopmentBootstrap.isolated {
            return original == activeSubscriptionURL() ? original : nil
        }
        guard Self.secureBase(original) || state.activation?.subscriptionURL == original,
              var components = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return nil }
        guard let activation = state.activation else {
            // Older compatibility-mode imports used their code in the URL.
            guard let code = state.accessCode, components.query == nil else { return nil }
            components.path = ""
            guard components.url?.appendingPathComponent("sub").appendingPathComponent(code) == original else { return nil }
            return subscriptionURL(for: code)
        }
        guard activation.subscriptionURL == original else { return nil }
        guard let replacement = state.cachedEndpoints?.subBase, Self.secureBase(replacement),
              components.path.hasPrefix("/managed-sub/"), components.user == nil, components.password == nil
        else { return original }
        components.scheme = replacement.scheme
        components.host = replacement.host
        components.port = replacement.port
        return components.url
    }

    // MARK: - 契约 E：遥测

    /// 有没有遥测能力。没走过 ticket 就没有设备凭据。
    public var canReportTelemetry: Bool { state.activation != nil }

    @discardableResult
    public func heartbeat(expectedDeviceToken: String? = nil) async throws -> String? {
        guard let activation = state.activation else { throw ShenxianyunError.notActivated }
        try checkCredential(activation, expected: expectedDeviceToken)
        let expires = try await transport.heartbeat(
            deviceToken: activation.deviceToken, bases: currentBases())
        try Task.checkCancellation()
        guard state.activation?.deviceToken == activation.deviceToken else { throw CancellationError() }
        if let expires, !expires.isEmpty {
            state.activation = ShenxianyunActivation(code: activation.code, expiresAt: expires,
                deviceToken: activation.deviceToken, subscriptionURL: activation.subscriptionURL,
                deviceID: activation.deviceID, limitMode: activation.limitMode)
        }
        return expires
    }

    public func reportTraffic(_ counter: TrafficCounter, final: Bool = false, expectedDeviceToken: String? = nil) async throws {
        guard let activation = state.activation else { throw ShenxianyunError.notActivated }
        try checkCredential(activation, expected: expectedDeviceToken)
        let fingerprint = SHA256.hash(data: Data(activation.deviceToken.utf8)).map { String(format: "%02x", $0) }.joined()
        var reports = state.trafficOutbox
        // One frozen packet per counter. Never re-date or change sequence on a
        // retry; a new tunnel counter may coexist with a failed final snapshot.
        let packet = PendingTrafficReport(credential: fingerprint, counter: counter)
        if !reports.contains(packet) {
            // The first packet is frozen for retry. Coalesce only a later,
            // never-attempted cumulative snapshot from that same counter.
            if let index = reports.lastIndex(where: { $0.credential == fingerprint && $0.counter.counterID == counter.counterID }), index > 0 {
                reports[index] = packet
            } else {
                guard reports.count < 64 else { throw ShenxianyunError.rateLimited(retryAfter: 300) }
                reports.append(packet)
            }
            state.trafficOutbox = reports
        }
        guard let pending = reports.first(where: { $0.credential == fingerprint }) else { return }
        let sender = final ? APITransport(http: transport.http, timeout: 2, platform: platform) : transport
        try await sender.reportTraffic(counter: pending.counter, deviceToken: activation.deviceToken,
            bases: final ? Array(currentBases().prefix(1)) : currentBases())
        try Task.checkCancellation()
        guard state.activation?.deviceToken == activation.deviceToken else { throw CancellationError() }
        // Read again after await; another lifecycle must not lose a newly queued
        // session. Only a matching successful packet is removed, never on 202.
        state.trafficOutbox = state.trafficOutbox.filter { $0 != pending }
        if pending.counter != counter {
            // Keep the latest cumulative observation too. It will follow this
            // committed packet, without overwriting a frozen predecessor.
            var remaining = state.trafficOutbox
            if !remaining.contains(where: { $0.credential == fingerprint && $0.counter.counterID == counter.counterID }) {
                remaining.append(PendingTrafficReport(credential: fingerprint, counter: counter))
                state.trafficOutbox = remaining
            }
            throw ShenxianyunError.rateLimited(retryAfter: 30)
        }
    }

    public func reportOffline(expectedDeviceToken: String? = nil) async throws {
        guard let activation = state.activation else { throw ShenxianyunError.notActivated }
        try checkCredential(activation, expected: expectedDeviceToken)
        try await APITransport(http: transport.http, timeout: 2, platform: platform).reportOffline(
            deviceToken: activation.deviceToken, bases: Array(currentBases().prefix(1)))
    }

    private func checkCredential(_ activation: ShenxianyunActivation, expected: String?) throws {
        try Task.checkCancellation()
        if let expected, activation.deviceToken != expected { throw CancellationError() }
    }

    // MARK: - Authoritative renewal / quota / file migration state

    private static let confirmedRestrictions: Set<String> = [
        "expired", "traffic_limit", "code_disabled", "invalid_code"
    ]

    public func rememberDeviceRestriction(_ error: ShenxianyunServerError, expectedDeviceToken: String) -> Bool {
        guard let activation = state.activation, activation.deviceToken == expectedDeviceToken,
              state.accessCode == activation.code, let reason = error.confirmedDeviceRestriction else { return false }
        state.restriction = AccessRestriction(code: activation.code, reason: reason)
        return true
    }

    public func accessRestriction() -> AccessRestriction? {
        guard let restriction = state.restriction, restriction.code == state.accessCode,
              Self.confirmedRestrictions.contains(restriction.reason) ||
                ["device_limit", "bound_limit", "credential_rejected"].contains(restriction.reason) else { return nil }
        return restriction
    }

    public func canConnectUsingSavedConfiguration(now: Date = Date()) -> Bool {
        guard let code = state.accessCode, accessRestriction() == nil else { return false }
        let recovery = state.recovery.flatMap { $0.code == code ? $0.expiresAt : nil }
        let activation = state.activation.flatMap { $0.code == code ? $0.expiresAt : nil }
        guard let expiry = activation ?? recovery else { return false }
        let value = expiry.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "null" { return true }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timestamp = String(value.prefix(19)).replacingOccurrences(of: "T", with: " ")
        guard let expiresAt = formatter.date(from: timestamp) else { return false }
        return now < expiresAt
    }

    public func checkSubscriptionState() async throws -> SubscriptionRecoverySnapshot {
        guard let code = state.accessCode else { throw ShenxianyunError.notActivated }
        let token = state.activation?.deviceToken
        let escaped = code.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~")))!
        let path = "/api/update-state/" + escaped
        let known = currentBases()
        let first: RawResponse?
        do {
            first = try await transport.sendWithFailover(bases: known, path: path)
        } catch let error as ShenxianyunError {
            guard case .allEndpointsFailed = error else { throw error }
            first = nil
        }
        let response: RawResponse
        if let first, first.status < 500 || first.retryAfter != nil {
            response = first
        } else {
            await refreshEndpoints()
            try Task.checkCancellation()
            guard state.accessCode == code, state.activation?.deviceToken == token else { throw CancellationError() }
            let discovered = currentBases().filter { !known.contains($0) }
            if !discovered.isEmpty {
                response = try await transport.sendWithFailover(bases: discovered, path: path)
            } else if let first {
                response = first
            } else {
                throw ShenxianyunError.allEndpointsFailed(underlying: URLError(.cannotConnectToHost))
            }
        }
        try Task.checkCancellation()
        guard state.accessCode == code, state.activation?.deviceToken == token else { throw CancellationError() }
        do { _ = try transport.decodeEnvelope(response) }
        catch let error as ShenxianyunError {
            if case let .server(server) = error, [403, 404].contains(server.statusCode),
               let reason = server.code,
               Self.confirmedRestrictions.contains(reason) {
                state.restriction = AccessRestriction(code: code, reason: reason)
            }
            throw error
        }
        let wire = try JSONDecoder().decode(SubscriptionStateWire.self, from: response.body)
        let record = SubscriptionRecoveryRecord(code: code, revision: wire.subscription_revision,
            version: wire.update_version ?? 0, expiresAt: wire.expires_at ?? "")
        let old = state.recovery
        let refresh = old?.code != code || accessRestriction() != nil || old?.expiresAt != record.expiresAt
            || (record.revision != nil && old?.revision != record.revision)
            || record.version > (old?.version ?? 0)
        return SubscriptionRecoverySnapshot(record: record, needsRefresh: refresh, deviceToken: token)
    }

    public func isCurrent(_ snapshot: SubscriptionRecoverySnapshot) -> Bool {
        state.accessCode == snapshot.record.code && state.activation?.deviceToken == snapshot.deviceToken
    }

    /// Caller must finish download, validation and installation first. A failed
    /// sync never consumes the revision or clears a known restriction.
    public func acknowledgeSubscriptionState(_ snapshot: SubscriptionRecoverySnapshot) throws {
        try Task.checkCancellation()
        guard isCurrent(snapshot) else { throw CancellationError() }
        state.recovery = snapshot.record
        state.restriction = nil
        if let active = state.activation {
            state.activation = ShenxianyunActivation(code: active.code, expiresAt: snapshot.record.expiresAt,
                deviceToken: active.deviceToken, subscriptionURL: active.subscriptionURL,
                deviceID: active.deviceID, limitMode: active.limitMode)
        }
    }

    // MARK: - 契约 F：续费

    public func purchaseURL() -> URL {
        payURL(action: "new", code: nil)
    }

    public func renewURL() -> URL {
        payURL(action: "renew", code: state.accessCode)
    }

    private func payURL(action: String, code: String?) -> URL {
        let base = currentBases().first ?? bootstrapAPI
        var components = URLComponents(
            url: base.appendingPathComponent("pay"), resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "action", value: action)]
        if let code, !code.isEmpty { items.append(URLQueryItem(name: "code", value: code)) }
        components?.queryItems = items
        return components?.url ?? base
    }

    // MARK: - 状态

    public func savedAccessCode() -> String? { state.accessCode }
    public func savedActivation() -> ShenxianyunActivation? { state.activation }
    public func stableClientID() -> String { state.clientID() }
    public func reset() { state.clearActivation() }
}
