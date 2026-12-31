#!/usr/bin/python3
"""Local MMS archive and one-shot mmsd-tng adapter. No SMS or server transport."""

import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

NUMBER = re.compile(r"\+[1-9][0-9]{4,14}\Z")
MAX_TEXT = 65536
MAX_PARTS = 25
MAX_PEERS = 20
NAME = "org.ofono.mms"
SERVICE = NAME + ".Service"
ROOT = "/org/ofono/mms"
TRANSPORT = "/usr/bin/mmsdtng"


def peers(sender, recipients, own):
    """Return canonical E.164 peers, failing closed without a known self."""
    if not isinstance(own, str) or not NUMBER.fullmatch(own):
        raise ValueError("self number unavailable")
    values = [sender, *recipients]
    if len(values) > MAX_PEERS + 2 or any(
            not isinstance(n, str) or not NUMBER.fullmatch(n) for n in values):
        raise ValueError("unsupported participant")
    result = sorted(set(values) - {own})
    if not result or len(result) > MAX_PEERS:
        raise ValueError("unsupported group")
    return result


def conversation(recipients):
    """Keep MMS thread identity separate from every ordinary SMS number."""
    return "mms:" + ",".join(recipients)


def journal(directory):
    """Open a private durable local archive under DIRECTORY."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_mode & 0o077:
        raise ValueError("private archive required")
    path = directory / "messages.sqlite3"
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    info = os.fstat(fd)
    os.close(fd)
    if info.st_uid != os.geteuid() or info.st_mode & 0o077 or info.st_nlink != 1:
        raise ValueError("private archive required")
    db = sqlite3.connect(path, timeout=2)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA synchronous=FULL")
    db.execute("CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, number TEXT NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL, direction TEXT NOT NULL, status TEXT NOT NULL, occurred_at TEXT, source TEXT UNIQUE, account TEXT NOT NULL)")
    db.commit()
    return db


def text_parts(attachments, store):
    """Read bounded plain text ranges only inside the daemon's local store."""
    if len(attachments) > MAX_PARTS:
        raise ValueError("too many parts")
    texts, total, other = [], 0, False
    store = store.resolve()
    for part in attachments:
        if len(part) != 5:
            raise ValueError("invalid part")
        _identifier, mime, filename, offset, size = part
        if str(mime).split(";", 1)[0].strip().lower() != "text/plain":
            other = other or str(mime) != "application/smil"
            continue
        if not isinstance(offset, int) or not isinstance(size, int) or offset < 0 or size < 0:
            raise ValueError("invalid range")
        total += size
        if total > MAX_TEXT:
            raise ValueError("text too large")
        path = Path(str(filename)).resolve()
        if not path.is_relative_to(store):
            raise ValueError("part outside store")
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or offset + size > info.st_size:
                raise ValueError("invalid part file")
            stream.seek(offset)
            data = stream.read(size)
            if len(data) != size:
                raise ValueError("short part")
            text = data.decode("utf-8", errors="replace").rstrip("\0")
            if "\0" in text:
                raise ValueError("invalid text")
            texts.append(text)
    if other:
        texts.append("[MMS attachment not displayed]")
    return "\n".join(texts) or "[MMS without plain text]"


def capture(db, path, properties, own, store):
    """Persist a received daemon message once, with its exact visible peers."""
    if properties.get("Status") not in ("received", "read"):
        return
    sender = str(properties.get("Sender", ""))
    recipients = properties.get("Recipients")
    if not isinstance(recipients, (list, tuple)) or not recipients:
        raise ValueError("incomplete recipient list")
    recipients = list(recipients)
    modem = str(properties.get("Modem Number", ""))
    if not modem or modem != own:
        raise ValueError("self number mismatch")
    group = peers(sender, recipients, own)
    text = text_parts(properties.get("Attachments", []), store)
    subject = str(properties.get("Subject", ""))
    if subject:
        if "\0" in subject or len(subject.encode()) > 4096:
            raise ValueError("invalid subject")
        text = subject + "\n" + text
    identity = "mms_" + hashlib.sha256(str(path).encode()).hexdigest()
    db.execute("INSERT OR IGNORE INTO messages VALUES (?,?,?,?,?,'received',?,?,?)",
               (identity, conversation(group), sender, text, "incoming",
                str(properties.get("Date", "")), str(path), own))
    db.commit()


