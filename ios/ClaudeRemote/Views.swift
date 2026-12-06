import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// 界面依据 apple-design-skill（Apple HIG 镜像）重构。
// 功能层（系统 Liquid Glass）：导航栏、工具栏、底部输入框。
// 内容层（不用玻璃，用实色填充）：消息、工具卡片、会话列表、机器状态。
// 品牌色 AccentColor（#B85A3C，白字对比约 4.6:1）只用于主要操作（发送、允许）和你自己的消息气泡。

@main
struct ClaudeRemoteApp: App {
    @StateObject private var store = Store()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onAppear { if !store.token.isEmpty { store.connect() } }
                .onChange(of: phase) { _, p in
                    if p == .active, !store.token.isEmpty, !store.connected { store.connect() }
                }
        }
    }
}

// MARK: - 根视图：侧栏（会话）+ 详情（对话）

struct RootView: View {
    @EnvironmentObject var store: Store
    @State private var showSettings = false
    @State private var search = ""
    @State private var folderFilter: String?

    private var folders: [String] { Array(Set(store.sessions.map(\.folder))).sorted() }

    private var filtered: [Session] {
        store.sessions.filter { s in
            (folderFilter == nil || s.folder == folderFilter) &&
            (search.isEmpty || s.title.localizedCaseInsensitiveContains(search)
                || (s.cwd ?? "").localizedCaseInsensitiveContains(search))
        }
    }

