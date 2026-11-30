import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var config: ConfigurationStore
    @EnvironmentObject private var sync: SyncCoordinator
    @ViewState private var credential: Configuration.Remote?
    @ViewState private var password = ""
    @ViewState private var credentialError: String?

    var body: some View {
        Form {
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
                if !config.legacyRemoteNames.isEmpty {
                    let names = config.legacyRemoteNames.joined(separator: "、")
                    Text(tr("旧設定だけにある同期先 · \(names)", "Remotes only in the legacy configuration · \(names)"))
                    Button(tr("未登録の同期先を取り込む", "Import Missing Remotes")) { config.importLegacyRemotes() }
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
                LabeledContent(tr("確認間隔", "Check interval"),
                               value: tr("\(Int(config.value.interval)) 秒", "\(Int(config.value.interval)) sec"))
                if config.value.remotes.isEmpty {
                    Text(tr("TOML の [[remote]] に同期フォルダを追加できます。",
                            "Add a [[remote]] entry to the TOML file to link a folder."))
                        .foregroundStyle(.secondary)
                }
                ForEach(config.value.remotes) { profile in
                    profileRow(profile)
                }
                HStack {
                    Button(tr("今すぐ同期", "Sync Now")) { sync.requestSync() }
                        .disabled(sync.gate != .open || !config.value.remotes.contains(where: \.active))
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

    private func profileRow(_ profile: Configuration.Remote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(profile.title, systemImage: profile.symbol).fontWeight(.medium)
                Spacer()
                if profile.type != .icloud {
                    Button(tr("パスワード", "Password")) {
                        password = ""
                        credentialError = nil
                        credential = profile
                    }
                    .help(tr("macOS キーチェーンのパスワードを設定", "Set a password in macOS Keychain"))
                }
            }
            Text(profile.type.rawValue.uppercased() + " · " + profile.local_path)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if profile.active {
                    phase(sync.phases[profile.id] ?? .idle)
                    if let days = profile.keep_days {
                        Text(tr("保持 \(days) 日", "Keep \(days) days"))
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
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func phase(_ phase: SyncCoordinator.Phase) -> some View {
        switch phase {
        case .idle:
            Text(tr("待機中", "Waiting"))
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
            sync.requestSync()
        } catch {
            credentialError = error.localizedDescription
        }
    }
}