def service(bus):
    """Bind one owner to the reviewed executable before any MMS service call."""
    import dbus
    owner = str(bus.get_name_owner(NAME))
    daemon = dbus.Interface(bus.get_object("org.freedesktop.DBus", "/org/freedesktop/DBus"),
                            "org.freedesktop.DBus")
    credentials = daemon.GetConnectionCredentials(owner, timeout=5)
    if int(credentials.get("UnixUserID", -1)) != os.geteuid():
        raise ValueError("MMS service user mismatch")
    pid = int(credentials.get("ProcessID", -1))
    if pid <= 0:
        raise ValueError("MMS service process unavailable")
    expected = reviewed_transport()
    running = os.stat(f"/proc/{pid}/exe")
    if (running.st_dev, running.st_ino) != (expected.st_dev, expected.st_ino):
        raise ValueError("MMS service executable mismatch")
    manager = dbus.Interface(bus.get_object(owner, ROOT), NAME + ".Manager")
    services = manager.GetServices(timeout=5)
    if len(services) != 1:
        raise ValueError("one MMS service required")
    path = str(services[0][0])
    return dbus.Interface(bus.get_object(owner, path), SERVICE)


def verify_self(own):
    """Require the current sole messaging modem to report the configured self."""
    import dbus
    bus = dbus.SystemBus()
    name = "org.freedesktop.ModemManager1"
    owner = str(bus.get_name_owner(name))
    manager = dbus.Interface(bus.get_object(owner, "/org/freedesktop/ModemManager1"),
                             "org.freedesktop.DBus.ObjectManager")
    modems = [interfaces for interfaces in manager.GetManagedObjects(timeout=5).values()
              if name + ".Modem.Messaging" in interfaces]
    if len(modems) != 1:
        raise ValueError("one messaging modem required")
    numbers = modems[0].get(name + ".Modem", {}).get("OwnNumbers", [])
    if not any(str(number) in (own, own[1:]) for number in numbers):
        raise ValueError("current modem self mismatch")


def collect(db, api, own, store):
    """Copy the daemon's existing local message inventory; never retrieve URLs."""
    messages = api.GetMessages(timeout=5)
    if len(messages) > 1000:
        raise ValueError("inventory too large")
    partial = False
    for path, properties in messages:
        if properties.get("Status") in ("sent", "sending_failed"):
            db.execute("UPDATE messages SET status=? WHERE source=? AND direction='outgoing'",
                       ("sent" if properties["Status"] == "sent" else "not_sent", str(path)))
            db.commit()
        try:
            capture(db, path, properties, own, store)
        except (OSError, ValueError, TypeError):
            # Retain unsupported upstream messages without blocking other groups.
            partial = True
    return partial


