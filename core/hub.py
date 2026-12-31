#!/usr/bin/env python3
"""AI Hub's local control plane. No web listener, no stored model credentials."""
from __future__ import annotations
import argparse, contextlib, datetime, hashlib, io, json, os, pathlib, re, shlex, shutil, subprocess, sys, tarfile, tempfile, unicodedata, uuid
from typing import Any

ROOT=pathlib.Path(os.environ.get("AIHUB_HOME",str(pathlib.Path.home()/"Library/Application Support/AIHub"))).expanduser()
AGENTS={"claude": ("Claude Code","claude"), "codex":("Codex","codex"),"grok":("Grok Build","grok"),"muse":("Muse Code","muse")}
REPO_RE=re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SHA_RE=re.compile(r"^[a-f0-9]{40}$")
BASE_RULES={"AGENTS.md","CLAUDE.md","GLOBAL-AGENT-RULES.md","SHARED-AGENT-RULES.md"}
class HubError(Exception): pass
def now(): return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
def setup():
    ROOT.mkdir(mode=0o700, parents=True,exist_ok=True)
    (ROOT/"snapshots").mkdir(mode=0o700,exist_ok=True)
def read_json(path, default):
    if not path.exists(): return default
    return json.loads(path.read_text(encoding="utf-8"))
def atomic_json(path, data):
    path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(prefix=".tmp-",dir=path.parent)
    try:
        with os.fdopen(fd,"w",encoding="utf-8") as f:
            json.dump(data,f,ensure_ascii=False,indent=2); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def settings():
    return read_json(ROOT/"config.json",{"repo":"","enabled":[],"fallback":{},"tool_access":{},"snapshot":None,"synced_at":None})
@contextlib.contextmanager
def locked():
    import fcntl
    setup()
    with open(ROOT/"state.lock","a") as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        try: yield
        finally: fcntl.flock(f,fcntl.LOCK_UN)
def find_cli(name):
    # Mac applications launched from Finder have a short PATH.
    home=pathlib.Path.home()
    node_bins=sorted((home/".nvm/versions/node").glob("*/bin"),reverse=True)
    paths=[str(home/".local/bin"),str(home/".npm-global/bin"),str(home/".volta/bin"),str(home/".local/share/mise/shims"),"/opt/homebrew/bin","/usr/local/bin","/opt/local/bin",os.environ.get("PATH",""),"/usr/bin","/bin",*[str(p) for p in node_bins]]
    return shutil.which(name,path=os.pathsep.join(paths))
def scan():
    return [{"id":k,"name":v[0],"installed":bool(find_cli(v[1])),"path":find_cli(v[1]),"supported_live":k in {"claude","codex"},"enabled":k in settings()["enabled"]} for k,v in AGENTS.items()]
def safe_env():
    # Subscription launches must not accidentally use externally supplied model API keys.
    denied={"ANTHROPIC_API_KEY","ANTHROPIC_AUTH_TOKEN","OPENAI_API_KEY","OPENAI_BASE_URL","ANTHROPIC_BASE_URL","CLAUDE_CODE_OAUTH_TOKEN","BWS_ACCESS_TOKEN","BWS_SERVER_URL","BW_SESSION","GH_TOKEN","GITHUB_TOKEN","GH_HOST","GH_ENTERPRISE_TOKEN","XAI_API_KEY","GROK_API_KEY","META_API_KEY"}
    return {k:v for k,v in os.environ.items() if k not in denied and not any(x in k.upper() for x in ("API_KEY","TOKEN","SECRET","PASSWORD"))}
