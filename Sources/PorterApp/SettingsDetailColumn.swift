import PorterCore
import SwiftUI

struct SettingsDetailColumn: View {
    @EnvironmentObject private var appearanceSettings: AppearanceSettingsStore
    @EnvironmentObject private var uploadPreferences: UploadPreferencesStore
    @EnvironmentObject private var terminalPreferences: TerminalPreferencesStore
    @EnvironmentObject private var transferHistory: TransferHistoryStore
    @Binding var selection: SettingsSection

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 22) {
                contentHeader

                switch selection {
                case .appearance:
                    appearancePane
                case .transfer:
                    transferPane
                case .terminal:
                    terminalPane
                case .configuration:
                    configurationPane
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: 720, alignment: .topLeading)
            .padding(.horizontal, 48)
            .padding(.top, 44)
            .padding(.bottom, 48)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.porterCanvas)
        .porterOverlayScrollIndicators()
        .scrollContentBackground(.hidden)
    }

    private var contentHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(selection.title)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.primary)

            Text(selection.subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingCard {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 24) {
                        appearanceDescription
                        Spacer(minLength: 20)
                        AppearanceModePicker(selection: $appearanceSettings.mode)
                            .frame(width: 320)
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        appearanceDescription
                        AppearanceModePicker(selection: $appearanceSettings.mode)
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var appearanceDescription: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("主题")
                .font(.system(.headline).weight(.semibold))
                .foregroundStyle(.primary)
            Text("使用浅色、深色，或匹配系统设置")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var transferPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            TransferEngineSettingsCard()

            SettingCard {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("上传冲突策略")
                            .font(.system(.headline).weight(.semibold))
                            .foregroundStyle(.primary)

                        Text("上传前检查远端同名项目：选择「覆盖」时先确认，选择「跳过」时保留远端已有项目。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    UploadConflictStrategyPicker(selection: $uploadPreferences.conflictStrategy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            TransferHistorySettingsCard()

            Spacer(minLength: 0)
        }
    }

    private var terminalPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingCard {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("终端应用")
                            .font(.system(.headline).weight(.semibold))
                            .foregroundStyle(.primary)

                        Text("单选一项；系统自带终端列在首位，第三方终端紧随其后。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    ExternalTerminalAppPicker(selection: $terminalPreferences.selectedApp)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)
        }
    }

    private var configurationPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            SSHConfigPathSettingsCard()
            DefaultDownloadDirectorySettingsCard()
            RemoteEditCacheSettingsCard()

            SettingCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("远端目录")
                        .font(.system(.headline).weight(.semibold))
                    Text("每台主机的默认上传目录仍在主窗口中设置；本机默认下载目录见上方。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)
        }
    }
}

private struct TransferEngineSettingsCard: View {
    private typealias Preferences = TransferEnginePreferences

    @AppStorage(Preferences.engineKey) private var engine = Preferences.Engine.automatic
    @AppStorage(Preferences.concurrencyKey) private var concurrency = Preferences.defaultConcurrency

    var body: some View {
        SettingCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("传输引擎")
                        .font(.system(.headline).weight(.semibold))
                    Spacer()
                    Picker("传输引擎", selection: $engine) {
                        Text("自动（默认）").tag(Preferences.Engine.automatic)
                        Text("OpenSSH").tag(Preferences.Engine.openSSH)
                        Text("Rust（实验）").tag(Preferences.Engine.rust)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .porterPointingHandCursor()
                }

                Text("连接由系统 SSH 管理。更改从下一次传输生效。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if engine != .openSSH {
                    Text(engine == .automatic
                        ? "批量下载时，连续 2 个及以上不超过 256 KiB 的普通文件使用 Rust。其他下载和所有上传使用 OpenSSH。"
                        : "Rust 支持普通文件流式传输，大文件最多同时传输 4 个。目录、空文件上传和确认覆盖的上传使用 OpenSSH。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if RustTransfer.executable == nil {
                        Text("未找到 Rust 辅助程序，当前使用 OpenSSH。")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    HStack {
                        Text("Rust 并发数")
                        Spacer()
                        Picker("Rust 并发数", selection: normalizedConcurrency) {
                            ForEach(Preferences.supportedConcurrency, id: \.self) { count in
                                Text(count == Preferences.defaultConcurrency ? "\(count) 路（推荐）" : "\(count) 路")
                                    .tag(count)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 140)
                        .porterPointingHandCursor()
                    }
                    Text(concurrencyHint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Color.porterAccent)
        }
    }

    private var concurrencyHint: String {
        switch Preferences.normalizedConcurrency(concurrency) {
        case 2: "适合资源受限的服务器，最多同时传输 2 个文件。"
        case 4: "适合少量文件或多人共用的服务器。"
        case 16: "网络延迟较高时可试用 16 路。若连接不稳定，请调回 8 路。"
        case 32: "适合批量传输小文件。请确认服务器资源充足，出现超时时可降低并发数。"
        default: "日常传输建议从 8 路开始。服务器资源有限时可调低，网络延迟较高时可试用 16 路。"
        }
    }

    private var normalizedConcurrency: Binding<Int> {
        Binding(
            get: { Preferences.normalizedConcurrency(concurrency) },
            set: { concurrency = $0 }
        )
    }
}
