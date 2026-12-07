import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var config: ConfigurationStore
    @EnvironmentObject private var sync: SyncCoordinator
    @ViewState private var credential: Configuration.Remote?
    @ViewState private var password = ""
    @ViewState private var credentialError: String?
    @ViewState private var iconError: String?
    let openLogs: () -> Void

    var body: some View {
        Form {
            iconSettings

            Section(tr("設定ファイル", "Configuration")) {
                LabeledContent("TOML") {
                    Text("~/.config/dimhop/config.toml")
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
                HStack {
                    Button(tr("TOML を開く", "Open TOML")) { config.open() }
                    Button(tr("再読み込み", "Reload")) { config.reload() }
                    Button(tr("既定の設定例", "Default Configuration")) { config.openReference() }
                    Spacer()
                }
                if let issue = config.issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }

            Section(tr("外観とナビゲーション", "Appearance and Navigation")) {
                Text(tr("TOML の [appearance]、[sidebar]、[tabs]、[jumps] で変更できます。",
                        "Customize these in [appearance], [sidebar], [tabs], and [jumps] in TOML."))
                    .foregroundStyle(.secondary)
                LabeledContent(tr("一覧のフォント", "List Font")) {
                    let font = (config.value.appearance ?? .init()).resolvedFont
                    Text((font.displayName ?? font.fontName) + " · " + font.pointSize.formatted() + " pt")
                }
            }

            Section(tr("同期", "Sync")) {
                LabeledContent(tr("状態", "Status"), value: sync.gate.message)
                LabeledContent(tr("キャッシュの目標容量", "Cache size target"),
                               value: config.value.sync?.cache_target_gb.map { $0.formatted() + " GB" } ?? tr("未設定", "Not set"))
                if let missing = sync.spaceNeeded {
                    LabeledContent(tr("ダウンロードに必要な追加の空き容量", "More space needed for downloads"),
                                   value: ByteCountFormatter.string(fromByteCount: missing, countStyle: .file))
                }
                LabeledContent(tr("確認間隔", "Check interval"),
                               value: config.value.interval.map { tr("\(Int($0)) 秒", "\(Int($0)) sec") } ?? tr("定期同期なし", "Periodic sync off"))
                if config.value.remotes.isEmpty {
                    Text(tr("TOML の [[remote]] に同期フォルダを追加できます。",
                            "Add a [[remote]] entry to the TOML file to link a folder."))
                        .foregroundStyle(.secondary)
                }
                ForEach(config.value.remotes) { profile in
                    profileRow(profile)
                }
                HStack {
                    Button(tr("すべて今すぐ同期", "Sync All Now")) { sync.syncNow() }
                        .disabled(sync.gate != .open || !config.value.remotes.contains(where: \.active))
                    Button(tr("ログを開く", "Open Logs"), action: openLogs)
                    if FileManager.default.fileExists(atPath: URL.dimhopConflicts.path) ||
                        sync.conflicts.values.contains(where: { $0 > 0 }) {
                        Button(tr("競合のコピーを表示", "Show Conflict Copies")) { NSWorkspace.shared.open(.dimhopConflicts) }
                    }
                    Spacer()
                }
            }

            Section("iCloud Drive") {
                LabeledContent(tr("場所", "Location")) {
                    Text(config.value.iCloud.path)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
                Text(tr("iCloud Drive 本体の同期と保存容量は macOS が管理します。",
                        "macOS manages iCloud Drive’s native sync and storage."))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 585, height: 470)
        .sheet(item: $credential, onDismiss: {
            password = ""
            credentialError = nil
        }) { profile in
            VStack(alignment: .leading, spacing: 14) {
                Text(profile.title).font(.title2.weight(.semibold))
                SecureField(tr("パスワード", "Password"), text: $password)
                    .onSubmit { store(profile, password: password) }
                if let credentialError {
                    Text(credentialError).foregroundStyle(.orange)
                }
                HStack {
                    Button(tr("保存済みパスワードを削除", "Remove Saved Password")) { store(profile, password: "") }
                    Spacer()
                    Button(tr("キャンセル", "Cancel")) { credential = nil }.keyboardShortcut(.cancelAction)
                    Button(tr("キーチェーンに保存", "Save to Keychain")) { store(profile, password: password) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(password.isEmpty)
                }
            }
            .padding(24)
            .frame(width: 465)
        }
    }

    private var iconSettings: some View {
        let icon = config.value.appIcon
        return Section(tr("アプリアイコン", "App Icon")) {
            HStack(spacing: 16) {
                if let image = icon.image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 76, height: 76)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Picker(tr("配色", "Color"), selection: Binding(
                        get: { config.value.appIcon.palette },
                        set: { setIcon(.init(palette: $0, background: config.value.appIcon.background)) }
                    )) {
                        ForEach(AppIcon.Palette.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker(tr("背景", "Background"), selection: Binding(
                        get: { config.value.appIcon.background },
                        set: { setIcon(.init(palette: config.value.appIcon.palette, background: $0)) }
                    )) {
                        ForEach(AppIcon.Background.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }
            Text(tr("起動中の Dock と「dimhop について」のアイコンに反映します。",
                    "Changes the icon in the Dock while dimhop is running and in About dimhop."))
                .foregroundStyle(.secondary)
            if let iconError {
                Label(iconError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
    }

    private func setIcon(_ icon: AppIcon) {
        do {
            try config.setAppIcon(icon)
            iconError = nil
        } catch {
            iconError = error.localizedDescription
        }
    }

    private func profileRow(_ profile: Configuration.Remote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(profile.title, systemImage: profile.symbol).fontWeight(.medium)
                Spacer()
                if profile.usesPassword {
                    Button(tr("パスワード", "Password")) {
                        password = ""
                        credentialError = nil
                        credential = profile
                    }
                    .help(tr("macOS キーチェーンのパスワードを設定", "Set a password in macOS Keychain"))
                }
                if let location = sync.providerRoots[profile.id] {
                    Button(tr("Finder で開く", "Open in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([location]) }
                }
                if profile.active {
                    Button(tr("今すぐ同期", "Sync Now")) { sync.syncNow(profile.id) }
                        .disabled(sync.gate != .open || sync.phases[profile.id] == .syncing)
                    Button(tr("同期を停止", "Stop Sync")) { sync.stopSync(profile.id) }
                        .disabled(sync.phases[profile.id] == .paused)
                }
            }
            Text(profile.type.rawValue.uppercased() + " · " + (sync.providerRoots[profile.id] ?? profile.root).path)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let issue = sync.providerIssues[profile.id] {
                Text(tr("Finder への登録", "Finder Registration") + " · " + issue).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if profile.active {
                    phase(sync.phases[profile.id] ?? .idle)
                    if let minutes = profile.keep_minutes {
                        Text(tr("保持 \(minutes) 分", "Keep \(minutes) minutes"))
                    } else if let days = profile.keep_days {
                        Text(tr("保持 \(days) 日", "Keep \(days) days"))
                    }
                    if let count = profile.retention?.count, count > 0 {
                        Text(tr("個別設定 \(count) 件", "\(count) directory rules"))
                    }
                    if let count = sync.conflicts[profile.id], count > 0 {
                        Text(tr("競合 \(count) 件", "\(count) conflicts")).foregroundStyle(.orange)
                    }
                } else {
                    Text(tr("無効", "Disabled"))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let progress = sync.progress(for: profile.id), sync.phases[profile.id] == .syncing {
                if let fraction = progress.fraction {
                    ProgressView(value: Double(fraction), total: 100) { Text(progress.summary) }
                } else {
                    ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                        Text(progress.summary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func phase(_ phase: SyncCoordinator.Phase) -> some View {
        switch phase {
        case .idle:
            Text(tr("待機中", "Waiting"))
        case .queued:
            Text(tr("同期の順番待ち", "Queued"))
        case .paused:
            Label(tr("同期停止中", "Paused"), systemImage: "pause.circle")
        case .syncing:
            Label(tr("同期中", "Syncing"), systemImage: "arrow.triangle.2.circlepath")
        case .ready(let last):
            Label(last.formatted(date: .omitted, time: .shortened), systemImage: "checkmark.circle")
                .help(tr("最後に同期した時刻", "Last sync"))
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .textSelection(.enabled)
        }
    }

    private func store(_ profile: Configuration.Remote, password: String) {
        do {
            try Credentials.save(password, for: profile)
            credential = nil
            sync.credentialsChanged(for: profile.id)
        } catch {
            credentialError = error.localizedDescription
        }
    }
}
