#!/usr/bin/env python3
"""Synthetic MMS adapter tests; no device, carrier, user HOME or real D-Bus."""

import importlib.util
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("phone_mms", ROOT / "phone-mms.py")
MMS = importlib.util.module_from_spec(spec)
spec.loader.exec_module(MMS)
SELF = "+12025550100"
ALICE = "+12025550101"
BOB = "+12025550102"
sys.modules["dbus"] = types.SimpleNamespace(
    Array=lambda value, signature: value,
    String=str,
    Struct=lambda value, signature: value)


class Service:
    def __init__(self, output):
        self.output = output

    def SendMessage(self, recipients, smil, attachments, timeout):
        assert timeout == 15
        assert smil == ""
        self.output.write_text(json.dumps({"recipients": recipients,
                                          "text": Path(attachments[0][2]).read_text()}))
        return "/org/ofono/mms/modemmanager/sent1"

    def GetMessages(self, timeout):
        return [("/org/ofono/mms/modemmanager/sent1", {"Status": "sent"})]


def send_fixture(directory):
    request = json.load(sys.stdin)
    db = MMS.journal(directory / "journal")
    try:
        print(MMS.send(db, Service(directory / "sent.json"), request, SELF,
                       directory / "journal"))
    finally:
        db.close()


class MMSIntegration(unittest.TestCase):
    def test_group_receive_restart_native_conversation_reply_once(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            store = directory / "store"
            store.mkdir()
            attachment = store / "message"
            attachment.write_text("Hi both, lunch tomorrow?")
            props = {"Status": "received", "Sender": ALICE,
                     "Recipients": [BOB, SELF], "Modem Number": SELF,
                     "Date": "2026-12-30T22:00:00Z",
                     "Attachments": [("text", "text/plain", str(attachment), 0,
                                      attachment.stat().st_size)]}
            db = MMS.journal(directory / "journal")
            MMS.capture(db, "/org/ofono/mms/modemmanager/incoming1", props, SELF, store)
            props["Status"] = "read"
            MMS.capture(db, "/org/ofono/mms/modemmanager/incoming1", props, SELF, store)
            db.close()
            db = MMS.journal(directory / "journal")
            page = MMS.history(db, {"messages": [], "truncated": False}, SELF)
            db.close()
            self.assertEqual(len(page["messages"]), 1)
            self.assertEqual(page["messages"][0]["number"], "mms:" + ALICE + "," + BOB)
            (directory / "history.json").write_text(json.dumps(page))
            elisp = r'''
(test-sms-chat--with-state
 (let ((fixture (getenv "MMS_FIXTURE")) (calls 0))
  (emacsos-sms-chat--apply-history
   (json-parse-string (with-temp-buffer
      (insert-file-contents (expand-file-name "history.json" fixture)) (buffer-string))
    :object-type 'alist :array-type 'list :false-object nil :null-object nil))
  (setq emacsos-mms-operation-function
   (lambda (recipients body done)
    (setq calls (1+ calls))
    (with-temp-buffer
     (insert (json-encode `((id . ,emacsos-sms--attempt-id)
                           (recipients . ,(vconcat recipients)) (text . ,body))))
     (let ((status (call-process-region (point-min) (point-max)
         "python3" t t nil "tests/test-phone-mms.py" "--send" fixture)))
      (should (= status 0))
      (funcall done (string-trim (buffer-string)))))
    "pending: synthetic MMS"))
  (let ((buffer (emacsos-sms-chat-open '(mms "+12025550101" "+12025550102"))))
   (with-current-buffer buffer
    (should (string-match-p "MMS group:" (buffer-string)))
    (should (string-match-p "+12025550101:" (buffer-string)))
    (should (string-match-p "lunch tomorrow" (buffer-string)))
    (goto-char (point-max)) (insert "Yes, noon works")
    (emacsos-sms-chat-send))
   (should (equal emacsos-sms--recipients '("+12025550101" "+12025550102")))
   (should (= calls 0))
   (emacsos-sms--send-tap)
   (emacsos-sms--post-command-disarm)
   (emacsos-sms--send-tap)
   (emacsos-sms--send-tap)
   (should (= calls 1))
   (should (eq emacsos-sms--state 'sent))
   (with-current-buffer buffer (should (equal (emacsos-sms-chat--draft) "")))
   (princ "WITNESS: received group text persisted across restart; visible sender and both peers; two local taps produced one MMS to both peers excluding self.\n"))))
'''
            result = subprocess.run(
                ["emacs", "-Q", "--batch", "-L", ".", "-L", "tests",
                 "-l", "tests/test-sms-chat.el", "--eval", elisp], cwd=ROOT,
                env={**os.environ, "HOME": temporary, "MMS_FIXTURE": temporary},
                capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            sent = json.loads((directory / "sent.json").read_text())
            self.assertEqual(sent, {"recipients": [ALICE, BOB], "text": "Yes, noon works"})
            db = MMS.journal(directory / "journal")
            after = MMS.history(db, {"messages": [], "truncated": False}, SELF)
            self.assertEqual([row["direction"] for row in after["messages"]],
                             ["incoming", "outgoing"])
            db.close()
            print(result.stdout.strip())

    def test_archive_truncation_at_100_and_101_records(self):
        with tempfile.TemporaryDirectory() as temporary:
            db = MMS.journal(Path(temporary) / "journal")
            for count in range(1, 102):
                db.execute("INSERT INTO messages VALUES (?,?,?,?,?,?,?,?,?)",
                           (f"in_{count}", MMS.conversation([ALICE, BOB]), ALICE,
                            "synthetic", "incoming", "received", "2026-12-31T00:00:00Z",
                            f"/synthetic/{count}", SELF))
                if count in (100, 101):
                    db.commit()
                    page = MMS.history(db, {"messages": [], "truncated": False}, SELF)
                    self.assertEqual(len(page["messages"]), 100)
                    self.assertEqual(page["truncated"], count == 101)
                    self.assertIn(f"in_{count}", [r["id"] for r in page["messages"]])
            db.close()

    def test_json_expansion_keeps_older_rows_and_full_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            text = "\x01" * 25000
            attachment = home / "message"
            attachment.write_text(text)
            db = MMS.journal(home / "journal")
            MMS.capture(db, "expanded", {"Status": "received", "Sender": ALICE,
                        "Recipients": [SELF, BOB], "Modem Number": SELF,
                        "Date": "2026-12-30T22:00:00Z",
                        "Attachments": [("text", "text/plain", str(attachment), 0, 25000)]}, SELF, home)
            page = MMS.history(db, {"messages": [{"id": "older", "text": "earlier SMS",
                                   "occurred_at": "2026-12-30T21:00:00Z"}], "truncated": False}, SELF)
            self.assertEqual(len(page["messages"]), 2)
            self.assertEqual(page["messages"][0]["text"], "earlier SMS")
            self.assertIn("retained in archive", page["messages"][1]["text"])
            self.assertTrue(page["messages"][1]["replyable"])
            self.assertTrue(page["truncated"])
            self.assertLess(len(json.dumps(page).encode()), 128 * 1024)
            self.assertEqual(db.execute("SELECT text FROM messages").fetchone()[0], text)
            db.close()

    def test_sms_failures_preserve_disabled_mms_archive(self):
        failures = [FileNotFoundError(), subprocess.TimeoutExpired("sms", 5),
                    subprocess.CalledProcessError(1, "sms"),
                    types.SimpleNamespace(stdout=b"invalid JSON"),
                    types.SimpleNamespace(stdout=b'{"messages":null}')]
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            db = MMS.journal(home / ".local/share/emacsos/mms")
            MMS.capture(db, "inbound", {"Status": "received", "Sender": ALICE,
                        "Recipients": [SELF, BOB], "Modem Number": SELF}, SELF, home)
            db.close()
            for failure in failures:
                with self.subTest(failure=type(failure).__name__):
                    output = io.StringIO()
                    stdin = io.TextIOWrapper(io.BytesIO(b'{"operation":"history"}'))
                    behavior = ({"side_effect": failure} if isinstance(failure, Exception)
                                else {"return_value": failure})
                    with mock.patch.object(MMS.Path, "home", return_value=home), \
                            mock.patch.object(MMS, "configuration", return_value={"enabled": False, "own_number": SELF}), \
                            mock.patch.object(MMS, "service") as api, \
                            mock.patch.object(MMS, "verify_self") as current, \
                            mock.patch.object(MMS.subprocess, "run", **behavior), \
                            mock.patch.object(MMS.sys, "stdin", stdin), contextlib.redirect_stdout(output):
                        self.assertIsNone(MMS.main())
                    page = json.loads(output.getvalue())
                    self.assertEqual(len(page["messages"]), 1)
                    self.assertFalse(page["messages"][0]["replyable"])
                    self.assertIn("MMS disabled", page["notice"])
                    self.assertIn("SMS history unavailable", page["notice"])
                    self.assertTrue(page["sms_unavailable"])
                    if isinstance(failure, FileNotFoundError):
                        control = r'''(test-sms-chat--with-state
                          (setq emacsos-sms-chat--records
                            (list (make-emacsos-sms-chat-record :id "cached-sms"
                              :number "+12025550103" :body "cached SMS" :direction 'incoming
                              :origin 'archive :state 'received)))
                          (emacsos-sms-chat--apply-history
                            (json-parse-string (getenv "MMS_PAGE") :object-type 'alist
                              :array-type 'list :false-object nil :null-object nil))
                          (should (= (length emacsos-sms-chat--records) 2))
                          (should (emacsos-sms-chat--find-id "cached-sms"))
                          (should (= (length (emacsos-sms-chat--records-for
                            '(mms "+12025550101" "+12025550102"))) 1)))'''
                        result = subprocess.run(["emacs", "-Q", "--batch", "-L", ".", "-L", "tests",
                                                 "-l", "tests/test-sms-chat.el", "--eval", control],
                                                cwd=ROOT, capture_output=True, text=True, timeout=30,
                                                env={**os.environ, "HOME": temporary, "MMS_PAGE": output.getvalue()})
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    api.assert_not_called()
                    current.assert_not_called()

    def test_missing_or_conflicting_self_cannot_capture_reply_targets(self):
        for own in ("", "unknown", None):
            with self.assertRaises(ValueError):
                MMS.peers(ALICE, [SELF, BOB], own)
        with self.assertRaises(ValueError):
            MMS.peers(ALICE, ["hidden@example.invalid", SELF], SELF)

    def test_unsupported_item_does_not_block_later_group(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            store = directory / "store"
            store.mkdir()
            props = {"Status": "received", "Sender": ALICE,
                     "Recipients": [SELF, BOB], "Modem Number": SELF,
                     "Attachments": []}
            db = MMS.journal(directory / "journal")
            api = types.SimpleNamespace(GetMessages=lambda timeout: [
                ("bad", {**props, "Recipients": ["unknown@example.invalid"]}),
                ("incomplete", {**props, "Recipients": []}),
                ("valid", props)])
            self.assertTrue(MMS.collect(db, api, SELF, store))
            rows = MMS.history(db, {"messages": [], "truncated": False}, SELF)["messages"]
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["number"], MMS.conversation([ALICE, BOB]))
            db.close()

    def test_current_modem_self_and_archive_account_must_agree(self):
        name = "org.freedesktop.ModemManager1"
        objects = {"modem": {name + ".Modem.Messaging": {},
                             name + ".Modem": {"OwnNumbers": [SELF]}}}
        manager = types.SimpleNamespace(GetManagedObjects=lambda timeout: objects)
        bus = types.SimpleNamespace(get_name_owner=lambda _: ":1.10",
                                    get_object=lambda *_: manager)
        fake = types.SimpleNamespace(SystemBus=lambda: bus, Interface=lambda obj, _: obj)
        with mock.patch.dict(sys.modules, {"dbus": fake}):
            MMS.verify_self(SELF)
            with self.assertRaises(ValueError):
                MMS.verify_self(BOB)
            objects["modem"][name + ".Modem"]["OwnNumbers"] = []
            with self.assertRaises(ValueError):
                MMS.verify_self(SELF)

    def test_disabled_operations_leave_archive_readable_without_service_calls(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            directory = home / ".local/share/emacsos/mms"
            db = MMS.journal(directory)
            MMS.capture(db, "inbound", {"Status": "received", "Sender": ALICE,
                        "Recipients": [SELF, BOB], "Modem Number": SELF}, SELF, home)
            db.close()
            config = {"enabled": False, "own_number": SELF}
            with mock.patch.object(MMS.Path, "home", return_value=home), \
                    mock.patch.object(MMS, "configuration", return_value=config), \
                    mock.patch.object(MMS, "verify_self") as current, \
                    mock.patch.object(MMS, "service") as api, \
                    mock.patch.object(MMS.subprocess, "run", return_value=types.SimpleNamespace(
                        stdout=b'{"messages":[],"truncated":false}')):
                for operation in ("send", "collect", "history"):
                    request = {"operation": operation}
                    if operation == "send":
                        request.update(id="disabled", recipients=[ALICE, BOB], text="never sent")
                    output = io.StringIO()
                    stdin = io.TextIOWrapper(io.BytesIO(json.dumps(request).encode()))
                    with mock.patch.object(MMS.sys, "stdin", stdin), contextlib.redirect_stdout(output):
                        MMS.main()
                    if operation == "send":
                        self.assertEqual(output.getvalue().strip(), "not-sent:no-service")
                    elif operation == "history":
                        page = json.loads(output.getvalue())
                        self.assertEqual(len(page["messages"]), 1)
                        self.assertFalse(page["messages"][0]["replyable"])
                        self.assertNotIn("sms_unavailable", page)
                current.assert_not_called()
                api.assert_not_called()

    def test_service_calls_require_the_reviewed_serving_executable(self):
        calls = []
        daemon = types.SimpleNamespace(GetConnectionCredentials=lambda owner, timeout: {
            "UnixUserID": os.geteuid(), "ProcessID": 123})
        manager = types.SimpleNamespace(GetServices=lambda timeout: (
            calls.append("services") or [("/org/ofono/mms/fixture", {})]))
        bus = types.SimpleNamespace(get_name_owner=lambda _: ":1.10", get_object=lambda owner, _: (
            daemon if owner == "org.freedesktop.DBus" else manager))
        fake = types.SimpleNamespace(Interface=lambda obj, _: obj)
        expected = types.SimpleNamespace(st_mode=0o100755, st_uid=0, st_dev=1, st_ino=2)
        other = types.SimpleNamespace(st_mode=0o100755, st_uid=0, st_dev=1, st_ino=3)
        with mock.patch.dict(sys.modules, {"dbus": fake}), \
                mock.patch.object(MMS.os, "stat", return_value=expected), \
                mock.patch.object(MMS.subprocess, "run", return_value=types.SimpleNamespace(
                    stdout=b"old-unreviewed-policy\n")):
            with self.assertRaises(ValueError):
                MMS.service(bus)
        self.assertEqual(calls, [])
        with mock.patch.dict(sys.modules, {"dbus": fake}), \
                mock.patch.object(MMS, "reviewed_transport", return_value=expected), \
                mock.patch.object(MMS.os, "stat", return_value=other):
            with self.assertRaises(ValueError):
                MMS.service(bus)
        self.assertEqual(calls, [])
        with mock.patch.dict(sys.modules, {"dbus": fake}), \
                mock.patch.object(MMS, "reviewed_transport", return_value=expected), \
                mock.patch.object(MMS.os, "stat", return_value=expected):
            self.assertIs(MMS.service(bus), manager)
        self.assertEqual(calls, ["services"])

    def test_failed_inventory_keeps_history_unreplyable(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            db = MMS.journal(home / ".local/share/emacsos/mms")
            MMS.capture(db, "inbound", {"Status": "received", "Sender": ALICE,
                        "Recipients": [SELF, BOB], "Modem Number": SELF}, SELF, home)
            db.close()
            api = types.SimpleNamespace(GetMessages=mock.Mock(side_effect=RuntimeError("unavailable")))
            output = io.StringIO()
            stdin = io.TextIOWrapper(io.BytesIO(b'{"operation":"history"}'))
            with mock.patch.object(MMS.Path, "home", return_value=home), \
                    mock.patch.object(MMS, "configuration", return_value={"enabled": True, "own_number": SELF}), \
                    mock.patch.object(MMS, "verify_self") as current, \
                    mock.patch.object(MMS, "service", return_value=api), \
                    mock.patch.dict(sys.modules, {"dbus": types.SimpleNamespace(SessionBus=lambda: object())}), \
                    mock.patch.object(MMS.subprocess, "run", return_value=types.SimpleNamespace(
                        stdout=b'{"messages":[],"truncated":false}')), \
                    mock.patch.object(MMS.sys, "stdin", stdin), contextlib.redirect_stdout(output):
                MMS.main()
            current.assert_called_once_with(SELF)
            api.GetMessages.assert_called_once_with(timeout=5)
            page = json.loads(output.getvalue())
            self.assertIn("unavailable", page["notice"])
            self.assertEqual(len(page["messages"]), 1)
            self.assertFalse(page["messages"][0]["replyable"])

    def test_attachment_outside_store_and_oversized_text_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            store = root / "store"
            store.mkdir()
            outside = root / "private"
            outside.write_text("secret")
            for part in (("x", "text/plain", str(outside), 0, 6),
                         ("x", "text/plain", str(store / "x"), 0, 65537)):
                with self.assertRaises(ValueError):
                    MMS.text_parts([part], store)

    def test_duplicate_attempt_and_uncertainty_never_resubmit(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            db = MMS.journal(directory / "journal")
            db.execute("INSERT INTO messages VALUES ('inbound', ?, ?, 'hi', 'incoming', 'received', '', 'source', ?)",
                       (MMS.conversation([ALICE, BOB]), ALICE, SELF))
            db.commit()
            request = {"id": "one", "recipients": [ALICE, BOB], "text": "hello"}
            api = Service(directory / "sent.json")
            self.assertEqual(MMS.send(db, api, request, SELF, directory), "sent")
            (directory / "sent.json").unlink()
            self.assertEqual(MMS.send(db, api, request, SELF, directory), "sent")
            self.assertFalse((directory / "sent.json").exists())
            db.execute("UPDATE messages SET status='unknown'")
            db.commit()
            self.assertEqual(MMS.send(db, api, request, SELF, directory), "unknown:time-limit")
            self.assertFalse((directory / "sent.json").exists())
            db.close()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--send":
        send_fixture(Path(sys.argv[2]))
    else:
        unittest.main()
