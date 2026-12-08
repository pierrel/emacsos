#!/usr/bin/python3
"""Megapixels 1.8 postprocessor: publish a verified JPEG under ~/camera."""

import datetime
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile


def run(arguments, timeout):
    """Bound a processing command and all children started by its shell script."""
    with subprocess.Popen(arguments, stdout=subprocess.DEVNULL, start_new_session=True) as process:
        try:
            result = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            raise
        if result:
            raise subprocess.CalledProcessError(result, arguments)


def notify(kind, text):
    """Return the capture result to the Emacs session that opened the camera."""
    auth = os.environ.get("EMACSOS_CAMERA_AUTH_FILE")
    token = os.environ.get("EMACSOS_CAMERA_TOKEN")
    if not auth or not token:
        return
    expression = "(emacsos-pinephone-camera-result %s %s %s)" % tuple(
        json.dumps(value, ensure_ascii=False) for value in (token, kind, text)
    )
    try:
        subprocess.run(
            ["/usr/bin/emacsclient", "-f", auth, "--eval", expression],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass


def capture(burst):
    """Convert the burst, then exclusively link its durable JPEG into camera."""
    destination = Path.home() / "camera"
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    # The packaged pipeline overwrites its target; give it a private directory.
    with tempfile.TemporaryDirectory(prefix=".capture-", dir=destination) as work:
        target = Path(work) / "photo"
        run(
            ["/usr/share/megapixels/postprocess.sh", burst, str(target), "0"],
            timeout=120,
        )
        image = target.with_suffix(".jpg")
        run(
            ["/usr/bin/identify", "+ping", "-quiet", "-regard-warnings", str(image)],
            timeout=15,
        )
        with image.open("rb") as stream:
            os.fsync(stream.fileno())
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        # link() fails if any earlier photo owns the name, including a symlink.
        while True:
            name = f"IMG{stamp}-{os.urandom(6).hex()}.jpg"
            saved = destination / name
            try:
                os.link(image, saved)
                break
            except FileExistsError:
                continue
        for directory in (destination, destination.parent):
            directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
    return saved


def main():
    # Megapixels passes burst directory, suggested target and save-raw setting.
    if len(sys.argv) != 4:
        return 2
    os.umask(0o077)
    try:
        saved = capture(sys.argv[1])
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Photo save not confirmed: {error}", file=sys.stderr)
        notify("error", "Photo save was not confirmed. Check *Camera log*.")
        # Megapixels 1.8 requires a final path line even when processing fails.
        print("/dev/null")
        return 1
    finally:
        # The native app creates exactly this private burst directory. Its
        # packaged processor removes it on success; we also clean up failures.
        burst = Path(sys.argv[1])
        if re.fullmatch(r"/tmp/megapixels\.[A-Za-z0-9]{6}", str(burst)) and not burst.is_symlink():
            shutil.rmtree(burst, ignore_errors=True)
    notify("saved", str(saved))
    print(saved)
    return 0


if __name__ == "__main__":
    sys.exit(main())
