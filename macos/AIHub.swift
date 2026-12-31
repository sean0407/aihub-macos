import SwiftUI
import AppKit
import Foundation
import Security

struct AgentRow: Codable, Identifiable { let id: String; let name: String; let installed: Bool; let path: String?; let supported_live: Bool; let enabled: Bool }
struct Config: Codable { let repo: String; let enabled: [String]; let snapshot: String?; let demo_snapshot: String?; let synced_at: String? }
struct RuleFile: Codable, Identifiable { let path: String; let sha256: String; var id: String { path } }
struct SkippedRule: Codable,Identifiable {let path:String;let reason:String;var id:String{path}}
struct Snapshot: Codable { let version: String; let repo: String; let demo: Bool; let files: [RuleFile]; let synced_at: String; let skipped:[SkippedRule]? }
struct Job: Codable, Identifiable { let id: String; let key: String; let agent: String; let mode: String; let title: String; let state: String; let version: Int; let rules_version: String; let created_at: String; let native_session: String?; let note: String? }
struct Dependency: Codable { let installed: Bool; let path: String?; let status: String? }
struct GitHubStatus: Codable { let installed: Bool; let status: String; let account: String?; let path: String? }
struct RepoChoice: Codable, Identifiable { let name: String; let visibility: String; var id: String { name } }
struct HubState: Codable { let config: Config; let agents: [AgentRow]; let snapshot: Snapshot?; let tasks: [Job]; let github: Dependency; let bitwarden: Dependency; let concord: Dependency; let npm_path: String?; let brew_path: String? }
struct Response<T: Decodable>: Decodable { let ok: Bool; let data: T?; let error: String? }
struct Basic: Codable { let ok: Bool; let error: String? }
enum HubError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let text) = self { return text }; return nil } }

func safeEnvironment() -> [String:String] {
    var environment = ProcessInfo.processInfo.environment.filter { key, _ in
        !["API_KEY","TOKEN","SECRET","PASSWORD","BASE_URL"].contains(where: { key.uppercased().contains($0) })
    }
    if environment["HOME"]?.isEmpty != false { environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path }
    return environment
}
private enum CoreInterpreter {
    // Use an actual compatible Python installed on this Mac, not a CI machine's path.
    static let path: String? = {
        let candidates = ["/opt/homebrew/bin/python3","/usr/local/bin/python3",Bundle.main.object(forInfoDictionaryKey:"AIHubPython") as? String ?? "", "/usr/bin/python3"]
        for version in ["(3,10)","(3,9)"] {
            for candidate in candidates where FileManager.default.isExecutableFile(atPath:candidate) {
                let p=Process();p.executableURL=URL(fileURLWithPath:candidate)
                p.arguments=["-c","import sys;sys.exit(0 if sys.version_info >= "+version+" else 1)"]
                p.environment=safeEnvironment();p.standardOutput=FileHandle.nullDevice;p.standardError=FileHandle.nullDevice
                do {try p.run();p.waitUntilExit();if p.terminationStatus==0{return candidate}} catch {}
            }
        }
        return nil
    }()
}
func runCore(_ arguments: [String]) throws -> Data {
    let p = Process(), output = Pipe()
    if let core = Bundle.main.resourceURL?.appendingPathComponent("hub-core/hub-core"), FileManager.default.isExecutableFile(atPath: core.path) {
        p.executableURL = core; p.arguments = arguments
    } else {
        guard let file = Bundle.main.url(forResource:"hub",withExtension:"py"),
              let interpreter = CoreInterpreter.path else { throw HubError.message("找不到可執行的本機核心或 Python 3.9 以上版本。") }
        p.executableURL = URL(fileURLWithPath:interpreter); p.arguments = [file.path] + arguments
    }
    p.standardOutput = output; p.standardError = FileHandle.nullDevice
    p.environment = safeEnvironment().merging(["PYTHONUNBUFFERED":"1"]){ _,new in new }
    try p.run()
    let data = output.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    guard !data.isEmpty else { throw HubError.message("本機核心沒有回傳狀態（代碼 \(p.terminationStatus)）。請重新檢查；不代表 GitHub 已登出。") }
    return data
}
func decode<T:Decodable>(_ type:T.Type,_ args:[String]) throws -> T {
    let r=try JSONDecoder().decode(Response<T>.self,from:runCore(args))
    guard r.ok,let data=r.data else { throw HubError.message(r.error ?? "操作未完成") }
    return data
}
func command(_ args:[String]) throws {
    let r=try JSONDecoder().decode(Basic.self,from:runCore(args))
    guard r.ok else { throw HubError.message(r.error ?? "操作未完成") }
}
func shellQuote(_ s:String)->String { "'" + s.replacingOccurrences(of:"'",with:"'\\''") + "'" }

