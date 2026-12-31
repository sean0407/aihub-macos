import SwiftUI
import AppKit
import Foundation

// Explicit property-wrapper alias avoids SDK macro-only @State on CLI-only macOS builds.
typealias HubBindingState<Value> = SwiftUI.State<Value>

private struct UpdateVersion: Comparable {
    let parts: [Int]
    init?(_ text: String) {
        let items = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard items.count == 3, items.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }),
              items.allSatisfy({ Int($0) != nil }) else { return nil }
        parts = items.compactMap { Int($0) }
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}
private struct UpdateCommit: Decodable { let sha: String }
private struct UpdateRun: Decodable {
    let head_sha: String, head_branch: String?, event: String, status: String, conclusion: String?
    func accepts(_ sha: String) -> Bool { head_sha == sha && head_branch == "main" && event == "push" && status == "completed" && conclusion == "success" }
}
private struct UpdateRuns: Decodable { let workflow_runs: [UpdateRun] }
private struct UpdateCandidate { let version: String, sha: String }
private struct UpdateFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
private enum UpdateService {
    static let repository = "https://github.com/sean0407/aihub-macos"
    static let api = "https://api.github.com/repos/sean0407/aihub-macos"
    static let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知版本"
    static func bytes(_ address: String) async throws -> Data {
        guard let url = URL(string: address), ["api.github.com", "raw.githubusercontent.com"].contains(url.host ?? ""), url.scheme == "https" else { throw UpdateFailure("無法確認更新來源。") }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.setValue("AIHub-macOS", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == url.host else {
            throw UpdateFailure("GitHub 暫時無法驗證更新。請稍後重試，不會變更現有 App。")
        }
        return data
    }
    static func check() async throws -> UpdateCandidate? {
        guard let current = UpdateVersion(installed) else { throw UpdateFailure("無法識別目前版本，請先使用官方建置版本。") }
        let commit = try JSONDecoder().decode(UpdateCommit.self, from: await bytes(api + "/commits/main"))
        let sha = commit.sha
        guard sha.count == 40, sha.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { throw UpdateFailure("GitHub 回傳的版本指紋無效。") }
        let raw = try await bytes("https://raw.githubusercontent.com/sean0407/aihub-macos/\(sha)/VERSION")
        guard let text = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), let version = UpdateVersion(text) else { throw UpdateFailure("新版缺少有效的版本資料。") }
        guard current < version else { return nil }
        let runs = try JSONDecoder().decode(UpdateRuns.self, from: await bytes(api + "/actions/workflows/macos.yml/runs?branch=main&event=push&head_sha=\(sha)&status=success"))
        guard runs.workflow_runs.contains(where: { $0.accepts(sha) }) else { throw UpdateFailure("新版 \(text) 尚未通過 macOS 編譯驗證。暫時保留目前版本。") }
        return UpdateCandidate(version: text, sha: sha)
    }
    static func run(_ executable: String, _ args: [String], in dir: URL, environment: [String:String]) throws -> String {
        let p = Process(), file = dir.appendingPathComponent(".update-log-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw UpdateFailure("無法建立暫存建置紀錄。") }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close(); try? FileManager.default.removeItem(at: file) }
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.currentDirectoryURL = dir; p.environment = environment
        p.standardOutput = output; p.standardError = output; p.standardInput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateFailure("更新建置或驗證失敗（\(URL(fileURLWithPath: executable).lastPathComponent)）。目前的 App 未變更。") }
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }
    static func stage(_ candidate: UpdateCandidate) throws -> (URL, URL) {
        let fm = FileManager.default, destination = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard destination.pathExtension == "app", Bundle.main.bundleIdentifier == "org.aihub.localbeta", !destination.path.contains("/AppTranslocation/"),
              fm.isWritableFile(atPath: destination.deletingLastPathComponent().path) else {
            throw UpdateFailure("目前 App 的位置不允許安全替換。請將 App 放在你可寫入的位置後再試，不必變更 macOS 安全設定。")
        }
        let scratch = fm.temporaryDirectory.appendingPathComponent("AIHubBuild-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let checkout = scratch.appendingPathComponent("source", isDirectory: true)
        try fm.createDirectory(at: checkout, withIntermediateDirectories: false)
        // Do not use inherited model keys, git credentials, project configuration, or actual Hub data.
        let env = ["PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                   "HOME":fm.homeDirectoryForCurrentUser.path, "TMPDIR":scratch.path,
                   "LANG":"en_US.UTF-8", "GIT_CONFIG_NOSYSTEM":"1", "GIT_CONFIG_GLOBAL":"/dev/null", "GIT_TERMINAL_PROMPT":"0",
                   "GIT_ASKPASS":"/usr/bin/false", "AIHUB_HOME":scratch.appendingPathComponent("fixture").path]
        _ = try run("/usr/bin/xcode-select", ["-p"], in: scratch, environment: env)
        _ = try run("/usr/bin/git", ["-c","core.hooksPath=/dev/null","init","--quiet"], in: checkout, environment: env)
        _ = try run("/usr/bin/git", ["-c","core.hooksPath=/dev/null","fetch","--quiet","--depth=1","--no-tags",repository + ".git",candidate.sha], in: checkout, environment: env)
        _ = try run("/usr/bin/git", ["-c","core.hooksPath=/dev/null","checkout","--quiet","--detach",candidate.sha], in: checkout, environment: env)
        let actual = try run("/usr/bin/git", ["rev-parse","HEAD"], in: checkout, environment: env).trimmingCharacters(in: .whitespacesAndNewlines)
        guard actual == candidate.sha else { throw UpdateFailure("下載的原始碼與已通過驗證的版本不一致。") }
        _ = try run("/bin/bash", ["build-mac.sh"], in: checkout, environment: env)
        let built = checkout.appendingPathComponent("dist/AI Hub.app", isDirectory: true)
        guard let bundle = Bundle(url: built), bundle.bundleIdentifier == "org.aihub.localbeta",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == candidate.version,
              bundle.object(forInfoDictionaryKey: "AIHubSourceCommit") as? String == candidate.sha,
              fm.isExecutableFile(atPath: built.appendingPathComponent("Contents/MacOS/AIHub").path) else {
            throw UpdateFailure("新版 App 的識別碼、版本或來源指紋不一致，已停止更新。")
        }
        _ = try run("/usr/bin/codesign", ["--verify","--deep","--strict",built.path], in: checkout, environment: env)
        // Same parent directory guarantees the staged renames remain on the same volume.
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".AIHub-update-\(UUID().uuidString)", isDirectory:true)
        try fm.createDirectory(at: stage, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700])
        do {
            try fm.copyItem(at: built, to: stage.appendingPathComponent("new.app"))
            return (stage, destination)
        } catch {
            try? fm.removeItem(at: stage)
            throw UpdateFailure("無法準備替換檔案。目前 App 未變更。")
        }
    }
    // This helper is fixed locally by the installed version, not downloaded from the network.
    // It waits for this process to quit, keeps the previous bundle, and rolls it back on a failed swap/launch.
    static let helper = """
    set -u
    old_pid="$1"; stage="$2"; dest="$3"
    backup="$stage/previous.app"; fresh="$stage/new.app"
    fail() { /usr/bin/osascript -e 'display dialog "AI Hub 更新未完成。原有 App 保留在原位或更新備份資料夾。" buttons {"好"} default button 1' >/dev/null 2>&1 || true; }
    while /bin/kill -0 "$old_pid" 2>/dev/null; do /bin/sleep 0.2; done
    if ! /bin/mv "$dest" "$backup"; then fail; /usr/bin/open "$dest" || true; exit 1; fi
    if ! /bin/mv "$fresh" "$dest"; then /bin/mv "$backup" "$dest" || true; fail; /usr/bin/open "$dest" || true; exit 1; fi
    if ! /usr/bin/open -n "$dest"; then
        /bin/mv "$dest" "$stage/failed.app" || true
        if [ ! -e "$dest" ]; then /bin/mv "$backup" "$dest" || true; fi
        fail; /usr/bin/open "$dest" || true; exit 1
    fi
    """
    static func install(_ stage: URL, destination: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", helper, "aihub-update", String(ProcessInfo.processInfo.processIdentifier), stage.path, destination.path]
        p.environment = ["PATH":"/usr/bin:/bin:/usr/sbin:/sbin"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run()
    }
}

