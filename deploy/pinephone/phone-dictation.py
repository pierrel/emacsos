#!/usr/bin/python3
"""One hold-to-dictate session; stdin EOF releases, SIGTERM cancels.

Stdout emits R only after the first PCM sample is retained for transcription.
Capture uses the existing PipeWire default microphone. Only matching transcript
prefixes are appended through Wayland; no BackSpace or submission is emitted.
Audio and transcripts stay in memory and are never logged or written to disk.
"""
from __future__ import annotations

import json
import math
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
SPEAK_SECONDS = 300
START_SECONDS = 15
FINAL_SECONDS = 35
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


class DictationError(RuntimeError):
    """A fixed private-safe failure category, never recognition content."""
    def __init__(self, code: int):
        self.code = code
        super().__init__({2: "Speech revised already inserted text",
                          3: "Speech timeout", 4: "Speech busy",
                          5: "Microphone capture failed", 6: "Text window changed",
                          7: "Speech decoder backlog", 8: "Speech protocol failed"}[code])


class Transcript:
    """Append-only LocalAgreement-2 for a bounded single press session.

    Agreement reduces revisions; it cannot guarantee recognition accuracy.
    A changed committed prefix stops insertion rather than deleting user text.
    """
    def __init__(self):
        self.previous: list[str] = []
        self.inserted: list[str] = []

    def update(self, text: str, final: bool, complete_tail: bool = False) -> str:
        raw = text if isinstance(text, str) else " ".join(text)
        words = text.split() if isinstance(text, str) else text
        if any(ord(character) < 32 or ord(character) == 127 for character in raw):
            raise ValueError("Speech returned control characters")
        if words[:len(self.inserted)] != self.inserted:
            raise DictationError(2)
        accepted = len(words) if final else 0
        if not final:
            for old, new in zip(self.previous, words if complete_tail else words[:-1]):
                if word_key(old) != word_key(new):
                    break
                accepted += 1
        self.previous = words
        additions = words[len(self.inserted):accepted]
        if not additions:
            return ""
        self.inserted.extend(additions)
        return " ".join(additions) + " "


def decode(session: requests.Session, url: str, pcm: bytes) -> dict:
    with session.post(url, data=pcm, headers={"Content-Type": "audio/pcm"},
                      timeout=(3, 15), allow_redirects=False, stream=True) as response:
        response.raise_for_status()
        data = bytearray()
        for chunk in response.iter_content(4096):
            data.extend(chunk)
            if len(data) > MAX_TEXT_BYTES:
                raise DictationError(8)
        try:
            result = json.loads(data)
            if not isinstance(result, dict) or not isinstance(result.get("text"), str):
                raise DictationError(8)
            words = result["words"]
            ends = result["segment_ends"]
            duration = len(pcm) / 32000
            if not isinstance(words, list) or not isinstance(ends, list):
                raise DictationError(8)
            previous = 0
            for start, end, text in words:
                if (not isinstance(text, str) or not text.strip() or
                        any(ord(c) < 32 or ord(c) == 127 for c in text) or
                        not all(isinstance(t, (int, float)) and math.isfinite(t)
                                for t in (start, end)) or
                        not 0 <= start <= end <= duration + .1 or end < previous):
                    raise DictationError(8)
                previous = end
            if any(not isinstance(t, (int, float)) or not math.isfinite(t) or
                   not 0 <= t <= duration + .1 for t in ends):
                raise DictationError(8)
            if ends != sorted(ends):
                raise DictationError(8)
            return result
        except (ValueError, KeyError, TypeError):
            raise DictationError(8) from None


def confirmed_cut(transcript: Transcript, result: dict, samples: int) -> tuple[int, int]:
    """Trim a confirmed native boundary; retain context except after short speech."""
    if samples < 15 * 16000:
        return 0, 0
    words = result["words"]
    accepted = len(transcript.inserted)
    choices = []
    for end in result["segment_ends"][:-1]:
        count = sum(word[1] <= end for word in words)
        if 0 < count <= accepted and 0 < int(end * 16000) <= samples:
            choices.append((int(end * 16000), count))
    if choices:
        return choices[-1]
    # A single long segment must also release confirmed audio. Keep its final
    # two confirmed words as context when available. A short utterance can
    # release all confirmed words once native timing shows trailing silence.
    if accepted:
        count = accepted - 2 if accepted > 2 else accepted
        end = int(words[count - 1][1] * 16000)
        if 0 < end <= samples and (accepted > 2 or samples - end >= 16000):
            return end, count
    return 0, 0