enum VaultKey {
    static let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"org.aihub.localbeta.bitwarden",kSecAttrAccount as String:"machine-access"]
    static func get() -> String? {
        var q=query; q[kSecReturnData as String]=true; var item:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item)==errSecSuccess,
              let data=item as? Data else { return nil }
        return String(data:data,encoding:.utf8)
    }
    static func store(_ token:String) throws {
        let data=Data(token.utf8)
        let status=SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status==errSecSuccess { return }
        guard status==errSecItemNotFound else { throw HubError.message("無法儲存到 macOS 鑰匙圈。") }
        var q=query; q[kSecValueData as String]=data
        guard SecItemAdd(q as CFDictionary,nil)==errSecSuccess else { throw HubError.message("無法儲存到 macOS 鑰匙圈。") }
    }
    static func exists() -> Bool {
        SecItemCopyMatching(query as CFDictionary,nil)==errSecSuccess
    }
    static func forget(){ SecItemDelete(query as CFDictionary) }
    static func check(path:String,token:String,project:String) throws {
        guard !token.isEmpty else { throw HubError.message("請先輸入 Secrets Manager 的機器存取權杖。") }
        let p=Process(); p.executableURL=URL(fileURLWithPath:path); p.arguments=["project","list"]
        p.environment=safeEnvironment().merging(["BWS_ACCESS_TOKEN":token]){ _,new in new }
        let output=Pipe()
        p.standardOutput=output; p.standardError=FileHandle.nullDevice
        try p.run()
        let timeout=DispatchWorkItem { if p.isRunning {p.terminate()} }
        DispatchQueue.global().asyncAfter(deadline:.now()+20,execute:timeout)
        let data=output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); timeout.cancel()
        guard p.terminationStatus == 0 else { throw HubError.message("Bitwarden 驗證未通過。請確認網路、機器帳號與服務區域。") }
        // Verify the intended project is accessible, not merely that authentication succeeded.
        struct Project:Decodable { let id:String; let name:String }
        guard let projects=try? JSONDecoder().decode([Project].self,from:data) else {
            throw HubError.message("無法確認 Bitwarden 專案清單；未儲存新權杖。")
        }
        let matched=projects.filter {$0.name==project && UUID(uuidString:$0.id) != nil}
        guard matched.count==1 else {throw HubError.message("機器帳號未取得唯一的指定專案。請檢查名稱與唯讀授權。")}
    }
}
@MainActor final class HubModel:ObservableObject {
    @Published var state:HubState?
    @Published var git:GitHubStatus?
    @Published var repos:[RepoChoice]=[]
    @Published var busy=false
    @Published var checkingGit=false
    @Published var error:String?
    @Published var repo=""
    @Published var selectedAgent="claude"
    @Published var title=""
    @Published var target="codex"
    @Published var vaultVerified=false
    @Published var vaultSaved=false
    @Published var vaultBusy=false
    @Published var vaultProject=UserDefaults.standard.string(forKey:"vaultProject") ?? "AI Hub"
    @Published var concordFolder:URL?
    @Published var concordReady=false
    private var loadedRepo=false
    private var loginPending=false
    func reload(checkGit:Bool=true) {
        perform([]); if checkGit { checkGitHub() }
    }
    func perform(_ args:[String]) {
        guard !busy else {return}; busy=true; error=nil
        Task {
            defer { busy=false }
            do {
                let next=try await Task.detached(priority:.userInitiated) { () -> HubState in
                    if !args.isEmpty {try command(args)}
                    return try decode(HubState.self,["state"])
                }.value
                state=next
                if !loadedRepo { repo=next.config.repo; loadedRepo=true }
                if !next.config.enabled.contains(selectedAgent), let first=next.config.enabled.first { selectedAgent=first }
                if args.first=="sync" { checkGitHub() }
            } catch { self.error=error.localizedDescription }
        }
    }
    func checkGitHub() {
        guard !checkingGit else {return}; checkingGit=true
        Task {
            defer { checkingGit=false }
            do {
                let value=try await Task.detached{try decode(GitHubStatus.self,["github-status"])}.value
                git=value
                if value.status=="connected" { loginPending=false }
            } catch {
                self.error=error.localizedDescription
                git=GitHubStatus(installed:state?.github.installed ?? false,status:"unverified",account:nil,path:state?.github.path)
            }
        }
    }
    func pollLogin() {
        loginPending=true
        Task {
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds:5_000_000_000)
                if !loginPending { return }; checkGitHub()
            }
            loginPending=false
        }
    }
    func listRepos() {
        guard !busy else { return }; busy=true; error=nil
        Task {
            defer{busy=false}
            do { repos=try await Task.detached{try decode([RepoChoice].self,["github-repos"])}.value; checkGitHub() }
            catch{ self.error=error.localizedDescription }
        }
    }
    func openWeb(_ url:String){ guard let link=URL(string:url) else{return}; NSWorkspace.shared.open(link) }
    func openTerminal(_ args:[String],folder:URL?=nil) {
        do {
            guard let exe=args.first,FileManager.default.isExecutableFile(atPath:exe) else { throw HubError.message("尚未找到所需的程式。") }
            let dir=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("AIHub/launchers",isDirectory:true)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            let file=dir.appendingPathComponent("Connect-"+UUID().uuidString+".command")
            let cd=folder.map{"cd "+shellQuote($0.path)+" || exit 1\n"} ?? ""
            // Only explicitly selected fixed commands. No credential or user-entered prompt in the script.
            let body="#!/bin/zsh\nset -e\nunset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GH_HOST\n"+cd+args.map(shellQuote).joined(separator:" ")+"\n"
            try body.write(to:file,atomically:true,encoding:.utf8)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:file.path)
            guard NSWorkspace.shared.open(file) else {throw HubError.message("無法開啟 Terminal。")}
        } catch {self.error=error.localizedDescription}
    }
    func connectGitHub() {
        if let path=git?.path ?? state?.github.path {
            openTerminal([path,"auth","login","--hostname","github.com","--web","--clipboard"]); pollLogin()
        } else { openWeb("https://cli.github.com/") }
    }
    func inspectSavedVault() { vaultSaved=VaultKey.exists() }
    func verifyVault(_ given:String?=nil) {
        guard !vaultBusy,let path=state?.bitwarden.path else {return}
        guard let token=given ?? VaultKey.get(), !token.isEmpty else { error="請先在 Bitwarden 建立機器存取權杖。"; return }
        let project=vaultProject.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !project.isEmpty else {error="請輸入 Bitwarden 專案名稱。";return}
        vaultBusy=true; error=nil; vaultVerified=false
        Task {
            defer{vaultBusy=false}
            do {
                try await Task.detached { try VaultKey.check(path:path,token:token,project:project); if given != nil {try VaultKey.store(token)} }.value
                vaultSaved=true; vaultVerified=true; UserDefaults.standard.set(project,forKey:"vaultProject")
            } catch { self.error=error.localizedDescription }
        }
    }
    func chooseConcordFolder() {
        let p=NSOpenPanel(); p.canChooseDirectories=true;p.canChooseFiles=false;p.allowsMultipleSelection=false
        p.message="選擇你允許 Concord 接入的專案資料夾"
        if p.runModal() == .OK {concordFolder=p.url;concordReady=false}
    }
    func concordDoctor() {
        guard let path=state?.concord.path,let folder=concordFolder else{return}
        openTerminal([path,"doctor"],folder:folder)
    }
}