#if !AIHUB_UPDATE_TEST
struct HubUpdateButton: View {
    var canInstall = true
    @HubBindingState private var show = false
    @HubBindingState private var working = false
    @HubBindingState private var candidate: UpdateCandidate?
    @HubBindingState private var status = ""
    var body: some View {
        Button { show = true; check() } label: { Label("檢查更新", systemImage:"arrow.down.circle") }
            .help("檢查 AI Hub 的新版，安裝前會先詢問")
            .sheet(isPresented: $show) {
                VStack(alignment: .leading, spacing: 18) {
                    Label("AI Hub 更新", systemImage:"arrow.down.circle").font(.title2.weight(.semibold))
                    LabeledContent("目前版本", value:UpdateService.installed)
                    if let version = candidate { LabeledContent("可用版本", value:version.version); Text("來源：官方專案 main · \(String(version.sha.prefix(10)))\n此版本已通過 macOS CI。將使用本機建置工具重新編譯，保留個人規則及鑰匙圈。原版會留作備份。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
                    HStack(alignment:.top, spacing:10) {
                        if working { ProgressView().controlSize(.small) }
                        Text(status).font(.callout).fixedSize(horizontal:false,vertical:true)
                    }
                    Link("查看 AI Hub 版本來源",destination:URL(string:UpdateService.repository)!).font(.callout)
                    HStack {
                        Spacer()
                        Button("關閉"){show = false}.keyboardShortcut(.cancelAction).disabled(working)
                        if let version=candidate {
                            Button("更新並重新開啟"){install(version)}.buttonStyle(.borderedProminent).disabled(working || !canInstall)
                        } else {
                            Button("重新檢查"){check()}.buttonStyle(.borderedProminent).disabled(working)
                        }
                    }
                    if !canInstall { Text("請等目前任務結束或停止後再更新。").font(.caption).foregroundStyle(.secondary) }
                }.padding(24).frame(width:500).interactiveDismissDisabled(working)
            }
    }
    private func check() {
        guard !working else { return }
        candidate=nil; working=true; status="正在確認官方 GitHub 版本與 macOS 編譯結果…"
        Task { @MainActor in
            defer { working=false }
            do { candidate=try await UpdateService.check(); status=candidate == nil ? "目前已是最新版本。":"新版可用。確認後才會安裝。" }
            catch { status=error.localizedDescription }
        }
    }
    private func install(_ version:UpdateCandidate) {
        guard !working, canInstall else { return }
        working=true; status="正在下載指定版本、執行測試並在這台 Mac 編譯。現有 App 與設定將保留。"
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                let (stage,dest)=try UpdateService.stage(version)
                DispatchQueue.main.async {
                    do { try UpdateService.install(stage,destination:dest); status="更新驗證通過，即將重新開啟。"; NSApplication.shared.terminate(nil) }
                    catch { working=false; status=error.localizedDescription }
                }
            } catch { DispatchQueue.main.async {working=false;status=error.localizedDescription} }
        }
    }
}
#else
@main private struct UpdatePolicySelfTest {
    static func main() throws {
        precondition(UpdateVersion("0.4.10")! < UpdateVersion("0.5.0")!)
        precondition(UpdateVersion("0.5.9")! < UpdateVersion("0.5.10")!)
        precondition(!(UpdateVersion("0.5.0")! < UpdateVersion("0.5.0")!))
        precondition(UpdateVersion("0.5") == nil && UpdateVersion("0.-1.0") == nil && UpdateVersion("0..0") == nil)
        let run=UpdateRun(head_sha:"exact",head_branch:"main",event:"push",status:"completed",conclusion:"success")
        precondition(run.accepts("exact") && !run.accepts("different"))
        precondition(!UpdateRun(head_sha:"exact",head_branch:"main",event:"push",status:"queued",conclusion:nil).accepts("exact"))
        precondition(!UpdateRun(head_sha:"exact",head_branch:"other",event:"push",status:"completed",conclusion:"success").accepts("exact"))
        precondition(!UpdateRun(head_sha:"exact",head_branch:"main",event:"pull_request",status:"completed",conclusion:"success").accepts("exact"))
        print("Update version and exact CI policy tests passed")
    }
}
#endif
