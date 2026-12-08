"""Filesystem contracts of the camera postprocessor, with synthetic conversion."""

import importlib.util
from pathlib import Path
import subprocess
import shutil
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "camera", Path(__file__).parents[1] / "deploy/pinephone/camera-postprocess.py"
)
camera = importlib.util.module_from_spec(spec)
spec.loader.exec_module(camera)


class CameraPublication(unittest.TestCase):
    def test_validation_rejects_truncated_jpeg(self):
        if not shutil.which("convert") or not shutil.which("identify"):
            self.skipTest("ImageMagick is required for the full-decoder check")
        image = subprocess.run(
            ["convert", "-size", "128x128", "plasma:fractal", "jpg:-"],
            stdout=subprocess.PIPE, check=True,
        ).stdout
        for payload, expected in [(image, 0), (image[:len(image) // 2], 1)]:
            result = subprocess.run(
                ["identify", "+ping", "-quiet", "-regard-warnings", "jpg:-"],
                input=payload, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.assertEqual(result.returncode, expected)

    def test_processing_timeout_stops_child(self):
        with tempfile.TemporaryDirectory() as work:
            pid_file = Path(work) / "child.pid"
            program = (
                "import subprocess,time,pathlib,sys; "
                "p=subprocess.Popen(['sleep','30']); "
                "pathlib.Path(sys.argv[1]).write_text(str(p.pid)); time.sleep(30)"
            )
            with self.assertRaises(subprocess.TimeoutExpired):
                camera.run([__import__("sys").executable, "-c", program, str(pid_file)], timeout=0.3)
            child = Path("/proc") / pid_file.read_text() / "stat"
            if child.exists():
                self.assertEqual(child.read_text().split()[2], "Z")

    def test_capture_collision_preserves_existing_photo(self):
        with tempfile.TemporaryDirectory() as home:
            destination = Path(home) / "camera"
            destination.mkdir()
            old = destination / "IMG20260102-030405-010101010101.jpg"
            old.write_bytes(b"previous photo")

            def convert(arguments, **_kwargs):
                if arguments[0].endswith("postprocess.sh"):
                    Path(arguments[2] + ".jpg").write_bytes(b"synthetic converted JPEG")

            with patch.object(camera.Path, "home", return_value=Path(home)), \
                 patch.object(camera, "run", side_effect=convert), \
                 patch.object(camera.datetime, "datetime") as clock, \
                 patch.object(camera.os, "urandom", side_effect=[b"\x01" * 6, b"\x02" * 6]):
                clock.now.return_value.strftime.return_value = "20260102-030405"
                saved = camera.capture("synthetic burst")
            self.assertEqual(old.read_bytes(), b"previous photo")
            self.assertEqual(saved.read_bytes(), b"synthetic converted JPEG")
            self.assertEqual(set(destination.iterdir()), {old, saved})

    def test_failed_conversion_does_not_publish_a_photo(self):
        with tempfile.TemporaryDirectory() as home:
            with patch.object(camera.Path, "home", return_value=Path(home)), \
                 patch.object(camera, "run", side_effect=subprocess.CalledProcessError(1, "convert")):
                with self.assertRaises(subprocess.CalledProcessError):
                    camera.capture("synthetic burst")
            self.assertEqual(list((Path(home) / "camera").iterdir()), [])

    def test_failed_validation_does_not_publish_a_photo(self):
        with tempfile.TemporaryDirectory() as home:
            def convert(arguments, **_kwargs):
                if arguments[0].endswith("postprocess.sh"):
                    Path(arguments[2] + ".jpg").write_bytes(b"broken image")
                else:
                    raise subprocess.CalledProcessError(1, "identify")

            with patch.object(camera.Path, "home", return_value=Path(home)), \
                 patch.object(camera, "run", side_effect=convert):
                with self.assertRaises(subprocess.CalledProcessError):
                    camera.capture("synthetic burst")
            self.assertEqual(list((Path(home) / "camera").iterdir()), [])


if __name__ == "__main__":
    unittest.main()
