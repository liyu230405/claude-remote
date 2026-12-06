import SwiftUI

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

struct RootView: View {
    @EnvironmentObject var store: Store
    @State private var showSettings = false
    @State private var search = ""
    @State private var folderFilter = "全部"

    private var folders: [String] {
        ["全部"] + Array(Set(store.sessions.map(\.folder))).sorted()
    }

    private var filtered: [Session] {
        store.sessions.filter { s in
            (folderFilter == "全部" || s.folder == folderFilter) &&
            (search.isEmpty || s.title.localizedCaseInsensitiveContains(search)
                || (s.cwd ?? "").localizedCaseInsensitiveContains(search))
        }
    }

    private var running: [Session] { filtered.filter { $0.live } }
    private var history: [Session] { filtered.filter { !$0.live } }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { store.selected }, set: { if let s = $0 { store.open(s) } })) {
                Section {
                    StatusCard()
                }
                if !running.isEmpty {
                    Section("本次打开的会话") {
                        ForEach(running) { s in SessionRow(s: s).tag(s.id) }
                    }
                }
                Section {
                    ForEach(history) { s in SessionRow(s: s).tag(s.id) }
                    if history.isEmpty {
                        Text(store.connected ? "没有历史会话" : "未连接").foregroundStyle(.secondary)
                    }
                } header: {
                    HStack {
                        Text("这台机器的历史会话（\(history.count)）")
                        Spacer()
                        Menu {
                            Picker("目录", selection: $folderFilter) {
                                ForEach(folders, id: \.self) { Text($0).tag($0) }
                            }
                        } label: {
                            Label(folderFilter, systemImage: "folder").labelStyle(.titleAndIcon).font(.caption)
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "搜索标题或目录")
            .refreshable { store.refreshSessions() }
            .navigationTitle("Claude Remote")
            .toolbar {
                ToolbarItem { Button { store.newSession() } label: { Image(systemName: "square.and.pencil") } }
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .onChange(of: store.activeHostID) { _, _ in folderFilter = "全部"; search = "" }
        } detail: {
            if let sid = store.selected {
                ChatView(sid: sid)
            } else {
                ContentUnavailableView("选一个会话，或点右上角新建", systemImage: "bubble.left.and.text.bubble.right")
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: Binding(get: { store.permissions.first }, set: { _ in })) { p in
            PermissionSheet(req: p)
        }
        .onAppear { if store.token.isEmpty { showSettings = true } }
    }
}

struct SessionRow: View {
    let s: Session

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if s.busy { ProgressView().controlSize(.mini) }
                Text(s.title).lineLimit(2)
            }
            HStack(spacing: 8) {
                Label(s.folder, systemImage: "folder").lineLimit(1)
                if let d = s.lastModified { Text(d, format: .relative(presentation: .named)) }
                if let c = s.cost, c > 0 { Text(String(format: "$%.3f", c)) }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct StatusCard: View {
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.hosts.count > 1 {
                Picker("主机", selection: Binding(get: { store.activeHost?.id }, set: { if let id = $0 { store.switchTo(id) } })) {
                    ForEach(store.hosts) { h in Text(h.name).tag(Optional(h.id)) }
                }
                .pickerStyle(.segmented)
                .padding(.bottom, 4)
            }
            HStack {
                Circle().fill(store.connected ? .green : .red).frame(width: 8, height: 8)
                Text(store.connected ? (store.status.host.isEmpty ? "已连接" : store.status.host) : "未连接")
                    .font(.headline)
                if store.status.fake { Text("假模式").font(.caption).foregroundStyle(.orange) }
            }
            if store.connected {
                if let g = store.status.gpu { Text(g).font(.caption) }
                HStack(spacing: 10) {
                    Text("CPU \(Int(store.status.cpu))%")
                    Text("内存 \(Int(store.status.ram))%")
                    if let p = store.status.plugged {
                        Text(p ? "插电" : "电池 \(store.status.battery ?? 0)%").foregroundStyle(p ? Color.secondary : Color.orange)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if !store.lastError.isEmpty {
                Text(store.lastError).font(.caption2).foregroundStyle(.red).lineLimit(3)
            }
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var store: Store
    let sid: String
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var busy: Bool { store.sessions.first { $0.id == sid }?.busy ?? false }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(store.events[sid] ?? []) { e in EventRow(e: e) }
                        if let s = store.streaming[sid], !s.isEmpty {
                            Text(s).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding()
                }
                .onChange(of: store.events[sid]?.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
                .onChange(of: store.streaming[sid]) { _, _ in proxy.scrollTo("bottom") }
            }
            Divider()
            HStack(alignment: .bottom) {
                TextField("告诉游戏本上的 Claude 做什么…", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                if busy {
                    Button(role: .destructive) { store.interrupt() } label: {
                        Image(systemName: "stop.circle.fill").font(.title)
                    }
                } else {
                    Button {
                        store.sendText(draft); draft = ""
                    } label: { Image(systemName: "arrow.up.circle.fill").font(.title) }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.connected)
                }
            }
            .padding()
        }
        .navigationTitle(store.sessions.first { $0.id == sid }?.title ?? "会话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItemGroup(placement: .topBarTrailing) { OptionsMenu() } }
        .overlay {
            if store.loadingHistory && (store.events[sid] ?? []).isEmpty { ProgressView("读取历史…") }
        }
    }
}

/// 模式 / 模型 / effort 三个菜单，样式参照 Claude Code：选中项打勾，带说明。
/// 用 Button 而不是 Picker：Picker 放在 toolbar 的 Menu 里时，在 iPad 上点了不回写（实测问题）。
struct OptionsMenu: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Menu {
            Section("Mode") {
                ForEach(store.modes) { m in
                    Button { store.setMode(m.id) } label: {
                        if m.id == store.currentMode { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                        Text(m.desc)
                    }
                    .accessibilityIdentifier("mode-\(m.id)")
                }
            }
        } label: {
            Label(store.modeLabel(store.currentMode), systemImage: "bolt.shield").labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("modeMenu")
        Menu {
            Section("Model") {
                ForEach(store.models, id: \.self) { m in
                    Button { store.setModel(m) } label: {
                        if m == store.currentModel { Label(m, systemImage: "checkmark") } else { Text(m) }
                    }
                    .accessibilityIdentifier("model-\(m)")
                }
            }
            Section("Effort") {
                ForEach(store.efforts, id: \.self) { e in
                    Button { store.setEffort(e) } label: {
                        if e == store.currentEffort { Label(e, systemImage: "checkmark") } else { Text(e) }
                    }
                    .accessibilityIdentifier("effort-\(e)")
                }
            }
        } label: {
            Label("\(store.currentModel) · \(store.currentEffort)", systemImage: "cpu").labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("modelMenu")
    }
}

struct EventRow: View {
    let e: Event
    @State private var expanded = false

    var body: some View {
        switch e.type {
        case "user":
            HStack {
                Spacer(minLength: 60)
                Text(e.text).padding(10).background(Color.accentColor.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 12)).textSelection(.enabled)
            }
        case "assistant_text":
            Text(LocalizedStringKey(e.text)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        case "thinking":
            DisclosureGroup("思考") { Text(e.text).font(.caption).foregroundStyle(.secondary) }
                .font(.caption)
        case "tool_use":
            DisclosureGroup(isExpanded: $expanded) {
                Text(e.input).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(e.tool, systemImage: "wrench.and.screwdriver").font(.callout.weight(.medium))
            }
            .padding(8).background(Color.secondary.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8))
        case "tool_result":
            DisclosureGroup {
                Text(e.text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(e.isError ? "结果（出错）" : "结果", systemImage: e.isError ? "xmark.octagon" : "checkmark.circle")
                    .font(.caption).foregroundStyle(e.isError ? .red : .secondary)
            }
            .padding(.horizontal, 8)
        case "result":
            HStack {
                Spacer()
                Text(e.isError ? "回合出错 \(e.text)" : "完成" + (e.cost.map { String(format: " · $%.4f", $0) } ?? ""))
                    .font(.caption2).foregroundStyle(e.isError ? .red : .secondary)
            }
        case "error":
            Text("错误：\(e.text)").font(.caption).foregroundStyle(.red)
        default:
            Text(e.text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PermissionSheet: View {
    @EnvironmentObject var store: Store
    let req: PermissionReq

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Claude 想运行 **\(req.tool)**")
                        .font(.title3)
                    Text(req.input).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .padding().frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.1)).clipShape(RoundedRectangle(cornerRadius: 8))
                    if store.permissions.count > 1 {
                        Text("还有 \(store.permissions.count - 1) 个请求在等待").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding()
            }
            .navigationTitle("需要批准").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("拒绝", role: .destructive) { store.answer(req, allow: false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("允许") { store.answer(req, allow: true) }
                }
            }
        }
        .interactiveDismissDisabled()
        .presentationDetents([.medium, .large])
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var editing: HostConfig?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.hosts) { h in
                        HStack {
                            Image(systemName: h.id == store.activeHost?.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(h.id == store.activeHost?.id ? Color.accentColor : .secondary)
                            VStack(alignment: .leading) {
                                Text(h.name)
                                Text(h.address).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("编辑") { editing = h }.buttonStyle(.borderless)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { store.switchTo(h.id); dismiss() }
                    }
                    .onDelete { idx in
                        let removed = idx.map { store.hosts[$0].id }
                        store.hosts.remove(atOffsets: idx)
                        if let a = store.activeHostID, removed.contains(a) {
                            store.disconnect(); store.activeHostID = store.hosts.first?.id
                        }
                    }
                    Button { editing = HostConfig(name: "", address: "", token: "") } label: {
                        Label("添加主机", systemImage: "plus")
                    }
                } header: {
                    Text("主机（点一下切换）")
                } footer: {
                    Text("地址填 Tailscale IP:端口，例如 100.x.y.z:8765；令牌是那台机器 daemon 的 CR_TOKEN。")
                }
                Section {
                    if store.connected {
                        Button("断开", role: .destructive) { store.disconnect() }
                    } else {
                        Button("重新连接") { store.connect(); dismiss() }.disabled(store.activeHost == nil)
                    }
                }
                if !store.lastError.isEmpty { Section { Text(store.lastError).foregroundStyle(.red) } }
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .sheet(item: $editing) { h in HostEditor(host: h) }
        }
    }
}

struct HostEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var host: HostConfig

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称（如 游戏本 / Mac）", text: $host.name)
                TextField("100.x.x.x:8765", text: $host.address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                SecureField("访问令牌", text: $host.token)
            }
            .navigationTitle(store.hosts.contains { $0.id == host.id } ? "编辑主机" : "添加主机")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let isActive = host.id == store.activeHost?.id
                        if let i = store.hosts.firstIndex(where: { $0.id == host.id }) {
                            store.hosts[i] = host
                        } else {
                            store.hosts.append(host)
                        }
                        if store.activeHostID == nil || isActive { store.switchTo(host.id) }
                        dismiss()
                    }
                    .disabled(host.name.isEmpty || host.address.isEmpty || host.token.isEmpty)
                }
            }
        }
    }
}