def github_status():
    binary=find_cli("gh")
    if not binary:return {"installed":False,"status":"missing","account":None,"path":None}
    # Verify real API access; do not infer logout from an arbitrary CLI failure or leak stderr.
    def result(status,account=None):return {"installed":True,"status":status,"account":account,"path":binary}
    try:
        p=subprocess.run([binary,"api","--hostname","github.com","user","--jq",".login"],env=safe_env(),capture_output=True,timeout=25,check=False)
        login=p.stdout.decode("utf-8",errors="replace").strip()
        if p.returncode==0 and re.fullmatch(r"[A-Za-z0-9-]{1,39}",login):return result("connected",login)
        message=p.stderr.decode("utf-8",errors="replace").lower()
        if any(s in message for s in ("rate limit","http 429")):return result("rate_limited")
        if any(s in message for s in ("keychain","keyring","interaction not allowed")):return result("credential_unavailable")
        if any(s in message for s in ("http 401","bad credentials","not logged in","gh auth login","authentication required")):return result("login_required")
        if any(s in message for s in ("dial tcp","network","connection","timeout","timed out","proxy","no such host","certificate")):return result("network_unavailable")
        return result("unverified")
    except subprocess.TimeoutExpired:return result("network_unavailable")
    except OSError:return result("unverified")
def github_repositories():
    status=github_status()
    if status["status"]!="connected": raise HubError("先完成 GitHub 登入並重新檢查。")
    raw=gh(["api","--hostname","github.com","user/repos?affiliation=owner,collaborator,organization_member&per_page=100","--paginate","--jq",".[] | {name:.full_name,visibility:.visibility}"],timeout=None)
    rows=[json.loads(line) for line in raw.decode().splitlines() if line.strip()]
    return [{"name":repo_path(r["name"]),"visibility":str(r["visibility"]).upper()} for r in rows]
def gh(args, timeout=90):
    binary=find_cli("gh")
    if not binary: raise HubError("未安裝 GitHub CLI（gh）。請先安裝並使用原廠登入。")
    p=subprocess.run([binary,*args],env=safe_env(),capture_output=True,timeout=timeout,check=False)
    if p.returncode: raise HubError("GitHub 操作失敗。請確認 gh auth status、私人 repo 權限與網路；原始輸出未保存。")
    return p.stdout
def repo_path(name):
    if not REPO_RE.fullmatch(name) or any(part in {".",".."} for part in name.split("/")): raise HubError("GitHub repo 必須為 owner/repository")
    return name
def valid_member(name):
    p=pathlib.PurePosixPath(name)
    return not p.is_absolute() and len(p.parts)>1 and all(part not in {".","..",""} for part in p.parts) and "\\" not in name
def useful(rel):
    if rel in BASE_RULES: return True
    p=pathlib.PurePosixPath(rel)
    # Only stage human-readable skill docs; do not execute remote scripts or install plugins.
    return p.parts[0] in {"skills","plugins",".agents"} and p.name=="SKILL.md" and "archive" not in p.parts
def snapshot_from_archive(payload, sha, repo, demo=False):
    if not SHA_RE.fullmatch(sha): raise HubError("無有效 Git 版本")
    dest=ROOT/"snapshots"/sha
    if dest.exists():
        manifest=read_json(dest/"manifest.json",{})
        if manifest.get("repo")!=repo or manifest.get("demo")!=demo: raise HubError("快照來源不一致")
        verify_snapshot(dest,manifest)
        return manifest
    temp=pathlib.Path(tempfile.mkdtemp(prefix=".staging-",dir=ROOT/"snapshots"))
    entries=[]
    try:
        with tarfile.open(fileobj=io.BytesIO(payload),mode="r:gz") as t:
            for m in t:
                if not valid_member(m.name): continue
                rel="/".join(pathlib.PurePosixPath(m.name).parts[1:])
                if not useful(rel): continue
                if not m.isfile(): raise HubError("規則庫包含不安全的檔案")
                blob=t.extractfile(m).read()
                blob.decode("utf-8")
                if any(x["path"]==rel for x in entries): raise HubError("規則庫含重複檔案")
                path=temp/rel; path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
                path.write_bytes(blob); path.chmod(0o600)
                entries.append({"path":rel,"sha256":hashlib.sha256(blob).hexdigest()})
        if not any(x["path"]=="AGENTS.md" for x in entries): raise HubError("找不到 AGENTS.md；保留目前版本")
        manifest={"version":sha,"repo":repo,"demo":demo,"files":sorted(entries,key=lambda x:x["path"]),"synced_at":now()}
        atomic_json(temp/"manifest.json",manifest)
        os.replace(temp,dest)
        return manifest
    finally:
        if temp.exists(): shutil.rmtree(temp)
