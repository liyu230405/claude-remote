import Foundation
import SwiftUI

struct Session: Identifiable, Hashable {
    var id: String
    var title: String
    var busy: Bool
    var live: Bool
    var cost: Double?
    var cwd: String?
    var mode: String?
    var model: String?
    var effort: String?
    var lastModified: Date?

    /// 目录名最后一段，用于在列表里分组/提示
    var folder: String {
        guard let c = cwd, !c.isEmpty else { return "（未知目录）" }
        return (c as NSString).lastPathComponent
    }
}

struct ModeOption: Identifiable, Hashable {
    var id: String
    var label: String
    var desc: String = ""
}

struct Event: Identifiable {
    let id = UUID()
    var type: String
    var text: String = ""
    var tool: String = ""
    var input: String = ""
    var toolId: String = ""
    var isError: Bool = false
    var cost: Double?
}

/// daemon 每 1.5 秒推一次：Claude 现在在干什么、有没有可能卡住。
struct Activity: Equatable {
    var phase: String          // thinking / writing / tool / approval / retry / dead ...
    var level: String          // ok / warn / bad
    var label: String
    var detail: String
    var timer: Double          // 当前阶段已持续秒数（工具阶段是工具已运行时间）
    var idle: Double           // 距离上次有输出多久
    var elapsed: Double        // 本轮已用时
    var received = Date()      // 收到的时刻，用来在两次推送之间本地累加计时
}

struct PermissionReq: Identifiable {
    var id: String
    var sid: String
    var tool: String
    var input: String
}

struct MachineStatus {
    var host = ""
    var cpu = 0.0
    var ram = 0.0
    var plugged: Bool?
    var battery: Int?
    var gpu: String?
    var fake = false
}

struct HostConfig: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var address: String
    var token: String
}

@MainActor
final class Store: ObservableObject {
    @Published var hosts: [HostConfig] = [] { didSet { saveHosts() } }
    @Published var activeHostID: UUID? { didSet { UserDefaults.standard.set(activeHostID?.uuidString, forKey: "activeHost") } }

    // 注意：UUID 用 uuidString（大写）比较；activeHostID 为空时才回退到第一台
    var activeHost: HostConfig? {
        if let a = activeHostID, let h = hosts.first(where: { $0.id == a }) { return h }
        return hosts.first
    }
    var host: String { activeHost?.address ?? "" }
    var token: String { activeHost?.token ?? "" }

