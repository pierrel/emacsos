import importlib.util
import os
import json
import subprocess
import sys
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location("contacts", Path(__file__).parent.parent / "phone-contacts.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


@pytest.fixture(params=["python", "native"], autouse=True)
def contacts_loader_backend(request, monkeypatch):
    "Exercise validation with each supported safe-loader backend."
    import yaml

    if request.param == "native":
        if not hasattr(yaml, "CSafeLoader"):
            pytest.skip("PyYAML native loader unavailable")
    else:
        monkeypatch.delattr(yaml, "CSafeLoader", raising=False)
    return request.param


def test_mapping_names_types_and_plain_fields(tmp_path):
    p = tmp_path / "contacts.yml"
    text = '''Alex Example:
  phone: "+12025550123"
  phone_satellite_backup: "2025550124"
  email: "alex@example.net"
  email_community: "alex.other@example.net"
  birthday: 1990-03-04
  notes: |
    A synthetic multiline note.
    Keep this field unchanged.
Jordan:
  name: Jordan Example
  phone_work: "+12025550125"
'''
    p.write_text(text)
    assert module.read_labels(p) == {
        "+12025550123": "Alex Example",
        "2025550124": "Alex Example [satellite_backup]",
        "+12025550125": "Jordan Example [work]",
    }
    assert p.read_text() == text


@pytest.mark.parametrize("text", [
    "Alex: [",
    "contacts: []",
    "Alex:\n  phone: 12025550123",
    "Alex:\n  phone: 'bad number'",
    "Alex:\n  password: secret",
    "Alex:\n  name: A\n  name: B",
    "Alex: &a {notes: *a}",
    "Alex: !!python/object/apply:os.system ['true']",
    "Alex:\n  phone_: '+12025550123'",
    "Alex:\n  notes: [unsupported, list]",
    "Alex:\n  birthday: 1990",
])
def test_invalid_data_rejected(tmp_path, text):
    p = tmp_path / "contacts.yml"
    p.write_text(text)
    with pytest.raises(Exception):
        module.read_labels(p)


def test_duplicate_numbers_are_ambiguous(tmp_path):
    p = tmp_path / "contacts.yml"
    p.write_text('Alex:\n  phone: "+12025550123"\nJordan:\n  phone_home: "+12025550123"\n')
    assert module.read_labels(p) == {}


def test_national_numbers_remain_exact(tmp_path):
    p = tmp_path / "contacts.yml"
    p.write_text('Alex:\n  phone: "2025550123"\n  phone_mobile: "+12025550123"\n')
    assert module.read_labels(p) == {
        "2025550123": "Alex", "+12025550123": "Alex [mobile]"}


def test_file_bound_and_special_file(tmp_path):
    p = tmp_path / "contacts.yml"
    p.write_bytes(b" " * (256 * 1024 + 1))
    with pytest.raises(ValueError):
        module.read_labels(p)
    p.unlink()
    os.mkfifo(p)
    with pytest.raises(ValueError):
        module.read_labels(p)


def test_native_reader_handles_phone_sized_book_without_python_scan(
        tmp_path, monkeypatch, contacts_loader_backend):
    "The 609-label book must use native parsing in both validation passes."
    if contacts_loader_backend != "native":
        pytest.skip("Native parser performance contract")
    import yaml.scanner

    def reject_python_scan(_self):
        pytest.fail("Native contacts reader entered the pure-Python scanner")

    monkeypatch.setattr(yaml.scanner.Scanner, "fetch_more_tokens", reject_python_scan)
    p = tmp_path / "contacts.yml"
    text = "".join(
        f'Synthetic{i:03d}:\n  phone: "+1202555{i:04d}"\n  notes: fixturedata\n'
        for i in range(609))
    assert len(text.encode()) == 35931
    p.write_text(text)
    expected = {f"+1202555{i:04d}": f"Synthetic{i:03d}" for i in range(609)}
    assert module.read_labels(p) == expected
    # A fresh CLI process retains the actual 128 MiB/2 CPU-second limits.
    result = subprocess.run(
        [sys.executable, "-I", str(Path(module.__file__))], input=str(p),
        capture_output=True, text=True, timeout=5)
    assert result.returncode == 0
    assert json.loads(result.stdout) == expected
    assert p.read_text() == text