def valid_rel(rel):
    if not isinstance(rel,str) or not rel or rel.startswith("/") or "\\" in rel or "\x00" in rel: return False
    return all(p not in {"",".","..",".git"} for p in rel.split("/"))
def file_hash(path, git_size=None):
    sha=hashlib.sha256()
    git=hashlib.sha1() if git_size is not None else None
    if git is not None: git.update(("blob "+str(git_size)+"\0").encode())
    with path.open("rb") as f:
        for data in iter(lambda:f.read(1024*1024),b""):
            sha.update(data)
            if git is not None: git.update(data)
    return sha.hexdigest(),git.hexdigest() if git else None
def verify_snapshot(path, manifest):
    for entry in manifest.get("files",[]):
        rel=entry["path"]
        if not valid_rel(rel): raise HubError("快照路徑不安全")
        p=path/rel
        if not p.is_file() or p.is_symlink() or not p.resolve().is_relative_to(path.resolve()) or file_hash(p)[0]!=entry["sha256"]:
            raise HubError("快照完整性檢查失敗")
    if not manifest.get("files"): raise HubError("無有效快照")
def snapshot_path(sha):
    base=ROOT/"snapshots"/sha
    complete=ROOT/"snapshots"/(sha+"-full")
    return complete if complete.exists() else base
def git_api(repo, endpoint, args=(), timeout=None):
    return gh(["api","--hostname","github.com",f"repos/{repo}"+("/"+endpoint if endpoint else ""),*args],timeout=timeout)
def git_tree(repo, tree_sha):
    if not SHA_RE.fullmatch(tree_sha): raise HubError("無有效 Git tree 版本")
    result=json.loads(git_api(repo,f"git/trees/{tree_sha}?recursive=1"))
    if not result.get("truncated"):
        return result["tree"]
    # GitHub truncates very large recursive trees; traverse subtrees instead of treating this as a file-count limit.
    pending=[("",tree_sha)]; all_entries=[]
    while pending:
        prefix,sha=pending.pop()
        data=json.loads(git_api(repo,f"git/trees/{sha}"))
        if data.get("truncated"): raise HubError("GitHub 未能完整列出單層樹狀目錄；保留原本快照")
        for entry in data["tree"]:
            rel=prefix+entry["path"]
            if not valid_rel(rel): raise HubError("GitHub 回傳不安全的檔案路徑")
            row={**entry,"path":rel}
            all_entries.append(row)
            if entry["type"]=="tree": pending.append((rel+"/",entry["sha"]))
    return all_entries
ROOT_CONFIG={"AGENTS.md","CLAUDE.md","GLOBAL-AGENT-RULES.md","SHARED-AGENT-RULES.md","MCP.md","mcp.json",".mcp.json","mcp-config.json",".claude/settings.json",".codex/config.toml"}
def select_tree(entries):
    # Synchronize complete Skill directories and known rule/MCP files; never execute their contents.
    valid=[e for e in entries if isinstance(e.get("path"),str) and valid_rel(e["path"])]
    skill_dirs={str(pathlib.PurePosixPath(e["path"]).parent) for e in valid
                if e.get("type")=="blob" and pathlib.PurePosixPath(e["path"]).name=="SKILL.md" and e["path"].split("/")[0] in {"skills","plugins",".agents",".claude"}}
    picked=[]; skipped=[]
    for entry in valid:
        rel=entry["path"]
        parts=rel.split("/")
        file_name=parts[-1].lower()
        if not (rel in ROOT_CONFIG or parts[0] in {"mcp","mcp-servers"} or any(rel.startswith(root+"/") for root in skill_dirs)):
            continue
        if entry.get("type")=="tree": continue
        if entry.get("type")!="blob" or entry.get("mode") not in {"100644","100755"}:
            skipped.append({"path":rel,"reason":"非一般檔案（符號連結或子模組）"});continue
        if file_name in {".env","credentials.json","secrets.json"} or file_name.startswith(".env.") or file_name.endswith((".pem",".key",".p12",".pfx")):
            skipped.append({"path":rel,"reason":"可能包含憑證，未複製"});continue
        if not SHA_RE.fullmatch(entry.get("sha","")) or not isinstance(entry.get("size"),int) or entry["size"]<0:
            raise HubError("GitHub 回傳無效的檔案版本")
        picked.append(entry)
    return picked,skipped
