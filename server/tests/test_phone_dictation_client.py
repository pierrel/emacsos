"""Synthetic dictation ownership, incremental text, and capture finalization."""
import importlib.util
import os
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

spec = importlib.util.spec_from_file_location(
    "phone_dictation", Path(__file__).parents[2] / "deploy/pinephone/phone-dictation.py"
)
dictation = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dictation)


@pytest.fixture(autouse=True)
def private_control_streams(monkeypatch):
    with open(os.devnull, "wb") as sink:
        monkeypatch.setattr(dictation, "sys", SimpleNamespace(stdin=sys.stdin, stdout=sink))
        yield


def response(text, duration=1):
    words = text.split()
    return {"text": text, "words": [(i * duration / len(words), (i + 1) * duration / len(words), word)
                                    for i, word in enumerate(words)], "segment_ends": [duration], "duration": duration}


def test_incremental_agreement_and_final_suffix_never_delete():
    text = dictation.Transcript()
    assert text.update(response("Hello there"), 0, False) == ""
    assert text.update(response("Hello there friend"), 0, False) == "Hello there "
    assert text.update(response("Hello there friend."), 0, True) == "friend. "
    before = text.inserted.copy()
    text.update(response("Goodbye there friend."), 0, True)
    assert text.inserted == before
    assert text.revised


def test_controls_cannot_become_keyboard_commands():
    result = {"words": [(0, 1, "hello\nsubmit")], "duration": 1}
    with pytest.raises(dictation.DictationError) as exc:
        dictation.Transcript().update(result, 0, True)
    assert exc.value.code == 8


@pytest.mark.parametrize("final", ["Hello, world again.", "hello world again."])
def test_context_punctuation_and_case_do_not_warn_or_rewrite(final):
    text = dictation.Transcript()
    assert text.update(response("Hello world"), 0, False) == ""
    assert text.update(response("Hello world again"), 0, False) == "Hello world "
    assert text.update(response(final), 0, True) == "again. "
    assert text.inserted == ["Hello", "world", "again."]
    assert not text.revised


def test_release_drains_already_recorded_pcm_before_final_decode(monkeypatch):
    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    os.write(audio_write, b"\x00\x01" * 100)
    os.close(control_write)
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        stopped = False
        def stop():
            nonlocal stopped
            if not stopped:
                os.close(audio_write)
                stopped = True
        recorder = SimpleNamespace(stdout=audio, terminate=stop)
        decoded, inserted = [], []
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        monkeypatch.setattr(dictation, "focused_window", lambda: 42)
        def decode(_session, _url, sample):
            decoded.append(sample)
            return response("synthetic speech", len(sample) / 32000)
        monkeypatch.setattr(dictation, "decode", decode)
        monkeypatch.setattr(dictation.subprocess, "run", lambda args, **kw: inserted.append((args, kw["input"])))
        dictation.dictate(recorder, None, "unused")
    assert decoded == [b"\x00\x01" * 100]
    assert inserted == [(["wtype", "-"], b"synthetic speech ")]


def test_listening_requires_retained_pcm_and_preserves_onset(monkeypatch):
    """A blocked recorder cannot announce readiness; the onset reaches decode."""
    import threading

    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    status_read, status_write = os.pipe()
    onset = b"\x01\x02" * 100
    decoded = []
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        stopped = False
        def stop():
            nonlocal stopped
            if not stopped:
                os.close(audio_write)
                stopped = True
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        monkeypatch.setattr(dictation.sys, "stdout", SimpleNamespace(fileno=lambda: status_write))
        monkeypatch.setattr(dictation, "focused_window", lambda: 42)
        monkeypatch.setattr(dictation, "decode", lambda _s, _u, sample: decoded.append(sample) or response(""))
        worker = threading.Thread(target=dictation.dictate, args=(SimpleNamespace(stdout=audio, terminate=stop), None, "unused"))
        worker.start()
        try:
            assert not dictation.select.select([status_read], [], [], .15)[0]
            os.write(audio_write, onset)
            assert dictation.select.select([status_read], [], [], 1)[0]
            assert os.read(status_read, 1) == b"R"
        finally:
            os.close(control_write)
            worker.join(timeout=2)
            os.close(status_read)
            os.close(status_write)
        assert not worker.is_alive()
    assert decoded == [onset]


def test_stalled_recorder_deadline_fails_without_announcing_readiness(monkeypatch):
    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        monkeypatch.setattr(dictation, "focused_window", lambda: 42)
        clock = iter([0, 31])
        monkeypatch.setattr(dictation.time, "monotonic", lambda: next(clock, 31))
        recorder = SimpleNamespace(stdout=audio, terminate=lambda: None)
        try:
            with pytest.raises(RuntimeError, match="Microphone capture failed"):
                dictation.dictate(recorder, None, "unused")
        finally:
            os.close(control_write)
            os.close(audio_write)


