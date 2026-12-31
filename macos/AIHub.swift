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
    ProcessInfo.processInfo.environment.filter { key, _ in
        !["API_KEY","TOKEN","SECRET","PASSWORD","BASE_URL"].contains(where: { key.uppercased().contains($0) })
    }
}
func runCore(_ arguments: [String]) throws -> Data {
    let p = Process(), output = Pipe()
    if let core = Bundle.main.resourceURL?.appendingPathComponent("hub-core/hub-core"), FileManager.default.isExecutableFile(atPath: core.path) {
        p.executableURL = core; p.arguments = arguments
    } else {
        guard let file = Bundle.main.url(forResource:"hub",withExtension:"py"),
              let interpreter = Bundle.main.object(forInfoDictionaryKey:"AIHubPython") as? String,
              FileManager.default.isExecutableFile(atPath:interpreter) else { throw HubError.message("找不到本機核心或 Python。請重新執行建置腳本。") }
        p.executableURL = URL(fileURLWithPath:interpreter); p.arguments = [file.path] + arguments
    }
    p.standardOutput = output; p.standardError = FileHandle.nullDevice
    p.environment = safeEnvironment().merging(["PYTHONUNBUFFERED":"1"]){ _,new in new }
    try p.run()
    let data = output.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    guard !data.isEmpty else { throw HubError.message("無法讀取本機狀態。") }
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
            } catch { self.error=error.localizedDescription }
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
            do { repos=try await Task.detached{try decode([RepoChoice].self,["github-repos"])}.value; }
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
        guard !project.isEmpty,project.count<=100 else {error="請輸入 Bitwarden 專案名稱。";return}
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
struct Badge:View {
    let title:String; var color:Color = .secondary
    var body:some View { Text(title).font(.caption.weight(.medium)).foregroundStyle(color).padding(.horizontal,8).padding(.vertical,4).background(color.opacity(0.11),in:Capsule()).fixedSize() }
}
struct Card<Content:View>:View {
    let title:String; let detail:String; let icon:String; let content:Content
    init(_ title:String,_ detail:String,icon:String,@ViewBuilder content:()->Content){self.title=title;self.detail=detail;self.icon=icon;self.content=content()}
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(alignment:.top,spacing:12){
                Image(systemName:icon).font(.title2).foregroundStyle(Color.accentColor).frame(width:32,height:32)
                VStack(alignment:.leading,spacing:4){Text(title).font(.headline);Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
                Spacer(minLength:0)
            }
            content
        }.padding(18).frame(maxWidth:.infinity,alignment:.leading)
          .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:11))
          .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(Color(nsColor:.separatorColor).opacity(0.45)))
    }
}
struct ContentView:View {
    @StateObject private var hub=HubModel()
    @State private var page:Page? = .connect
    @State private var showVault=false
    @State private var token=""
    @State private var showRepoPicker=false
    @State private var repoQuery=""
    @State private var expandOptional=false
    @State private var confirmInstall=false
    private var selected:Page{page ?? .connect}
    private var gitConnected:Bool{hub.git?.status=="connected"}
    private var realRules:Bool{hub.state?.snapshot?.demo==false}
    var body:some View {
        NavigationSplitView {
            List(selection:$page) {
                Section("工作流程") {
                    ForEach(Page.allCases){item in Label(item.rawValue,systemImage:item.icon).tag(item)}
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min:170,ideal:190,max:220)
              .safeAreaInset(edge:.bottom){VStack(alignment:.leading,spacing:5){
                  Text("AI Hub").font(.headline);Text("0.4 · 本機開發預覽").font(.caption).foregroundStyle(.secondary)
              }.frame(maxWidth:.infinity,alignment:.leading).padding(16)}
        } detail: {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    VStack(alignment:.leading,spacing:5){
                        Text(selected.rawValue).font(.largeTitle.weight(.semibold))
                        Text(selected == .connect ? "先連上帳號，接著選擇共用規範，最後建立任務。" : selected == .rules ? "選一份 GitHub 規則庫，讓每次工作都有明確的規範版本。" : "選擇 Agent，先試走一遍不耗用任何模型額度的流程。")
                            .font(.body).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    if let error=hub.error {
                        HStack(alignment:.top){Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange);Text(error).fixedSize(horizontal:false,vertical:true);Spacer();Button("關閉"){hub.error=nil}.buttonStyle(.borderless)}.padding(12).background(Color.orange.opacity(0.08),in:RoundedRectangle(cornerRadius:8))
                    }
                    switch selected {
                    case .connect:connections
                    case .rules:rules
                    case .work:work
                    }
                }.frame(maxWidth:760,alignment:.leading).padding(24).frame(maxWidth:.infinity,alignment:.center)
            }.background(Color(nsColor:.windowBackgroundColor))
        }
        .frame(minWidth:790,minHeight:610)
        .toolbar {ToolbarItem(placement:.primaryAction){Button{hub.reload()}label:{Label("重新檢查",systemImage:"arrow.clockwise")}.disabled(hub.busy)};ToolbarItem(placement:.automatic){if hub.busy || hub.checkingGit{ProgressView().controlSize(.small)}}}
        .task{hub.reload();hub.inspectSavedVault()}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)){_ in hub.reload()}
        .sheet(isPresented:$showVault){vaultSheet}
        .sheet(isPresented:$showRepoPicker){repoSheet}
        .confirmationDialog("安裝 Concord MCP？",isPresented:$confirmInstall,titleVisibility:.visible){
            Button("安裝") {if let path=hub.state?.npm_path {hub.openTerminal([path,"install","-g","@concord-ai/concord-mcp"])}}
            Button("取消",role:.cancel){}
        }message:{Text("將以官方 npm 套件安裝在本機，不會自動啟用任何 Agent。")}

    }
    var connections:some View {
        VStack(spacing:15){
            Card("1 · GitHub","使用你自己的 GitHub 帳號；不需要在 AI Hub 輸入密碼。",icon:"link"){
                HStack {
                    VStack(alignment:.leading,spacing:4){
                        Text(gitConnected ? "@"+(hub.git?.account ?? "") : gitStatusText).font(.headline)
                        Text(gitConnected ? "已驗證登入，現在可以挑選規則庫。" : "按登入後會由 GitHub 官方頁面完成授權，回來時會自動重新檢查。").foregroundStyle(.secondary).font(.subheadline).fixedSize(horizontal:false,vertical:true)
                    }
                    Spacer(minLength:12)
                    Badge(title:gitConnected ? "已連線":"未驗證",color:gitConnected ? .green:.secondary)
                }
                HStack {
                    if gitConnected {Button("下一步：選規則庫"){page = .rules}.buttonStyle(.borderedProminent)}
                    else if hub.state?.github.installed == false {
                        if let brew=hub.state?.brew_path {Button("安裝 GitHub CLI"){hub.openTerminal([brew,"install","gh"])}.buttonStyle(.borderedProminent)}
                        else {Button("下載 GitHub CLI"){hub.openWeb("https://cli.github.com/")}.buttonStyle(.borderedProminent)}
                    } else {Button("登入 GitHub"){hub.connectGitHub()}.buttonStyle(.borderedProminent).disabled(hub.checkingGit)}
                    Button("重新確認登入"){hub.checkGitHub()}.disabled(hub.checkingGit)
                }
            }
            Card("2 · 選擇 Agent","開啟你想使用的工具。找到執行檔不表示訂閱帳號已驗證。",icon:"cpu"){
                if let agents=hub.state?.agents {
                    ForEach(agents){row in
                        HStack(alignment:.center,spacing:12){
                            Image(systemName:row.id=="claude" ? "sparkles" : row.id=="codex" ? "terminal":"cpu").font(.title3).frame(width:28)
                            VStack(alignment:.leading,spacing:3){Text(row.name).font(.body.weight(.medium));Text(row.supported_live ? (row.installed ? "已找到本機工具":"尚未安裝；仍可試用模擬流程") : "之後擴充支援").foregroundStyle(.secondary).font(.caption)}
                            Spacer()
                            Badge(title:row.installed ? "已偵測":"未安裝",color:row.installed ? .green:.secondary)
                            Toggle("啟用 "+row.name,isOn:Binding(get:{row.enabled},set:{v in hub.perform(["enable",row.id,v ? "yes":"no"])})).labelsHidden().toggleStyle(.switch).disabled(hub.busy || !row.supported_live)
                        }.padding(.vertical,5)
                        if row.id != agents.last?.id{Divider()}
                    }
                } else {Text("正在讀取本機工具…").foregroundStyle(.secondary)}
            }
            DisclosureGroup(isExpanded:$expandOptional) {
              VStack(spacing:15) {
            Card("3 · Bitwarden（選填）","使用 Secrets Manager 管理 MCP 金鑰；不需要金鑰的工作可先跳過。",icon:"lock.shield"){
                HStack{Text(hub.vaultVerified ? "已確認指定專案可存取" : hub.vaultSaved ? "已存機器憑證，待重新驗證":"尚未連線");Spacer();Badge(title:hub.vaultVerified ? "專案可讀":"選填",color:hub.vaultVerified ? .green:.secondary)}
                HStack{
                    Button("開啟 Bitwarden"){hub.openWeb("https://vault.bitwarden.com/")}.buttonStyle(.borderedProminent)
                    if hub.state?.bitwarden.installed==true {Button("連接機器帳號"){showVault=true}}
                    else {Button("安裝 bws（官方說明）"){hub.openWeb("https://bitwarden.com/help/secrets-manager-cli/#download-and-install")}}
                    if hub.vaultSaved{Button("驗證"){hub.verifyVault()}.disabled(hub.vaultBusy);Button("移除"){VaultKey.forget();hub.vaultSaved=false;hub.vaultVerified=false}}
                }
                Text(hub.state?.bitwarden.installed==true ? "已偵測 Secrets Manager CLI；機器憑證只存 macOS 鑰匙圈，不進 GitHub 或模型提示。" : "尚未偵測 bws。按「連接機器帳號」開啟官方安裝說明。").font(.caption).foregroundStyle(.secondary)
                Link("查看官方機器帳號設定指南",destination:URL(string:"https://bitwarden.com/help/secrets-manager-quick-start/")!)
            }
            Card("4 · Concord（選填）","讓兩個 Agent 在同一個專案交接。每個專案要先明確授權。",icon:"arrow.triangle.branch"){
                HStack{Text(hub.state?.concord.installed==true ? "已偵測 Concord（不代表已配置）":"尚未安裝");Spacer();Badge(title:"選填")}
                if hub.state?.concord.installed == true{
                    HStack{Button("選擇專案"){hub.chooseConcordFolder()};Button("檢查現有設定"){hub.concordDoctor()}.disabled(hub.concordFolder==nil)}
                    if let url=hub.concordFolder {Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary)}
                }else{
                    HStack{if hub.state?.npm_path != nil{Button("安裝 Concord"){confirmInstall=true}.buttonStyle(.borderedProminent)};Button("開啟安裝指南"){hub.openWeb("https://github.com/Get-Concord-AI/concord-mcp/blob/main/README.zh-TW.md")}}
                }
                Text("暫不提供自動設定，以免改動你原有的全域 Agent 配置；只可安裝與檢查現有設定。").font(.caption).foregroundStyle(.secondary)
            }
              }.padding(.top,12)
            } label: {Label("進階工具（選填，可稍後設定）",systemImage:"slider.horizontal.3").font(.headline)}
        }
    }
    var gitStatusText:String {
        if hub.checkingGit{return "正在確認 GitHub 帳號…"}
        switch hub.git?.status{case "missing":return "尚未找到 GitHub CLI";case "login_required":return "尚未確認登入";case "unverified":return "連線未驗證，請重新檢查網路";default:return "等待登入確認"}
    }
    var rules:some View {
        VStack(spacing:15) {
            Card("共用規則庫","GitHub 是唯一正本。同步只讀設定，不會改動原本的私人 repo。",icon:"books.vertical") {
                if !gitConnected{HStack{Label("請先連接 GitHub",systemImage:"info.circle").foregroundStyle(.secondary);Spacer();Button("回到登入"){page = .connect}}}
                HStack{
                    TextField("GitHub repo，例如 owner/workspace-skills",text:$hub.repo).textFieldStyle(.roundedBorder)
                    Button("選擇規則庫"){showRepoPicker=true;repoQuery="";hub.listRepos()}.disabled(!gitConnected)
                }
                Button("同步這份規則"){hub.perform(["sync","--repo",hub.repo])}.buttonStyle(.borderedProminent).disabled(!gitConnected || hub.repo.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || hub.busy)
                if hub.busy {Label("正在逐一讀取選定版本的規則及工具檔案；完整驗證後才切換。",systemImage:"arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.secondary)}
                if let snap=hub.state?.snapshot, !snap.demo{
                    Divider()
                    Label("已同步 "+snap.repo,systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                    Text("版本 "+String(snap.version.prefix(10))+" · "+String(snap.files.count)+" 個規則檔").font(.subheadline).foregroundStyle(.secondary)
                } else {Text("目前尚無正式共用規則。選擇 repo 後按一次同步。").font(.subheadline).foregroundStyle(.secondary)}
            }
            Card("已同步的規範","查看 AGENTS.md、完整 Skill 資料夾與 MCP 設定。僅建立唯讀快照，不執行來源檔案或改其他 Agent 的原生設定。",icon:"doc.text"){
                if let snap=hub.state?.snapshot, !snap.demo {
                    ForEach(snap.files){file in HStack{Image(systemName:file.path.hasSuffix("SKILL.md") ? "puzzlepiece":"doc.text").foregroundStyle(.secondary);Text(file.path).lineLimit(1).truncationMode(.middle);Spacer()}.font(.callout);Divider()}
                    if let skipped=snap.skipped,!skipped.isEmpty {
                        Text("未複製的非一般檔案／憑證（安全規則，不是容量限制）").font(.caption).foregroundStyle(.secondary)
                        ForEach(skipped){item in Text(item.path+" · "+item.reason).font(.caption).foregroundStyle(.secondary)}
                    }
                }else{Text("這裡會顯示同步結果。").foregroundStyle(.secondary)}
            }
            Card("工具與權限","Bitwarden 和 Concord 從開始使用頁面個別接入。MCP／Skills 的跨 Agent 自動套用還在開發，未完成前不會偷偷覆寫設定。",icon:"slider.horizontal.3"){
                Button("管理連接"){page = .connect}.buttonStyle(.bordered)
            }
        }
    }
    var work:some View {
        VStack(spacing:15){
            Card("建立第一個任務","先試用模擬流程。沒有模型請求，也不會動到正式專案或使用訂閱額度。",icon:"play.circle"){
                if hub.state?.config.enabled.isEmpty != false {HStack{Text("還沒有啟用 Agent。").foregroundStyle(.secondary);Spacer();Button("選擇 Agent"){page = .connect}}}
                if hub.state?.config.demo_snapshot==nil && hub.state?.snapshot?.demo != true {
                    Button("準備示範資料"){hub.perform(["sync","--demo","--version","1"])}.buttonStyle(.borderedProminent).disabled(hub.busy)
                }else{
                    Picker("執行工具",selection:$hub.selectedAgent){ForEach(hub.state?.agents.filter(\.enabled) ?? []){row in Text(row.name).tag(row.id)}}
                    TextField("要做什麼？例如：整理這週的待辦",text:$hub.title).textFieldStyle(.roundedBorder)
                    Button("建立模擬任務"){hub.perform(["task",hub.selectedAgent,hub.title])}.buttonStyle(.borderedProminent).disabled(hub.busy || hub.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !(hub.state?.config.enabled.contains(hub.selectedAgent) ?? false))
                    Text("先建立工作，按開始體驗執行；停止後可以交給另一個已開啟的 Agent。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Card("工作清單","這裡是真正的本機模擬任務紀錄。原廠雲端與訂閱派工尚未開放，因此不會冒用額度。",icon:"list.bullet.rectangle"){
                if hub.state?.tasks.isEmpty != false {Text("還沒有任務。從上方開始第一個。").foregroundStyle(.secondary)}
                ForEach(hub.state?.tasks ?? []){job in
                    VStack(alignment:.leading,spacing:8){
                        HStack{Text(job.title).font(.headline);Spacer();Badge(title:stateText(job.state),color:job.state=="running" ? .blue:job.state=="completed" ? .green:.secondary)}
                        Text((hub.state?.agents.first(where:{$0.id==job.agent})?.name ?? job.agent)+" · 規則版本 "+String(job.rules_version.prefix(8))).font(.caption).foregroundStyle(.secondary)
                        HStack{
                            if job.state=="ready"{Button("開始"){transition(job,"start")}.buttonStyle(.borderedProminent)}
                            if job.state=="running"{Button("完成"){transition(job,"finish")}.buttonStyle(.borderedProminent);Button("停止"){transition(job,"stop")}}
                            if job.state=="stopped"{Picker("交給",selection:$hub.target){ForEach(hub.state?.agents.filter{$0.enabled && $0.id != job.agent} ?? []){row in Text(row.name).tag(row.id)}}.frame(maxWidth:220);Button("確認交接"){hub.perform(["transition",job.id,"handoff",String(job.version),"--agent",hub.target])}.disabled(hub.target==job.agent || !(hub.state?.config.enabled.contains(hub.target) ?? false))}
                        }.disabled(hub.busy)
                    }.padding(.vertical,4);Divider()
                }
            }
        }
    }
    var vaultSheet:some View{
        VStack(alignment:.leading,spacing:16){
            Text("連接 Bitwarden 機器帳號").font(.title2.bold())
            Text("在 Bitwarden Secrets Manager 建立僅有必要讀取權限的機器帳號。輸入專案名稱及存取權杖，這不是網頁登入密碼。").fixedSize(horizontal:false,vertical:true)
            Link("開啟官方建立權杖說明",destination:URL(string:"https://bitwarden.com/help/access-tokens/")!)
            TextField("Secrets Manager 專案名稱",text:$hub.vaultProject).textFieldStyle(.roundedBorder)
            SecureField("機器存取權杖",text:$token).textFieldStyle(.roundedBorder)
            Text("只有確認指定專案可讀後，才將機器憑證存進 macOS 鑰匙圈。尚未啟用金鑰注入。").font(.caption).foregroundStyle(.secondary)
            HStack{Spacer();Button("取消"){token="";showVault=false};Button("驗證並連接"){let value=token.trimmingCharacters(in:.whitespacesAndNewlines);token="";showVault=false;hub.verifyVault(value)}.buttonStyle(.borderedProminent).disabled(token.isEmpty || hub.vaultBusy)}
        }.padding(24).frame(width:480)
    }
    var repoSheet:some View{
        VStack(alignment:.leading,spacing:14){
            Text("選擇共用規則庫").font(.title2.bold())
            Text("列出你帳號最近的 GitHub repo。找不到時，可在原畫面直接輸入 owner/repository。").foregroundStyle(.secondary)
            TextField("搜尋名稱",text:$repoQuery).textFieldStyle(.roundedBorder)
            if hub.busy{ProgressView("正在讀取 GitHub…")}
            List(hub.repos.filter{repoQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(repoQuery)}){row in Button{hub.repo=row.name;showRepoPicker=false}label:{HStack{Text(row.name);Spacer();Badge(title:row.visibility=="PRIVATE" ? "私人":"公開")}}.buttonStyle(.plain)}
            Button("關閉"){showRepoPicker=false}.keyboardShortcut(.cancelAction)
        }.padding(22).frame(width:590,height:450)
    }
    func stateText(_ s:String)->String{["ready":"待開始","running":"執行模擬中","stopped":"已停止","completed":"完成"][s] ?? s}
    func transition(_ job:Job,_ action:String){hub.perform(["transition",job.id,action,String(job.version)])}
}
@main struct AIHubApp:App{
    var body:some Scene{WindowGroup("AI Hub"){ContentView()}.defaultSize(width:970,height:730).commands{CommandGroup(replacing:.newItem){}}}
}
