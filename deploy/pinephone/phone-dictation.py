#!/usr/bin/python3
"""One hold-to-dictate session; stdin EOF releases, SIGTERM cancels.

Stdout emits R only after the first PCM sample is retained for transcription.
Capture uses the existing PipeWire default microphone. Only matching transcript
prefixes are appended through Wayland; no BackSpace or submission is emitted.
Audio and transcripts stay in memory and are never logged or written to disk.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit

import requests

MAX_PCM_BYTES = 30 * 16000 * 2
MAX_TEXT_BYTES = 32 * 1024
CAPTURE = ["pw-record", "--raw", "--rate=16000", "--channels=1", "--format=s16", "-"]


def focused_window() -> int:
    result = subprocess.run(
        ["swaymsg", "-t", "get_tree", "-r"], capture_output=True,
        check=True, timeout=2,
    )
    def find(node):
        if node.get("focused") and node.get("type") == "con":
            return node["id"]
        for child in node.get("nodes", []) + node.get("floating_nodes", []):
            found = find(child)
            if found is not None:
                return found
        return None
    window = find(json.loads(result.stdout))
    if window is None:
        raise RuntimeError("No focused text window")
    return window


def word_key(word: str) -> str:
    return word.casefold().strip(".,!?;:")


class Transcript:
    """Append-only LocalAgreement-2 for a bounded single press session.

    Agreement reduces revisions; it cannot guarantee recognition accuracy.
    A changed committed prefix stops insertion rather than deleting user text.
    """
    def __init__(self):
        self.previous: list[str] = []
        self.inserted: list[str] = []

    def update(self, text: str, final: bool) -> str:
        words = text.split()
        if any(ord(character) < 32 or ord(character) == 127 for character in text):
            raise ValueError("Speech returned control characters")
        if words[:len(self.inserted)] != self.inserted:
            raise RuntimeError("Speech revised already inserted text")
        accepted = len(words) if final else 0
        if not final:
            for old, new in zip(self.previous, words[:-1]):
                if word_key(old) != word_key(new):
                    break
                accepted += 1
        self.previous = words
        additions = words[len(self.inserted):accepted]
        if not additions:
            return ""
        self.inserted.extend(additions)
        return " ".join(additions) + " "


def decode(session: requests.Session, url: str, pcm: bytes) -> str:
    with session.post(url, data=pcm, headers={"Content-Type": "audio/pcm"},
                      timeout=(3, 15), allow_redirects=False, stream=True) as response:
        response.raise_for_status()
        data = bytearray()
        for chunk in response.iter_content(4096):
            data.extend(chunk)
            if len(data) > MAX_TEXT_BYTES:
                raise ValueError("Speech response is too large")
        text = json.loads(data)["text"]
        if not isinstance(text, str):
            raise ValueError("Invalid speech response")
        return text


def dictate(recorder: subprocess.Popen, session: requests.Session, url: str) -> None:
    owner = focused_window()
    pcm = bytearray()
    lock = threading.Lock()
    released = threading.Event()
    failed = threading.Event()

    def capture():
        deadline = time.monotonic() + 30
        stopping = False
        announced = False
        try:
            while time.monotonic() < deadline:
                streams = [recorder.stdout] if stopping else [sys.stdin.buffer, recorder.stdout]
                ready, _, _ = select.select(streams, [], [], .1)
                if not stopping and sys.stdin.buffer in ready:
                    if not os.read(sys.stdin.fileno(), 1):
                        stopping = True
                        recorder.terminate()
                        deadline = time.monotonic() + .5
                if recorder.stdout in ready:
                    chunk = os.read(recorder.stdout.fileno(), 4096)
                    if not chunk:
                        if not stopping:
                            failed.set()
                        break
                    with lock:
                        pcm.extend(chunk[:MAX_PCM_BYTES - len(pcm)])
                        if len(pcm) >= 2 and not announced and not stopping:
                            os.write(sys.stdout.fileno(), b"R")
                            announced = True
                        if len(pcm) == MAX_PCM_BYTES:
                            break
            if not stopping and len(pcm) < 2:
                failed.set()
        except Exception:
            failed.set()
        finally:
            recorder.terminate()
            released.set()

    worker = threading.Thread(target=capture, daemon=True)
    worker.start()
    transcript = Transcript()
    last_size = 0
    try:
        while True:
            final = released.wait(1)
            if failed.is_set():
                raise RuntimeError("Microphone capture failed")
            if focused_window() != owner:
                raise RuntimeError("Text window changed")
            with lock:
                sample = bytes(pcm[:len(pcm) // 2 * 2])
            if sample and (len(sample) != last_size or final):
                text = decode(session, url, sample)
                # Release during a decode needs a fresh final decode of all PCM.
                if focused_window() != owner:
                    raise RuntimeError("Text window changed")
                addition = transcript.update(text, final)
                if addition:
                    subprocess.run(["wtype", "-"], input=addition.encode(),
                                   check=True, timeout=3, stderr=subprocess.DEVNULL)
                last_size = len(sample)
            if final:
                return
    finally:
        recorder.terminate()
        worker.join(timeout=1)


def main() -> int:
    def cancel(_signum, _frame):
        raise SystemExit(1)
    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    recorder = None
    try:
        base = Path("/etc/emacsos-openrc/assist-web-url").read_text().strip()
        parsed = urlsplit(base)
        if parsed.scheme != "https" and not (
            parsed.scheme == "http" and parsed.hostname in {"localhost", "127.0.0.1"}
        ):
            raise ValueError("Speech requires HTTPS")
        token = (Path.home() / ".config/emacsos/assist-web-token").read_text().strip()
        if not token or len(token) > 512:
            raise ValueError("Speech authentication is unavailable")
        with requests.Session() as session:
            session.trust_env = False
            session.headers["Authorization"] = "Bearer " + token
            session.verify = "/etc/emacsos-openrc/assist-web-ca.pem" if parsed.scheme == "https" else True
            recorder = subprocess.Popen(CAPTURE, stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            dictate(recorder, session, base.rstrip("/") + "/dictation")
        return 0
    except Exception:
        # Keep transcript, recording, credentials, and server response private.
        print("Dictation failed; inserted text was retained.", file=sys.stderr)
        return 1
    finally:
        if recorder is not None:
            recorder.terminate()
            try:
                recorder.wait(timeout=1)
            except subprocess.TimeoutExpired:
                recorder.kill()
                recorder.wait(timeout=1)


if __name__ == "__main__":
    raise SystemExit(main())