def send(db, api, request, own, directory):
    """Commit attempt identity before one MMS request. Never repeat an attempt."""
    import dbus
    identity, recipients, text = request["id"], request["recipients"], request["text"]
    if (not isinstance(identity, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", identity)
            or not isinstance(recipients, list) or not recipients
            or recipients != peers(recipients[0], recipients, own)
            or own in recipients or not isinstance(text, str) or not text or "\0" in text
            or len(text.encode()) > 4096):
        raise ValueError("invalid send")
    group = conversation(recipients)
    db.execute("BEGIN IMMEDIATE")
    existing = db.execute("SELECT * FROM messages WHERE id=?", (identity,)).fetchone()
    if existing:
        db.rollback()
        if existing["number"] != group or existing["text"] != text:
            raise ValueError("attempt mismatch")
        return {"sent": "sent", "not_sent": "not-sent:send-failed"}.get(existing["status"], "unknown:time-limit")
    if not db.execute("SELECT 1 FROM messages WHERE number=? AND account=? AND direction='incoming'",
                      (group, own)).fetchone():
        db.rollback()
        return "not-sent:invalid-input"
    db.execute("INSERT INTO messages VALUES (?,?,?,?,?,'unknown',?,NULL,?)",
               (identity, group, own, text, "outgoing", datetime.now(timezone.utc).isoformat(), own))
    db.commit()
    # The file contains only the exact approved text and stays private to this user.
    with tempfile.NamedTemporaryFile(dir=directory, suffix=".txt") as attachment:
        attachment.write(text.encode())
        attachment.flush()
        path = str(api.SendMessage(
            dbus.Array(recipients, signature="s"), dbus.String(""),
            dbus.Array([dbus.Struct(("text", "text/plain", attachment.name), signature="sss")], signature="(sss)"), timeout=15))
    db.execute("UPDATE messages SET source=? WHERE id=?", (path, identity))
    db.commit()
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        states = dict(api.GetMessages(timeout=5))
        status = states.get(path, {}).get("Status")
        if status in ("sent", "sending_failed"):
            db.execute("UPDATE messages SET status=?,source=? WHERE id=?",
                       ("sent" if status == "sent" else "not_sent", path, identity))
            db.commit()
            return "sent" if status == "sent" else "not-sent:send-failed"
        time.sleep(1)
    return "unknown:time-limit"


def history(db, sms, own=None):
    """Combine bounded local pages while retaining protocol and sender identity."""
    rows = []
    archived = db.execute("SELECT * FROM messages ORDER BY rowid DESC LIMIT 101").fetchall()
    for row in archived[:100]:
        item = {key: row[key] for key in ("id", "number", "sender", "text", "direction", "status", "occurred_at")}
        item["replyable"] = row["account"] == own
        item["protocol"] = "mms"
        rows.append(item)
    rows.extend(sms["messages"])
    def timestamp(row):
        try:
            value = datetime.fromisoformat(row.get("occurred_at") or "")
            if value.tzinfo is None:
                value = value.replace(tzinfo=timezone.utc)
            return value.astimezone(timezone.utc)
        except ValueError:
            return datetime.min.replace(tzinfo=timezone.utc)
    rows.sort(key=timestamp)
    selected, size, shortened = [], 0, False
    for row in reversed(rows):
        cost = len(json.dumps(row, ensure_ascii=False).encode())
        if cost > 120 * 1024:
            row = {**row, "text": "[Message too large for local view; retained in archive]"}
            cost = len(json.dumps(row, ensure_ascii=False).encode())
            shortened = True
        if len(selected) >= 100 or size + cost > 120 * 1024:
            break
        selected.append(row)
        size += cost
    return {"messages": list(reversed(selected)),
            "truncated": bool(len(archived) > 100 or shortened or sms["truncated"] or len(selected) < len(rows))}


def configuration():
    """Read bounded private operator settings without exposing their values."""
    path = Path.home() / ".config/emacsos/mms.json"
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise ValueError("private MMS configuration required")
    with path.open("rb") as stream:
        raw = stream.read(4097)
    if len(raw) > 4096:
        raise ValueError("configuration too large")
    value = json.loads(raw)
    if not isinstance(value, dict) or not NUMBER.fullmatch(value.get("own_number", "")):
        raise ValueError("self number unavailable")
    return value


def reviewed_transport():
    """Check the fixed root-owned executable and its transport policy version."""
    info = os.stat(TRANSPORT)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022):
        raise ValueError("reviewed MMS executable required")
    version = subprocess.run([TRANSPORT, "--transport-policy-version"],
                             capture_output=True, timeout=5, check=True)
    if version.stdout != b"emacsos-mms-policy-2\n":
        raise ValueError("reviewed MMS transport required")
    current = os.stat(TRANSPORT)
    if (current.st_dev, current.st_ino) != (info.st_dev, info.st_ino):
        raise ValueError("MMS executable changed during verification")
    return info


