"""Synthetic dictation ownership, incremental text, and capture finalization."""
import importlib.util
import os
from pathlib import Path
from types import SimpleNamespace

import pytest

spec = importlib.util.spec_from_file_location(
    "phone_dictation", Path(__file__).parents[2] / "deploy/pinephone/phone-dictation.py"
)
dictation = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dictation)


def test_incremental_agreement_and_final_suffix_never_delete():
    text = dictation.Transcript()
    assert text.update("Hello there", False) == ""
    assert text.update("Hello there friend", False) == "Hello there "
    assert text.update("Hello there friend.", True) == "friend. "
    with pytest.raises(RuntimeError, match="revised"):
        text.update("Goodbye there friend.", True)
    assert text.inserted == ["Hello", "there", "friend."]


def test_controls_cannot_become_keyboard_commands():
    with pytest.raises(ValueError, match="control"):
        dictation.Transcript().update("hello\nsubmit", True)


@pytest.mark.parametrize("final", ["Hello, world again.", "hello world again."])
def test_committed_punctuation_and_case_revisions_report_failure(final):
    text = dictation.Transcript()
    assert text.update("Hello world", False) == ""
    assert text.update("Hello world again", False) == "Hello world "
    with pytest.raises(RuntimeError, match="revised"):
        text.update(final, True)
    assert text.inserted == ["Hello", "world"]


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
            return "synthetic speech"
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
        monkeypatch.setattr(dictation, "decode", lambda _s, _u, sample: decoded.append(sample) or "")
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
        monkeypatch.setattr(dictation.time, "monotonic", lambda: next(clock))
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