    private var running: [Session] { filtered.filter { $0.live } }
    private var history: [Session] { filtered.filter { !$0.live } }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { store.selected }, set: { if let s = $0 { store.open(s) } })) {
                Section { MachineSummary() }
                if !running.isEmpty {
                    Section("进行中") {
                        ForEach(running) { s in SessionRow(s: s).tag(s.id) }
                    }
                }
                Section(folderFilter.map { "历史 · \($0)" } ?? "历史") {
                    ForEach(history) { s in SessionRow(s: s).tag(s.id) }
                }
            }
            .listStyle(.sidebar)
            .tint(.primary)   // 选中行用中性灰，品牌色只留给发送/允许
            .overlay { sidebarEmptyState }
            .searchable(text: $search, placement: .sidebar, prompt: "搜索会话")
            .refreshable { store.refreshSessions() }
            .navigationTitle(store.activeHost?.name ?? "Claude Remote")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { HostMenu(showSettings: $showSettings) }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    folderMenu
                    Button("新建会话", systemImage: "square.and.pencil") { store.newSession() }
                        .disabled(!store.connected)
                        .keyboardShortcut("n", modifiers: .command)
                }
            }
            .onChange(of: store.activeHostID) { _, _ in folderFilter = nil; search = "" }
        } detail: {
            if let sid = store.selected {
                ChatView(sid: sid)
            } else {
                detailEmptyState
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: Binding(get: { store.permissions.first }, set: { _ in })) { p in
            PermissionSheet(req: p)
        }
        .onAppear { if store.hosts.isEmpty { showSettings = true } }
    }

    private var folderMenu: some View {
        Menu {
            Button { folderFilter = nil } label: {
                if folderFilter == nil { Label("全部目录", systemImage: "checkmark") } else { Text("全部目录") }
            }
            Section("目录") {
                ForEach(folders, id: \.self) { f in
                    Button { folderFilter = f } label: {
                        if folderFilter == f { Label(f, systemImage: "checkmark") } else { Text(f) }
                    }
                }
            }
        } label: {
            Label("按目录筛选", systemImage: folderFilter == nil
                  ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .disabled(folders.isEmpty)
    }

    @ViewBuilder private var sidebarEmptyState: some View {
        if store.connected && filtered.isEmpty {
            if search.isEmpty && folderFilter == nil {
                ContentUnavailableView("还没有会话", systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text("点右上角的新建按钮开始。"))
            } else {
                ContentUnavailableView.search(text: search)
            }
        }
    }

    @ViewBuilder private var detailEmptyState: some View {
        if store.hosts.isEmpty {
            ContentUnavailableView {
                Label("还没有添加主机", systemImage: "desktopcomputer")
            } description: {
                Text("添加游戏本或 Mac 的 Tailscale 地址和访问令牌后，就能在这里给它上面的 Claude 发指令。")
            } actions: {
                Button("添加主机") { showSettings = true }.buttonStyle(.glassProminent)
            }
        } else {
            ContentUnavailableView {
                Label("没有打开的会话", systemImage: "bubble.left.and.text.bubble.right")
            } description: {
                Text("从左侧选择一个历史会话继续，或者新建一个。")
            } actions: {
                Button("新建会话") { store.newSession() }
                    .buttonStyle(.glassProminent)
                    .disabled(!store.connected)
            }
        }
    }
}
// MARK: - 侧栏：主机切换菜单、机器状态、会话行

/// 工具栏左侧：显示当前主机，点开可切换主机或进入设置。代替原来的分段控件（主机多了放不下）。
struct HostMenu: View {
    @EnvironmentObject var store: Store
    @Binding var showSettings: Bool

    var body: some View {
        Menu {
            Section("主机") {
                ForEach(store.hosts) { h in
                    Button { store.switchTo(h.id) } label: {
                        if h.id == store.activeHost?.id {
                            Label(h.name, systemImage: "checkmark")
                        } else {
                            Text(h.name)
                        }
                        Text(h.address)
                    }
                }
            }
            Button("设置…", systemImage: "gearshape") { showSettings = true }
        } label: {
            Label("主机", systemImage: store.connected ? "desktopcomputer" : "desktopcomputer.trianglebadge.exclamationmark")
        }
        .accessibilityLabel("主机：\(store.activeHost?.name ?? "未设置")")
    }
}

/// 侧栏顶部的机器状态。属于内容层，用普通列表行，不加玻璃。
struct MachineSummary: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: store.connected ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(store.connected ? Color.green : Color.red)
                    .accessibilityHidden(true)
                Text(store.connected ? (store.status.host.isEmpty ? "已连接" : store.status.host) : "未连接")
                    .font(.headline)
                    .lineLimit(1)
                if store.status.fake {
                    Text("假模式")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: .capsule)
                        .foregroundStyle(.orange)
                }
            }
            .accessibilityElement(children: .combine)
            if store.connected {
                if let g = store.status.gpu {
                    Label(g, systemImage: "memorychip").font(.subheadline).lineLimit(2)
                }
                HStack(spacing: 12) {
                    Label("\(Int(store.status.cpu))%", systemImage: "cpu").accessibilityLabel("CPU \(Int(store.status.cpu))%")
                    Label("\(Int(store.status.ram))%", systemImage: "square.stack.3d.up").accessibilityLabel("内存 \(Int(store.status.ram))%")
                    if let p = store.status.plugged {
                        // 不用电池图标：SF Symbols 只有几档固定电量，和实际百分比对不上
                        Text(p ? "插电" : "电池 \(store.status.battery ?? 0)%")
                            .foregroundStyle(p ? Color.secondary : Color.orange)
                            .accessibilityLabel(p ? "已插电" : "电池 \(store.status.battery ?? 0)%")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } else if !store.lastError.isEmpty {
                Text(store.lastError).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .padding(.vertical, 4)
    }
}

struct SessionRow: View {
    let s: Session

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if s.busy {
                    ProgressView().controlSize(.small).accessibilityLabel("运行中")
                }
                Text(s.title).font(.body).lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(s.folder).lineLimit(1).truncationMode(.middle)
                if let d = s.lastModified {
                    Text("·")
                    Text(d, format: .relative(presentation: .named))
                }
                if let c = s.cost, c > 0 {
                    Text("·")
                    Text(c, format: .currency(code: "USD").precision(.fractionLength(2...3)))
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
// MARK: - 运行状态（思考中 / 工具在跑 / 可能卡住）

/// 对话底部的一行状态：绿=正常，橙=好久没动静，红=疑似出问题。
/// 计时在本地每秒累加，daemon 只负责告诉我们"现在是什么阶段"。
struct ActivityBar: View {
    @EnvironmentObject var store: Store
    let sid: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 没收到 daemon 的状态时（刚发送 / 旧版 daemon），先显示一个通用的"处理中"
        let a = store.activity[sid]
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let extra = a.map { max(0, ctx.date.timeIntervalSince($0.received)) } ?? 0
            HStack(alignment: .top, spacing: 10) {
                icon(a?.level ?? "ok")
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(a?.label ?? "正在连接 Claude").font(.subheadline.weight(.medium))
                        if let a, a.phase != "approval" {
                            Text(clock(a.timer + extra)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if let a, !a.detail.isEmpty {
                        Text(a.detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(tint(a?.level ?? "ok").opacity(0.12), in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("activityBar")
        }
    }

    @ViewBuilder private func icon(_ level: String) -> some View {
        switch level {
        case "bad": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case "warn": Image(systemName: "hourglass").foregroundStyle(.orange)
        default: ProgressView().controlSize(.small)
        }
    }

    private func tint(_ level: String) -> Color {
        switch level { case "bad": .red; case "warn": .orange; default: .secondary }
    }

    private func clock(_ sec: Double) -> String {
        let s = Int(sec)
        return s < 60 ? "\(s) 秒" : "\(s / 60) 分 \(s % 60) 秒"
    }
}

// MARK: - 对话

struct ChatView: View {
    @EnvironmentObject var store: Store
    let sid: String
    @State private var draft = ""
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var attachments: [Attachment] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false

    private var session: Session? { store.sessions.first { $0.id == sid } }
    private var busy: Bool { session?.busy ?? false }
    // 状态条不单靠 busy：activity 消息到达也算（session_update 偶尔会慢一拍）
    private var showActivity: Bool { busy || store.activity[sid] != nil }
    private var uploading: Bool { attachments.contains { $0.uploading } }
    private var readyFiles: [String] { attachments.compactMap(\.path) }
    private var canSend: Bool {
        store.connected && !uploading &&
        (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !readyFiles.isEmpty)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(store.events[sid] ?? []) { e in EventRow(e: e) }
                    if let s = store.streaming[sid], !s.isEmpty {
                        Text(s).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    if showActivity { ActivityBar(sid: sid) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 820)          // 横屏 iPad 上把正文行宽控制在舒适范围
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.events[sid]?.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            .onChange(of: store.streaming[sid]) { _, _ in proxy.scrollTo("bottom") }
            .onChange(of: store.activity[sid]?.level) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
        }
        .overlay {
            if store.loadingHistory && (store.events[sid] ?? []).isEmpty {
                ProgressView("正在读取历史…")
            }
        }
        .safeAreaInset(edge: .bottom) {
            composer
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            for item in items { addPhoto(item) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { for u in urls { addFile(u) } }
        }
        #if DEBUG
        .task {
            // UI 测试用：-testSend "文本" 时自动发一条消息（模拟器里键盘焦点不稳定，绕开打字）
            if let t = UserDefaults.standard.string(forKey: "testSend"), !t.isEmpty, (store.events[sid] ?? []).isEmpty {
                try? await Task.sleep(nanoseconds: 500_000_000)
                store.sendText(t)
            }
        }
        .task {
            // UI 测试用：-testUpload 1 时自动附上一张内置图片，走真实上传流程
            if UserDefaults.standard.bool(forKey: "testUpload"), attachments.isEmpty,
               let img = UIImage(systemName: "photo")?.withTintColor(.orange),
               let data = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData(actions: { _ in
                   img.draw(in: CGRect(x: 0, y: 0, width: 64, height: 64)) }) as Data? {
                let a = Attachment(name: "test.png", isImage: true, thumbnail: UIImage(data: data))
                attachments.append(a)
                await upload(a.id, data: data, name: "test.png")
            }
        }
        #endif
        .navigationTitle(session?.title ?? "会话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { OptionsMenu() }
        }
    }

    /// 功能层：一个玻璃容器里放输入框和发送/停止按钮。
    /// 按 skill 的 Chat 示例用 safeAreaInset 而不是 safeAreaBar（后者 @FocusState 有已知问题）。
    private var composer: some View {
        VStack(spacing: 8) {
            if !attachments.isEmpty { attachmentStrip }
            composerBar
        }
    }

    /// 待发送附件：内容层，用实色小卡片，不用玻璃（玻璃上不叠玻璃）。
    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { a in
                    HStack(spacing: 8) {
                        if let img = a.thumbnail {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 36, height: 36).clipShape(.rect(cornerRadius: 8))
                        } else {
                            Image(systemName: a.isImage ? "photo" : "doc")
                                .frame(width: 36, height: 36)
                                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.name).font(.footnote).lineLimit(1).truncationMode(.middle)
                            if let e = a.error {
                                Text(e).font(.caption).foregroundStyle(.red).lineLimit(1)
                            } else if a.uploading {
                                Text("上传中…").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("已上传").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: 160, alignment: .leading)
                        if a.uploading {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                attachments.removeAll { $0.id == a.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除 \(a.name)")
                        }
                    }
                    .padding(6)
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
                }
            }
        }
    }

    private var composerBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(alignment: .bottom, spacing: 10) {
                Menu {
                    Button("照片", systemImage: "photo.on.rectangle") { showPhotos = true }
                    Button("文件", systemImage: "doc") { showFiles = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
                .disabled(!store.connected)
                .accessibilityLabel("添加附件")
                .accessibilityIdentifier("attachMenu")

                TextField("给 Claude 发消息", text: $draft, axis: .vertical)
                    .lineLimit(1...8)
                    .focused($focused)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(minHeight: 48)
                    .glassEffect(.regular, in: .rect(cornerRadius: 24))
                    .onSubmit(send)

                if busy {
                    Button(action: store.interrupt) {
                        Image(systemName: "stop.fill")
                            .font(.title3.weight(.semibold))
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .tint(.primary)
                    .accessibilityLabel("停止")
                    .keyboardShortcut(".", modifiers: .command)
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.title3.weight(.semibold))
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .disabled(!canSend)
                    .accessibilityLabel("发送")
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .animation(reduceMotion ? .smooth : .snappy, value: busy)
    }

    private func send() {
        guard canSend else { return }
        store.sendText(draft, files: readyFiles)
        draft = ""
        attachments.removeAll { $0.path != nil }
    }

    private func addPhoto(_ item: PhotosPickerItem) {
        let a = Attachment(name: "照片", isImage: true)
        attachments.append(a)
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                return update(a.id) { $0.error = "读取失败" }
            }
            // HEIC 等格式统一转 JPEG，Claude 一定能读
            let img = UIImage(data: data)
            let jpeg = img?.jpegData(compressionQuality: 0.9) ?? data
            let name = "photo-\(Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "")).jpg"
            update(a.id) { $0.name = name; $0.thumbnail = img?.preparingThumbnail(of: CGSize(width: 96, height: 96)) }
            await upload(a.id, data: jpeg, name: name)
        }
    }

    private func addFile(_ url: URL) {
        let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
        let a = Attachment(name: url.lastPathComponent, isImage: isImage)
        attachments.append(a)
        Task {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                return update(a.id) { $0.error = "读取失败" }
            }
            if isImage, let img = UIImage(data: data) {
                update(a.id) { $0.thumbnail = img.preparingThumbnail(of: CGSize(width: 96, height: 96)) }
            }
            await upload(a.id, data: data, name: url.lastPathComponent)
        }
    }

    private func upload(_ id: UUID, data: Data, name: String) async {
        do {
            let path = try await store.upload(data: data, filename: name)
            update(id) { $0.path = path }
        } catch {
            update(id) { $0.error = error.localizedDescription }
        }
    }

    private func update(_ id: UUID, _ change: (inout Attachment) -> Void) {
        if let i = attachments.firstIndex(where: { $0.id == id }) { change(&attachments[i]) }
    }
}

/// 模式 / 模型 / 思考强度。一个工具栏菜单，选中项打勾，带说明（参照 Claude Code 的样式）。
/// 用 Button 而不是 Picker：Picker 放在工具栏 Menu 里时 iPad 上点了不回写（实测）。
struct OptionsMenu: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Menu {
            Section("模式") {
                ForEach(store.modes) { m in
                    Button { store.setMode(m.id) } label: {
                        if m.id == store.currentMode { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                        if !m.desc.isEmpty { Text(m.desc) }
                    }
                    .accessibilityIdentifier("mode-\(m.id)")
                }
            }
            Section("模型") {
                ForEach(store.models, id: \.self) { m in
                    Button { store.setModel(m) } label: {
                        if m == store.currentModel { Label(m.capitalized, systemImage: "checkmark") } else { Text(m.capitalized) }
                    }
                    .accessibilityIdentifier("model-\(m)")
                }
            }
            Section("思考强度") {
                ForEach(store.efforts, id: \.self) { e in
                    Button { store.setEffort(e) } label: {
                        if e == store.currentEffort { Label(effortLabel(e), systemImage: "checkmark") } else { Text(effortLabel(e)) }
                    }
                    .accessibilityIdentifier("effort-\(e)")
                }
            }
        } label: {
            // 工具栏会把 Label 折成只剩图标，所以用 HStack 让当前模式和模型一直可见
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                Text("\(store.modeLabel(store.currentMode)) · \(store.currentModel.capitalized)")
            }
            .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("模式 \(store.modeLabel(store.currentMode))，模型 \(store.currentModel)")
        .accessibilityIdentifier("optionsMenu")
    }

    private func effortLabel(_ e: String) -> String {
        switch e {
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "很高"
        case "max": return "最高"
        default: return e
        }
    }
}
// MARK: - 消息与工具调用（内容层，实色填充）

struct EventRow: View {
    let e: Event
    @State private var expanded = false

    var body: some View {
        switch e.type {
        case "user":
            HStack {
                Spacer(minLength: 80)
                Text(e.text)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .foregroundStyle(.white)
                    .background(Color.accentColor, in: .rect(cornerRadius: 18))
                    .textSelection(.enabled)
            }
        case "assistant_text":
            Text(LocalizedStringKey(e.text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        case "thinking":
            DisclosureGroup(isExpanded: $expanded) {
                Text(e.text).font(.callout).foregroundStyle(.secondary).padding(.top, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("思考过程", systemImage: "brain").font(.subheadline).foregroundStyle(.secondary)
            }
        case "tool_use":
            ToolCard(title: e.tool, symbol: symbol(for: e.tool), detail: e.input, expanded: $expanded)
        case "tool_result":
            DisclosureGroup(isExpanded: $expanded) {
                Text(e.text).font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            } label: {
                Label(e.isError ? "结果出错" : "结果",
                      systemImage: e.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(e.isError ? Color.red : Color.secondary)
            }
            .padding(.horizontal, 12)
        case "result":
            HStack(spacing: 6) {
                Spacer()
                Image(systemName: e.isError ? "exclamationmark.triangle.fill" : "checkmark")
                Text(e.isError ? "这一轮出错了 \(e.text)" : "完成")
                if !e.isError, let c = e.cost {
                    Text(c, format: .currency(code: "USD").precision(.fractionLength(3...4)))
                }
            }
            .font(.footnote)
            .foregroundStyle(e.isError ? Color.red : Color.secondary)
        case "error":
            Label(e.text, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.red)
        default:
            Text(e.text).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func symbol(for tool: String) -> String {
        switch tool {
        case "Bash", "PowerShell": return "terminal"
        case "Read": return "doc.text"
        case "Write": return "square.and.pencil"
        case "Edit", "MultiEdit": return "pencil"
        case "Glob", "Grep": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent": return "person.2"
        default: return "wrench.and.screwdriver"
        }
    }
}

/// 工具调用卡片：内容层用系统次级背景实色，不用玻璃（HIG：玻璃只给浮动控件）。
struct ToolCard: View {
    let title: String
    let symbol: String
    let detail: String
    @Binding var expanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(detail).font(.callout.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        } label: {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .tint(.secondary)
        .padding(12)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 14))
    }
}

// MARK: - 审批

struct PermissionSheet: View {
    @EnvironmentObject var store: Store
    let req: PermissionReq

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label {
                        Text("Claude 想运行 \(req.tool)").font(.title3.weight(.semibold))
                    } icon: {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                    }
                    Text(req.input)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
                    if store.permissions.count > 1 {
                        Text("还有 \(store.permissions.count - 1) 个请求在等待")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .navigationTitle("需要你批准")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("拒绝") { store.answer(req, allow: false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("允许") { store.answer(req, allow: true) }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        // 不能滑走：滑走等于既没允许也没拒绝，Claude 会一直卡住
        .interactiveDismissDisabled()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var editing: HostConfig?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.hosts) { h in
                        Button {
                            store.switchTo(h.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(h.name).foregroundStyle(.primary)
                                    Text(h.address).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if h.id == store.activeHost?.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                                        .accessibilityLabel("当前主机")
                                }
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { delete(h) }
                            Button("编辑") { editing = h }.tint(.gray)
                        }
                        .contextMenu {
                            Button("编辑", systemImage: "pencil") { editing = h }
                            Button("删除", systemImage: "trash", role: .destructive) { delete(h) }
                        }
                    }
                    Button("添加主机", systemImage: "plus") {
                        editing = HostConfig(name: "", address: "", token: "")
                    }
                } header: {
                    Text("主机")
                } footer: {
                    Text("地址是那台机器的 Tailscale IP 加端口，例如 100.x.y.z:8765。令牌是它 daemon 的 CR_TOKEN。左滑可以编辑或删除。")
                }

                Section("连接") {
                    LabeledContent("状态", value: store.connected ? "已连接" : "未连接")
                    if store.connected {
                        Button("断开连接", role: .destructive) { store.disconnect() }
                    } else {
                        Button("重新连接") { store.connect() }.disabled(store.activeHost == nil)
                    }
                    if !store.lastError.isEmpty {
                        Text(store.lastError).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $editing) { h in HostEditor(host: h) }
        }
    }

    private func delete(_ h: HostConfig) {
        let wasActive = h.id == store.activeHostID
        store.hosts.removeAll { $0.id == h.id }
        if wasActive {
            store.disconnect()
            store.activeHostID = store.hosts.first?.id
            if store.activeHostID != nil { store.connect() }
        }
    }
}

struct HostEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var host: HostConfig

    private var isNew: Bool { !store.hosts.contains { $0.id == host.id } }
    private var valid: Bool { !host.name.isEmpty && !host.address.isEmpty && !host.token.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称", text: $host.name, prompt: Text("游戏本"))
                    TextField("地址", text: $host.address, prompt: Text("100.x.y.z:8765"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("访问令牌", text: $host.token, prompt: Text("daemon 的 CR_TOKEN"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("令牌在游戏本安装包的 token.txt 里，Mac 上在 ~/.claude-remote/token。")
                }
            }
            .navigationTitle(isNew ? "添加主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "添加" : "存储") { save() }.disabled(!valid)
                }
            }
        }
        .interactiveDismissDisabled(valid && isNew)
    }

    private func save() {
        let isActive = host.id == store.activeHost?.id
        if let i = store.hosts.firstIndex(where: { $0.id == host.id }) {
            store.hosts[i] = host
        } else {
            store.hosts.append(host)
        }
        if store.activeHostID == nil || isActive || isNew { store.switchTo(host.id) }
        dismiss()
    }
}
