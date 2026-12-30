"""Offline checks for the guided Docker helper. No Docker daemon is contacted."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class DockerInstallerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.log = self.home / "calls"
        docker = self.bin / "docker"
        docker.write_text("""#!/bin/sh
printf '%s\\n' "$*" >> "$MOCK_LOG"
case "$1" in
  context) printf '%s\\n' "${MOCK_ENDPOINT:-unix:///var/run/docker.sock}" ;;
  info) [ "${MOCK_FAILURE:-}" != info ] || exit 1
        printf '%s\\n' linux/x86_64 ;;
  compose)
    case "$2" in
      version) exit 0 ;;
      up) printf '%s\\n' '--wait' ;;
      *) [ "${MOCK_FAILURE:-}" != config ] ;;
    esac ;;
  ps) [ "${MOCK_FAILURE:-}" != ps ] || exit 1
      [ "${MOCK_COLLISION:-}" != container ] || printf 'existing\\n' ;;
  volume) [ "${MOCK_COLLISION:-}" != volume ] || printf 'clubboard_board-data\\n' ;;
  network) [ "${MOCK_COLLISION:-}" != network ] || printf 'clubboard_default\\n' ;;
  image) [ "${MOCK_COLLISION:-}" != image ] || printf 'rubyboard-clubboard:local\\n' ;;
  *) exit 99 ;;
esac
""")
        docker.chmod(0o755)
        ss = self.bin / "ss"
        ss.write_text("#!/bin/sh\nexit 0\n")
        ss.chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin",
                    "MOCK_LOG": str(self.log)}
        for key in ("DOCKER_HOST", "DOCKER_CONTEXT", "COMPOSE_FILE", "COMPOSE_PROFILES"):
            self.env.pop(key, None)

    def invoke(self, *args, **changes):
        return subprocess.run([str(ROOT / "bin/install-docker"), *args],
                              env={**self.env, **changes}, text=True, capture_output=True)

    def check(self, *args, **changes):
        return self.invoke("--host", "forum.example.test", "--project", "clubboard",
                           "--check", *args, **changes)

    def test_help_needs_no_daemon(self):
        self.assertEqual(self.invoke("--help").returncode, 0)
        self.assertFalse(self.log.exists())

    def test_read_only_default_and_sqlite_checks(self):
        for args in ((), ("--database", "sqlite")):
            result = self.check(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("No image, volume or board was created", result.stdout)
        self.assertFalse((self.home / ".local").exists())
        calls = self.log.read_text().splitlines()
        self.assertFalse(any(" build " in line or " run " in line or " exec " in line for line in calls))
        self.assertTrue(any("compose.postgresql.yaml" in line for line in calls))

    def test_invalid_inputs_do_not_contact_docker(self):
        for args in (("--host", "https://forum.example.test", "--project", "clubboard"),
                     ("--host", "127.0.0.1", "--project", "clubboard"),
                     ("--host", "forum.example.test\nOTHER=value", "--project", "clubboard"),
                     ("--host", "forum.example.test", "--project", "Bad"),
                     ("--host", "forum.example.test", "--project", "clubboard", "--database", "mysql")):
            with self.subTest(args=args):
                self.assertNotEqual(self.invoke("--check", *args).returncode, 0)
        self.assertFalse(self.log.exists())

    def test_existing_resources_are_refused(self):
        for collision in ("container", "volume", "network", "image"):
            with self.subTest(collision=collision):
                self.assertNotEqual(self.check(MOCK_COLLISION=collision).returncode, 0)
        self.assertFalse((self.home / ".local").exists())

    def test_remote_and_failed_inspection_are_refused(self):
        self.assertNotEqual(self.check(MOCK_ENDPOINT="ssh://host").returncode, 0)
        self.assertNotEqual(self.check(MOCK_FAILURE="info").returncode, 0)
        self.assertNotEqual(self.check(MOCK_FAILURE="ps").returncode, 0)
        self.assertNotEqual(self.check(MOCK_FAILURE="config").returncode, 0)
        self.assertNotEqual(self.check(DOCKER_HOST="tcp://localhost:2375").returncode, 0)

    def test_noninteractive_install_refused(self):
        result = self.invoke("--host", "forum.example.test", "--project", "clubboard", "--yes")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("private interactive terminal", result.stderr)
        self.assertFalse((self.home / ".local").exists())

    def test_existing_state_refused(self):
        state = self.home / ".local/share/rubyboard-compose/clubboard"
        state.mkdir(parents=True, mode=0o700)
        self.assertNotEqual(self.check().returncode, 0)
        self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