def test_early_release_without_pcm_is_not_a_startup_failure(monkeypatch):
    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    os.close(control_write)
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        stopped = False
        def stop():
            nonlocal stopped
            if not stopped:
                os.close(audio_write)
                stopped = True
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        monkeypatch.setattr(dictation, "focused_window", lambda: 42)
        dictation.dictate(SimpleNamespace(stdout=audio, terminate=stop), None, "unused")


def test_five_minute_capture_trims_snapshots_and_keeps_incremental_words(monkeypatch):
    """Accelerated synthetic microphone clock; real capture thread and pipe IO."""
    import threading
    import time
    from array import array

    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    status_read, status_write = os.pipe()
    stop = threading.Event()
    begun = time.monotonic()
    decoded_sizes, inserted = [], []
    max_end = 0
    monkeypatch.setattr(dictation, "time", SimpleNamespace(monotonic=lambda: (time.monotonic() - begun) * 12.5))
    monkeypatch.setattr(dictation, "focused_window", lambda: 42)
    def writer():
        time.sleep(.16)  # Startup precedes Listening and cannot consume speaking time.
        for second in range(1, 301):
            if stop.is_set():
                break
            try:
                os.write(audio_write, array("h", [second] * 16000).tobytes())
            except OSError:
                break
            time.sleep(.08)
    def terminate():
        if not stop.is_set():
            stop.set()
            os.close(audio_write)
    def decode(_session, _url, sample):
        nonlocal max_end
        values = memoryview(sample).cast("h")
        first, last = values[0], values[-1]
        # Native relative word timestamps identify complete words, not fixed cuts.
        duration = len(sample) / 32000
        words = [(max(0, second - first), min(duration, second - first + 1), f"word{second}")
                 for second in range(first, last + 1)]
        decoded_sizes.append(len(sample))
        max_end = max(max_end, last)
        return {"text": "unused", "words": words,
                "segment_ends": list(range(5, int(duration), 5)) + [duration]}
    monkeypatch.setattr(dictation, "decode", decode)
    monkeypatch.setattr(dictation.subprocess, "run", lambda _args, **kw: inserted.extend(kw["input"].decode().split()))
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        monkeypatch.setattr(dictation.sys, "stdout", SimpleNamespace(fileno=lambda: status_write))
        producer = threading.Thread(target=writer)
        producer.start()
        try:
            dictation.dictate(SimpleNamespace(stdout=audio, terminate=terminate), None, "unused")
        finally:
            terminate();producer.join(timeout=1);os.close(control_write);os.close(status_write)
    status = os.read(status_read, 8);os.close(status_read)
    assert status == b"RF"
    assert max(decoded_sizes) <= dictation.MAX_PCM_BYTES
    assert max_end == 300
    assert inserted == [f"word{second}" for second in range(1, 301)]
    assert len(decoded_sizes) > 10


@pytest.mark.parametrize("tokens", [["hello"], ["hello", "there"]])
def test_short_utterance_silence_then_repeated_new_speech(tokens):
    transcript = dictation.Transcript()
    words = [(i / 2, (i + 1) / 2, token) for i, token in enumerate(tokens)]
    result = {"words": words, "segment_ends": [len(tokens) / 2], "duration": 2}
    assert transcript.update(result, 0, False) == ""
    assert transcript.update(result, 0, False) == " ".join(tokens) + " "
    cut, count = dictation.confirmed_cut(transcript, result, 15 * 16000)
    assert cut == len(tokens) * 8000 and count == len(tokens)
    transcript.trim(cut)
    assert transcript.update({"words": [], "duration": 15}, cut, False) == ""
    assert transcript.update(result, cut, False) == ""
    assert transcript.update(result, cut, True) == " ".join(tokens) + " "



@pytest.mark.parametrize("payload", [{"text": "legacy"},
    {"text": "bad", "words": [[0, 1, "bad\ncommand"]], "segment_ends": [1]}])
def test_timestamp_protocol_rejects_legacy_server_or_control_text(payload):
    import json
    class Response:
        def __enter__(self): return self
        def __exit__(self, *args): pass
        def raise_for_status(self): pass
        def iter_content(self, _size): yield json.dumps(payload).encode()
    session = SimpleNamespace(post=lambda *args, **kwargs: Response())
    with pytest.raises(dictation.DictationError) as exc:
        dictation.decode(session, "unused", b"\0" * 32000)
    assert exc.value.code == 8


