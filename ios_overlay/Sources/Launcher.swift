// Launcher: settings + offline authorization + native UIKit file picker resource importer + save import/export.
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import os

private func info(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

private func topMostViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    let window = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
    guard var top = window?.rootViewController else { return nil }
    while let next = top.presentedViewController { top = next }
    return top
}

/// Native UIKit UIDocumentPickerViewController wrapper.
/// Avoids SwiftUI .fileImporter bugs on real iOS devices where tapping large .zip files does nothing.
private final class NativeDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var active: NativeDocumentPicker?
    private let onPick: (URL) -> Void

    private init(onPick: @escaping (URL) -> Void) {
        self.onPick = onPick
    }

    static func present(contentTypes: [UTType], asCopy: Bool, onPick: @escaping (URL) -> Void) {
        guard let top = topMostViewController() else {
            fputs("launcher: cannot find top view controller for document picker\n", stderr)
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.overrideUserInterfaceStyle = .dark
        let helper = NativeDocumentPicker(onPick: onPick)
        picker.delegate = helper
        picker.presentationController?.delegate = helper
        Self.active = helper
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = onPick
        Self.active = nil
        guard let url = urls.first else { return }
        fputs("launcher: documentPicker picked \(url.path)\n", stderr)
        DispatchQueue.main.async { cb(url) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        fputs("launcher: documentPicker cancelled\n", stderr)
        Self.active = nil
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Self.active = nil
    }
}

private struct CloudSavesSection: View {
    let checking: Bool
    let folder: String
    let note: String
    let choose: () -> Void
    let clear: () -> Void

    var body: some View {
        Section {
            HStack {
                Text("iCloud 云存档")
                Spacer()
                Text(folder.isEmpty ? "关闭" : (folder as NSString).lastPathComponent)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Button(folder.isEmpty ? "选择 iCloud 云盘文件夹…" : "更换云存档文件夹…", action: choose)
                .disabled(checking)
            if !folder.isEmpty {
                Button("关闭云存档", role: .destructive, action: clear)
                    .disabled(checking)
            }
        } footer: {
            Text(note.isEmpty
                 ? "在 iCloud 云盘中选择一个文件夹（与 Mac 版选择同一文件夹即可同步）。启动游戏时拉取存档，每次保存后上传；被覆盖的旧存档会备份在 save-backups 中。"
                 : note)
        }
    }
}

private struct DeviceBindSheet: View {
    @Binding var isBound: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var tokenInput: String = ""
    @State private var copied: Bool = false
    @State private var feedback: String = ""
    @State private var feedbackError: Bool = false

    private let deviceTag = ShaderCacheHelper.shared.deviceSlotTag

    var body: some View {
        NavigationStack {
            Form {
                Section("本机机器码") {
                    HStack {
                        Text(deviceTag)
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                            .textSelection(.enabled)
                        Spacer()
                        Button(copied ? "已复制" : "复制机器码") {
                            UIPasteboard.general.string = deviceTag
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Section("离线授权码") {
                    TextField("请粘贴完整 Base64 授权码", text: $tokenInput, axis: .vertical)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .lineLimit(3...5)

                    HStack {
                        Button("从剪贴板粘贴") {
                            if let s = UIPasteboard.general.string {
                                tokenInput = s.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                        Button("确认绑定") {
                            if ShaderCacheHelper.shared.bindProfile(tokenInput) {
                                isBound = true
                                feedback = "设备绑定成功！"
                                feedbackError = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dismiss() }
                            } else {
                                feedback = "授权码无效或与本机机器码不匹配，请核对后重试。"
                                feedbackError = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !feedback.isEmpty {
                        Text(feedback)
                            .font(.footnote)
                            .foregroundStyle(feedbackError ? .red : .green)
                    }
                }

                Section {
                    Text("请将上方机器码发给卖家获取离线授权码。本授权完全离线验证，重签名覆盖安装或卸载重装不会改变机器码。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("绑定设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    @StateObject private var resources = ResourcePackManager()
    let play: () -> Void

    @State private var memory = os_proc_available_memory()
    @State private var checking = false
    @State private var check = 0
    @State private var report: SaveSyncReport?
    @State private var asking: SaveSyncReport.Step?

    @State private var showingBindSheet = false
    @State private var isAuthorized = ShaderCacheHelper.shared.isReady

    @State private var cloudFolder = ""
    @State private var cloudNote = ""
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showingAlert = false
    @State private var saveBusy = false

    private var canStartGame: Bool {
        isAuthorized && resources.isComplete && !resources.isImporting && !checking && !saveBusy
    }

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= geometry.size.height {
                HStack(spacing: 0) {
                    ScrollView(.vertical, showsIndicators: false) {
                        header(icon: 76)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                    }
                    .frame(width: max(250, geometry.size.width * 0.34), height: geometry.size.height)
                    settingsList
                        .frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    header(icon: 56)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    settingsList
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingBindSheet, onDismiss: {
            isAuthorized = ShaderCacheHelper.shared.isReady
            resources.refreshStatus()
        }) {
            DeviceBindSheet(isBound: $isAuthorized)
        }
        .alert(alertTitle, isPresented: $showingAlert) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .confirmationDialog(SaveSyncReport.chooseTitle, isPresented: isAsking(.choose), titleVisibility: .visible, presenting: report) { r in
            Button(r.localLabel(here: "iPhone")) { go(r.localChoice) }
            Button(r.cloudLabel) { go(r.cloudChoice) }
            Button("取消", role: .cancel) {}
        } message: { r in Text(r.chooseMessage(here: "iPhone")) }
        .confirmationDialog(SaveSyncReport.unreadableTitle, isPresented: isAsking(.unreadable), titleVisibility: .visible, presenting: report) { r in
            Button("使用本机存档") { go("offline") }
            Button("重试") { DispatchQueue.main.async { start() } }
            Button("取消", role: .cancel) {}
        } message: { r in Text(r.unreadableMessage(here: "iPhone")) }
        .confirmationDialog(SaveSyncReport.missingTitle, isPresented: isAsking(.missing), titleVisibility: .visible, presenting: report) { r in
            Button("重试") { DispatchQueue.main.async { start() } }
            Button("仅游玩不上传") { go("offline") }
            Button(r.sendLabel(here: "iPhone"), role: .destructive) { go(r.localChoice) }
            Button("取消", role: .cancel) {}
        } message: { r in Text(r.missingMessage(here: "iPhone")) }
        .task {
            while !Task.isCancelled {
                memory = os_proc_available_memory()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onAppear {
            refreshCloudSaves()
            isAuthorized = ShaderCacheHelper.shared.isReady
            resources.refreshStatus()
            if let v = m.values["DM_ROTATION"] { dm_rotation_set(v) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            isAuthorized = ShaderCacheHelper.shared.isReady
            resources.refreshStatus()
        }
        .onChange(of: m.values["DM_ROTATION"]) { _, v in if let v { dm_rotation_set(v) } }
    }

    private func header(icon size: CGFloat) -> some View {
        VStack(spacing: size > 64 ? 10 : 7) {
            if let icon = appIcon() {
                Image(uiImage: icon).resizable().frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 22 / 96))
                    .accessibilityHidden(true)
            }
            Text((info("CFBundleDisplayName") as? String) ?? "塞尔达传说：旷野之息")
                .font(size > 64 ? .title3.weight(.bold) : .headline.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text("版本 \((info("CFBundleShortVersionString") as? String) ?? "")")
                .font(.caption).foregroundStyle(.secondary)

            // Authorization status + Bind Device button
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isAuthorized ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(isAuthorized ? "已授权" : "未授权")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAuthorized ? Color.green : Color.orange)
                }
                Spacer(minLength: 4)
                Button(isAuthorized ? "设备信息" : "绑定设备") {
                    showingBindSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 240)

            // Resource completeness status
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(resources.isComplete ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(resources.isComplete
                         ? (resources.hasPSO ? "加密资源已就绪 · 60帧管线就绪" : "加密资源已就绪")
                         : (resources.awaitingAuthUnlock ? "已检测到加密资源（绑定授权后解锁）" : "缺少配套加密资源包"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(resources.isComplete ? Color.secondary : Color.orange)
                    Spacer()
                }
                if !resources.missingItems.isEmpty {
                    ForEach(resources.missingItems, id: \.self) { item in
                        Text("• \(item)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 240)

            // Play button (Guard #1)
            playButton

            // Import Resource Pack button (Guard #2) + live progress bar
            VStack(spacing: 6) {
                Button {
                    ShaderCacheHelper.shared.executeIfReady({
                        presentResourcePicker()
                    }, onFail: {
                        isAuthorized = false
                        showingBindSheet = true
                    })
                } label: {
                    Label(resources.isImporting ? "正在导入资源包…" : "导入资源包", systemImage: "archivebox.fill")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(resources.isImporting || checking || saveBusy)
                .frame(maxWidth: 240)

                // Quick-extract button if user dropped BotW_ResourcePack.zip directly into App's Documents/
                if !resources.isComplete && !resources.isImporting, let localZip = resources.localZipPacks.first {
                    Button {
                        ShaderCacheHelper.shared.executeIfReady({
                            runResourceImport(url: localZip, isTemporaryCopy: false)
                        }, onFail: {
                            isAuthorized = false
                            showingBindSheet = true
                        })
                    } label: {
                        Label("直接解压 \(localZip.lastPathComponent)", systemImage: "bolt.fill")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .frame(maxWidth: 240)
                }

                if resources.isImporting {
                    VStack(spacing: 4) {
                        ProgressView(value: resources.progress)
                            .progressViewStyle(.linear)
                        Text(resources.statusText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 240)
                }
            }

            // Import Save & Export Save buttons
            HStack(spacing: 8) {
                Button {
                    presentSaveImportPicker()
                } label: {
                    Label("导入存档", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(resources.isImporting || checking || saveBusy)

                Button {
                    exportSaves()
                } label: {
                    Label("导出存档", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(resources.isImporting || checking || saveBusy)
            }
            .frame(maxWidth: 240)
        }
    }

    private var settingsList: some View {
        List {
            ForEach(m.sections, id: \.self) { section in
                let rows = m.rows(in: section)
                if !rows.isEmpty {
                    Section(section) {
                        ForEach(rows) { SettingRow(s: $0, m: m) }
                    }
                }
            }
            Section {
                Button("恢复推荐默认设置") { m.reset() }
                    .disabled(!m.changed)
            } footer: {
                Text("将所有选项恢复为经过测试的推荐默认值。")
            }
            CloudSavesSection(
                checking: checking,
                folder: cloudFolder,
                note: cloudNote,
                choose: { presentCloudFolderPicker() },
                clear: { dm_clear_cloud_saves(); refreshCloudSaves(); cloudNote = "" }
            )
            if PrewarmManifestUpdate.available || PrewarmUpload.available {
                Section {
                    if PrewarmManifestUpdate.available { PrewarmManifestSetting() }
                    if PrewarmUpload.available { PrewarmUploadSetting() }
                }
            }
            Section {
                HStack {
                    Text("当前可用内存")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.horizontal, 12, for: .scrollContent)
    }

    @ViewBuilder var playButton: some View {
        let button = Button(action: handlePlayTap) {
            Text("开始游戏")
                .font(.headline.weight(.semibold))
                .frame(maxWidth: 240)
        }
        .controlSize(.large)
        .opacity(canStartGame ? 1.0 : 0.45)
        .disabled(resources.isImporting || checking || saveBusy)

        if #available(iOS 26.0, *) { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.borderedProminent) }

        if checking {
            VStack(spacing: 6) {
                HStack(spacing: 6) { ProgressView(); Text("正在检查云存档…").font(.callout).foregroundStyle(.secondary) }
                Button("跳过云存档直接开始") { check += 1; go("offline") }.font(.callout)
            }
        }
    }

    private func handlePlayTap() {
        // Guard #1: Inline Ed25519 check on Play tap
        ShaderCacheHelper.shared.executeIfReady({
            isAuthorized = true
            resources.refreshStatus()
            guard resources.isComplete else {
                showAlert(
                    title: "缺少游戏资源",
                    message: "请先点击「导入资源包」导入包含游戏数据与着色器的 .zip 资源包。\n\n当前缺失：\n" + resources.missingItems.joined(separator: "\n")
                )
                return
            }
            guard front_ios_prepare_runtime() != 0 else {
                showAlert(title: "无法加载资源", message: "游戏资源校验未通过，请重新导入完整的外部资源包。")
                return
            }
            start()
        }, onFail: {
            isAuthorized = false
            showingBindSheet = true
        })
    }

    private func presentResourcePicker() {
        // asCopy: true (UIDocumentPickerModeImport) works reliably across third-party signing tools on iOS 26/27
        // where open-in-place (asCopy: false) is silently rejected by fileproviderd.
        // The temporary Inbox copy in tmp/ is automatically deleted after extraction completes.
        NativeDocumentPicker.present(contentTypes: [.zip, .archive, .data], asCopy: true) { url in
            runResourceImport(url: url, isTemporaryCopy: true)
        }
    }

    private func runResourceImport(url: URL, isTemporaryCopy: Bool) {
        resources.importResourcePack(from: url, isTemporaryCopy: isTemporaryCopy) { res in
            switch res {
            case .success(let msg):
                let extra = resources.isComplete ? "" : "\n\n仍缺少：\n" + resources.missingItems.joined(separator: "\n")
                showAlert(title: "导入完成", message: msg + extra)
            case .failure(let err):
                showAlert(title: "导入失败", message: err.localizedDescription)
            }
        }
    }

    private func presentSaveImportPicker() {
        NativeDocumentPicker.present(contentTypes: [.zip, .archive, .data], asCopy: true) { url in
            saveBusy = true
            DispatchQueue.global(qos: .userInitiated).async {
                defer { ResourcePackManager.removeTempInboxCopyIfNeeded(url) }
                do {
                    let msg = try SaveArchiveManager.importSaveArchive(from: url)
                    DispatchQueue.main.async {
                        saveBusy = false
                        showAlert(title: "导入存档成功", message: msg)
                    }
                } catch {
                    DispatchQueue.main.async {
                        saveBusy = false
                        showAlert(title: "导入存档失败", message: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func presentCloudFolderPicker() {
        NativeDocumentPicker.present(contentTypes: [.folder], asCopy: false) { url in
            if dm_store_cloud_saves(url) {
                cloudNote = "已保存，点击开始游戏后生效。"
                refreshCloudSaves()
            } else {
                cloudNote = "无法记住该文件夹，请换一个目录重试。"
            }
        }
    }

    private func exportSaves() {
        saveBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let zipURL = try SaveArchiveManager.exportSaveArchive()
                DispatchQueue.main.async {
                    saveBusy = false
                    presentShareSheet(for: zipURL)
                }
            } catch {
                DispatchQueue.main.async {
                    saveBusy = false
                    showAlert(title: "导出存档失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func presentShareSheet(for fileURL: URL) {
        guard let top = topMostViewController() else {
            showAlert(title: "导出失败", message: "无法弹出系统分享菜单。")
            return
        }
        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(activity, animated: true)
    }

    private func showAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showingAlert = true
    }

    private func refreshCloudSaves() {
        var stale: ObjCBool = false
        cloudFolder = dm_cloud_saves_path(&stale) ?? ""
        if stale.boolValue && cloudFolder.isEmpty {
            cloudNote = "之前选择的云存档文件夹已失效，请重新选择。"
        }
    }

    private func isAsking(_ step: SaveSyncReport.Step) -> Binding<Bool> {
        Binding(get: { asking == step }, set: { if !$0 && asking == step { asking = nil } })
    }

    private func start() {
        dm_cloud_saves_env()
        let folder = getenv("DM_SAVE_SYNC").map { String(cString: $0) }
        guard let folder, SaveSyncReport.syncEnabled(folder) else { go(nil); return }
        check += 1; checking = true; asking = nil
        let mine = check
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.compare(folder: folder)
            DispatchQueue.main.async {
                guard checking, check == mine else { return }
                checking = false
                switch SaveSyncReport.step(r) {
                case .play(let choice): go(choice)
                case let step: report = r; asking = step
                }
            }
        }
    }

    private static func compare(folder: String) -> SaveSyncReport? {
        guard let save = getenv("DM_SAVE") else { return nil }
        var buf = [CChar](repeating: 0, count: 1024)
        let r = folder.withCString { save_sync_report(save, dm_save_title(), $0, SaveSyncReport.waitMs, &buf, buf.count) }
        guard r == 0 else { return nil }
        return SaveSyncReport(line: String(cString: buf))
    }

    private func go(_ choice: String?) {
        asking = nil
        if let choice { setenv("DM_SAVE_SYNC_CHOICE", choice, 1) }
        play()
    }

    private func appIcon() -> UIImage? {
        if let i = UIImage(named: "AppIcon") { return i }
        guard let icons = info("CFBundleIcons") as? [String: Any], let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String], let last = files.last else { return nil }
        return UIImage(named: last)
    }
}

@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @convention(c) () -> Void) -> Bool {
    let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) } ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
    guard let url = dir?.appendingPathComponent("launcher.json"), let data = try? Data(contentsOf: url) else { return false }
    guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else { return false }
    let model = LauncherModel(file.settings)
    gameMenuModel = model
    if ProcessInfo.processInfo.environment["DM_LAUNCHER"] == "0" && ShaderCacheHelper.shared.isReady && front_ios_prepare_runtime() != 0 {
        model.apply(persist: false)
        return false
    }
    let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
    var host: UIViewController?
    let view = LauncherView(m: model) {
        ShaderCacheHelper.shared.executeIfReady({
            guard let h = host else { return }
            host = nil
            model.apply()
            h.dismiss(animated: false) { done() }
        }, onFail: {
            // Silently block launch if tampered
        })
    }
    let h = DmHostingController(rootView: view)
    h.modalPresentationStyle = .fullScreen
    h.overrideUserInterfaceStyle = .dark
    host = h
    parent.present(h, animated: false)
    return true
}
