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

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { store.selected }, set: { if let s = $0 { store.open(s) } })) {
                Section {
                    StatusCard()
                }
                Section("会话") {
                    ForEach(store.sessions) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                if s.busy { ProgressView().controlSize(.mini) }
                                Text(s.title).lineLimit(1)
                            }
                            if let c = s.cost, c > 0 {
                                Text(String(format: "$%.3f", c)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .tag(s.id)
                    }
                }
            }
            .navigationTitle("Claude Remote")
            .toolbar {
                ToolbarItem { Button { store.newSession() } label: { Image(systemName: "square.and.pencil") } }
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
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

struct StatusCard: View {
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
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

    var body: some View {
        NavigationStack {
            Form {
                Section("游戏本地址（Tailscale IP:端口）") {
                    TextField("100.x.x.x:8765", text: $store.host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                }
                Section("访问令牌（daemon 的 CR_TOKEN）") {
                    SecureField("令牌", text: $store.token)
                }
                Section {
                    Button("连接") { store.connect(); dismiss() }
                        .disabled(store.token.isEmpty || store.host.isEmpty)
                    if store.connected { Button("断开", role: .destructive) { store.disconnect() } }
                }
                if !store.lastError.isEmpty { Section { Text(store.lastError).foregroundStyle(.red) } }
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