    init() {
        let d = UserDefaults.standard
        if let t = ProcessInfo.processInfo.environment["CR_TEST_HOST"], case let parts = t.split(separator: "|"), parts.count == 2 {
            hosts = [HostConfig(name: "测试", address: String(parts[0]), token: String(parts[1]))]
            activeHostID = hosts.first?.id
            return
        }
        // 迁移旧版单主机设置
        if let data = d.data(forKey: "hosts"), let h = try? JSONDecoder().decode([HostConfig].self, from: data) {
            hosts = h
        } else if let a = d.string(forKey: "host"), let t = d.string(forKey: "token"), !t.isEmpty {
            hosts = [HostConfig(name: a.contains("100.") ? "Mac" : "游戏本", address: a, token: t)]
        }
        // 恢复当前主机选择
        if let s = d.string(forKey: "activeHost"), let u = UUID(uuidString: s), hosts.contains(where: { $0.id == u }) {
            activeHostID = u
        } else {
            activeHostID = hosts.first?.id
        }
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) { UserDefaults.standard.set(data, forKey: "hosts") }
    }

    /// 切换到另一台主机：清空当前视图，断开旧连接，连新的。
    func switchTo(_ id: UUID) {
        guard id != activeHostID || !connected else { return }
        disconnect()
        activeHostID = id
        sessions = []; events = [:]; streaming = [:]; activity = [:]; permissions = []
        status = MachineStatus(); selected = nil; lastError = ""
        connect()
    }

    @Published var connected = false
    @Published var lastError = ""
    @Published var sessions: [Session] = []
    @Published var events: [String: [Event]] = [:]
    @Published var streaming: [String: String] = [:]
    @Published var activity: [String: Activity] = [:]
    @Published var permissions: [PermissionReq] = []
    @Published var status = MachineStatus()
    @Published var selected: String?
    @Published var modes: [ModeOption] = []
    @Published var models: [String] = []
    @Published var defaultMode = "auto"
    @Published var defaultModel = "sonnet"
    @Published var efforts: [String] = []
    @Published var defaultEffort = "high"
    @Published var loadingHistory = false

    var current: Session? { sessions.first { $0.id == selected } }

    private var task: URLSessionWebSocketTask?
    private var reconnectWork: Task<Void, Never>?
    private var wantConnected = false

    func connect() {
        guard activeHost != nil else { lastError = "先在设置里添加一台主机"; return }
        wantConnected = true
        reconnectWork?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        let q = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let url = URL(string: "ws://\(host)/ws?token=\(q)") else {
            lastError = "地址格式不对"; return
        }
        let t = URLSession.shared.webSocketTask(with: url)
        task = t
        t.resume()
        receive(t)
        send(["type": "ping"])
    }

    func disconnect() {
        wantConnected = false
        reconnectWork?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connected = false
    }

    private func scheduleReconnect() {
        guard wantConnected else { return }
        reconnectWork?.cancel()
        reconnectWork = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run { self?.connect() }
        }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, t === self.task else { return }
                switch result {
                case .failure(let e):
                    self.connected = false
                    self.activity = [:]
                    self.lastError = "连接断开：\(e.localizedDescription)"
                    self.scheduleReconnect()
                case .success(let msg):
                    self.connected = true
                    self.lastError = ""
                    if case .string(let s) = msg,
                       let d = s.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        self.handle(obj)
                    }
                    self.receive(t)
                }
            }
        }
    }

    func send(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        task?.send(.string(s)) { _ in }
    }
    // MARK: - 用户操作

    func newSession() {
        send(["type": "new_session", "mode": defaultMode, "model": defaultModel, "effort": defaultEffort])
    }

    func refreshSessions() { send(["type": "list_sessions"]) }

    func open(_ sid: String) {
        selected = sid
        if events[sid] == nil { loadingHistory = true }
        send(["type": "open", "sid": sid])
    }

    func setMode(_ mode: String) {
        guard let sid = selected else { return }
        send(["type": "set_options", "sid": sid, "mode": mode])
    }

    func setModel(_ model: String) {
        guard let sid = selected else { return }
        send(["type": "set_options", "sid": sid, "model": model])
    }

    func setEffort(_ effort: String) {
        guard let sid = selected else { return }
        send(["type": "set_options", "sid": sid, "effort": effort])
    }

    /// 历史会话还没加载进 daemon 时没有 mode/model/effort，用默认值显示
    var currentMode: String { current?.mode ?? defaultMode }
    var currentModel: String { current?.model ?? defaultModel }
    var currentEffort: String { current?.effort ?? defaultEffort }

    func modeLabel(_ id: String?) -> String {
        modes.first { $0.id == id }?.label ?? (id ?? "")
    }

    func sendText(_ text: String, files: [String] = []) {
        guard let sid = selected,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty else { return }
        send(["type": "send", "sid": sid, "text": text, "files": files])
    }

    /// 上传一个文件到当前主机，返回它在会话工作目录里的相对路径（uploads/xxx）。
    func upload(data: Data, filename: String) async throws -> String {
        guard let h = activeHost else { throw UploadError.message("没有选中主机") }
        var comps = URLComponents(string: "http://\(h.address)/upload")
        if let sid = selected { comps?.queryItems = [URLQueryItem(name: "sid", value: sid)] }
        guard let url = comps?.url else { throw UploadError.message("地址格式不对") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(h.token, forHTTPHeaderField: "X-Token")
        req.setValue(filename.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file",
                     forHTTPHeaderField: "X-Filename")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        let (body, resp) = try await URLSession.shared.upload(for: req, from: data)
        guard let http = resp as? HTTPURLResponse else { throw UploadError.message("没有响应") }
        guard http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let path = obj["path"] as? String else {
            let detail = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["detail"] as? String
            throw UploadError.message(detail ?? "上传失败（HTTP \(http.statusCode)）")
        }
        return path
    }

    func answer(_ p: PermissionReq, allow: Bool) {
        send(["type": "permission", "id": p.id, "allow": allow])
        permissions.removeAll { $0.id == p.id }
    }

    func interrupt() {
        if let sid = selected { send(["type": "interrupt", "sid": sid]) }
    }

    // MARK: - 服务端消息

    private func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let v, let d = try? JSONSerialization.data(withJSONObject: v), let s = String(data: d, encoding: .utf8) { return s }
        return ""
    }

    private func toSession(_ o: [String: Any]) -> Session? {
        guard let sid = o["sid"] as? String else { return nil }
        var date: Date?
        if let ms = o["last_modified"] as? Double { date = Date(timeIntervalSince1970: ms / 1000) }
        return Session(id: sid, title: (o["title"] as? String) ?? "会话", busy: (o["busy"] as? Bool) ?? false,
                       live: (o["live"] as? Bool) ?? false, cost: o["cost"] as? Double,
                       cwd: o["cwd"] as? String, mode: o["mode"] as? String, model: o["model"] as? String,
                       effort: o["effort"] as? String,
                       lastModified: date)
    }

    private func toEvent(_ o: [String: Any]) -> Event {
        Event(type: (o["type"] as? String) ?? "", text: str(o["text"]), tool: str(o["tool"]),
              input: str(o["input"]), toolId: str(o["id"]), isError: (o["error"] as? Bool) ?? false,
              cost: o["cost"] as? Double)
    }

    private func upsert(_ s: Session) {
        if let i = sessions.firstIndex(where: { $0.id == s.id }) {
            sessions[i] = s
        } else {
            sessions.insert(s, at: 0)
        }
    }

    private func addPermission(_ o: [String: Any]) {
        guard let id = o["id"] as? String, !permissions.contains(where: { $0.id == id }) else { return }
        permissions.append(PermissionReq(id: id, sid: str(o["sid"]), tool: str(o["tool"]), input: str(o["input"])))
    }

    private func handle(_ o: [String: Any]) {
        let type = (o["type"] as? String) ?? ""
        let sid = o["sid"] as? String
        switch type {
        case "hello":
            sessions = ((o["sessions"] as? [[String: Any]]) ?? []).compactMap(toSession)
            #if DEBUG
            // 模拟器截图测试用：启动参数 -autoOpen <sid> 直接打开会话
            if selected == nil, let s = UserDefaults.standard.string(forKey: "autoOpen") { selected = s }
            #endif
            modes = ((o["modes"] as? [[String: Any]]) ?? []).compactMap {
                guard let id = $0["id"] as? String else { return nil }
                return ModeOption(id: id, label: ($0["label"] as? String) ?? id, desc: ($0["desc"] as? String) ?? "")
            }
            models = (o["models"] as? [String]) ?? []
            defaultMode = (o["default_mode"] as? String) ?? "auto"
            defaultModel = (o["default_model"] as? String) ?? models.first ?? "sonnet"
            efforts = (o["efforts"] as? [String]) ?? []
            defaultEffort = (o["default_effort"] as? String) ?? "high"
            permissions = []
            ((o["pending"] as? [[String: Any]]) ?? []).forEach(addPermission)
            if let s = selected { open(s) }
        case "sessions":
            sessions = ((o["sessions"] as? [[String: Any]]) ?? []).compactMap(toSession)
        case "session_update":
            if let s = toSession(o) {
                upsert(s)
                // 续聊历史会话后，daemon 用 sdk_id 作为新会话的身份时，把选中项跟过去
                if let old = o["sdk_id"] as? String, selected == old, s.id != old { selected = s.id }
            }
        case "session_created":
            if let sid { open(sid) }
        case "history":
            if let sid {
                events[sid] = ((o["events"] as? [[String: Any]]) ?? []).map(toEvent)
                streaming[sid] = nil
            }
            loadingHistory = false
        case "status":
            var g: String?
            if let gpu = o["gpu"] as? [String: Any] {
                g = "\(str(gpu["name"])) · \(gpu["util"] ?? 0)% · \(gpu["mem_used"] ?? 0)/\(gpu["mem_total"] ?? 0) MiB · \(gpu["temp"] ?? 0)°C"
            }
            status = MachineStatus(host: str(o["host"]), cpu: (o["cpu"] as? Double) ?? 0, ram: (o["ram"] as? Double) ?? 0,
                                   plugged: o["plugged"] as? Bool, battery: o["battery"] as? Int, gpu: g,
                                   fake: (o["fake"] as? Bool) ?? false)
        case "text_delta":
            if let sid { streaming[sid, default: ""] += str(o["text"]) }
        case "activity":
            guard let sid else { return }
            if (o["phase"] as? String) == "idle" || o["label"] == nil {
                activity[sid] = nil
            } else {
                activity[sid] = Activity(phase: str(o["phase"]), level: str(o["level"]), label: str(o["label"]),
                                         detail: str(o["detail"]), timer: (o["timer"] as? Double) ?? 0,
                                         idle: (o["idle"] as? Double) ?? 0, elapsed: (o["elapsed"] as? Double) ?? 0)
            }
        case "permission_request":
            addPermission(o)
        case "permission_resolved":
            permissions.removeAll { $0.id == str(o["id"]) }
        case "pong":
            break
        default:
            guard let sid else {
                if type == "notice" { lastError = str(o["text"]) }
                return
            }
            if type == "assistant_text" || type == "turn_end" { streaming[sid] = nil }
            if type == "turn_end" {
                activity[sid] = nil
            }
            if type != "turn_end" { events[sid, default: []].append(toEvent(o)) }
        }
    }
}

enum UploadError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// 输入框里待发送的附件。上传完成后才有 path。
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var isImage: Bool
    var thumbnail: UIImage?
    var path: String?
    var error: String?
    var uploading: Bool { path == nil && error == nil }
}
