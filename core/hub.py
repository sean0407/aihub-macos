#!/usr/bin/env python3
"""AI Hub's local control plane. No web listener, no stored model credentials."""
from __future__ import annotations
import argparse, contextlib, datetime, hashlib, io, json, os, pathlib, re, shutil, subprocess, sys, tarfile, tempfile, uuid
from typing import Any

ROOT=pathlib.Path(os.environ.get("AIHUB_HOME",str(pathlib.Path.home()/"Library/Application Support/AIHub"))).expanduser()
AGENTS={"claude": ("Claude Code","claude"), "codex":("Codex","codex"),"grok":("Grok Build","grok"),"muse":("Muse Code","muse")}
REPO_RE=re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SHA_RE=re.compile(r"^[a-f0-9]{40}$")
MAX_ARCHIVE=80*1024*1024
MAX_FILE=512*1024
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
    if not binary: return {"installed":False,"status":"missing","account":None,"path":None}
    try:
        p=subprocess.run([binary,"api","--hostname","github.com","user","--jq",".login"],env=safe_env(),capture_output=True,timeout=12,check=False)
        login=p.stdout.decode("utf-8",errors="replace").strip()
        if p.returncode==0 and re.fullmatch(r"[A-Za-z0-9-]{1,39}",login):
            return {"installed":True,"status":"connected","account":login,"path":binary}
        # Never surface stderr (may contain credentials). Avoid treating network failure as logout.
        auth=subprocess.run([binary,"auth","status","--hostname","github.com"],env=safe_env(),capture_output=True,timeout=8,check=False)
        return {"installed":True,"status":"unverified" if auth.returncode==0 else "login_required","account":None,"path":binary}
    except (OSError,subprocess.TimeoutExpired):
        return {"installed":True,"status":"unverified","account":None,"path":binary}
def github_repositories():
    status=github_status()
    if status["status"]!="connected": raise HubError("先完成 GitHub 登入並重新檢查。")
    raw=gh(["repo","list",status["account"],"--limit","100","--json","nameWithOwner,visibility"],timeout=20)
    rows=json.loads(raw)
    return [{"name":repo_path(r["nameWithOwner"]),"visibility":r["visibility"]} for r in rows if isinstance(r,dict) and isinstance(r.get("nameWithOwner"),str)]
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
    if len(payload)>MAX_ARCHIVE: raise HubError("規則庫超過預設大小上限")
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
                if not m.isfile() or m.size>MAX_FILE: raise HubError("規則庫包含不安全或過大的檔案")
                blob=t.extractfile(m).read()
                blob.decode("utf-8")
                if any(x["path"]==rel for x in entries): raise HubError("規則庫含重複檔案")
                if len(entries)>3000: raise HubError("規則庫檔案數過多")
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
def verify_snapshot(path, manifest):
    for entry in manifest.get("files",[]):
        p=path/entry["path"]
        if not p.is_file() or p.is_symlink() or hashlib.sha256(p.read_bytes()).hexdigest()!=entry["sha256"]: raise HubError("快照完整性檢查失敗")
    if not manifest.get("files"): raise HubError("無有效快照")
def demo_archive(version="1"):
    files={"AGENTS.md":f"# AI Hub 測試規則 {version}\n僅使用虛構資料。不得修改正式專案。\n","skills/test-skill/SKILL.md":"---\nname: test-skill\ndescription: 合成測試技能\n---\n回覆測試識別。\n"}
    b=io.BytesIO()
    with tarfile.open(fileobj=b,mode="w:gz") as t:
        for rel,s in files.items():
            data=s.encode(); m=tarfile.TarInfo("fixture/"+rel); m.size=len(data); t.addfile(m,io.BytesIO(data))
    return b.getvalue(),hashlib.sha1(("fixture-"+version).encode()).hexdigest()
def sync(repo, demo=False, version="1"):
    if not demo: repo=repo_path(repo)
    if demo: archive,sha=demo_archive(version); repo="fixture/demo"
    else:
        branch=gh(["api","--hostname","github.com",f"repos/{repo}","--jq",".default_branch"]).decode().strip()
        if not branch or len(branch)>200 or any(c in branch for c in "\r\n?&#"): raise HubError("無有效 GitHub 預設分支")
        from urllib.parse import quote
        sha=gh(["api","--hostname","github.com",f"repos/{repo}/commits/{quote(branch,safe='')}","--jq",".sha"]).decode().strip()
        if not SHA_RE.fullmatch(sha): raise HubError("GitHub 無有效 commit SHA")
        archive=gh(["api","--hostname","github.com",f"repos/{repo}/tarball/{sha}"],timeout=180)
    with locked():
        m=snapshot_from_archive(archive,sha,repo,demo)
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
    path=ROOT/"snapshots"/sha; m=read_json(path/"manifest.json",{})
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
    if not title.strip() or len(title)>256: raise HubError("請輸入 1–256 字的任務名稱")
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
