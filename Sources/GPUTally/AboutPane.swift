import AppKit
import GPUTallyCore
import SwiftUI

/// 設定の「情報」。アプリの名前と版、アップデート、リンク。
struct AboutPane: View {
    @ObservedObject var store: Store
    @ObservedObject var updater: Updater

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { store.config.checksForUpdates }, set: {
                    store.setChecksForUpdates($0)
                    updater.setAutomatic($0)
                })) { RowLabel("自動で確認", "1日に1回、GitHubで新しい版を探します。使用量や設定は送りません。") }
                HStack {
                    status
                    Spacer()
                    Button("今すぐ確認") { Task { await updater.check() } }
                        .disabled(updater.phase == .checking || Updater.version == nil)
                }
                if let release = updater.release { instructions(release) }
            } header: {
                VStack(alignment: .leading, spacing: 24) {
                    hero.frame(maxWidth: .infinity)
                    Text("アップデート")
                }
            }
            Section {
                LinkRow("GitHub", symbol: "chevron.left.forwardslash.chevron.right", path: nil)
                LinkRow("リリースノート", symbol: "list.bullet.rectangle", path: "releases")
                LinkRow("不具合の報告・要望", symbol: "exclamationmark.bubble", path: "issues")
                LinkRow("ライセンス（MIT）", symbol: "doc.text", path: "blob/main/LICENSE")
            } header: { Text("リンク") } footer: {
                Text("© 2026 Itoshi NIKAIDO").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 4)
            }
        }
        .settingsForm()
    }

    private var hero: some View {
        VStack(spacing: 4) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 104, height: 104).accessibilityHidden(true)
            Text("GPUTally").font(.title2.bold())
            Group {
                if let version = Updater.version {
                    Text("バージョン \(version)\(Updater.build.map { String(localized: "（ビルド \($0)）") } ?? "")").textSelection(.enabled)
                } else {
                    Text("開発版")
                }
            }
            .font(.body).foregroundStyle(.secondary)
            if let date = Updater.buildDate {
                Text("\(date.formatted(.dateTime.year().month().day().hour().minute())) にビルド")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("GPUスパコンの使用量を、メニューバーに。").font(.callout).fontWeight(.regular).padding(.top, 6)
        }
    }

    @ViewBuilder private var status: some View {
        switch updater.phase {
        case .idle: Text("まだ確認していません").foregroundStyle(.secondary)
        case .checking: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("確認しています…").foregroundStyle(.secondary) }
        case .upToDate: Label { Text("最新の版です") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        case .available(let r): Label { Text("新しい版 \(r.version) があります") } icon: { Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue) }
        case .failed(let message):
            Label { Text(message).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private func instructions(_ release: Updates.Release) -> some View {
        if Updater.isHomebrew {
            VStack(alignment: .leading, spacing: 6) {
                Text("ターミナルで次を実行してから、GPUTallyを開き直してください。").font(.caption).foregroundStyle(.secondary)
                CommandRow(command: "brew update && brew upgrade gputally")
            }
        }
        LabeledContent("変更点と入手方法") { Button("リリースを見る") { NSWorkspace.shared.open(release.page) } }
    }
}

/// コピーできるコマンド。
private struct CommandRow: View {
    let command: String
    @State private var isCopied = false

    var body: some View {
        HStack {
            Text(command).font(.callout.monospaced()).textSelection(.enabled)
            Spacer()
            Button(isCopied ? "コピーしました" : "コピー", systemImage: isCopied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                isCopied = NSPasteboard.general.setString(command, forType: .string)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("コピー")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        .task(id: isCopied) {
            guard isCopied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            isCopied = false
        }
    }
}

private struct LinkRow: View {
    let title: LocalizedStringKey, symbol: String, url: URL
    init(_ title: LocalizedStringKey, symbol: String, path: String?) {
        self.title = title
        self.symbol = symbol
        url = path.map { Updates.repository.appending(path: $0) } ?? Updates.repository
    }

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.forward").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(url.absoluteString)
    }
}
