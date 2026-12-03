"""Real local Git repositories exercise the persistent phone checkout."""

import importlib.util
import ctypes
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "assist-web-git-helper.py"
SPEC = importlib.util.spec_from_file_location("assist_web_git_helper", SCRIPT)
helper = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(helper)


def git(*args, cwd=None):
    result = subprocess.run(["git", *map(str, args)], cwd=cwd, check=True,
                            capture_output=True, text=True)
    return result.stdout.strip()


def commit(root, name, body):
    (root / name).write_text(body)
    git("add", name, cwd=root)
    git("-c", "user.name=Test", "-c", "user.email=test@localhost",
        "commit", "-m", name, cwd=root)
    return git("rev-parse", "HEAD", cwd=root)


class WorkspacePromotionTest(unittest.TestCase):
    def test_old_cache_setting_before_package_load_is_preserved(self):
        expression = ("(progn (setq emacsos-assist-web-git-cache-directory "
                      "\"/tmp/custom-before-load\") (require 'assist-web-git) "
                      "(princ emacsos-assist-web-git-legacy-directory))")
        result = subprocess.run(["emacs", "-Q", "--batch", "-L", str(SCRIPT.parent),
                                 "--eval", expression], check=True, capture_output=True,
                                text=True)
        self.assertEqual(result.stdout, "/tmp/custom-before-load")

    def test_native_promotion_does_not_replace_existing_destination(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stage = root / "stage"
            stage.mkdir()
            (stage / "local").write_text("stage")
            destination = root / "destination"
            for kind in ("file", "directory", "symlink"):
                with self.subTest(kind=kind):
                    if kind == "file":
                        destination.write_text("keep")
                    elif kind == "directory":
                        destination.mkdir()
                    else:
                        destination.symlink_to(stage, target_is_directory=True)
                    with self.assertRaisesRegex(helper.Refusal, "already exists"):
                        helper.promote_workspace(stage, destination)
                    self.assertTrue((stage / "local").exists())
                    if kind == "directory":
                        destination.rmdir()
                    else:
                        destination.unlink()
            helper.promote_workspace(stage, destination)
            self.assertEqual((destination / "local").read_text(), "stage")

    def test_darwin_exclusive_rename_binding(self):
        from unittest.mock import Mock
        rename = Mock(return_value=0)
        with patch.object(helper.sys, "platform", "darwin"), \
                patch.object(ctypes, "CDLL", return_value=Mock(renamex_np=rename)):
            helper.promote_workspace(Path("stage"), Path("destination"))
            rename.assert_called_once_with(b"stage", b"destination", 4)
            self.assertEqual(rename.argtypes,
                             (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint))
            rename.return_value = -1
            with patch.object(ctypes, "get_errno", return_value=errno.EEXIST):
                with self.assertRaisesRegex(helper.Refusal, "local work preserved"):
                    helper.promote_workspace(Path("stage"), Path("destination"))


class CheckoutTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="assist-git-test-")
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        self.source, seed, self.phone = (root / name for name in
                                         ("source.git", "seed", "phone"))
        self.workspaces = root / "workspaces"
        self.workspaces.mkdir(mode=0o700)
        git("init", "--bare", self.source)
        git("init", "-b", "main", seed)
        commit(seed, "README", "initial\n")
        git("remote", "add", "origin", self.source, cwd=seed)
        git("push", "origin", "main", cwd=seed)
        git("switch", "-c", "assist/thread", cwd=seed)
        git("push", "origin", "assist/thread", cwd=seed)
        git("clone", "--no-hardlinks", "-b", "assist/thread", self.source, self.phone)
        environment = {"PATH": "/usr/bin:/bin", "HOME": str(root),
                       "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                       "GIT_NO_REPLACE_OBJECTS": "1", "GIT_TERMINAL_PROMPT": "0",
                       "GIT_SSH_COMMAND": "ssh -F /dev/null", "LC_ALL": "C"}
        self.real_configuration = helper.configuration
        self.real_configured_source = helper.configured_source
        self.configured = patch.object(helper, "configuration", return_value=
                                       (str(self.source), environment))
        self.configured.start()
        self.addCleanup(self.configured.stop)
        self.local_source = patch.object(helper, "configured_source",
                                         return_value=str(self.source))
        self.local_source.start()
        self.addCleanup(self.local_source.stop)
        self.request = {"action": "sync", "workspace_root": str(self.workspaces),
                        "repo_key": "a" * 20, "thread_id": "thread-1",
                        "branch": "assist/thread"}

    def assert_client_receipt(self, result, *, path=None, header=None, error=None,
                              cache=None):
        metadata = ("'(:tid \"thread-1\" :repo-key \"" + self.request["repo_key"]
                    + "\" :branch \"assist/thread\")")
        expression = ("(progn (require 'assist-web) (require 'assist-web-git) "
                      "(with-temp-buffer "
                      f"(setq emacsos-assist-web-git-workspace-directory {json.dumps(str(self.workspaces))} "
                      f"emacsos-assist-web-git-legacy-directory {json.dumps(str(cache or self.workspaces))} "
                      f"emacsos-assist-web-git--metadata {metadata}) "
                      "(emacsos-assist-web-git--receive (current-buffer) "
                      "emacsos-assist-web-git--metadata 0 "
                      f"{json.dumps(json.dumps(result))} 0 nil) "
                      f"(unless (equal (and (emacsos-assist-web-git-local-directory) "
                      f"(directory-file-name (emacsos-assist-web-git-local-directory))) "
                      f"{json.dumps(str(path)) if path else 'nil'}) "
                      "(error \"Client selected wrong checkout\")) "
                      f"(unless (equal emacsos-assist-web-git--unavailable "
                      f"{json.dumps(error) if error else 'nil'}) "
                      "(error \"Client missed helper error\")) "
                      + (f"(unless (string-match-p {json.dumps(header)} "
                         "(emacsos-assist-web-git--thread-header)) "
                         "(error \"Client missed Git status\")) " if header else "")
                      + "))")
        subprocess.run(["emacs", "-Q", "--batch", "-L", str(SCRIPT.parent),
                        "--eval", expression], capture_output=True, text=True, check=True)

    def test_read_only_head_inspection_named_detached_wrong_and_missing(self):
        missing = helper.inspect(self.request)
        self.assertIsNone(missing["local_oid"])
        self.assertTrue(missing["observed_at"])
        checkout = Path(helper.sync(self.request)["checkout_path"])
        (checkout / "untracked.txt").write_text("keep\n")
        index = (checkout / ".git" / "index").read_bytes()
        branch = git("rev-parse", "refs/heads/assist/thread", cwd=checkout)
        with patch.object(helper, "directory", side_effect=AssertionError("status created a directory")), \
                patch.object(helper, "configuration", side_effect=AssertionError("status loaded credentials")):
            named = helper.inspect(self.request)
        self.assertEqual((named["branch"], named["local_oid"], named["detached"]),
                         ("assist/thread", branch, False))
        self.assertTrue(named["observed_at"])
        self.assertEqual((checkout / ".git" / "index").read_bytes(), index)
        git("switch", "-c", "other", cwd=checkout)
        wrong = helper.inspect(self.request)
        self.assertEqual((wrong["branch"], wrong["local_oid"]), ("other", branch))
        git("checkout", "--detach", cwd=checkout)
        detached = helper.inspect(self.request)
        self.assertEqual((detached["branch"], detached["local_oid"], detached["detached"]),
                         (None, branch, True))
        self.assertEqual((checkout / ".git" / "index").read_bytes(), index)
        self.assertEqual((checkout / "untracked.txt").read_text(), "keep\n")

    def test_inspect_entrypoint_does_not_create_missing_legacy_root(self):
        legacy = self.workspaces / "missing" / "legacy"
        request = dict(self.request, action="inspect", legacy_root=str(legacy))
        stdin = io.TextIOWrapper(io.BytesIO(json.dumps(request).encode()))
        stdout = io.StringIO()
        with patch.object(helper.sys, "stdin", stdin), patch.object(helper.sys, "stdout", stdout):
            helper.main()
        self.assertTrue(json.loads(stdout.getvalue())["ok"])
        self.assertFalse(legacy.parent.exists())

    def test_inspect_reports_head_despite_sync_only_filter_policy(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        tip = git("rev-parse", "HEAD", cwd=checkout)
        git("config", "filter.spy.process", "/bin/false", cwd=checkout)
        self.assertEqual(helper.inspect(self.request)["local_oid"], tip)
        with self.assertRaises(helper.Refusal):
            helper.sync(self.request)

    def test_new_checkout_and_later_phone_push_fast_forward(self):
        first = helper.sync(self.request)
        checkout = Path(first["checkout_path"])
        self.assert_client_receipt(first, path=checkout, header="Git: assist/thread")
        self.assertTrue(checkout.is_relative_to(self.workspaces))
        self.assertEqual(git("rev-parse", "HEAD", cwd=checkout), first["thread_oid"])
        self.assertIsNone(first["pending"])
        phone_tip = commit(self.phone, "phone.txt", "explicit phone push\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        updated = helper.sync(self.request)
        self.assert_client_receipt(updated, path=checkout, header="Git: assist/thread")
        self.assertEqual(updated["local_oid"], phone_tip)
        self.assertEqual(updated["thread_oid"], phone_tip)
        self.assertEqual((checkout / "phone.txt").read_text(), "explicit phone push\n")
        self.assertEqual(git("rev-parse", "refs/remotes/origin/main", cwd=checkout),
                         first["main_oid"])

    def test_failed_initial_checkout_removes_stage_and_can_retry(self):
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        with patch.object(helper, "network_snapshot", side_effect=helper.Refusal("interrupted")):
            with self.assertRaisesRegex(helper.Refusal, "interrupted"):
                helper.sync(self.request)
        self.assertFalse(target.exists())
        self.assertEqual(list(target.parent.glob("." + target.name + ".initial-*")), [])
        recovered = helper.sync(self.request)
        self.assertTrue(recovered["ok"])
        self.assert_client_receipt(recovered, path=Path(recovered["checkout_path"]))

    def test_crash_leftover_stage_requires_inspection_without_duplication(self):
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        target.parent.mkdir()
        abandoned = target.parent / ("." + target.name + ".initial-old")
        abandoned.mkdir()
        (abandoned / "unfinished").write_text("preserve")
        with self.assertRaisesRegex(helper.Refusal, "local inspection"):
            helper.sync(self.request)
        self.assertEqual((abandoned / "unfinished").read_text(), "preserve")
        self.assertEqual(list(target.parent.glob("." + target.name + ".initial-*")),
                         [abandoned])

    def test_repeated_blob_paths_are_bounded_before_checkout(self):
        seed = Path(self.temporary.name) / "seed"
        blob = git("rev-parse", "HEAD:README", cwd=seed)
        for number in range(20):
            git("update-index", "--add", "--cacheinfo", "100644", blob,
                "copy-" + str(number), cwd=seed)
        git("-c", "user.name=Test", "-c", "user.email=test@localhost",
            "commit", "-m", "repeated blob", cwd=seed)
        git("push", "origin", "assist/thread", cwd=seed)
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        with patch.object(helper, "MAX_TREE_BYTES", 100):
            with self.assertRaisesRegex(helper.Refusal, "size bound"):
                helper.sync(self.request)
        self.assertFalse(target.exists())
        self.assertEqual(list(target.parent.glob("." + target.name + ".initial-*")), [])
        self.assertTrue(helper.sync(self.request)["ok"])

    def test_fast_forward_size_refusal_preserves_checkout(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        before = git("rev-parse", "HEAD", cwd=checkout)
        commit(self.phone, "later.txt", "later\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        with patch.object(helper, "MAX_TREE_BYTES", 8):
            with self.assertRaisesRegex(helper.Refusal, "size bound"):
                helper.sync(self.request)
        self.assertEqual(git("rev-parse", "HEAD", cwd=checkout), before)
        self.assertFalse((checkout / "later.txt").exists())

    def test_no_free_inodes_hold_before_initial_checkout(self):
        available = SimpleNamespace(f_files=1000, f_favail=0,
                                    f_bavail=1000000, f_frsize=4096)
        with patch.object(helper.os, "statvfs", return_value=available):
            with self.assertRaisesRegex(helper.Refusal, "inodes"):
                helper.sync(self.request)

    def test_deep_directory_tree_counts_checkout_inodes(self):
        seed = Path(self.temporary.name) / "seed"
        deep = seed.joinpath(*(f"level-{number}" for number in range(20)))
        deep.mkdir(parents=True)
        (deep / "empty").write_bytes(b"")
        git("add", ".", cwd=seed)
        git("-c", "user.name=Test", "-c", "user.email=test@localhost",
            "commit", "-m", "deep zero-byte tree", cwd=seed)
        git("push", "origin", "assist/thread", cwd=seed)
        with patch.object(helper, "MAX_TREE_ENTRIES", 10):
            with self.assertRaisesRegex(helper.Refusal, "size bound"):
                helper.sync(self.request)

    def test_ignored_local_attributes_hold_clean_fast_forward(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        before = git("rev-parse", "HEAD", cwd=checkout)
        (checkout / ".git" / "info").mkdir(exist_ok=True)
        with (checkout / ".git" / "info" / "exclude").open("a") as ignore:
            ignore.write("\n.gitattributes\n")
        (checkout / ".gitattributes").write_text("*.txt text eol=crlf\n")
        self.assertEqual(git("status", "--porcelain", cwd=checkout), "")
        commit(self.phone, "later.txt", "later\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        with self.assertRaisesRegex(helper.Refusal, "Local checkout transformations"):
            helper.sync(self.request)
        self.assertEqual(git("rev-parse", "HEAD", cwd=checkout), before)
        self.assertFalse((checkout / "later.txt").exists())

    def test_checkout_transform_attributes_require_manual_git(self):
        seed = Path(self.temporary.name) / "seed"
        commit(seed, ".gitattributes", "*.txt text eol=crlf\n")
        git("push", "origin", "assist/thread", cwd=seed)
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        with self.assertRaisesRegex(helper.Refusal, "explicit Git pull"):
            helper.sync(self.request)
        self.assertFalse(target.exists())
        self.assertEqual(list(target.parent.glob("." + target.name + ".initial-*")), [])
        commit(seed, ".gitattributes", "*.txt linguist-language=Python\n")
        git("push", "origin", "assist/thread", cwd=seed)
        self.assertTrue(helper.sync(self.request)["ok"])

    def test_local_filter_config_cannot_run_during_fast_forward(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        marker = Path(self.temporary.name) / "filter-ran"
        git("config", "filter.unsafe.smudge", "touch " + str(marker), cwd=checkout)
        commit(self.phone, "later.txt", "later\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        with self.assertRaisesRegex(helper.Refusal, "configuration"):
            helper.sync(self.request)
        self.assertFalse(marker.exists())
        self.assertFalse((checkout / "later.txt").exists())

    def test_dirty_and_unpushed_local_work_survive_refresh(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        (checkout / "draft.txt").write_text("unsaved phone edit\n")
        before_index = (checkout / ".git" / "index").read_bytes()
        remote = commit(self.phone, "remote.txt", "server or other phone commit\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        blocked = helper.sync(self.request)
        self.assertEqual(blocked["thread_oid"], remote)
        self.assertNotEqual(blocked["local_oid"], remote)
        self.assertTrue(blocked["dirty"])
        self.assertIn("local edits are unchanged", blocked["pending"])
        self.assertEqual((checkout / "draft.txt").read_text(), "unsaved phone edit\n")
        self.assertEqual((checkout / ".git" / "index").read_bytes(), before_index)
        (checkout / "draft.txt").unlink()
        local = commit(checkout, "local.txt", "not pushed\n")
        blocked = helper.sync(self.request)
        self.assertEqual(blocked["local_oid"], local)
        self.assertEqual(blocked["thread_oid"], remote)
        self.assertIn("diverged", blocked["pending"])
        self.assertEqual(git("rev-parse", "refs/heads/assist/thread", cwd=self.source),
                         remote)

    def test_clean_local_ahead_remains_ahead_after_refresh(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        local = commit(checkout, "local.txt", "unpushed\n")
        result = helper.sync(self.request)
        self.assertEqual(result["local_oid"], local)
        self.assertNotEqual(result["local_oid"], result["thread_oid"])
        self.assertFalse(result["dirty"])
        self.assertIn("not published", result["pending"])
        self.assertEqual(git("rev-parse", "HEAD", cwd=checkout), local)

    def test_checkout_local_config_cannot_redirect_credentialed_fetch(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        marker = Path(self.temporary.name) / "redirect-ran"
        git("config", "url.ext::sh -c 'touch " + str(marker) + "'.insteadOf",
            "refs/heads/", cwd=checkout)
        commit(self.phone, "later.txt", "later\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        self.assertTrue(helper.sync(self.request)["ok"])
        self.assertFalse(marker.exists())

    def test_checkout_ref_symlink_cannot_redirect_local_fast_forward(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        heads = checkout / ".git" / "refs" / "heads"
        for child in heads.iterdir():
            if child.is_dir():
                for leaf in child.iterdir():
                    leaf.unlink()
                child.rmdir()
            else:
                child.unlink()
        heads.rmdir()
        heads.symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(helper.Refusal, "bound directory"):
            helper.sync(self.request)
        self.assertEqual(list(outside.iterdir()), [])

    def test_checkout_core_worktree_cannot_redirect_local_fast_forward(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        git("config", "core.worktree", outside, cwd=checkout)
        with self.assertRaisesRegex(helper.Refusal, "configuration"):
            helper.sync(self.request)
        self.assertEqual(list(outside.iterdir()), [])

    def test_checkout_commondir_cannot_redirect_local_fast_forward(self):
        checkout = Path(helper.sync(self.request)["checkout_path"])
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        (checkout / ".git" / "commondir").write_text(str(outside) + "\n")
        with self.assertRaisesRegex(helper.Refusal, "metadata"):
            helper.sync(self.request)
        self.assertEqual(list(outside.iterdir()), [])

    def test_helper_termination_reaps_credentialed_git_child(self):
        root = Path(self.temporary.name)
        executable = root / "git"
        ready = root / "ready.fifo"
        os.mkfifo(ready, 0o600)
        executable.write_text(
            "#!/usr/bin/env python3\n"
            "import os, time\n"
            "with open(os.environ['READY_FIFO'], 'w') as connection:\n"
            "    connection.write(str(os.getpid()) + '\\n')\n"
            "time.sleep(30)\n")
        executable.chmod(0o700)
        code = (
            "import importlib.util, os, signal, sys\n"
            "spec = importlib.util.spec_from_file_location('helper', sys.argv[1])\n"
            "helper = importlib.util.module_from_spec(spec)\n"
            "spec.loader.exec_module(helper)\n"
            "signal.signal(signal.SIGTERM, helper.stop_on_signal)\n"
            "helper.git(['version'], dict(os.environ), seconds=30)\n")
        environment = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                           READY_FIFO=str(ready))
        descriptor = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
        try:
            process = subprocess.Popen([sys.executable, "-c", code, str(SCRIPT)],
                                       env=environment, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
            child = None
            try:
                readable, _, _ = select.select([descriptor], [], [], 5)
                self.assertTrue(readable, "Git child did not start")
                child = int(os.read(descriptor, 32))
                os.kill(process.pid, signal.SIGTERM)
                self.assertEqual(process.wait(timeout=5), 128 + signal.SIGTERM)
                with self.assertRaises(ProcessLookupError):
                    os.kill(child, 0)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
                if child is not None:
                    try:
                        os.kill(child, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
        finally:
            os.close(descriptor)

    def test_duplicate_repo_key_in_private_map_is_rejected(self):
        config = Path(self.temporary.name) / "config"
        config.mkdir(mode=0o700)
        key = self.request["repo_key"]
        (config / "assist-git-remotes.json").write_text(
            '{"' + key + '":"ssh://git@example.test/one.git","' + key
            + '":"ssh://git@example.test/two.git"}')
        (config / "assist-git-key").write_text("placeholder")
        (config / "assist-git-known-hosts").write_text("placeholder")
        for path in config.iterdir():
            os.chmod(path, 0o600)
        with patch.object(helper, "configured_source", self.real_configured_source):
            with self.assertRaisesRegex(helper.Refusal, "duplicate"):
                self.real_configuration(config, key)

    def test_missing_desktop_git_setup_names_only_fixed_files(self):
        config = Path(self.temporary.name) / "desktop-config"
        config.mkdir(mode=0o700)
        key = self.request["repo_key"]
        files = (
            ("assist-git-remotes.json", json.dumps({key: "ssh://git@example.test/repo.git"})),
            ("assist-git-key", "placeholder"),
            ("assist-git-known-hosts", "placeholder"),
        )
        with patch.object(helper, "configured_source", self.real_configured_source):
            for name, content in files:
                with self.assertRaisesRegex(helper.Refusal,
                                            "Desktop Git setup is missing " + name) as caught:
                    self.real_configuration(config, key)
                self.assertNotIn(str(config), str(caught.exception))
                target = config / name
                target.write_text(content)
                os.chmod(target, 0o600)
            self.assertEqual(self.real_configuration(config, key)[0],
                             "ssh://git@example.test/repo.git")

    def test_missing_desktop_map_reaches_client_as_actionable_refusal(self):
        desktop_home = Path(self.temporary.name) / "desktop-home"
        desktop_home.mkdir(mode=0o700)
        (desktop_home / ".config" / "emacsos").mkdir(parents=True, mode=0o700)
        environment = dict(os.environ, HOME=str(desktop_home), PYTHONDONTWRITEBYTECODE="1")
        process = subprocess.run([sys.executable, str(SCRIPT)],
                                 input=json.dumps(self.request), text=True,
                                 capture_output=True, check=True, env=environment)
        response = json.loads(process.stdout)
        self.assertFalse(response["ok"])
        self.assertIn("Desktop Git setup is missing assist-git-remotes.json",
                      response["error"])
        self.assertNotIn(str(desktop_home), response["error"])
        self.assert_client_receipt(response, error=response["error"],
                                   header="Desktop Git setup is missing")
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        self.assertFalse(target.exists())

    def test_unmapped_repository_reaches_client_as_actionable_refusal(self):
        desktop_home = Path(self.temporary.name) / "desktop-home"
        config = desktop_home / ".config" / "emacsos"
        config.mkdir(parents=True, mode=0o700)
        mapped_key = "b" * 20
        remotes = config / "assist-git-remotes.json"
        contents = json.dumps({mapped_key: "ssh://git@example.test/other.git"})
        remotes.write_text(contents)
        os.chmod(remotes, 0o600)
        environment = dict(os.environ, HOME=str(desktop_home), PYTHONDONTWRITEBYTECODE="1")
        process = subprocess.run([sys.executable, str(SCRIPT)],
                                 input=json.dumps(self.request), text=True,
                                 capture_output=True, check=True, env=environment)
        response = json.loads(process.stdout)
        message = ("Git setup is missing this repository in assist-git-remotes.json; "
                   "provision its approved SSH URL")
        self.assertFalse(response["ok"])
        self.assertEqual(response["error"], message)
        self.assertNotIn(str(desktop_home), response["error"])
        self.assert_client_receipt(response, error=message,
                                   header="Git setup is missing this repository")
        self.assertFalse(self.workspaces.joinpath(self.request["repo_key"]).exists())
        self.assertEqual(remotes.read_text(), contents)

    def test_present_null_repository_mapping_remains_invalid(self):
        with patch.object(helper, "desktop_git_file", return_value=json.dumps(
                {self.request["repo_key"]: None}).encode()):
            with self.assertRaisesRegex(helper.Refusal, "^Git repository map is invalid$"):
                self.real_configured_source(Path("unused"), self.request["repo_key"])

    def legacy_fixture(self, relative=False):
        cache = Path(self.temporary.name) / "cache"
        for name in ("routes", "checkouts", "locks"):
            (cache / name).mkdir(parents=True, mode=0o700)
        key = self.request["repo_key"] + "\n" + self.request["thread_id"]
        route_id = hashlib.sha256(key.encode()).hexdigest()
        legacy_id = hashlib.sha256((key + "\n" + self.request["branch"]).encode()).hexdigest()
        relative_path = "repo/thread-" + route_id[:12] if relative else None
        old = (self.workspaces / relative_path if relative_path
               else cache / "checkouts" / legacy_id)
        old.parent.mkdir(parents=True, exist_ok=True)
        git("clone", "--no-hardlinks", "-b", self.request["branch"], self.source, old)
        (old / "draft.txt").write_text("unchanged private draft\n")
        route = cache / "routes" / (route_id + ".json")
        route.write_text(json.dumps({"repo_key": self.request["repo_key"],
                                     "thread_id": self.request["thread_id"],
                                     "legacy": None if relative else legacy_id,
                                     "relative": relative_path,
                                     "initialized": True}))
        os.chmod(route, 0o600)
        return cache, old

    def test_explicit_legacy_migration_preserves_dirty_bytes_and_index(self):
        cache, old = self.legacy_fixture()
        before_index = (old / ".git" / "index").read_bytes()
        refreshed = helper.sync(self.request, cache=cache)
        self.assertEqual(refreshed["checkout_path"], str(old))
        self.assertTrue(refreshed["legacy"])
        self.assertTrue(refreshed["dirty"])
        self.assertTrue(old.exists())
        result = helper.migrate(self.request, cache=cache)
        checkout = Path(result["checkout_path"])
        self.assertFalse(old.exists())
        self.assertEqual((checkout / "draft.txt").read_text(), "unchanged private draft\n")
        self.assertEqual((checkout / ".git" / "index").read_bytes(), before_index)
        self.assertEqual(git("status", "--short", cwd=checkout), "?? draft.txt")
        self.assertEqual(git("rev-parse", "HEAD", cwd=checkout),
                         git("rev-parse", "HEAD", cwd=self.phone))
        self.assertTrue(helper.sync(self.request, cache=cache)["ok"])

    def test_custom_legacy_root_refreshes_bound_path_without_moving_it(self):
        cache, old = self.legacy_fixture()
        self.assertEqual(helper.selected_legacy_root({"legacy_root": str(cache)}), cache)
        result = helper.sync(self.request, cache=cache)
        self.assertEqual(result["checkout_path"], str(old))
        self.assertTrue(result["legacy"])
        self.assertTrue(old.exists())
        self.assertFalse(helper.checkout_path(self.workspaces, self.request["repo_key"],
                                              self.request["thread_id"]).exists())

    def test_old_literal_attributes_policy_refreshes_bound_checkout_in_place(self):
        cache, old = self.legacy_fixture(relative=True)
        attributes = old / ".git" / "info" / "attributes"
        attributes.write_bytes(helper.OLD_LITERAL_ATTRIBUTES)
        (old / "draft.txt").unlink()
        phone_tip = commit(self.phone, "phone.txt", "phone edit\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        result = helper.sync(self.request, cache=cache)
        self.assertEqual(result["checkout_path"], str(old))
        self.assertEqual(result["local_oid"], phone_tip)
        self.assert_client_receipt(result, path=old, header="Git: assist/thread", cache=cache)
        self.assertFalse(result["dirty"])
        self.assertTrue(attributes.exists())
        self.assertEqual(attributes.read_bytes(), helper.OLD_LITERAL_ATTRIBUTES)
        self.assertFalse(helper.checkout_path(self.workspaces, self.request["repo_key"],
                                              self.request["thread_id"]).exists())

    def test_changed_local_info_attributes_hold_checkout_unchanged(self):
        cache, old = self.legacy_fixture(relative=True)
        attributes = old / ".git" / "info" / "attributes"
        attributes.write_bytes(helper.OLD_LITERAL_ATTRIBUTES + b"*.txt filter=unsafe\n")
        before = git("rev-parse", "HEAD", cwd=old)
        phone_tip = commit(self.phone, "phone.txt", "phone edit\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        with self.assertRaisesRegex(helper.Refusal, "Unknown local Git attributes") as caught:
            helper.sync(self.request, cache=cache)
        self.assert_client_receipt({"ok": False, "error": str(caught.exception)},
                                   error=str(caught.exception), cache=cache)
        self.assertEqual(git("rev-parse", "HEAD", cwd=old), before)
        self.assertNotEqual(before, phone_tip)
        self.assertFalse((old / "phone.txt").exists())

    def test_hardlinked_old_attributes_policy_is_not_admitted(self):
        cache, old = self.legacy_fixture(relative=True)
        attributes = old / ".git" / "info" / "attributes"
        attributes.write_bytes(helper.OLD_LITERAL_ATTRIBUTES)
        os.link(attributes, Path(self.temporary.name) / "attributes-alias")
        with self.assertRaisesRegex(helper.Refusal, "Unknown local Git attributes"):
            helper.sync(self.request, cache=cache)
        self.assertTrue(old.exists())

    def test_old_checkout_on_other_branch_stays_usable_without_switching(self):
        cache, old = self.legacy_fixture(relative=True)
        (old / ".git" / "info" / "attributes").write_bytes(
            helper.OLD_LITERAL_ATTRIBUTES)
        (old / "draft.txt").unlink()
        git("switch", "-c", "assist/earlier", cwd=old)
        result = helper.sync(self.request, cache=cache)
        self.assertEqual(result["branch"], "assist/earlier")
        self.assertIn("select the thread branch", result["pending"])
        self.assert_client_receipt(result, path=old, header="update pending", cache=cache)
        self.assertEqual(git("symbolic-ref", "--short", "HEAD", cwd=old), "assist/earlier")

    def test_old_named_workspace_fast_forwards_only_when_clean(self):
        cache, old = self.legacy_fixture(relative=True)
        before_index = (old / ".git" / "index").read_bytes()
        phone_tip = commit(self.phone, "phone.txt", "phone commit\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        held = helper.sync(self.request, cache=cache)
        self.assert_client_receipt(held, path=old, header="local edits", cache=cache)
        self.assertEqual(held["checkout_path"], str(old))
        self.assertNotEqual(held["local_oid"], phone_tip)
        self.assertEqual((old / "draft.txt").read_text(), "unchanged private draft\n")
        self.assertEqual((old / ".git" / "index").read_bytes(), before_index)
        (old / "draft.txt").unlink()
        advanced = helper.sync(self.request, cache=cache)
        self.assert_client_receipt(advanced, path=old, header="Git: assist/thread", cache=cache)
        self.assertEqual(advanced["local_oid"], phone_tip)
        self.assertEqual(advanced["checkout_path"], str(old))

    def test_changed_legacy_binding_does_not_create_another_checkout(self):
        cache, old = self.legacy_fixture(relative=True)
        route_id = hashlib.sha256((self.request["repo_key"] + "\n"
                                   + self.request["thread_id"]).encode()).hexdigest()
        route = cache / "routes" / (route_id + ".json")
        data = json.loads(route.read_text())
        data["repo_key"] = "b" * 20
        route.write_text(json.dumps(data))
        with self.assertRaisesRegex(helper.Refusal, "not movable"):
            helper.sync(self.request, cache=cache)
        self.assertTrue(old.exists())
        self.assertFalse(helper.checkout_path(self.workspaces, self.request["repo_key"],
                                              self.request["thread_id"]).exists())

    def test_bound_legacy_target_missing_or_source_changed_holds_without_new_checkout(self):
        cache, old = self.legacy_fixture(relative=True)
        canonical = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                         self.request["thread_id"])
        git("remote", "set-url", "origin", str(self.source) + ".other", cwd=old)
        with self.assertRaisesRegex(helper.Refusal, "another Git remote"):
            helper.sync(self.request, cache=cache)
        self.assertFalse(canonical.exists())
        git("remote", "set-url", "origin", self.source, cwd=old)
        old.rename(old.with_name("old-held-for-test"))
        with self.assertRaisesRegex(helper.Refusal, "missing"):
            helper.sync(self.request, cache=cache)
        self.assertFalse(canonical.exists())

    def test_interrupted_bound_refresh_retries_without_losing_local_commit(self):
        cache, old = self.legacy_fixture(relative=True)
        local_tip = commit(old, "local.txt", "unpublished user commit\n")
        phone_tip = commit(self.phone, "phone.txt", "separate remote commit\n")
        git("push", "origin", "assist/thread", cwd=self.phone)
        with patch.object(helper, "network_snapshot", side_effect=helper.Refusal("interrupted")):
            with self.assertRaisesRegex(helper.Refusal, "interrupted"):
                helper.sync(self.request, cache=cache)
        refreshed = helper.sync(self.request, cache=cache)
        self.assert_client_receipt(refreshed, path=old, header="update pending", cache=cache)
        self.assertEqual(refreshed["checkout_path"], str(old))
        self.assertEqual(refreshed["local_oid"], local_tip)
        self.assertEqual(refreshed["thread_oid"], phone_tip)
        self.assertIn("diverged", refreshed["pending"])
        self.assertEqual((old / "draft.txt").read_text(), "unchanged private draft\n")

    def test_real_helper_receipt_selects_bound_legacy_path_in_emacs(self):
        cache, old = self.legacy_fixture(relative=True)
        result = helper.sync(self.request, cache=cache)
        metadata = ("'(:tid \"thread-1\" :repo-key \"" + self.request["repo_key"]
                    + "\" :branch \"assist/thread\")")
        expression = ("(progn (require 'assist-web) (require 'assist-web-git) "
                      "(with-temp-buffer "
                      f"(setq emacsos-assist-web-git-workspace-directory {json.dumps(str(self.workspaces))} "
                      f"emacsos-assist-web-git-legacy-directory {json.dumps(str(cache))} "
                      f"emacsos-assist-web-git--metadata {metadata}) "
                      "(emacsos-assist-web-git--receive (current-buffer) "
                      "emacsos-assist-web-git--metadata 0 "
                      f"{json.dumps(json.dumps(result))} 0 nil) "
                      "(unless (string-match-p \"local edits\" "
                      "(emacsos-assist-web-git--thread-header)) "
                      "(error \"Client missed local edits\")) "
                      "(princ (emacsos-assist-web-git-local-directory))))")
        client = subprocess.run(["emacs", "-Q", "--batch", "-L", str(SCRIPT.parent),
                                 "--eval", expression], capture_output=True, text=True,
                                check=True)
        self.assertEqual(Path(client.stdout), old)

    def test_migration_refuses_existing_target_without_touching_legacy(self):
        cache, old = self.legacy_fixture()
        target = helper.checkout_path(self.workspaces, self.request["repo_key"],
                                      self.request["thread_id"])
        target.parent.mkdir()
        target.mkdir()
        with self.assertRaises(helper.Refusal):
            helper.migrate(self.request, cache=cache)
        self.assertEqual((old / "draft.txt").read_text(), "unchanged private draft\n")

    def test_explicit_migration_of_old_named_workspace_preserves_dirty_work(self):
        cache, old = self.legacy_fixture(relative=True)
        result = helper.migrate(self.request, cache=cache)
        checkout = Path(result["checkout_path"])
        self.assertFalse(old.exists())
        self.assertEqual((checkout / "draft.txt").read_text(), "unchanged private draft\n")
        self.assertTrue(helper.sync(self.request, cache=cache)["dirty"])


if __name__ == "__main__":
    unittest.main()
