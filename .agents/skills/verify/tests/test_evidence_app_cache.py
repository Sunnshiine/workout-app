from evidence_support import *  # noqa: F401,F403
from evidence_lane import *  # noqa: F401,F403


class AppCache(Lane):
    def setUp(self):
        super().setUp()
        self.slot = self.cache / "slot"

    def entries(self):
        return sorted(p.name for p in self.cache.iterdir())

    def worktrees(self):
        return [line for line in self.git("worktree", "list", "--porcelain").splitlines() if line.startswith("worktree ")]

    def install_held_in_its_build(self, commit):
        install = subprocess.Popen([str(self.verify_path), "install", commit], cwd=str(self.checkout),
                                   env=self.environment({"STUB_BUILD_HOLD": "1"}), start_new_session=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
        for _ in range(100):
            if (self.tmp / "building").exists() or install.poll() is not None:
                break
            time.sleep(0.1)
        return install

    def test_install_builds_a_commit_once_and_every_later_install_reuses_it(self):
        self.assertEqual(self.verify("install", self.a[:7]),
                         (0, self.cached_build(b"v1\n", self.a) + "\n", self.building(self.a)))
        self.assertEqual([call for call in self.calls() if call.startswith("xcodebuild")], [
            "xcodebuild build -project {c}/slot/src/WorkoutTracker.xcodeproj -scheme WorkoutTracker "
            "-destination platform=iOS Simulator,id={sim} -derivedDataPath {c}/slot/dd -skipPackagePluginValidation "
            "-skipMacroValidation CODE_SIGNING_ALLOWED=NO".format(c=self.cache, a=self.a, sim=self.sim)
            + cache_settings(self.tmp / "home") + lean_settings()])
        self.assertEqual(self.entries(), [self.a, self.a + ".lock", "logs", "slot", "slot.lock"],
                         "the abbreviated SHA keys the full one, and the build slot stays for the next commit")
        self.assertEqual((self.cache / self.a / "WorkoutTracker.app" / "verify-stamp").read_text(),
                         "commit=%s\ndirty=0\norigin=cache\ncode_sha256=%s\n" % (self.a, bundle_hash(b"v1\n")))
        self.assertEqual(self.worktrees(), ["worktree %s" % self.checkout, "worktree %s" % (self.slot / "src")])
        self.assertEqual(self.verify("install", self.a), (0, self.cached_build(b"v1\n", self.a) + "\n", ""))
        self.assertEqual([call for call in self.calls() if call.startswith("xcodebuild")], [], "a hit builds nothing")

    def test_two_installs_of_one_commit_at_once_build_it_once(self):
        first = self.install_held_in_its_build(self.a)
        self.assertTrue((self.tmp / "building").exists(), "the first install never reached its build")
        waited = self.tmp / "second.err"
        with open(str(waited), "w") as err:
            second = subprocess.Popen([str(self.verify_path), "install", self.a], cwd=str(self.checkout),
                                      env=self.environment({"SIM": self.other_sim, "SIMLOCK_AGENT_ID": "other-agent",
                                                            "STUB_BUILD_HOLD": "1"}),
                                      start_new_session=True, stdout=subprocess.PIPE, stderr=err, universal_newlines=True)
        wait_line = "waiting for another build of %s into the app cache (lsof %s/%s.lock lists it)\n" % (
            self.a[:8], self.cache, self.a)
        for _ in range(100):
            if waited.read_text() == wait_line or second.poll() is not None:
                break
            time.sleep(0.1)
        (self.tmp / "release").touch()
        first_out, first_err = first.communicate(timeout=30)
        second_out, _ = second.communicate(timeout=30)
        self.assertEqual((first.returncode, first_out, first_err), (0, self.cached_build(b"v1\n", self.a) + "\n",
                                                                    self.building(self.a)))
        self.assertEqual((second.returncode, second_out, waited.read_text()),
                         (0, self.cached_build(b"v1\n", self.a) + "\n", wait_line))
        self.assertEqual(len([call for call in self.calls() if call.startswith("xcodebuild")]), 1)

    def test_a_failed_build_publishes_nothing_and_the_next_install_builds_it(self):
        self.assertEqual(self.verify("install", self.a, STUB_BUILD_FAIL="1"), (65, "", self.building(self.a) + (
            "error: stub compile error\n** BUILD FAILED **\nbuild log: {c}/logs/{a}.log\napp on {sim} unchanged: nothing "
            "installed; this install wanted {a8} from the app cache, and its build failed\n").format(
                c=self.cache, a=self.a, sim=self.sim, a8=self.a[:8])))
        self.assertEqual(self.entries(), [self.a + ".lock", "logs", "slot.lock"], "no entry, and no slot to build on")
        self.assertEqual(self.worktrees(), ["worktree %s" % self.checkout])
        self.assertEqual(self.verify("install", self.a), (0, self.cached_build(b"v1\n", self.a) + "\n", self.building(self.a)))

    def killed_build(self, commit):
        install = self.install_held_in_its_build(commit)
        self.addCleanup(install.communicate)
        self.assertTrue((self.tmp / "building").exists(), "the install never reached its build")
        os.killpg(install.pid, signal.SIGKILL)
        install.wait()
        (self.tmp / "building").unlink()
        self.assertEqual(self.entries(), [commit + ".lock", "logs", "slot", "slot.lock"])

    def test_the_next_commit_builds_on_the_slots_derived_data_with_nothing_of_the_last_checkout(self):
        self.verify("install", self.a)
        kept = self.slot / "dd" / "kept"
        kept.touch()
        src = self.slot / "src"
        (src / "App" / "Main.swift").write_text("edited in the slot\n")
        (src / "App" / "Untracked.swift").touch()
        (src / ".build").mkdir()
        (src / "Secrets.xcconfig").write_text("STALE = 1\n")
        self.assertEqual(self.verify("install", self.b), (0, "replaced %s\n%s\n" % (
            self.cached_build(b"v1\n", self.a), self.cached_build(b"v2\n", self.b)), self.building(self.b)))
        self.assertTrue(kept.exists(), "the second commit builds on the first one's DerivedData")
        self.assertEqual(self.git("rev-parse", "HEAD", cwd=src), self.b)
        self.assertEqual(self.git("status", "--porcelain", "--ignored", cwd=src), "!! Secrets.xcconfig")
        self.assertEqual((src / "Secrets.xcconfig").read_text(), "", "the secrets are copied afresh for each build")
        self.assertEqual((self.cache / self.b / "WorkoutTracker.app" / "verify-stamp").read_text(),
                         "commit=%s\ndirty=0\norigin=cache\ncode_sha256=%s\n" % (self.b, bundle_hash(b"v2\n")))

    def test_a_build_that_makes_no_app_never_publishes_the_last_commits(self):
        self.verify("install", self.a)
        code, out, _ = self.verify("install", self.b, STUB_BUILD_NO_APP="1")
        self.assertNotEqual((code, out), (0, self.cached_build(b"v1\n", self.b) + "\n"))
        self.assertNotEqual(code, 0)
        self.assertFalse((self.cache / self.b).exists())
        self.assertEqual(self.verify("install", self.b)[0], 0)

    def test_two_commits_at_once_build_one_after_the_other_in_the_slot(self):
        first = self.install_held_in_its_build(self.a)
        self.assertTrue((self.tmp / "building").exists(), "the first install never reached its build")
        waited = self.tmp / "second.err"
        with open(str(waited), "w") as err:
            second = subprocess.Popen([str(self.verify_path), "install", self.b], cwd=str(self.checkout),
                                      env=self.environment({"SIM": self.other_sim, "SIMLOCK_AGENT_ID": "other-agent"}),
                                      start_new_session=True, stdout=subprocess.PIPE, stderr=err, universal_newlines=True)
        wait_line = ("waiting for the build of another commit into the app cache, then building %s (lsof %s.lock lists it)\n"
                     % (self.b[:8], self.slot))
        for _ in range(100):
            if waited.read_text() == wait_line or second.poll() is not None:
                break
            time.sleep(0.1)
        self.assertEqual(waited.read_text(), wait_line)
        self.assertEqual(len([call for call in self.calls() if call.startswith("xcodebuild")]), 1)
        (self.tmp / "release").touch()
        first_out, _ = first.communicate(timeout=30)
        second_out, _ = second.communicate(timeout=30)
        self.assertEqual((first.returncode, first_out), (0, self.cached_build(b"v1\n", self.a) + "\n"))
        self.assertEqual((second.returncode, second_out, waited.read_text()),
                         (0, self.cached_build(b"v2\n", self.b) + "\n", wait_line + self.building(self.b)))

    def test_a_slot_git_cannot_move_is_made_again(self):
        self.verify("install", self.a)
        (self.slot / "dd" / "kept").touch()
        Path(self.git("rev-parse", "--path-format=absolute", "--git-path", "index.lock", cwd=self.slot / "src")).touch()
        self.assertEqual(self.verify("install", self.b)[1].splitlines()[-1], self.cached_build(b"v2\n", self.b))
        self.assertFalse((self.slot / "dd" / "kept").exists())

    def test_an_install_sweeps_the_scratch_a_killed_build_left_before_the_slot(self):
        left = self.cache / (self.a + ".build")
        self.git("worktree", "add", "-q", "--detach", str(left / "src"), self.a)
        (self.cache / (self.a + ".tmp")).mkdir()
        self.assertEqual(self.verify("install", self.b)[0], 0)
        self.assertEqual(self.entries(), sorted([self.a + ".lock", self.b, self.b + ".lock", "logs", "slot", "slot.lock"]))
        self.assertEqual(self.worktrees(), ["worktree %s" % self.checkout, "worktree %s" % (self.slot / "src")])

    def test_a_killed_installs_lock_frees_when_its_build_exits_though_git_leaves_processes_behind(self):
        real = [os.environ.get("GIT_CONFIG_GLOBAL") or os.path.expanduser("~/.gitconfig"),
                os.path.expanduser("~/.config/git/config")]
        hooks = self.tmp / "hooks"
        hooks.mkdir()
        (hooks / "post-checkout").write_text('#!/bin/sh\nsleep 60 >/dev/null 2>&1 &\necho $! >> "%s"\n'
                                             % (self.tmp / "hook-pids"))
        (hooks / "post-checkout").chmod(0o755)
        (self.tmp / "gitconfig").write_text("[include]\n%s[core]\n\tfsmonitor = true\n\thooksPath = %s\n"
                                            % ("".join("\tpath = %s\n" % path for path in real), hooks))
        (self.tmp / "bin" / "bash").symlink_to("/bin/bash")
        locks = [str(self.cache / (self.a + ".lock")), str(self.cache / "slot.lock")]
        if shutil.which("lsof"):
            self.addCleanup(subprocess.run, ["sh", "-c", 'lsof -t "$@" | xargs kill -9', "sh"] + locks,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        install = self.install_held_in_its_build(self.a)
        self.addCleanup(install.communicate)
        self.addCleanup(subprocess.run, ["sh", "-c", 'kill -9 $(cat "$0") 2>/dev/null', str(self.tmp / "hook-pids")])
        self.assertTrue((self.tmp / "building").exists(), "the install never reached its build")
        os.kill(install.pid, signal.SIGKILL)
        (self.tmp / "release").touch()
        install.wait()
        after = subprocess.Popen([str(self.verify_path), "install", self.a], cwd=str(self.checkout),
                                 env=self.environment({}), start_new_session=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True)
        try:
            out, _ = after.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(after.pid, signal.SIGKILL)
            after.communicate()
            self.fail("the next install still waits on a lock 20 s after the killed install's build exited")
        self.assertEqual((after.returncode, out), (0, self.cached_build(b"v1\n", self.a) + "\n"))

    def test_the_next_install_builds_in_the_slot_a_killed_build_left(self):
        for commit, code in [(self.a, b"v1\n"), (self.b, b"v2\n")]:
            with self.subTest(after_kill=commit):
                shutil.rmtree(str(self.cache), ignore_errors=True)
                self.git("worktree", "prune")
                self.killed_build(self.a)
                kept = self.slot / "dd" / "kept"
                kept.parent.mkdir(exist_ok=True)
                kept.touch()
                self.assertEqual(self.verify("install", commit)[1].splitlines()[-1], self.cached_build(code, commit))
                self.assertTrue(kept.exists(), "the killed build's DerivedData is built on, not recreated")

    def test_a_commit_the_repo_does_not_know_is_refused_before_any_simulator(self):
        self.assertEqual(self.verify("install", "0badc0de"),
                         (2, "", "0badc0de names no single commit in this repo (unknown or ambiguous)\n"))
        self.assertEqual(self.calls(), [])


class EvidenceBase(Lane):
    def setUp(self):
        super().setUp()
        self.verify("build")

    def test_a_branchs_runs_land_in_the_main_checkout_under_the_branch_name(self):
        self.git("checkout", "-q", "-b", "lane/x+y")
        self.assertEqual(self.verify("launch", "session", VERIFY_RUN="lane-1"),
                         (0, self.launched(self.worktree_build(b"v2\n", self.b), lane="lane-x-y"), ""))

    def test_a_detached_worktrees_runs_land_under_its_directory_name(self):
        self.git("checkout", "-q", "--detach")
        self.assertEqual(self.verify("launch", "session", VERIFY_RUN="lane-1"),
                         (0, self.launched(self.worktree_build(b"v2\n", self.b), lane="detached-checkout"), ""))

    def test_verify_evidence_names_the_parent_of_the_run_directories(self):
        elsewhere = self.tmp / "elsewhere"
        code, out, err = self.verify("launch", "session", VERIFY_RUN="lane-1", VERIFY_EVIDENCE=str(elsewhere))
        self.assertEqual((code, out.splitlines()[-1], err), (0, "evidence %s/lane-1" % elsewhere, ""))

    def test_a_linked_worktrees_runs_land_in_the_main_checkout_so_they_outlive_it(self):
        linked = self.tmp / "linked"
        self.git("worktree", "add", "-q", "-b", "lane/linked", str(linked))
        verify = self.link_verify(linked)
        self.assertEqual(self.verify("diff", "01-before", "02-after-log", verify=verify, VERIFY_RUN="lane-1"), (1, "", (
            "no evidence directory for this run in %s; name one: VERIFY_RUN=<run> %s diff ...\nrecent runs:\n"
        ) % (self.checkout / ".claude" / "work" / "evidence" / "lane-linked", verify)))
