"""Exercise the real replacement helper without launching Vela or an AppImage mount."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


HELPER = Path(sys.argv.pop(1)).resolve()


class UpdateHelperTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="vela-updater-test-")
        self.directory = Path(self.temp.name)
        self.helper = self.directory / "helper"
        shutil.copy2(HELPER, self.helper)
        self.current = self.directory / "Vela.AppImage"
        self.staged = self.directory / "staged.AppImage"
        self.backup = self.directory / "previous.AppImage"
        self.marker = self.directory / "started"
        self.rollback_marker = self.directory / "rolled-back"
        self.old = self.program("old")
        self.new = self.program("new")
        self.current.write_bytes(self.old)
        self.current.chmod(0o700)
        self.staged.write_bytes(self.new)
        self.staged.chmod(0o700)
        self.original = self.current.stat()
        parent = subprocess.Popen(["true"])
        parent.wait()
        self.exited_parent = parent.pid

    def tearDown(self):
        self.temp.cleanup()

    def program(self, name):
        acknowledgement = ""
        if name == "new":
            acknowledgement = (
                "python3 -c 'import os,socket; s=socket.socket(socket.AF_UNIX,"
                "socket.SOCK_DGRAM); s.sendto(b\"1\",os.environ[\"VELA_UPDATE_READY_SOCKET\"])'\n"
                "sleep 1\n"
            )
        elif name == "old":
            acknowledgement = (
                f'if [ "$VELA_UPDATE_ROLLED_BACK" = 1 ]; then touch \'{self.rollback_marker}\'; fi\n'
            )
        return f"#!/bin/sh\nprintf {name} > '{self.marker}'\n{acknowledgement}".encode()

    def start_helper(self, digest=None, timeout_ms=500):
        checksum = digest or hashlib.sha256(self.staged.read_bytes()).hexdigest()
        return subprocess.Popen(
            [str(self.helper), str(self.current), str(self.staged), str(self.backup),
             checksum, str(self.exited_parent), str(self.original.st_dev),
             str(self.original.st_ino), str(timeout_ms)],
            env=os.environ | {"TMPDIR": str(self.directory)},
        )

    def install(self, digest=None, expected="old", timeout_ms=500):
        with self.start_helper(digest, timeout_ms) as helper:
            result = helper.wait(timeout=5)
        for _ in range(100):
            if self.marker.exists() and self.marker.read_text() == expected:
                break
            time.sleep(0.01)
        return result

    def test_replaces_and_relaunches(self):
        self.assertEqual(self.install(expected="new", timeout_ms=3000), 0)
        self.assertEqual(self.current.read_bytes(), self.new)
        self.assertEqual(self.marker.read_text(), "new")
        self.assertFalse(self.backup.exists())
        self.assertFalse(self.staged.exists())
        self.assertFalse(self.helper.exists())

    def test_tampered_payload_keeps_old_version(self):
        self.assertEqual(self.install("0" * 64), 4)
        self.assertEqual(self.current.read_bytes(), self.old)
        self.assertEqual(self.marker.read_text(), "old")

    def test_changed_installation_is_not_overwritten(self):
        replacement = self.directory / "different.AppImage"
        replacement.write_bytes(self.program("other"))
        replacement.chmod(0o700)
        os.replace(replacement, self.current)
        self.assertEqual(self.install(expected="other"), 4)
        self.assertEqual(self.marker.read_text(), "other")

    def test_existing_backup_is_not_overwritten(self):
        self.backup.write_text("user file")
        self.assertEqual(self.install(), 5)
        self.assertEqual(self.backup.read_text(), "user file")
        self.assertEqual(self.current.read_bytes(), self.old)

    def test_failed_launch_restores_old_version(self):
        self.staged.write_bytes(b"not an executable")
        self.assertEqual(self.install(), 7)
        self.assertEqual(self.current.read_bytes(), self.old)
        self.assertEqual(self.marker.read_text(), "old")

    def test_crash_after_exec_restores_old_version(self):
        self.staged.write_bytes(b"#!/bin/sh\nexit 1\n")
        self.assertEqual(self.install(), 7)
        self.assertEqual(self.current.read_bytes(), self.old)
        self.assertEqual(self.marker.read_text(), "old")
        self.assertFalse(self.backup.exists())
        for _ in range(100):
            if self.rollback_marker.exists():
                break
            time.sleep(0.01)
        self.assertTrue(self.rollback_marker.exists())

    def test_startup_timeout_stops_candidate_and_restores_old_version(self):
        self.staged.write_bytes(b"#!/bin/sh\nsleep 60\n")
        self.assertEqual(self.install(), 7)
        self.assertEqual(self.current.read_bytes(), self.old)
        self.assertEqual(self.marker.read_text(), "old")
        self.assertFalse(self.backup.exists())

    def test_target_changed_during_startup_keeps_backup_and_new_target(self):
        self.staged.write_bytes(self.program("pending") + b"sleep 60\n")
        with self.start_helper(timeout_ms=1000) as helper:
            for _ in range(100):
                if self.marker.exists():
                    break
                time.sleep(0.01)
            self.assertEqual(self.marker.read_text(), "pending")
            other = self.directory / "user-replacement"
            other.write_bytes(self.program("other"))
            other.chmod(0o700)
            os.replace(other, self.current)
            self.assertEqual(helper.wait(timeout=5), 7)
        self.assertEqual(self.backup.read_bytes(), self.old)
        self.assertEqual(self.current.read_bytes(), self.program("other"))

    def test_interrupted_helper_retains_previous_package(self):
        self.staged.write_bytes(self.program("pending") + b"sleep 2\n")
        with self.start_helper(timeout_ms=3000) as helper:
            for _ in range(100):
                if self.marker.exists():
                    break
                time.sleep(0.01)
            self.assertEqual(self.marker.read_text(), "pending")
            helper.kill()
            helper.wait(timeout=5)
        self.assertEqual(self.backup.read_bytes(), self.old)
        self.assertEqual(self.current.read_bytes(), self.program("pending") + b"sleep 2\n")

    def test_symlink_is_rejected_without_touching_its_target(self):
        payload = self.directory / "payload"
        payload.write_bytes(self.new)
        self.staged.unlink()
        self.staged.symlink_to(payload)
        self.assertEqual(self.install(), 4)
        self.assertEqual(payload.read_bytes(), self.new)
        self.assertEqual(self.current.read_bytes(), self.old)


if __name__ == "__main__":
    unittest.main()