enum Page:String,CaseIterable,Identifiable {
    case connect="開始使用",rules="規範與工具",work="任務"
    var id:String{rawValue}
    var icon:String{switch self{case .connect:return "person.crop.circle.badge.checkmark";case .rules:return "doc.text";case .work:return "checklist"}}
}
// Keep all page sections on the same content grid. Use native macOS typography,
// controls, system colors and a single set of row insets, in both appearances.
struct Badge: View {
    let title: String
    var color: Color = .secondary
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(title).font(.callout).foregroundStyle(color)
        }.fixedSize(horizontal: true, vertical: false)
    }
}
struct Panel<Content: View>: View {
    let title: String
    let detail: String
    let content: Content
    init(_ title: String, _ detail: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.detail = detail; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)))
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct PanelRow<Content: View>: View {
    let title: String
    let detail: String
    let icon: String?
    let content: Content
    init(_ title: String, _ detail: String = "", icon: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.detail = detail; self.icon = icon; self.content = content()
    }
    var description: some View {
        HStack(alignment: .top, spacing: 10) {
            if let icon {
                Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 20) {
                description.frame(minWidth: 160)
                content.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 12) {
                description
                content.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }.padding(.horizontal, 16).padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct PanelBody<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(.horizontal, 16).padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct ContentView: View {
    @StateObject private var hub = HubModel()
    @HubBindingState private var page: Page? = .connect
    @HubBindingState private var showVault = false
    @HubBindingState private var token = ""
    @HubBindingState private var showRepoPicker = false
    @HubBindingState private var repoQuery = ""
    @HubBindingState private var ruleQuery = ""
    @HubBindingState private var expandOptional = false
    @HubBindingState private var confirmInstall = false
    private var selected: Page { page ?? .connect }
    private var gitConnected: Bool { hub.git?.status == "connected" }
    private var realRules: Bool { hub.state?.snapshot?.demo == false }
    private var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "開發預覽" }
    private var summary: String {
        switch selected {
        case .connect: return "連接帳號並選擇本機 Agent，完成後即可同步共用規範。"
        case .rules: return "從 GitHub 同步唯一正本，查看每個工作使用的版本。"
        case .work: return "建立、停止及交接本機模擬任務，不消耗模型額度。"
        }
    }
    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Section("工作流程") {
                    ForEach(Page.allCases) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 175, ideal: 192, max: 220)
                .safeAreaInset(edge: .bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        Divider()
                        Text("AI Hub").font(.headline)
                        Text("\(appVersion) · 本機開發預覽").font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 16)
                }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(selected.rawValue).font(.largeTitle.weight(.semibold))
                        Text(summary).font(.body).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if let error = hub.error {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(error).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("關閉") { hub.error = nil }.buttonStyle(.borderless)
                        }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                    switch selected {
                    case .connect: connections
                    case .rules: rules
                    case .work: work
                    }
                }.frame(maxWidth: 820, alignment: .leading).padding(.horizontal, 28).padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.background(Color(nsColor: .windowBackgroundColor))
                .navigationTitle("AI Hub")
        }
        .frame(minWidth: 790, minHeight: 610)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if hub.busy || hub.checkingGit { ProgressView().controlSize(.small) }
                Button { hub.reload() } label: { Label("重新檢查", systemImage: "arrow.clockwise") }.disabled(hub.busy)
                HubUpdateButton(canInstall: !hub.busy && !hub.vaultBusy && !(hub.state?.tasks.contains(where: { $0.state == "running" }) ?? false))
            }
        }
        .task { hub.reload(); hub.inspectSavedVault() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in hub.reload() }
        .sheet(isPresented: $showVault) { vaultSheet }
        .sheet(isPresented: $showRepoPicker) { repoSheet }
        .confirmationDialog("安裝 Concord MCP？", isPresented: $confirmInstall, titleVisibility: .visible) {
            Button("安裝") { if let path = hub.state?.npm_path { hub.openTerminal([path, "install", "-g", "@concord-ai/concord-mcp"]) } }
            Button("取消", role: .cancel) {}
        } message: { Text("將以官方 npm 套件安裝在本機，不會自動啟用任何 Agent。") }
    }
    var connections: some View {
        VStack(alignment: .leading, spacing: 24) {
            Panel("1. GitHub 帳號", "密碼由 GitHub 官方管理，不會儲存在 AI Hub。") {
                PanelRow(gitConnected ? "@" + (hub.git?.account ?? "") : gitStatusText,
                    gitConnected ? "帳號已驗證，可以選擇共用規則庫。" : "只要已在 Mac 終端機登入 GitHub CLI，通常不必重新授權。", icon: "person.crop.circle") {
                    Badge(title: gitConnected ? "已連線" : "未驗證", color: gitConnected ? .green : .secondary)
                }
                Divider().padding(.horizontal, 16)
                PanelBody {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button("重新檢查連線") { hub.checkGitHub() }.disabled(hub.checkingGit)
                        if gitConnected {
                            Button("下一步：選規則庫") { page = .rules }.buttonStyle(.borderedProminent)
                        } else if hub.state?.github.installed == false {
                            if let brew = hub.state?.brew_path {
                                Button("安裝 GitHub CLI") { hub.openTerminal([brew, "install", "gh"]) }.buttonStyle(.borderedProminent)
                            } else {
                                Button("下載 GitHub CLI") { hub.openWeb("https://cli.github.com/") }.buttonStyle(.borderedProminent)
                            }
                        } else if hub.git?.status=="login_required" {
                            Button("登入 GitHub") { hub.connectGitHub() }.buttonStyle(.borderedProminent).disabled(hub.checkingGit)
                        } else {
                            Button("繼續選規則庫") { page = .rules }.buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            Panel("2. 本機 Agent", "偵測到執行檔不代表原廠訂閱已驗證。開關由你自行決定。") {
                if let agents = hub.state?.agents {
                    ForEach(agents) { row in
                        PanelRow(row.name, row.supported_live ? (row.installed ? "已找到本機工具" : "尚未安裝；仍可試用模擬流程") : "後續擴充支援",
                                 icon: row.id == "claude" ? "sparkles" : row.id == "codex" ? "terminal" : "cpu") {
                            HStack(spacing: 18) {
                                Badge(title: row.installed ? "已偵測" : "未安裝", color: row.installed ? .green : .secondary)
                                Toggle("啟用 " + row.name, isOn: Binding(get: { row.enabled }, set: { v in hub.perform(["enable", row.id, v ? "yes" : "no"]) }))
                                    .labelsHidden().toggleStyle(.switch).disabled(hub.busy || !row.supported_live)
                            }
                        }
                        if row.id != agents.last?.id { Divider().padding(.horizontal, 16) }
                    }
                } else { PanelBody { Text("正在讀取本機工具…").foregroundStyle(.secondary) } }
            }
            DisclosureGroup(isExpanded: $expandOptional) {
                VStack(alignment: .leading, spacing: 24) {
                    Panel("Bitwarden", "機器憑證只存 macOS 鑰匙圈，不進 GitHub 或模型提示。金鑰注入尚未開放。") {
                        PanelRow(hub.vaultVerified ? "已確認指定專案可存取" : hub.vaultSaved ? "已存機器憑證，待重新驗證" : "尚未連線",
                                 hub.state?.bitwarden.installed == true ? "已偵測 Secrets Manager CLI" : "尚未偵測 bws 工具", icon: "lock.shield") {
                            Badge(title: hub.vaultVerified ? "專案可讀" : "選填", color: hub.vaultVerified ? .green : .secondary)
                        }
                        Divider().padding(.horizontal, 16)
                        PanelBody {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) { vaultActions }.fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .trailing, spacing: 8) { vaultActions }.frame(maxWidth: .infinity, alignment: .trailing)
                            }.frame(maxWidth: .infinity, alignment: .trailing)
                            Link("官方機器帳號設定指南", destination: URL(string: "https://bitwarden.com/help/secrets-manager-quick-start/")!).font(.caption)
                        }
                    }
                    Panel("Concord", "目前只提供安裝、專案選擇與檢查，避免自動覆寫既有全域 Agent 設定。") {
                        PanelRow(hub.state?.concord.installed == true ? "已偵測 Concord" : "尚未安裝",
                                 hub.concordFolder?.lastPathComponent ?? "尚未選擇專案", icon: "arrow.triangle.branch") {
                            Badge(title: "選填")
                        }
                        Divider().padding(.horizontal, 16)
                        PanelBody {
                            HStack(spacing: 8) {
                                Spacer(minLength: 0)
                                if hub.state?.concord.installed == true {
                                    Button("選擇專案") { hub.chooseConcordFolder() }
                                    Button("檢查現有設定") { hub.concordDoctor() }.disabled(hub.concordFolder == nil)
                                } else {
                                    Button("開啟安裝指南") { hub.openWeb("https://github.com/Get-Concord-AI/concord-mcp/blob/main/README.zh-TW.md") }
                                    if hub.state?.npm_path != nil { Button("安裝 Concord") { confirmInstall = true }.buttonStyle(.borderedProminent) }
                                }
                            }
                        }
                    }
                }.padding(.top, 16)
            } label: { Text("進階工具（選填）").font(.headline) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder var vaultActions: some View {
        if hub.vaultSaved {
            Button("移除") { VaultKey.forget(); hub.vaultSaved = false; hub.vaultVerified = false }
            Button("驗證") { hub.verifyVault() }.disabled(hub.vaultBusy)
        }
        Button("開啟 Bitwarden") { hub.openWeb("https://vault.bitwarden.com/") }
        if hub.state?.bitwarden.installed == true {
            Button("連接機器帳號") { showVault = true }.buttonStyle(.borderedProminent)
        } else {
            Button("安裝 bws") { hub.openWeb("https://bitwarden.com/help/secrets-manager-cli/#download-and-install") }.buttonStyle(.borderedProminent)
        }
    }
    var gitStatusText: String {
        if hub.checkingGit { return "正在確認 GitHub 帳號…" }
        switch hub.git?.status {
        case "missing": return "尚未找到 GitHub CLI"
        case "login_required": return "GitHub 需要登入"
        case "network_unavailable": return "網路連線無法驗證，請重試"
        case "rate_limited": return "GitHub 暫時限制查詢，請稍後重試"
        case "credential_unavailable": return "系統鑰匙圈憑證暫時無法使用"
        case "unverified": return "帳號尚未驗證，不代表已登出"
        default: return "正在等待帳號驗證"
        }
    }
    var rules: some View {
        VStack(alignment: .leading, spacing: 24) {
            Panel("共用規則庫", "GitHub 是唯一正本；同步只讀，不會改動私人 repo。") {
                if !gitConnected {
                    PanelRow("GitHub 帳號待驗證", "若已在 Mac 登入，可直接選擇或同步規則庫，無須重新登入。", icon: "info.circle") { Button("重新檢查") { hub.checkGitHub() }.disabled(hub.checkingGit) }
                    Divider().padding(.horizontal, 16)
                }
                PanelBody {
                    Text("GitHub 儲存庫").font(.body.weight(.medium))
                    HStack(spacing: 8) {
                        TextField("例如 owner/workspace-skills", text: $hub.repo).textFieldStyle(.roundedBorder)
                        Button("選擇規則庫") { showRepoPicker = true; repoQuery = ""; hub.listRepos() }.disabled(hub.busy)
                    }
                    HStack(spacing: 8) {
                        if hub.busy { ProgressView().controlSize(.small); Text("GitHub 批次取得並驗證規則庫…").font(.caption).foregroundStyle(.secondary) }
                        Spacer(minLength: 0)
                        Button("同步這份規則") { hub.perform(["sync", "--repo", hub.repo]) }.buttonStyle(.borderedProminent)
                            .disabled(hub.repo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hub.busy)
                    }
                }
                Divider().padding(.horizontal, 16)
                if let snap = hub.state?.snapshot, !snap.demo {
                    PanelRow(snap.repo, "版本 " + String(snap.version.prefix(10)) + " · " + String(snap.files.count) + " 個規則檔", icon: "checkmark.circle") {
                        Badge(title: "已同步", color: .green)
                    }
                } else {
                    PanelRow("尚無正式共用規則", "選擇 repo 後按一次同步。", icon: "doc.text") { Badge(title: "未同步") }
                }
            }
            Panel("已同步的規範", "建立 AGENTS.md、完整 Skill 及 MCP 設定的唯讀快照，不執行內容，也不改其他 Agent 的原生設定。") {
                if let snap = hub.state?.snapshot, !snap.demo {
                    PanelBody {
                        TextField("搜尋規則檔…", text: $ruleQuery).textFieldStyle(.roundedBorder)
                        Text("共 \(snap.files.count) 個檔案").font(.caption).foregroundStyle(.secondary)
                    }
                    Divider().padding(.horizontal, 16)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(snap.files.filter { ruleQuery.isEmpty || $0.path.localizedCaseInsensitiveContains(ruleQuery) }) { file in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: file.path.hasSuffix("SKILL.md") ? "puzzlepiece" : "doc.text").foregroundStyle(.secondary).frame(width: 20)
                                Text(file.path).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 16).padding(.vertical, 9)
                            Divider().padding(.horizontal, 16)
                        }
                        if let skipped = snap.skipped, !skipped.isEmpty {
                            PanelBody {
                                Text("安全性略過（非一般檔案或憑證）").font(.callout.weight(.medium))
                                ForEach(skipped) { item in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.path).font(.caption).textSelection(.enabled)
                                        Text(item.reason).font(.caption).foregroundStyle(.secondary)
                                    }.fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                } else { PanelBody { Text("同步完成後，檔案會顯示在這裡。").foregroundStyle(.secondary) } }
            }
            Panel("工具與權限", "MCP／Skills 的跨 Agent 自動套用仍在開發，不會擅自覆寫原有設定。") {
                PanelRow("Bitwarden 與 Concord", "從開始使用頁面分別管理連線。", icon: "slider.horizontal.3") {
                    Button("管理連接") { page = .connect; expandOptional = true }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    var work: some View {
        VStack(alignment: .leading, spacing: 24) {
            Panel("建立任務", "目前是本機模擬流程，不會送出模型請求、改動正式專案或消耗訂閱額度。") {
                if hub.state?.config.enabled.isEmpty != false {
                    PanelRow("還沒有啟用 Agent", "請選擇至少一個要使用的工具。", icon: "cpu") { Button("選擇 Agent") { page = .connect } }
                    Divider().padding(.horizontal, 16)
                }
                if hub.state?.config.demo_snapshot == nil && hub.state?.snapshot?.demo != true {
                    PanelRow("準備示範資料", "先以本機假資料體驗流程。", icon: "play.circle") {
                        Button("準備示範資料") { hub.perform(["sync", "--demo", "--version", "1"]) }.buttonStyle(.borderedProminent).disabled(hub.busy)
                    }
                } else {
                    PanelBody {
                        Picker("執行工具", selection: $hub.selectedAgent) {
                            ForEach(hub.state?.agents.filter(\.enabled) ?? []) { row in Text(row.name).tag(row.id) }
                        }.pickerStyle(.menu)
                        Text("任務內容").font(.body.weight(.medium))
                        TextField("例如：整理這週的待辦", text: $hub.title).textFieldStyle(.roundedBorder)
                        HStack {
                            Spacer(minLength: 0)
                            Button("建立模擬任務") { hub.perform(["task", hub.selectedAgent, hub.title]) }.buttonStyle(.borderedProminent)
                                .disabled(hub.busy || hub.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(hub.state?.config.enabled.contains(hub.selectedAgent) ?? false))
                        }
                    }
                }
            }
            Panel("工作清單", "原廠雲端與訂閱派工尚未開放。停止後可以交給另一個已開啟的 Agent。") {
                if hub.state?.tasks.isEmpty != false { PanelBody { Text("尚未建立任務。").foregroundStyle(.secondary) } }
                ForEach(hub.state?.tasks ?? []) { job in
                    PanelBody {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(job.title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                                Text((hub.state?.agents.first(where: { $0.id == job.agent })?.name ?? job.agent) + " · 規則版本 " + String(job.rules_version.prefix(8))).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Badge(title: stateText(job.state), color: job.state == "running" ? .blue : job.state == "completed" ? .green : .secondary)
                        }
                        if job.state != "completed" {
                            HStack(spacing: 8) {
                                Spacer(minLength: 0)
                                if job.state == "ready" { Button("開始") { transition(job, "start") }.buttonStyle(.borderedProminent) }
                                if job.state == "running" {
                                    Button("停止") { transition(job, "stop") }
                                    Button("完成") { transition(job, "finish") }.buttonStyle(.borderedProminent)
                                }
                                if job.state == "stopped" {
                                    Picker("交給", selection: $hub.target) {
                                        ForEach(hub.state?.agents.filter { $0.enabled && $0.id != job.agent } ?? []) { row in Text(row.name).tag(row.id) }
                                    }.frame(maxWidth: 220)
                                    Button("確認交接") { hub.perform(["transition", job.id, "handoff", String(job.version), "--agent", hub.target]) }
                                        .buttonStyle(.borderedProminent).disabled(hub.target == job.agent || !(hub.state?.config.enabled.contains(hub.target) ?? false))
                                }
                            }.disabled(hub.busy)
                        }
                    }
                    if job.id != hub.state?.tasks.last?.id { Divider().padding(.horizontal, 16) }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    var vaultSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("連接 Bitwarden 機器帳號").font(.title2.bold())
            Text("在 Secrets Manager 建立僅有必要讀取權限的機器帳號。輸入專案名稱及存取權杖，這不是網頁登入密碼。").fixedSize(horizontal: false, vertical: true)
            Link("官方建立權杖說明", destination: URL(string: "https://bitwarden.com/help/access-tokens/")!)
            VStack(alignment: .leading, spacing: 6) {
                Text("Secrets Manager 專案名稱").font(.callout.weight(.medium))
                TextField("例如 AI Hub", text: $hub.vaultProject).textFieldStyle(.roundedBorder)
                Text("機器存取權杖").font(.callout.weight(.medium)).padding(.top, 4)
                SecureField("貼上機器存取權杖", text: $token).textFieldStyle(.roundedBorder)
            }
            Text("只有確認指定專案可讀後，才將機器憑證存進 macOS 鑰匙圈。尚未啟用金鑰注入。").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer(); Button("取消") { token = ""; showVault = false }.keyboardShortcut(.cancelAction)
                Button("驗證並連接") { let value = token.trimmingCharacters(in: .whitespacesAndNewlines); token = ""; showVault = false; hub.verifyVault(value) }
                    .buttonStyle(.borderedProminent).disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hub.vaultBusy)
            }
        }.padding(24).frame(width: 480)
    }
    var repoSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("選擇共用規則庫").font(.title2.bold())
            Text("列出你有權存取的 GitHub repo。也可以直接輸入 owner/repository。").foregroundStyle(.secondary)
            TextField("搜尋名稱", text: $repoQuery).textFieldStyle(.roundedBorder)
            if hub.busy { ProgressView("正在讀取 GitHub…") }
            List(hub.repos.filter { repoQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(repoQuery) }) { row in
                Button { hub.repo = row.name; showRepoPicker = false } label: {
                    HStack { Text(row.name); Spacer(); Badge(title: row.visibility == "PRIVATE" ? "私人" : "公開") }
                }.buttonStyle(.plain)
            }
            HStack { Spacer(); Button("關閉") { showRepoPicker = false }.keyboardShortcut(.cancelAction) }
        }.padding(22).frame(width: 590, height: 450)
    }
    func stateText(_ s: String) -> String { ["ready": "待開始", "running": "執行模擬中", "stopped": "已停止", "completed": "完成"][s] ?? s }
    func transition(_ job: Job, _ action: String) { hub.perform(["transition", job.id, action, String(job.version)]) }
}
@main struct AIHubApp: App {
    var body: some Scene {
        WindowGroup("AI Hub") { ContentView() }.defaultSize(width: 1000, height: 750).commands { CommandGroup(replacing: .newItem) {} }
    }
}