def dictate(recorder: subprocess.Popen, session: requests.Session, url: str,
            on_capture_end=lambda: None) -> None:
    owner = focused_window()
    pcm = bytearray()
    origin = 0
    lock = threading.Lock()
    released = threading.Event()
    failure = []
    ended_at = None

    def finish_capture():
        nonlocal ended_at
        if ended_at is None:
            ended_at = time.monotonic()
            on_capture_end()
            os.write(sys.stdout.fileno(), b"F")

    def capture():
        nonlocal ended_at
        deadline = time.monotonic() + START_SECONDS
        stopping = False
        announced = False
        total = 0
        try:
            while time.monotonic() < deadline:
                streams = [recorder.stdout] if stopping else [sys.stdin.buffer, recorder.stdout]
                ready, _, _ = select.select(streams, [], [], .1)
                if not stopping and sys.stdin.buffer in ready:
                    if not os.read(sys.stdin.fileno(), 1):
                        stopping = True
                        finish_capture()
                        recorder.terminate()
                        deadline = ended_at + .5
                if recorder.stdout in ready:
                    chunk = os.read(recorder.stdout.fileno(), 4096)
                    if not chunk:
                        if not stopping:
                            raise DictationError(5)
                        break
                    total += len(chunk)
                    with lock:
                        if len(pcm) + len(chunk) > MAX_PCM_BYTES:
                            raise DictationError(7)
                        pcm.extend(chunk)
                        if len(pcm) >= 2 and not announced and not stopping:
                            deadline = time.monotonic() + SPEAK_SECONDS
                            os.write(sys.stdout.fileno(), b"R")
                            announced = True
                            total = 0
                    if total >= SPEAK_SECONDS * 32000:
                        break
            if not announced and not stopping:
                raise DictationError(5)
        except DictationError as exc:
            failure.append(exc.code)
        except Exception:
            failure.append(5)
        finally:
            recorder.terminate()
            try:
                finish_capture()
            finally:
                released.set()

    worker = threading.Thread(target=capture, daemon=True)
    worker.start()
    transcript = Transcript()
    last_end = -1
    try:
        while True:
            final = released.wait(1)
            if failure:
                raise DictationError(failure[0])
            if ended_at is not None and time.monotonic() - ended_at > FINAL_SECONDS:
                raise DictationError(3)
            if focused_window() != owner:
                raise DictationError(6)
            with lock:
                snapshot_origin = origin
                sample = bytes(pcm[:len(pcm) // 2 * 2])
            snapshot_end = snapshot_origin + len(sample) // 2
            if sample and (snapshot_end != last_end or final):
                result = decode(session, url, sample)
                if focused_window() != owner:
                    raise DictationError(6)
                words = [word[2].strip() for word in result["words"]]
                complete_tail = bool(words) and result["words"][-1][1] <= len(sample) / 32000 - 1
                addition = transcript.update(words, final, complete_tail)
                if addition:
                    subprocess.run(["wtype", "-"], input=addition.encode(),
                                   check=True, timeout=3, stderr=subprocess.DEVNULL)
                cut, count = confirmed_cut(transcript, result, len(sample) // 2)
                if not words and not transcript.inserted:
                    cut = len(sample) // 2
                if cut:
                    with lock:
                        # Capture only appends; this cut applies to the exact
                        # copied prefix, preserving audio added during decode.
                        assert origin == snapshot_origin
                        del pcm[:cut * 2]
                        origin += cut
                    transcript.inserted = transcript.inserted[count:]
                    transcript.previous = transcript.previous[count:]
                last_end = snapshot_end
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
    def timeout(_signum, _frame):
        raise DictationError(3)
    signal.signal(signal.SIGALRM, timeout)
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
            dictate(recorder, session, base.rstrip("/") + "/dictation",
                    lambda: signal.setitimer(signal.ITIMER_REAL, FINAL_SECONDS))
        return 0
    except DictationError as exc:
        return exc.code
    except requests.Timeout:
        return 3
    except requests.HTTPError as exc:
        return 4 if exc.response is not None and exc.response.status_code == 429 else 8
    except Exception:
        # Keep transcript, recording, credentials, and server response private.
        print("Dictation failed; inserted text was retained.", file=sys.stderr)
        return 1
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        if recorder is not None:
            recorder.terminate()
            try:
                recorder.wait(timeout=1)
            except subprocess.TimeoutExpired:
                recorder.kill()
                recorder.wait(timeout=1)


if __name__ == "__main__":
    raise SystemExit(main())
