import sys, tempfile, pathlib, unittest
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
if __name__=="__main__":unittest.main()