def fetch_blob_file(repo,entry,path):
    binary=find_cli("gh")
    if not binary: raise HubError("未安裝 GitHub CLI")
    with path.open("xb") as out:
        p=subprocess.run([binary,"api","--hostname","github.com",f"repos/{repo}/git/blobs/{entry['sha']}","-H","Accept: application/vnd.github.raw+json"],env=safe_env(),stdout=out,stderr=subprocess.DEVNULL,check=False)
    if p.returncode: raise HubError("GitHub 未能下載規則檔案；請確認連線、權限或 GitHub 服務限制。原有快照保留。")
    path.chmod(0o600)
    if path.stat().st_size!=entry["size"]: raise HubError("GitHub 檔案長度與固定版本不符；原有快照保留")
    digest,git_digest=file_hash(path,entry["size"])
    if git_digest!=entry["sha"]: raise HubError("GitHub 檔案完整性與固定版本不符；原有快照保留")
    return {"path":entry["path"],"sha256":digest,"git_sha":git_digest}
def git_transport_env():
    # The Git credential helper reads the existing CLI keyring directly. Never export a token.
    # Do not inherit Git config, hooks, model secrets or user-provided audit/trace variables.
    allowed={"PATH","HOME","TMPDIR","LANG","LC_ALL","LC_CTYPE","XDG_CONFIG_HOME","GH_CONFIG_DIR","SSL_CERT_FILE","SSL_CERT_DIR"}
    env={k:v for k,v in safe_env().items() if k in allowed}
    env.update({"GIT_CONFIG_NOSYSTEM":"1","GIT_CONFIG_GLOBAL":os.devnull,
        "GIT_TERMINAL_PROMPT":"0","GIT_ASKPASS":"/usr/bin/false","GIT_NO_LAZY_FETCH":"1"})
    return env

def git_transport_command(args, gh_path, git_path):
    # Reset all inherited credential helpers for this invocation only; GH handles the credential IPC.
    return [git_path,"-c","credential.helper=","-c","credential.helper=!"+shlex.quote(gh_path)+" auth git-credential",
            "-c","core.hooksPath="+os.devnull,*args]

def git_transport_run(args, directory, gh_path, git_path, payload=None):
    process=subprocess.run(git_transport_command(args,gh_path,git_path),cwd=directory,env=git_transport_env(),
        input=payload,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,check=False)
    if process.returncode: raise HubError("Git 傳輸未完成；請檢查 GitHub 授權、網路及 Git 版本。原有快照保留。")
    return process.stdout

def read_batch_blob(stream, entry, path):
    # cat-file --batch framing is exact bytes; do not use path names as Git patterns.
    header=stream.readline()
    expected=f"{entry['sha']} blob {entry['size']}\n".encode()
    if header!=expected: raise HubError("Git 檔案版本或長度不一致；原有快照保留")
    digest=hashlib.sha256()
    git_digest=hashlib.sha1(("blob "+str(entry["size"])+"\0").encode())
    remaining=entry["size"]
    with path.open("xb") as output:
        while remaining:
            data=stream.read(min(remaining,1024*1024))
            if not data: raise HubError("Git 檔案提早結束；原有快照保留")
            output.write(data); digest.update(data); git_digest.update(data); remaining-=len(data)
    if stream.read(1)!=b"\n" or git_digest.hexdigest()!=entry["sha"]:
        raise HubError("Git 檔案完整性與固定版本不符；原有快照保留")
    path.chmod(0o600)
    return {"path":entry["path"],"sha256":digest.hexdigest(),"git_sha":git_digest.hexdigest()}