def test_decoder_backlog_fails_without_unbounded_capture(monkeypatch):
    import threading
    control_read, control_write = os.pipe()
    audio_read, audio_write = os.pipe()
    stopped = threading.Event()
    def stop():
        if not stopped.is_set():
            stopped.set();os.close(audio_write)
    def produce():
        try:
            os.write(audio_write, b"\0" * (dictation.MAX_PCM_BYTES + 4096))
        except OSError:
            pass
    monkeypatch.setattr(dictation, "focused_window", lambda: 42)
    monkeypatch.setattr(dictation, "decode", lambda *args: pytest.fail("overrun must stop before decode"))
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        producer = threading.Thread(target=produce);producer.start()
        try:
            with pytest.raises(dictation.DictationError) as exc:
                dictation.dictate(SimpleNamespace(stdout=audio, terminate=stop), None, "unused")
            assert exc.value.code == 7
        finally:
            stop();producer.join(timeout=1);os.close(control_write)


def test_focus_change_after_timestamp_decode_never_inserts(monkeypatch):
    control_read, control_write = os.pipe();audio_read, audio_write = os.pipe()
    os.write(audio_write, b"\0" * 320);os.close(control_write)
    owner = iter([42, 42, 43]);stopped = False
    def stop():
        nonlocal stopped
        if not stopped:stopped = True;os.close(audio_write)
    monkeypatch.setattr(dictation, "focused_window", lambda: next(owner))
    monkeypatch.setattr(dictation, "decode", lambda *args: response("hello", .01))
    monkeypatch.setattr(dictation.subprocess, "run", lambda *a, **k: pytest.fail("changed focus must not insert"))
    with os.fdopen(control_read, "rb", buffering=0) as control, os.fdopen(audio_read, "rb", buffering=0) as audio:
        monkeypatch.setattr(dictation.sys, "stdin", SimpleNamespace(buffer=control, fileno=control.fileno))
        with pytest.raises(dictation.DictationError) as exc:
            dictation.dictate(SimpleNamespace(stdout=audio, terminate=stop), None, "unused")
        assert exc.value.code == 6


def timed(words, duration=3):
    return {"words": words, "duration": duration, "segment_ends": [duration]}


def commit_yes():
    text = dictation.Transcript();first = timed([(0, .5, "yes")])
    assert text.update(first, 0, False) == ""
    assert text.update(first, 0, False) == "yes "
    return text


@pytest.mark.parametrize("words", [
    [(0, .5, "YES!"), (.5, .9, "yes")],
    [(.01, .53, "yes"), (.53, .9, "yes")],
    [(0, .48, "yes"), (.49, .9, "yes")],
])
def test_boundary_jitter_never_removes_later_repeated_word(words):
    text = commit_yes();result = timed(words)
    assert text.update(result, 0, False) == ""
    assert text.update(result, 0, False) == "yes "
    assert text.inserted == ["yes", "yes"]
    assert not text.revised


def test_equal_text_at_different_times_is_not_the_same_pending_occurrence():
    text = dictation.Transcript()
    assert text.update(timed([(1, 1.2, "yes")]), 0, False) == ""
    assert text.update(timed([(2, 2.2, "yes")], 4), 0, False) == ""
    assert text.update(timed([(2, 2.2, "yes")], 4), 0, False) == "yes "


def test_context_word_revision_preserves_typed_prefix_and_final_tail():
    text = dictation.Transcript();old = timed([(0, .5, "The"), (.5, 1, "boat")])
    text.update(old, 0, False);assert text.update(old, 0, False) == "The boat "
    revised = timed([(0, .5, "A"), (.5, 1, "boat"), (1, 1.5, "arrives")])
    assert text.update(revised, 0, True) == "arrives "
    assert text.inserted == ["The", "boat", "arrives"]
    assert text.revised
    watermark = text.committed_end;boundary = text.boundary
    text.trim(watermark)
    assert text.committed_end == watermark and text.boundary == boundary


def test_ambiguous_changed_boundary_word_is_retained_with_warning():
    text = dictation.Transcript();old = timed([(0, 1, "cat")])
    text.update(old, 0, False);assert text.update(old, 0, False) == "cat "
    changed = timed([(.8, 1.1, "dog")])
    assert text.update(changed, 0, False) == ""
    assert text.update(changed, 0, False) == "dog "
    assert text.inserted == ["cat", "dog"] and text.revised


def test_empty_decode_consumes_only_owned_audio_and_keeps_pending_tail():
    text = commit_yes()
    pending = timed([(0, .5, "yes"), (.5, 1, "later")])
    text.update(pending, 0, False)
    watermark, boundary, previous = text.committed_end, text.boundary, text.previous.copy()
    empty = timed([], 20)
    assert text.update(empty, 0, False) == ""
    cut, count = dictation.confirmed_cut(text, empty, 20 * 16000)
    assert cut == watermark and count == 0
    text.trim(cut)
    assert not text.context
    assert text.committed_end == watermark and text.boundary == boundary
    assert text.previous == previous  # Unowned speech remains available to agree.
    assert text.update(timed([(0, .5, "later")]), cut, True) == "later "
    assert text.inserted == ["yes", "later"]


