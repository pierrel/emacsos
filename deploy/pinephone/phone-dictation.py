#!/usr/bin/python3
"""One hold-to-dictate session; stdin EOF releases, SIGTERM cancels.

Stdout emits R only after the first PCM sample is retained for transcription.
Capture uses the existing PipeWire default microphone. Only stable uncommitted
word occurrences are appended through Wayland; no BackSpace or submission is emitted.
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
    return "".join(character for character in word.casefold() if character.isalnum())


def overlaps(left, right) -> bool:
    return (max(left[0], right[0]) < min(left[1], right[1]) or
            left[0] == left[1] == right[0] == right[1])


class DictationError(RuntimeError):
    """A fixed private-safe failure category, never recognition content."""
    def __init__(self, code: int):
        self.code = code
        super().__init__({2: "Speech integrity failed", 3: "Speech timeout",
                          4: "Speech busy", 5: "Microphone capture failed",
                          6: "Text window changed", 7: "Speech decoder backlog",
                          8: "Speech protocol failed"}[code])


class Transcript:
    """Append stable uncommitted occurrences; timestamps own committed audio.

    Typed text is immutable. Re-decoding its context can revise recognition;
    lexical revisions latch a completion warning, never rewrite or reinsert it.
    Native alignment and agreement do not guarantee recognition accuracy.
    """
    def __init__(self):
        self.previous = []
        self.inserted: list[str] = []
        self.context = []
        self.boundary = None
        self.committed_end = 0
        self.covered = 0
        self.revised = False

    def update(self, result: dict, origin: int, final: bool) -> str:
        # Zero-duration owned words need no PCM context; keep boundary identity.
        self.trim(origin)
        words = [(origin + round(start * 16000), origin + round(end * 16000), text.strip())
                 for start, end, text in result["words"]]
        if any(ord(c) < 32 or ord(c) == 127 for _, _, text in words for c in text):
            raise DictationError(8)
        if not words:
            # A rejected/empty hypothesis cannot discard a known pending tail.
            self.covered = 0
            return ""
        context, tail = [], []
        zero_boundary_seen = False
        for word in words:
            owned = self.boundary and word[1] <= self.committed_end
            if owned and word[0] == word[1] == self.committed_end:
                # A point at the trim boundary has no owned audio interval.
                # Deduplicate one known occurrence; retain ambiguity with warning.
                known = (word[:2] == self.boundary[:2] and
                         word_key(word[2]) == word_key(self.boundary[2]))
                owned = known and not zero_boundary_seen
                zero_boundary_seen |= bool(owned)
                if not owned:
                    self.revised = True
            (context if owned else tail).append(word)
        # Deduplicate at most the known boundary occurrence. A later repeated
        # word stays new even when its spelling is identical.
        if self.boundary and tail:
            known = any(overlaps(word, self.boundary) and
                        word_key(word[2]) == word_key(self.boundary[2]) for word in context)
            first = tail[0]
            if (not known and first[0] < self.committed_end and
                    overlaps(first, self.boundary)):
                if word_key(first[2]) == word_key(self.boundary[2]):
                    context.append(tail.pop(0))
                else:
                    # This may be a revised old word or new overlapping speech.
                    # Keep it rather than drop possible speech; warn on completion.
                    self.revised = True
        old = [word for word in self.context
               if any(overlaps(word, current) for current in context)]
        comparable = [word for word in context
                      if any(overlaps(word, known) for known in old)]
        if comparable:
            def lexical(items):
                return [key for token in " ".join(word[2] for word in items).split()
                        if (key := word_key(token))]
            # A partial decode may omit old words without revising the rest.
            # Only substitutions/additions in comparable owned context warn.
            remaining = iter(lexical(old))
            if not all(any(candidate == token for candidate in remaining)
                       for token in lexical(comparable)):
                self.revised = True
        accepted = len(tail) if final else 0
        if not final:
            complete_tail = bool(tail) and tail[-1][1] <= origin + round(result["duration"] * 16000) - 16000
            for before, after in zip(self.previous, tail if complete_tail else tail[:-1]):
                if word_key(before[2]) != word_key(after[2]) or not overlaps(before, after):
                    break
                accepted += 1
        additions = tail[:accepted]
        self.previous = tail[accepted:]
        self.covered = len(context) + accepted
        if additions:
            self.inserted.extend(word[2] for word in additions)
            self.context.extend(additions)
            self.boundary = additions[-1]
            self.committed_end = additions[-1][1]
        return " ".join(word[2] for word in additions) + (" " if additions else "")

    def trim(self, origin: int) -> None:
        self.context = [word for word in self.context if word[1] > origin]
        # The absolute watermark/boundary and uncommitted occurrences survive.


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
            result["duration"] = duration
            return result
        except (ValueError, KeyError, TypeError):
            raise DictationError(8) from None


def confirmed_cut(transcript: Transcript, result: dict, samples: int, origin: int = 0) -> tuple[int, int]:
    """Trim a confirmed native boundary; retain context except after short speech."""
    # Ownership alone is not permission to cut through an overlapping pending
    # occurrence. Preserve its complete PCM interval, even after an empty decode.
    limit = min(transcript.committed_end,
                min((word[0] for word in transcript.previous),
                    default=transcript.committed_end))
    if not result["words"]:
        return max(0, min(samples, limit - origin)), 0
    if samples < 15 * 16000:
        return 0, 0
    words = result["words"]
    accepted = transcript.covered
    choices = []
    for end in result["segment_ends"][:-1]:
        count = sum(word[1] <= end for word in words)
        if (0 < count <= accepted and 0 < round(end * 16000) <= samples and
                origin + round(end * 16000) <= limit):
            choices.append((round(end * 16000), count))
    if choices:
        return choices[-1]
    # A single long segment must also release confirmed audio. Keep its final
    # two confirmed words as context when available. A short utterance can
    # release all confirmed words once native timing shows trailing silence.
    if accepted:
        count = accepted - 2 if accepted > 2 else accepted
        end = round(words[count - 1][1] * 16000)
        if (0 < end <= samples and origin + end <= limit and
                (accepted > 2 or samples - end >= 16000)):
            return end, count
    return 0, 0


def dictate(recorder: subprocess.Popen, session: requests.Session, url: str,
            on_capture_end=lambda: None) -> int:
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
                result["duration"] = len(sample) / 32000
                addition = transcript.update(result, snapshot_origin, final)
                if addition:
                    subprocess.run(["wtype", "-"], input=addition.encode(),
                                   check=True, timeout=3, stderr=subprocess.DEVNULL)
                cut, count = confirmed_cut(transcript, result, len(sample) // 2, snapshot_origin)
                if not result["words"] and not transcript.context and not transcript.previous:
                    cut = len(sample) // 2
                if cut:
                    with lock:
                        # Capture only appends; this cut applies to the exact
                        # copied prefix, preserving audio added during decode.
                        assert origin == snapshot_origin
                        del pcm[:cut * 2]
                        origin += cut
                    transcript.trim(origin)
                last_end = snapshot_end
            if final:
                return 9 if transcript.revised else 0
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
            return dictate(recorder, session, base.rstrip("/") + "/dictation",
                    lambda: signal.setitimer(signal.ITIMER_REAL, FINAL_SECONDS))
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