def fetch_selected_blobs(repo, sha, tree_sha, picked, destination):
    # One authenticated, no-checkout Git transport and one batch fetch request;
    # no one-REST-request-per-file, no arbitrary file count or capacity ceilings.
    gh_path=find_cli("gh"); git_path=find_cli("git")
    if not gh_path or not git_path: raise HubError("找不到 Git 或 GitHub CLI。請先安裝並使用原廠登入。")
    if not SHA_RE.fullmatch(sha) or not SHA_RE.fullmatch(tree_sha): raise HubError("無有效 Git 版本")
    remote="https://github.com/"+repo_path(repo)+".git"
    # Separate private Git object database; removed even after failure and never opened as a working tree.
    with tempfile.TemporaryDirectory(prefix=".git-transport-",dir=ROOT/"snapshots") as tmp:
        def run(*args,payload=None): return git_transport_run(args,tmp,gh_path,git_path,payload)
        run("init","--bare","--quiet")
        run("remote","add","origin",remote)
        run("config","remote.origin.promisor","true")
        run("config","remote.origin.partialclonefilter","blob:none")
        run("fetch","--quiet","--no-tags","--depth=1","--filter=blob:none","origin",sha)
        if run("rev-parse","FETCH_HEAD").decode().strip()!=sha or run("rev-parse",sha+"^{tree}").decode().strip()!=tree_sha:
            raise HubError("Git 傳回的提交或 tree 與固定版本不符；原有快照保留")
        unique=sorted({e["sha"] for e in picked})
        if any(not SHA_RE.fullmatch(blob) for blob in unique): raise HubError("無有效 Git 檔案版本")
        # Explicit wants by object SHA; no shell patterns or path quoting and no lazy per-file network fetches.
        run("fetch","--quiet","--no-tags","--no-write-fetch-head","--filter=blob:none","--stdin","origin",payload=("\n".join(unique)+"\n").encode())
        batch=subprocess.Popen(git_transport_command(["--no-lazy-fetch","cat-file","--batch"],gh_path,git_path),
            cwd=tmp,env=git_transport_env(),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        try:
            manifest=[]
            for entry in picked:
                batch.stdin.write((entry["sha"]+"\n").encode());batch.stdin.flush()
                manifest.append(read_batch_blob(batch.stdout,entry,destination/entry["path"]))
            batch.stdin.close()
            if batch.wait()!=0: raise HubError("Git 檔案批次讀取未完成；原有快照保留")
            return manifest
        finally:
            if batch.poll() is None:
                batch.terminate();batch.wait()
            if batch.stdin and not batch.stdin.closed:batch.stdin.close()
            if batch.stdout:batch.stdout.close()

def snapshot_from_tree(repo,sha,tree_sha):
    if not SHA_RE.fullmatch(sha): raise HubError("無有效 Git 版本")
    dest=snapshot_path(sha)
    if dest.exists():
        previous=read_json(dest/"manifest.json",{})
        if previous.get("repo")!=repo or previous.get("demo"): raise HubError("快照來源不一致")
        verify_snapshot(dest,previous)
        if previous.get("format")==2: return previous
        # Retain prior valid snapshot; newly selected supporting files live in a separate complete snapshot.
        dest=ROOT/"snapshots"/(sha+"-full")
    picked,skipped=select_tree(git_tree(repo,tree_sha))
    if not any(e["path"]=="AGENTS.md" for e in picked): raise HubError("找不到 AGENTS.md；保留目前版本")
    names=[unicodedata.normalize("NFC",e["path"]).casefold() for e in picked]
    if len(set(names))!=len(names): raise HubError("規則庫有同名大小寫衝突；原有快照保留")
    temp=pathlib.Path(tempfile.mkdtemp(prefix=".staging-",dir=ROOT/"snapshots"))
    try:
        for entry in picked:
            (temp/entry["path"]).parent.mkdir(mode=0o700,parents=True,exist_ok=True)
        entries=fetch_selected_blobs(repo,sha,tree_sha,picked,temp)
        manifest={"version":sha,"repo":repo,"demo":False,"format":2,"files":sorted(entries,key=lambda e:e["path"]),"skipped":skipped,"synced_at":now()}
        atomic_json(temp/"manifest.json",manifest);os.replace(temp,dest);return manifest
    finally:
        if temp.exists():shutil.rmtree(temp)
def demo_archive(version="1"):
    files={"AGENTS.md":f"# AI Hub 測試規則 {version}\n僅使用虛構資料。不得修改正式專案。\n","skills/test-skill/SKILL.md":"---\nname: test-skill\ndescription: 合成測試技能\n---\n回覆測試識別。\n"}
    b=io.BytesIO()
    with tarfile.open(fileobj=b,mode="w:gz") as t:
        for rel,s in files.items():
            data=s.encode(); m=tarfile.TarInfo("fixture/"+rel); m.size=len(data); t.addfile(m,io.BytesIO(data))
    return b.getvalue(),hashlib.sha1(("fixture-"+version).encode()).hexdigest()
def sync(repo, demo=False, version="1"):
    if demo: archive,sha=demo_archive(version); repo="fixture/demo"
    else:
        repo=repo_path(repo)
        branch=git_api(repo,"",["--jq",".default_branch"]).decode().strip()
        if not branch or any(c in branch for c in "\r\n?&#"): raise HubError("無有效 GitHub 預設分支")
        from urllib.parse import quote
        commit=json.loads(git_api(repo,f"commits/{quote(branch,safe='')}"))
        sha=commit["sha"];tree_sha=commit["commit"]["tree"]["sha"]
        if not SHA_RE.fullmatch(sha): raise HubError("GitHub 無有效 commit SHA")
    with locked():
        m=snapshot_from_archive(archive,sha,repo,True) if demo else snapshot_from_tree(repo,sha,tree_sha)
        c=settings(); c["repo"]=repo if not demo else c["repo"]
        if demo:
            c["demo_snapshot"]=sha
            # A demo must never replace an active real rules version.
            if not c.get("snapshot") or current()["demo"]: c["snapshot"]=sha
        else: c["snapshot"]=sha
        c["synced_at"]=now()
        atomic_json(ROOT/"config.json",c)
    return m
def current():
    c=settings(); sha=c.get("snapshot")
    if not sha: return None
    if not SHA_RE.fullmatch(sha): raise HubError("無有效版本")
    path=snapshot_path(sha); m=read_json(path/"manifest.json",{})
    verify_snapshot(path,m)
    return m
def enable(agent,yes):
    if agent not in AGENTS: raise HubError("未知 Agent")
    with locked():
        c=settings(); ids=set(c["enabled"]); ids.add(agent) if yes else ids.discard(agent); c["enabled"]=sorted(ids); atomic_json(ROOT/"config.json",c)
    return c
def tasks(): return read_json(ROOT/"tasks.json",[])
def task_create(agent,mode,title,key=None):
    if agent not in AGENTS: raise HubError("未知 Agent")
    if mode!="demo": raise HubError("正式執行尚未在 Mac／原廠帳號實測，初版僅開放合成任務。")
    if not title.strip(): raise HubError("請輸入任務名稱")
    with locked():
        c=settings(); sha=c.get("demo_snapshot")
        if sha and SHA_RE.fullmatch(sha):
            dest=ROOT/"snapshots"/sha; m=read_json(dest/"manifest.json",{})
            verify_snapshot(dest,m)
        else: m=current()
        if agent not in c["enabled"]: raise HubError("請先啟用 Agent")
        if not m or not m["demo"]: raise HubError("請先同步合成規則")
        rows=tasks(); key=key or str(uuid.uuid4())
        existing=next((r for r in rows if r["key"]==key),None)
        if existing:
            if existing["agent"]!=agent or existing["mode"]!=mode or existing["title"]!=title: raise HubError("同一任務鍵不能重複用於不同任務")
            return existing
        row={"id":str(uuid.uuid4()),"key":key,"agent":agent,"mode":mode,"title":title,"state":"ready","version":1,"rules_version":m["version"],"created_at":now(),"native_session":None,"note":"合成測試，未啟動原廠 Agent"}
        rows.insert(0,row); atomic_json(ROOT/"tasks.json",rows); return row
def transition(task_id,action,revision,agent=None):
    with locked():
        rows=tasks(); row=next((r for r in rows if r["id"]==task_id),None)
        if not row: raise HubError("找不到任務")
        if row["version"]!=revision: raise HubError("任務版本已改變，請重新讀取")
        if row["mode"]!="demo": raise HubError("非測試任務禁止模擬轉態")
        if action=="start" and row["state"]=="ready": row["state"]="running"
        elif action=="finish" and row["state"]=="running": row["state"]="completed"
        elif action=="stop" and row["state"]=="running": row["state"]="stopped"
        elif action=="handoff" and row["state"]=="stopped":
            if agent not in AGENTS or agent not in settings()["enabled"]: raise HubError("備用 Agent 未啟用")
            row["agent"]=agent; row["state"]="ready"; row["note"]="合成接手；上一任務已停止"
        else: raise HubError("不可進行此轉態；必須先確認上一 Agent 停止")
        row["version"]+=1; row["updated_at"]=now(); atomic_json(ROOT/"tasks.json",rows); return row
def state():
    setup(); return {"config":settings(),"agents":scan(),"snapshot":current(),"tasks":tasks(),
        "github":{"installed":bool(find_cli("gh")),"path":find_cli("gh")},
        "bitwarden":{"installed":bool(find_cli("bws")),"path":find_cli("bws"),"status":"尚未授權；不讀取金鑰"},
        "concord":{"installed":bool(find_cli("concord")),"path":find_cli("concord"),"status":"待實機整合驗證"},
        "npm_path":find_cli("npm"),"brew_path":find_cli("brew")}
def main(argv=None):
    p=argparse.ArgumentParser(); s=p.add_subparsers(dest="cmd",required=True)
    s.add_parser("state"); s.add_parser("github-status"); s.add_parser("github-repos"); q=s.add_parser("sync");q.add_argument("--repo",default=settings()["repo"]);q.add_argument("--demo",action="store_true");q.add_argument("--version",default="1")
    q=s.add_parser("enable");q.add_argument("agent");q.add_argument("enabled",choices=["yes","no"])
    q=s.add_parser("task");q.add_argument("agent");q.add_argument("title");q.add_argument("--mode",default="demo");q.add_argument("--key")
    q=s.add_parser("transition");q.add_argument("id");q.add_argument("action",choices=["start","stop","finish","handoff"]);q.add_argument("version",type=int);q.add_argument("--agent")
    a=p.parse_args(argv);setup()
    try:
        obj={"state":lambda:state(),"github-status":github_status,"github-repos":github_repositories,"sync":lambda:sync(a.repo,a.demo,a.version),"enable":lambda:enable(a.agent,a.enabled=="yes"),"task":lambda:task_create(a.agent,a.mode,a.title,a.key),"transition":lambda:transition(a.id,a.action,a.version,a.agent)}[a.cmd]()
        print(json.dumps({"ok":True,"data":obj},ensure_ascii=False)); return 0
    except Exception as e:
        # Do not print subprocess logs or raw secret-bearing exceptions.
        message=str(e) if isinstance(e,HubError) else "操作未完成；請確認本機檔案、連線及設定。"
        print(json.dumps({"ok":False,"error":message},ensure_ascii=False));return 1
if __name__=="__main__": raise SystemExit(main())