def daemon():
    """Launch only the reviewed transport, explicitly enabled by the operator."""
    config = configuration()
    if config.get("enabled") is not True:
        return 0
    reviewed_transport()
    env = dict(os.environ)
    # An unset origin blocks downloads while retaining notification PDUs locally.
    env["MMS_CONTENT_ORIGIN"] = str(config.get("content_origin", ""))
    os.execve(TRANSPORT, [TRANSPORT], env)


def main():
    """Accept bounded stdin JSON; all runtime paths are fixed beneath HOME."""
    os.umask(0o077)
    if sys.argv[1:] == ["--daemon"]:
        try:
            return daemon()
        except Exception:
            print("MMS service unavailable; check local configuration and package.", file=sys.stderr)
            return 1
    raw = sys.stdin.buffer.read(32769)
    if len(raw) > 32768:
        raise ValueError("request too large")
    request = json.loads(raw)
    if not isinstance(request, dict):
        raise ValueError("invalid request")
    directory = Path.home() / ".local/share/emacsos/mms"
    db = journal(directory)
    sending = request.get("operation") == "send"
    attempt_started = False
    try:
        if sending and set(request) != {"operation", "id", "recipients", "text"}:
            raise ValueError("invalid send request")
        if sending or request == {"operation": "collect"}:
            config = configuration()
            if config.get("enabled") is not True:
                print("not-sent:no-service" if sending else '{"collected":false,"disabled":true}')
                return 0
            import dbus
            own = config["own_number"]
            verify_self(own)
            api = service(dbus.SessionBus())
            if sending:
                attempt_started = True
                print(send(db, api, request, own, directory))
            else:
                partial = collect(db, api, own, Path.home() / ".mms")
                print(json.dumps({"collected": True, "partial": partial}))
        elif request == {"operation": "history"}:
            own, notice = None, None
            try:
                import dbus
                config = configuration()
                if config.get("enabled") is True:
                    verify_self(config["own_number"])
                    api = service(dbus.SessionBus())
                    partial = collect(db, api, config["own_number"], Path.home() / ".mms")
                    own = config["own_number"]
                    if partial:
                        notice = "MMS refresh partial; unsupported messages retained by service."
                else:
                    notice = "MMS disabled; showing local archive."
            except Exception:
                notice = "MMS refresh unavailable; showing local archive."
            sms_unavailable = False
            try:
                sms = subprocess.run(["/usr/bin/doas", "-n", "/usr/local/sbin/emacsos-openrc-sms"],
                                     input=b'{"operation":"history"}', capture_output=True, timeout=5, check=True)
                sms_page = json.loads(sms.stdout)
                if (not isinstance(sms_page, dict) or not isinstance(sms_page.get("messages"), list)
                        or not isinstance(sms_page.get("truncated"), bool)):
                    raise ValueError("invalid SMS history")
            except (OSError, subprocess.SubprocessError, ValueError):
                sms_page = {"messages": [], "truncated": False}
                sms_unavailable = True
                notice = ((notice + " ") if notice else "") + "SMS history unavailable."
            page = history(db, sms_page, own)
            if sms_unavailable:
                page["sms_unavailable"] = True
            if notice:
                page["notice"] = notice
            print(json.dumps(page, ensure_ascii=False))
        else:
            raise ValueError("invalid operation")
    except Exception:
        if sending:
            print("unknown:dbus-unavailable" if attempt_started else "not-sent:no-service")
        else:
            print("MMS local read unavailable.", file=sys.stderr)
            return 1
    finally:
        db.close()


if __name__ == "__main__":
    sys.exit(main())
