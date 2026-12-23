import PorterCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appearanceSettings: AppearanceSettingsStore
    @EnvironmentObject private var terminalPreferences: TerminalPreferencesStore
    @EnvironmentObject private var sshConfigPreferences: SSHConfigPreferencesStore
    @EnvironmentObject private var uploadPreferences: UploadPreferencesStore
    @EnvironmentObject private var remoteFileEditCoordinator: RemoteFileEditCoordinator
    @EnvironmentObject private var transferHistory: TransferHistoryStore
    @EnvironmentObject private var hostOrder: HostOrderStore
    @EnvironmentObject private var recentHosts: RecentHostStore
    @EnvironmentObject private var hostNotes: HostNotesStore
    @EnvironmentObject private var bookmarks: RemoteBookmarkStore
    @StateObject private var model = AppModel()
    @State private var sshConfigWatcher = SSHConfigFileWatcher()
    @State private var isFileImporterPresented = false
    @State private var isDropTargeted = false
    @State private var isRemoteBrowserPresented = false
    @State private var isSettingsPresented = false
    @State private var isTransferHistoryPresented = false
    @State private var settingsSection: SettingsSection = .appearance
    @State private var hostFrames: [String: CGRect] = [:]
    @State private var hostDropTarget: String?
    @State private var sidebarSearchText = ""
    @State private var isNoteExpanded = false
    @State private var fileImportDestination: UploadDestination?
    @State private var refreshSpin = 0

    var body: some View {
        workspaceWithLifecycle
            .sheet(isPresented: $isTransferHistoryPresented) {
                TransferHistorySheet()
            }
            .alert("确认覆盖远端同名项目？", isPresented: Binding(
                get: { model.pendingOverwrite != nil },
                set: { if !$0 { model.pendingOverwrite = nil } }
            ), presenting: model.pendingOverwrite) { pending in
                Button("覆盖并上传", role: .destructive) { model.confirmOverwrite(pending, transferHistory: transferHistory) }
                Button("取消", role: .cancel) { model.cancelOverwrite() }
            } message: { pending in
                    Text("目标：\(pending.destination.host.name) → \(pending.destination.remotePath)\n\n同名项目：\n\(pending.names.prefix(8).joined(separator: "\n"))\(pending.names.count > 8 ? "\n另有 \(pending.names.count - 8) 项" : "")\n\n同名文件内容将被覆盖；目录内同名文件也可能被覆盖。")
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterShowSettings)) { _ in
                guard !isTransferHistoryPresented else { return }
                isRemoteBrowserPresented = false
                settingsSection = .appearance
                isSettingsPresented = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterUploadFiles)) { _ in
                guard canRunMainWorkspaceAction else { return }
                isFileImporterPresented = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterRefreshHosts)) { _ in
                guard !isTransferHistoryPresented else { return }
                performHostsRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterBrowseRemote)) { _ in
                guard canRunMainWorkspaceAction, model.selectedHost != nil else { return }
                isRemoteBrowserPresented = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterSelectPreviousHost)) { _ in
                selectAdjacentHost(offset: -1)
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterSelectNextHost)) { _ in
                selectAdjacentHost(offset: 1)
            }
            .onReceive(NotificationCenter.default.publisher(for: .porterSSHConfigPathChanged)) { _ in
                isRemoteBrowserPresented = false
                performHostsRefresh()
            }
    }

    private var workspaceLayout: some View {
        NavigationSplitView {
            Group {
                if isSettingsPresented {
                    SettingsSidebarColumn(selection: $settingsSection) {
                        isSettingsPresented = false
                    }
                    .navigationSplitViewColumnWidth(min: 220, ideal: 236, max: 360)
                } else {
                    sidebarView
                }
            }
            .navigationTitle("Porter")
        } detail: {
            Group {
                if isSettingsPresented {
                    SettingsDetailColumn(selection: $settingsSection)
                } else {
                    workspaceDetailColumn
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .disabled(isRemoteBrowserPresented)
        .accessibilityHidden(isRemoteBrowserPresented)
        .overlay {
            if isRemoteBrowserPresented {
                remoteBrowserOverlay
                    .transition(.opacity)
            }
        }
        .tint(.porterAccent)
        .toolbarBackground(Color.porterCanvas, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
    }

    private var workspaceWithLifecycle: some View {
        workspaceLayout
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                uploadSelectedURLs(urls, destination: fileImportDestination)
            case .failure(let error):
                model.presentTransientNotice("无法读取所选文件：\(error.localizedDescription)", kind: .error)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isRemoteBrowserPresented)
        .onAppear {
            model.refreshHosts(using: sshConfigPreferences)
            remoteFileEditCoordinator.pruneSessionsWithMissingLocalFiles()
            sshConfigWatcher.watch(configURL: sshConfigPreferences.resolvedConfigURL)
        }
        .onDisappear {
            sshConfigWatcher.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: .porterRemoteEditSyncFailed)) { notification in
            let name = notification.userInfo?["fileName"] as? String ?? "文件"
            let detail = notification.userInfo?["message"] as? String ?? "上传失败"
            model.presentTransientNotice("编辑同步失败：\(name)\n\(detail)", kind: .error, duration: .seconds(4))
        }
        .onReceive(NotificationCenter.default.publisher(for: .porterRemoteEditSyncSucceeded)) { notification in
            let detail = notification.userInfo?["message"] as? String ?? "已同步到远端"
            model.presentTransientNotice(detail, kind: .success)
        }
        .onChange(of: sshConfigPreferences.configPath) { _, _ in
            sshConfigWatcher.watch(configURL: sshConfigPreferences.resolvedConfigURL)
        }
        .onChange(of: sidebarSearchText) { _, _ in
            syncSelectedHostWithFilteredHosts()
        }
        .onChange(of: model.hosts) { _, _ in
            syncSelectedHostWithFilteredHosts()
        }
        .onChange(of: isRemoteBrowserPresented) { _, isPresented in
            guard isPresented, let host = model.selectedHost else { return }
            recentHosts.markVisited(host.name)
        }
        .onChange(of: model.isUploading) { _, isUploading in
            if isUploading { isTransferHistoryPresented = false }
        }
        .onChange(of: isFileImporterPresented) { _, isPresented in
            if isPresented { fileImportDestination = model.uploadDestination }
        }
    }

    private var canRunMainWorkspaceAction: Bool {
        !isSettingsPresented && !isTransferHistoryPresented && !isRemoteBrowserPresented && !isFileImporterPresented && !model.isUploading && model.pendingOverwrite == nil
    }

    private var workspaceDetailColumn: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                Color.porterCanvas.ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: true) {
                    detailView
                        .frame(
                            maxWidth: .infinity,
                            minHeight: detailContentMinimumHeight(for: proxy),
                            alignment: .topLeading
                        )
                        .padding(.horizontal, detailHorizontalPadding(for: proxy.size.width))
                        .padding(.top, 18)
                        .padding(.bottom, 28)
                }
                .porterOverlayScrollIndicators()
                .scrollContentBackground(.hidden)
            }
            .overlay(alignment: .top) {
                if let notice = model.transientNotice {
                    PorterTransientToast(notice: notice)
                        .padding(.horizontal, detailHorizontalPadding(for: proxy.size.width))
                        .padding(.top, max(20, proxy.safeAreaInsets.top + 12))
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.transientNotice?.id)
        }
        .frame(minWidth: 640, minHeight: 520)
    }

    private var sidebarView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color.porterAccent)
                    .frame(width: 36, height: 36)
                    .background(Color.porterAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Porter").font(.system(size: 18, weight: .semibold))
                    Text("远端文件工作台").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 20)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.tertiary)
                        .imageScale(.small)

                    TextField("搜索主机名称", text: $sidebarSearchText)
                        .textFieldStyle(.plain)

                    if !sidebarSearchText.isEmpty {
                        Button {
                            sidebarSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                        .porterPointingHandCursor()
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.porterSurface.opacity(0.85))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.porterBorder, lineWidth: 1)
                )

                refreshHostsButton
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            let visible = filteredHosts
            let pinned = visible.filter { hostOrder.isPinned($0.id) }
            let regular = visible.filter { !hostOrder.isPinned($0.id) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !pinned.isEmpty {
                        sidebarSection(title: "已置顶", hosts: pinned)
                    }
                    if !regular.isEmpty {
                        sidebarSection(
                            title: sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (pinned.isEmpty ? "全部主机" : "其他主机") : "搜索结果",
                            hosts: regular
                        )
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .coordinateSpace(name: "hostList")
            .onPreferenceChange(HostRowFrames.self) { hostFrames = $0 }
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView(
                        sidebarSearchText.isEmpty ? "没有可用主机" : "未找到匹配主机",
                        systemImage: "magnifyingglass",
                        description: Text(
                            sidebarSearchText.isEmpty
                                ? "请检查 \(sshConfigPreferences.displayPath)。"
                                : "请尝试其他主机名称。"
                        )
                    )
                    .foregroundStyle(.secondary)
                }
            }
            .porterOverlayScrollIndicators()

            Divider().overlay(Color.porterBorder)
            HStack {
                Label("\(model.hosts.count) 台主机", systemImage: "server.rack")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    isTransferHistoryPresented = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(model.isUploading || model.pendingOverwrite != nil)
                .help(model.isUploading ? "传输结束后查看记录" : "传输记录")
                .accessibilityLabel("打开传输记录")
                .porterPointingHandCursor()
                Button {
                    isSettingsPresented = true
                } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("设置（⌘,）")
                .accessibilityLabel("打开设置")
                .porterPointingHandCursor()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .background(Color.porterSidebar)
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 360)
    }

    private func sidebarSection(title: String, hosts: [SSHHost]) -> some View {
        Group {
            Text(title)
                .font(.system(.caption2).weight(.semibold))
                .tracking(0.7)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
                .padding(.top, 4)

            ForEach(hosts) { host in
                hostSidebarButton(for: host, in: hosts)
            }
        }
    }

    private func hostSidebarButton(for host: SSHHost, in hosts: [SSHHost]) -> some View {
        func target(at point: CGPoint) -> String? {
            hosts.first { row in
                row.id != host.id && hostFrames[row.id]?.insetBy(dx: 0, dy: -2).contains(point) == true
            }?.id
        }

        return HostSidebarButton(
            host: host,
            note: hostNotes.note(for: host.name),
            isSelected: model.selectedHostID == host.id,
            isRecent: recentHosts.recentAliases().prefix(5).contains(host.name),
            isPinned: hostOrder.isPinned(host.id),
            canReorder: hosts.count > 1,
            isDropTarget: hostDropTarget == host.id,
            dragChanged: { point in hostDropTarget = point.flatMap(target) },
            dragEnded: { point in
                hostDropTarget = nil
                if let destination = target(at: point) {
                    _ = hostOrder.move(host.id, onto: destination, visible: hosts, all: model.hosts)
                }
            },
            togglePin: { hostOrder.togglePin(host.id) }
        ) {
            withoutAnimation {
                model.selectedHostID = host.id
            }
            recentHosts.markVisited(host.name)
        }
    }

    private var filteredHosts: [SSHHost] {
        let query = sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = hostOrder.ordered(model.hosts)
        guard !query.isEmpty else { return hosts }
        return hosts.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var remoteBrowserOverlay: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    isRemoteBrowserPresented = false
                }

            if let host = model.selectedHost {
                RemoteDirectoryBrowserContainer(
                    hostAlias: host.name,
                    path: model.pathBinding(for: host),
                    onDismiss: {
                        isRemoteBrowserPresented = false
                    }
                )
                .id(host.id)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .onTapGesture {}
                .shadow(color: .black.opacity(0.22), radius: 24, x: 0, y: 14)
            } else {
                Text("未选择主机")
                    .padding(24)
                    .background(Color.porterCanvas, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.16), radius: 18, x: 0, y: 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func withoutAnimation(_ updates: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }

    private var refreshHostsButton: some View {
        Button {
            performHostsRefresh()
        } label: {
            Image(systemName: "arrow.clockwise")
                .imageScale(.medium)
                .rotationEffect(.degrees(Double(refreshSpin) * 360))
                .frame(width: 32, height: 32)
                .background(
                    Circle()
                        .fill(Color.porterSurface.opacity(0.9))
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.porterBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.porterAccent)
        .help("重新读取 \(sshConfigPreferences.displayPath) 中的 Host 列表（⌘R）")
        .accessibilityLabel("重新读取 SSH 配置")
        .porterPointingHandCursor()
    }

    private func performHostsRefresh() {
        withAnimation(.spring(response: 0.45, dampingFraction: 0.75)) {
            refreshSpin += 1
        }
        model.refreshHosts(using: sshConfigPreferences)
    }

    private func syncSelectedHostWithFilteredHosts() {
        let hosts = filteredHosts
        guard !hosts.contains(where: { $0.id == model.selectedHostID }) else { return }
        model.selectedHostID = hosts.first?.id
    }

    private func selectAdjacentHost(offset: Int) {
        guard canRunMainWorkspaceAction else { return }
        let hosts = filteredHosts
        guard !hosts.isEmpty else { return }

        let currentIndex: Int
        if let selectedID = model.selectedHostID,
           let index = hosts.firstIndex(where: { $0.id == selectedID }) {
            currentIndex = index
        } else {
            currentIndex = 0
        }

        let nextIndex = (currentIndex + offset + hosts.count) % hosts.count
        withoutAnimation {
            model.selectedHostID = hosts[nextIndex].id
        }
        recentHosts.markVisited(hosts[nextIndex].name)
    }

    private func detailHorizontalPadding(for width: CGFloat) -> CGFloat {
        if width < 700 { return 20 }
        if width < 900 { return 28 }
        return 40
    }

    private func detailContentMinimumHeight(for proxy: GeometryProxy) -> CGFloat {
        max(0, proxy.size.height - proxy.safeAreaInsets.top - 48)
    }

    @ViewBuilder
    private var detailView: some View {
        if let host = model.selectedHost {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("文件工作区", systemImage: "square.grid.2x2")
                        .font(.system(.caption).weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    transferHistoryButton
                }

                HostDetailHeader(host: host)

                PathField(text: model.pathBinding(for: host), isRemoteBrowserPresented: $isRemoteBrowserPresented)

                RemoteFavoriteDirectories(hostAlias: host.name, currentPath: model.defaultPaths[host.id, default: ""], store: bookmarks) { path in
                    model.pathBinding(for: host).wrappedValue = path
                }

                uploadDestinationSummary(host: host)

                ViewThatFits(in: .horizontal) {
                    actionButtons(axis: .horizontal, host: host)
                    actionButtons(axis: .vertical, host: host)
                }

                if model.isUploading, let progress = model.uploadProgress {
                    UploadProgressCard(progress: progress, cancelling: model.isCancellingUpload) {
                        model.cancelUpload()
                    }
                } else {
                    if let summary = visibleSummary, let destination = model.activeUploadDestination {
                        UploadResultCard(summary: summary, destination: destination, details: model.uploadDetails,
                            errors: model.uploadErrorDetail, retryCount: model.failedUpload?.urls.count ?? 0) {
                            model.retryFailedUpload(transferHistory: transferHistory)
                        }
                    }
                    DropZone(isTargeted: isDropTargeted, compact: visibleSummary != nil)
                        .onTapGesture { isFileImporterPresented = true }
                        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                            guard !model.isUploading else { return false }
                            loadDroppedURLs(from: providers)
                            return true
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { isFileImporterPresented = true }
                }

                if let failure = model.connectionFailure,
                   failure.host == host.name,
                   failure.configPath == SSHConfigPathResolver.preferredConfigPath {
                    ConnectionFailurePanel(failure: failure, isTesting: model.isTestingConnection) {
                        model.testConnection()
                    } onConfiguration: {
                        settingsSection = .configuration
                        isSettingsPresented = true
                    }
                }

                if !model.isUploading {
                    if shouldShowStatusRow {
                        StatusRow(log: model.log)
                    }
                    if visibleSummary == nil {
                        if model.lastUpload == nil, let detail = model.uploadErrorDetail {
                            DisclosureGroup("上传错误详情") {
                                Text(detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        if let failed = model.failedUpload {
                            Button("重试未完成的 \(failed.urls.count) 项 · \(failed.destination.host.name)") {
                                model.retryFailedUpload(transferHistory: transferHistory)
                            }
                            .help("上传目标：\(failed.destination.remotePath)")
                        }
                    }
                }

                Divider().overlay(Color.porterBorder)
                DisclosureGroup(isExpanded: $isNoteExpanded) {
                    HostNoteEditor(note: Binding(
                        get: { hostNotes.note(for: host.name) },
                        set: { hostNotes.setNote($0, for: host.name) }
                    ))
                    .padding(.top, 12)
                } label: {
                    Label(hostNotes.note(for: host.name).isEmpty ? "添加主机备注" : "主机备注", systemImage: "note.text")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            emptyState
        }
    }

    private var transferHistoryButton: some View {
        Button {
            isTransferHistoryPresented = true
        } label: {
            Label("传输记录", systemImage: "clock.arrow.circlepath")
                .font(.callout)
        }
        .buttonStyle(.bordered)
        .disabled(model.isUploading || model.pendingOverwrite != nil)
        .help(model.isUploading ? "传输结束后查看记录" : "查看最近上传与下载记录")
        .porterPointingHandCursor(!model.isUploading)
    }

    private func uploadDestinationSummary(host: SSHHost) -> some View {
        let destination = model.isUploading ? model.activeUploadDestination : model.uploadDestination
        let path = destination?.remotePath ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(model.isUploading ? "正在上传到" : "上传目标", systemImage: "arrow.up.doc")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize()
                Text("\(destination?.host.name ?? host.name) → \(path.isEmpty ? "请先选择目录" : path)")
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle)
            }
            Text(uploadPreferences.conflictStrategy == .overwrite ? "遇到同名项目时先确认覆盖" : "自动跳过远端同名项目")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            VStack(spacing: 6) {
                Text("没有可用的 SSH 主机")
                    .font(.system(.title3).weight(.semibold))
                Text("请在 \(sshConfigPreferences.displayPath) 中添加 Host alias，然后点击侧栏刷新或按 ⌘R 重新加载。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            Button("配置 SSH 主机") {
                settingsSection = .configuration
                isSettingsPresented = true
            }
            .buttonStyle(.borderedProminent)
            .porterPointingHandCursor()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var visibleSummary: UploadSummary? {
        guard model.activeUploadDestination?.host.id == model.selectedHostID,
              model.activeUploadDestination?.configPath == SSHConfigPathResolver.preferredConfigPath else { return nil }
        return model.lastUpload
    }

    private var shouldShowStatusRow: Bool {
        if let summary = model.lastUpload, model.log == summary.message { return false }
        return !model.log.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func actionButtons(axis: Axis, host: SSHHost) -> some View {
        let stack = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return stack {
            Button {
                isFileImporterPresented = true
            } label: {
                Label("选择文件上传", systemImage: "tray.and.arrow.up")
                    .frame(maxWidth: axis == .vertical ? .infinity : nil, alignment: .center)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isUploading)
            .porterPointingHandCursor(!model.isUploading)
            .keyboardShortcut("u", modifiers: .command)

            Button {
                recentHosts.markVisited(host.name)
                model.testConnection()
            } label: {
                Label("测试连接", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: axis == .vertical ? .infinity : nil, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.isTestingConnection)
            .porterPointingHandCursor(!model.isTestingConnection)

            Button {
                openSSHTest(host: host)
            } label: {
                Label("打开终端", systemImage: "terminal")
                    .frame(maxWidth: axis == .vertical ? .infinity : nil, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(model.isUploading)
            .porterPointingHandCursor(!model.isUploading)

            if axis == .horizontal {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func loadDroppedURLs(from providers: [NSItemProvider]) {
        let destination = model.uploadDestination
        DroppedFileURLLoader.loadURLs(from: providers) { urls in
            uploadSelectedURLs(urls, destination: destination)
        }
    }

    private func uploadSelectedURLs(_ urls: [URL], destination: UploadDestination?) {
        guard let destination else { return }
        recentHosts.markVisited(destination.host.name)
        model.upload(
            urls: urls,
            conflictStrategy: uploadPreferences.conflictStrategy,
            transferHistory: transferHistory,
            destination: destination
        )
    }

    private func openSSHTest(host: SSHHost) {
        recentHosts.markVisited(host.name)
        let remotePath = model.defaultPaths[host.id, default: ""]
        let command = PorterSSHInteractiveCommand.localShellInvocation(hostAlias: host.name, remotePath: remotePath)

        Task { @MainActor in
            switch await ExternalTerminalLauncher.openSSHSession(
                app: terminalPreferences.selectedApp,
                command: command,
                hostLabel: host.name
            ) {
            case .success(let statusMessage):
                if let statusMessage {
                    model.log = statusMessage
                }
            case .failed(let message):
                ExternalTerminalLauncher.showFailureAlert(message)
            }
        }
    }
}
