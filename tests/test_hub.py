import sys, tempfile, pathlib, unittest, subprocess, os
from unittest.mock import patch
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/"core"))
import hub
class HubTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        hub.ROOT=pathlib.Path(self.tmp.name)
        hub.setup()
    def tearDown(self): self.tmp.cleanup()
    def setup_demo(self):
        hub.sync("example/rules",True);hub.enable("claude",True);hub.enable("codex",True)
    def test_demo_snapshot(self):
        self.setup_demo(); self.assertEqual(len(hub.current()["files"]),2);self.assertTrue(hub.current()["demo"])
    def test_version_pinned(self):
        self.setup_demo(); t=hub.task_create("claude","demo","test","one")
        hub.sync("example/rules",True,"2")
        self.assertNotEqual(t["rules_version"],hub.current()["version"])
        self.assertEqual(t["rules_version"],hub.tasks()[0]["rules_version"])
    def test_idempotence(self):
        self.setup_demo(); a=hub.task_create("claude","demo","test","one")
        b=hub.task_create("claude","demo","test","one");self.assertEqual(a["id"],b["id"])
        with self.assertRaises(hub.HubError):hub.task_create("codex","demo","different","one")
        self.assertEqual(len(hub.tasks()),1)
    def test_handoff_requires_stopped(self):
        self.setup_demo();t=hub.task_create("claude","demo","test")
        t=hub.transition(t["id"],"start",1)
        with self.assertRaises(hub.HubError):hub.transition(t["id"],"handoff",2,"codex")
        t=hub.transition(t["id"],"stop",2)
        t=hub.transition(t["id"],"handoff",3,"codex")
        self.assertEqual(t["agent"],"codex");self.assertEqual(t["state"],"ready")
    def test_stale_version(self):
        self.setup_demo();t=hub.task_create("claude","demo","test");hub.transition(t["id"],"start",1)
        with self.assertRaises(hub.HubError):hub.transition(t["id"],"stop",1)
    def test_live_is_blocked(self):
        self.setup_demo()
        with self.assertRaises(hub.HubError):hub.task_create("claude","cloud","test")
    def test_disabled_agent(self):
        self.setup_demo();hub.enable("claude",False)
        with self.assertRaises(hub.HubError):hub.task_create("claude","demo","test")
    def test_snapshot_tamper(self):
        self.setup_demo(); f=hub.ROOT/"snapshots"/hub.current()["version"]/"AGENTS.md";f.write_text("tampered")
        with self.assertRaises(hub.HubError):hub.current()
    def test_traversal(self):
        self.assertFalse(hub.valid_member("root/../AGENTS.md"))
        self.assertFalse(hub.valid_member("/root/AGENTS.md"))
    def test_repo_scope(self):
        with self.assertRaises(hub.HubError):hub.repo_path("../../../secret")
    def test_github_status_reports_verified_account(self):
        with patch.object(hub,"find_cli",return_value="/fake/gh"),patch.object(hub.subprocess,"run",return_value=subprocess.CompletedProcess([],0,b"example-user\n",b"private token")) as run:
            result=hub.github_status()
            self.assertEqual(result["account"],"example-user")
            self.assertEqual(result["status"],"connected")
            self.assertNotIn("private token",str(result))
            self.assertEqual(run.call_args.args[0][1:6],["api","--hostname","github.com","user","--jq"])
    def test_github_status_missing_cli(self):
        with patch.object(hub,"find_cli",return_value=None):
            self.assertEqual(hub.github_status()["status"],"missing")
    def test_github_status_never_displays_failed_output(self):
        with patch.object(hub,"find_cli",return_value="/fake/gh"),patch.object(hub.subprocess,"run",return_value=subprocess.CompletedProcess([],1,b"secret text",b"secret error")):
            result=hub.github_status()
            self.assertEqual(result["status"],"login_required")
            self.assertNotIn("secret",str(result))
    def test_github_repos_requires_verified_login(self):
        with patch.object(hub,"github_status",return_value={"status":"unverified"}):
            with self.assertRaises(hub.HubError):hub.github_repositories()
    def test_demo_preserves_real_snapshot(self):
        raw,sha=hub.demo_archive("real-test")
        m=hub.snapshot_from_archive(raw,sha,"example/rules",False)
        c=hub.settings();c.update(repo="example/rules",snapshot=m["version"]);hub.atomic_json(hub.ROOT/"config.json",c)
        self.setup_demo()
        self.assertEqual(hub.current()["version"],sha)
        self.assertFalse(hub.current()["demo"])
        demo=hub.task_create("claude","demo","example")
        self.assertNotEqual(demo["rules_version"],sha)
    def test_auth_env_does_not_forward_model_tokens(self):
        with patch.dict(os.environ,{"GH_TOKEN":"dummy","OPENAI_API_KEY":"dummy","BWS_ACCESS_TOKEN":"dummy","GH_HOST":"other.invalid"}):
            self.assertFalse(set(["GH_TOKEN","OPENAI_API_KEY","BWS_ACCESS_TOKEN","GH_HOST"]) & set(hub.safe_env()))
if __name__=="__main__":unittest.main()
