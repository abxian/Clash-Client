import ShenxianyunKit
import SwiftUI

/// 提取码导入。用户只需要输入提取码，其余（校验、ticket、受管订阅）全在后台完成。
struct ShenxianyunImportView: View {
    let client: ShenxianyunClient
    let onImported: (ShenxianyunClient.ImportOutcome, String) async throws -> Void
    let onOtherImported: (URL, Bool) async throws -> Void
    let canSelectOther: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var isWorking = false
    @State private var errorText: String?
    @State private var showsOther = false
    @State private var link = ""
    @FocusState private var focused: Bool

    private var trimmed: String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ZStack {
            SXYTheme.canvas
            if showsOther {
                otherSubscriptionForm
            } else {
                codeForm
            }
        }
        .task {
            code = await client.savedAccessCode() ?? ""
            focused = code.isEmpty
        }
        .interactiveDismissDisabled(isWorking)
        .shenxianyunLight()
    }

    private var codeForm: some View {
        VStack(spacing: 18) {
                Capsule()
                    .fill(SXYTheme.chevron.opacity(0.5))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                Text("输入提取码")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(SXYTheme.textSoft)
                Text("输入神仙云提取码，自动导入订阅并设为当前配置。")
                    .font(.system(size: 13))
                    .foregroundStyle(SXYTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                Text("连接时向神仙云发送设备状态与累计流量，用于设备和套餐额度校验。")
                    .font(.caption).foregroundStyle(SXYTheme.textMuted)
                    .multilineTextAlignment(.center).padding(.horizontal, 28)

                TextField("提取码", text: $code)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.go)
                    .onSubmit(submit)
                    .font(.system(size: 19, weight: .medium, design: .rounded))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(SXYTheme.textSoft)
                    .padding(.vertical, 14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(SXYTheme.surface))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(SXYTheme.surfaceStrokeSoft, lineWidth: 1))
                    .padding(.horizontal, 24)

                // 错误文案直接用后端返回的中文——它本来就是写给用户看的。
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(Color(hex: 0xC0392B))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }

                Button(action: submit) {
                    HStack(spacing: 8) {
                        if isWorking { ProgressView().controlSize(.small).tint(.white) }
                        Text(isWorking ? "导入中…" : "导入订阅")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(SXYTheme.powerFill))
                    .opacity(trimmed.isEmpty || isWorking ? 0.5 : 1)
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty || isWorking)
                .padding(.horizontal, 24)

                // 同 ShenxianyunHomeView：3.1.3(f) 禁止应用内出现购买引导。
                // 关闭时这里**什么都不显示**，连「请到官网购买」这类提示也不给——
                // 那同样构成 call to action，Apple 拒过这种擦边写法。
                if ShenxianyunProfile.paymentEntryEnabled {
                    Button("没有提取码？去购买") {
                        Task { await UIApplication.shared.open(client.purchaseURL()) }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(SXYTheme.purple)
                }

            Button("导入其他订阅", action: openOtherSubscription)
                .disabled(isWorking)
            Spacer(minLength: 0)
        }
        .padding(.bottom, 24)
    }

    private var otherSubscriptionForm: some View {
        NavigationView {
            Form {
                TextField("HTTPS 订阅链接", text: $link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .disabled(isWorking)
                Button("保存") { submitOther(select: false) }
                    .disabled(isWorking || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("保存并使用") { submitOther(select: true) }
                    .disabled(!canSelectOther || isWorking || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if !canSelectOther { Text("断开当前连接后即可切换订阅。") }
                if let errorText { Text(errorText).foregroundColor(.red) }
            }
            .navigationTitle("导入其他订阅")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") {
                        errorText = nil
                        link = ""
                        showsOther = false
                    }.disabled(isWorking)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func openOtherSubscription() {
        focused = false
        errorText = nil
        showsOther = true
    }

    private func submitOther(select: Bool) {
        guard !isWorking else { return }
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            errorText = "请输入有效的 HTTPS 订阅链接"
            return
        }
        isWorking = true
        errorText = nil
        Task {
            defer { isWorking = false }
            do {
                try await onOtherImported(url, select)
                dismiss()
            } catch {
                errorText = (error as? SXYOtherImportError)?.errorDescription
                    ?? "未能导入，请检查链接、网络或配置格式。"
            }
        }
    }

    private func submit() {
        let value = trimmed
        guard !value.isEmpty, !isWorking else { return }
        if value.lowercased() == "other" {
            openOtherSubscription()
            return
        }
        isWorking = true
        errorText = nil
        Task {
            defer { isWorking = false }
            do {
                let outcome = try await client.prepareImport(value)
                try await onImported(outcome, value)
                dismiss()
            } catch let error as ShenxianyunError {
                errorText = error.userMessage
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription ?? "导入失败，请检查网络后重试"
            }
        }
    }
}