def test_no_cut_crosses_known_overlapping_pending_word_start():
    text = dictation.Transcript();old = timed([(0, 1, "cat")])
    text.update(old, 0, False);text.update(old, 0, False)
    current = timed([(0, .9, "cat"), (.8, 1.1, "dog")], 20)
    assert text.update(current, 0, False) == ""
    pending = text.previous.copy();boundary = text.boundary
    # A fresh native boundary at .9 is too late: the pending word starts at .8.
    cut, _ = dictation.confirmed_cut(text, current, 20 * 16000)
    assert cut == 0
    empty = timed([], 20);text.update(empty, 0, False)
    cut, _ = dictation.confirmed_cut(text, empty, 20 * 16000)
    assert cut == 12800 < text.committed_end
    text.trim(cut)
    assert text.previous == pending and text.boundary == boundary
    assert text.committed_end == 16000
    assert text.update(timed([(0, .3, "dog")]), cut, True) == "dog "
    assert text.inserted == ["cat", "dog"] and text.revised


def test_zero_duration_initial_word_requires_actual_committed_ownership():
    text = dictation.Transcript()
    result = timed([(0, 0, "Hello"), (0, .5, "there")])
    assert text.update(result, 0, True) == "Hello there "
    assert text.inserted == ["Hello", "there"] and not text.revised
    assert text.update(result, 0, True) == ""
    assert text.inserted == ["Hello", "there"]


def test_zero_duration_owned_word_does_not_block_empty_window_progress():
    text = dictation.Transcript()
    result = timed([(0, 0, "Hello")])
    assert text.update(result, 0, True) == "Hello "
    boundary = text.boundary
    assert text.update(timed([], 20), 0, False) == ""
    assert not text.context and not text.previous
    assert text.boundary == boundary and text.inserted == ["Hello"]
    assert text.update(result, 0, True) == ""


def test_ambiguous_zero_word_at_trim_boundary_is_retained_with_warning():
    text = dictation.Transcript()
    text.update(timed([(0, .5, "hello")]), 0, True)
    text.trim(8000)
    assert text.update(timed([(0, 0, "there"), (0, .5, "friend")]), 8000, True) == "there friend "
    assert text.inserted == ["hello", "there", "friend"] and text.revised


@pytest.mark.parametrize("word,expected,warning", [
    ("there", "there ", True), ("hello", "", False), ("HELLO!", "", False)])
def test_zero_boundary_identity_survives_pruned_context(word, expected, warning):
    text = dictation.Transcript()
    text.update(timed([(0, 0, "hello")]), 0, True)
    assert text.update(timed([(0, 0, word)]), 0, True) == expected
    assert text.revised is warning


def test_known_zero_boundary_deduplicates_only_one_occurrence():
    text = dictation.Transcript()
    text.update(timed([(0, 0, "hello")]), 0, True)
    assert text.update(timed([(0, 0, "hello"), (0, 0, "hello")]), 0, True) == "hello "
    assert text.inserted == ["hello", "hello"] and text.revised


@pytest.mark.parametrize("current,warning", [
    ([(0, 1, "different")], True),
    ([(0, 1, "hello")], False),
    ([(0, 1, "HELLO!")], False),
    ([(1, 2, "world")], False),
    ([(0, 1.2, "hello")], False),
    ([(0, .5, "hello"), (.5, 1, "extra")], True),
])
def test_partial_owned_context_warns_for_revision_not_omission(current, warning):
    text = dictation.Transcript()
    text.update(timed([(0, 1, "hello"), (1, 2, "world")]), 0, True)
    assert text.update(timed(current), 0, True) == ""
    assert text.inserted == ["hello", "world"] and text.revised is warning


def test_partial_context_revision_does_not_drop_new_pending_speech():
    text = dictation.Transcript()
    text.update(timed([(0, 1, "hello"), (1, 2, "world")]), 0, True)
    result = timed([(0, 1, "different"), (2, 3, "later")], 4)
    assert text.update(result, 0, False) == ""
    assert text.revised and len(text.previous) == 1
    assert text.update(result, 0, True) == "later "
    assert text.inserted == ["hello", "world", "later"]


def test_ambiguous_negation_omission_keeps_typed_text_without_warning():
    text = dictation.Transcript()
    text.update(timed([(0, 1, "do"), (1, 2, "not")]), 0, True)
    assert text.update(timed([(0, 1, "do")]), 0, True) == ""
    assert text.inserted == ["do", "not"] and not text.revised
