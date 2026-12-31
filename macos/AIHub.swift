import SwiftUI
import AppKit
import Foundation

struct AgentRow: Codable, Identifiable {
    let id: String
    let name: String
    let installed: Bool
    let path: String?
    let supported_live: Bool
    let enabled: Bool
}
struct Config: Codable {
    let repo: String
    let enabled: [String]
    let snapshot: String?
    let synced_at: String?
}
struct RuleFile: Codable, Identifiable { let path: String; let sha256: String; var id: String { path } }
struct Snapshot: Codable {
    let version: String; let repo: String; let demo: Bool; let files: [RuleFile]; let synced_at: String
}
struct Job: Codable, Identifiable {
    let id: String; let key: String; let agent: String; let mode: String; let title: String
    let state: String; let version: Int; let rules_version: String; let created_at: String
    let native_session: String?; let note: String?
}
struct Dependency: Codable { let installed: Bool; let status: String }
struct HubState: Codable {
    let config: Config; let agents: [AgentRow]; let snapshot: Snapshot?; let tasks: [Job]
    let bitwarden: Dependency; let concord: Dependency
}
struct Response: Codable { let ok: Bool; let data: HubState?; let error: String? }
struct Basic: Codable { let ok: Bool; let error: String? }

enum CoreError: LocalizedError {
    case missing, failed(String)
    var errorDescription: String? {
        switch self { case .missing: return "找不到 App 內附核心或 Python 3。請重新執行安裝腳本。"
        case .failed(let text): return text }
    }
}
func runCore(_ arguments: [String]) throws -> Data {
    let p = Process(), output = Pipe(), errors = Pipe()
    if let core = Bundle.main.resourceURL?.appendingPathComponent("hub-core/hub-core"),
       FileManager.default.isExecutableFile(atPath: core.path) {
        p.executableURL = core
        p.arguments = arguments
    } else {
        guard let file = Bundle.main.url(forResource: "hub", withExtension: "py"),
              let interpreter = Bundle.main.object(forInfoDictionaryKey: "AIHubPython") as? String,
              FileManager.default.isExecutableFile(atPath: interpreter) else { throw CoreError.missing }
        p.executableURL = URL(fileURLWithPath: interpreter)
        p.arguments = [file.path] + arguments
    }
    p.standardOutput = output
    p.standardError = errors
    p.environment = ProcessInfo.processInfo.environment.merging(["PYTHONUNBUFFERED": "1"]) { _, new in new }
    try p.run()
    // Drain stderr independently; never surface raw provider output, which may contain credentials.
    errors.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    errors.fileHandleForReading.readabilityHandler = nil
    guard !data.isEmpty else { throw CoreError.failed("核心未回傳結果。") }
    return data
}

@MainActor final class HubModel: ObservableObject {
    @Published var state: HubState?
    @Published var busy = false
    @Published var error: String?
    @Published var repo = ""
    @Published var selectedAgent = "claude"
    @Published var title = ""
    @Published var target = "codex"
    func refresh() { perform(["state"], refreshOnly: true) }
    func perform(_ args: [String], refreshOnly: Bool = false) {
        guard !busy else { return }
        busy = true; error = nil
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { () -> HubState in
                    let raw = try runCore(args)
                    if refreshOnly {
                        let reply = try JSONDecoder().decode(Response.self, from: raw)
                        guard reply.ok, let data = reply.data else { throw CoreError.failed(reply.error ?? "無法讀取狀態") }
                        return data
                    }
                    let first = try JSONDecoder().decode(Basic.self, from: raw)
                    guard first.ok else { throw CoreError.failed(first.error ?? "操作未成功") }
                    let next = try JSONDecoder().decode(Response.self, from: runCore(["state"]))
                    guard next.ok, let data = next.data else { throw CoreError.failed(next.error ?? "無法讀取狀態") }
                    return data
                }.value
                state = result
                repo = result.config.repo
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
    func copyLogin() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("gh auth login --hostname github.com --web", forType: .string)
    }
}

enum Page: String, CaseIterable, Identifiable {
    case agents = "Agent", rules = "規範與工具", work = "任務"
    var id: String { rawValue }
    var symbol: String {
        switch self { case .agents: return "cpu"; case .rules: return "doc.text"; case .work: return "checklist" }
    }
}
struct StatusPill: View {
    var text: String; var tint: Color = .secondary
    var body: some View {
        Label(text, systemImage: "circle.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(tint.opacity(0.10), in: Capsule())
    }
}
struct Panel<Content: View>: View {
    let name: String; let subtitle: String?
    let content: Content
    init(_ name: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.name = name; self.subtitle = subtitle; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(name).font(.headline)
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
            content
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))
    }
}

struct ContentView: View {
    @StateObject var hub = HubModel()
    @State private var selection: Page? = .agents
    private var page: Page { selection ?? .agents }
    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("工作台") {
                    ForEach(Page.allCases) { p in Label(p.rawValue, systemImage: p.symbol).tag(p) }
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
                .safeAreaInset(edge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("本機測試版", systemImage: "macmini").font(.caption.weight(.medium))
                        Text("AI Hub 0.1 · 原廠帳號未接入").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(page.rawValue).font(.largeTitle.bold())
                            Text(page == .agents ? "發現本機代理，明確管理啟用權限。" : page == .rules ? "一個版本，所有 Agent 共用。" : "以合成資料驗證交接，不啟動真實模型。")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(text: "安全測試", tint: .orange)
                    }
                    if let error = hub.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                    }
                    switch page {
                    case .agents: agentContent
                    case .rules: rulesContent
                    case .work: taskContent
                    }
                }.padding(24).frame(maxWidth: 930).frame(maxWidth: .infinity)
            }.background(Color(nsColor: .windowBackgroundColor))
        }.frame(minWidth: 790, minHeight: 560)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { hub.refresh() } label: { Label("重新整理", systemImage: "arrow.clockwise") }.disabled(hub.busy)
                }
                ToolbarItem(placement: .automatic) { if hub.busy { ProgressView().controlSize(.small) } }
            }.task { hub.refresh() }
    }
    var agentContent: some View {
        VStack(spacing: 14) {
            Panel("本機 Agent", subtitle: "僅偵測執行檔；偵測到不代表已登入或確認訂閱。") {
                if let data = hub.state {
                    ForEach(data.agents) { row in
                        HStack(spacing: 12) {
                            Image(systemName: row.id == "claude" ? "sparkle" : row.id == "codex" ? "terminal" : "cpu")
                                .font(.title3).frame(width: 30).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.name).font(.body.weight(.semibold))
                                Text(row.installed ? "已找到執行檔" : "未找到 · 可進行合成測試")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            StatusPill(text: row.installed ? "已偵測" : "未安裝", tint: row.installed ? .green : .secondary)
                            Toggle("啟用", isOn: Binding(get: { row.enabled }, set: { v in hub.perform(["enable", row.id, v ? "yes" : "no"]) }))
                                .labelsHidden().toggleStyle(.switch).disabled(hub.busy)
                                .accessibilityLabel("啟用 \(row.name)")
                        }
                        if row.id != data.agents.last?.id { Divider() }
                    }
                } else { Text("讀取本機狀態…").foregroundStyle(.secondary) }
            }
            Panel("連接與憑證") {
                HStack { Label("GitHub CLI", systemImage: "arrow.up.right.square"); Spacer()
                    Button("複製原廠登入指令") { hub.copyLogin() }
                }
                Text("在 Terminal 執行指令，透過 GitHub 官方流程登入。App 不收集密碼。").foregroundStyle(.secondary).font(.caption)
                Divider()
                HStack { Label("Bitwarden Secrets Manager", systemImage: "lock.shield"); Spacer()
                    StatusPill(text: hub.state?.bitwarden.installed == true ? "已偵測 · 未授權" : "尚未接入")
                }
                Divider()
                HStack { Label("Concord MCP", systemImage: "arrow.triangle.branch"); Spacer()
                    StatusPill(text: hub.state?.concord.installed == true ? "已偵測 · 待驗證" : "尚未接入")
                }
            }
        }
    }
    var rulesContent: some View {
        VStack(spacing: 14) {
            Panel("GitHub 唯一正本", subtitle: "同步只讀取指定版本的規則與 Skill.md，不修改倉庫，不執行來源腳本。") {
                TextField("owner/repository", text: $hub.repo).textFieldStyle(.roundedBorder)
                HStack {
                    Button("同步 GitHub") { hub.perform(["sync","--repo",hub.repo]) }.buttonStyle(.borderedProminent)
                    Button("載入合成資料") { hub.perform(["sync","--demo","--version","1"]) }
                    Button("模擬規則更新") { hub.perform(["sync","--demo","--version","2"]) }
                }.disabled(hub.busy)
                if let snapshot = hub.state?.snapshot {
                    Divider()
                    HStack { Text("版本").foregroundStyle(.secondary); Spacer(); Text(snapshot.version.prefix(12)).font(.system(.body,design:.monospaced)).textSelection(.enabled) }
                    HStack { Text("來源").foregroundStyle(.secondary); Spacer(); Text(snapshot.repo); StatusPill(text: snapshot.demo ? "合成" : "GitHub", tint: snapshot.demo ? .orange : .green) }
                    HStack { Text("已驗證檔案").foregroundStyle(.secondary); Spacer(); Text("\(snapshot.files.count)") }
                }
            }
            Panel("規範版本與 Skills", subtitle: "核心核對完整性；正式的各 Agent 原生設定、MCP 與 Bitwarden 接入須在 Mac 驗收。") {
                if let snapshot = hub.state?.snapshot {
                    ForEach(Array(snapshot.files.prefix(30))) { file in
                        HStack {
                            Image(systemName: file.path.hasSuffix("SKILL.md") ? "puzzlepiece" : "doc.text").foregroundStyle(.secondary)
                            Text(file.path).font(.callout).lineLimit(1).truncationMode(.middle)
                            Spacer(); Text(file.sha256.prefix(8)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                    if snapshot.files.count > 30 { Text("只顯示前 30 筆；快照保留所有核准檔案。").font(.caption).foregroundStyle(.secondary) }
                } else { Text("尚無已同步版本。").foregroundStyle(.secondary) }
            }
        }
    }
    var taskContent: some View {
        VStack(spacing: 14) {
            Panel("啟動合成任務", subtitle: "這是無網路派工、無訂閱費的本地交接驗證。正式本機與雲端 Agent 啟動尚未開放。") {
                Picker("Agent",selection: $hub.selectedAgent) {
                    ForEach(hub.state?.agents.filter(\.enabled) ?? []) { row in Text(row.name).tag(row.id) }
                }
                TextField("測試任務名稱", text: $hub.title)
                Button("建立測試任務") {
                    let agent = hub.selectedAgent
                    hub.perform(["task",agent,hub.title])
                }.buttonStyle(.borderedProminent)
                    .disabled(hub.busy || hub.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hub.state?.snapshot?.demo != true || !(hub.state?.config.enabled.contains(hub.selectedAgent) ?? false))
            }
            Panel("任務與交接", subtitle: "每筆任務固定規則版本；執行中不能交接，需先停止。") {
                if hub.state?.tasks.isEmpty ?? true { Text("尚無任務。").foregroundStyle(.secondary) }
                ForEach(hub.state?.tasks ?? []) { job in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(job.title).font(.headline)
                            Spacer(); StatusPill(text: displayState(job.state), tint: job.state=="running" ? .blue : job.state=="completed" ? .green : .secondary)
                        }
                        Text("\(job.agent)  ·  規則 \(job.rules_version.prefix(10))  ·  版本 \(job.version)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        HStack {
                            if job.state == "ready" { Button("開始模擬") { transition(job,"start") } }
                            if job.state == "running" { Button("完成") { transition(job,"finish") }; Button("停止") { transition(job,"stop") } }
                            if job.state == "stopped" {
                                Picker("交接給",selection: $hub.target) { ForEach(hub.state?.agents.filter(\.enabled) ?? []) { row in Text(row.name).tag(row.id) } }.frame(maxWidth: 220)
                                Button("確認交接") { hub.perform(["transition",job.id,"handoff",String(job.version),"--agent",hub.target]) }.disabled(!(hub.state?.config.enabled.contains(hub.target) ?? false))
                            }
                        }.disabled(hub.busy)
                    }.padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }
    func displayState(_ text: String) -> String {
        ["ready":"待啟動","running":"模擬中","stopped":"已停止","completed":"已完成"][text] ?? text
    }
    func transition(_ job: Job,_ action: String) { hub.perform(["transition",job.id,action,String(job.version)]) }
}
@main struct AIHubApp: App {
    var body: some Scene {
        WindowGroup("AI Hub") { ContentView() }.defaultSize(width: 980,height: 690)
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}
