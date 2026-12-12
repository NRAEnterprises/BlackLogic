"""Exercise blacklogic.sh with inert stages; never run the real installer."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class OrchestrationTests(unittest.TestCase):
    def run_pipeline(self, first=0, second=0, recovery=0):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            source = (ROOT / 'blacklogic.sh').read_text()
            entry = path / 'blacklogic.sh'
            entry.write_text(source.replace('/var/log/blacklogic.log', str(path / 'run.log')))
            (path / 'blacklogic-ensure-tools.sh').write_text(
                'require_root() { :; }; ensure_tools() { :; }\n')
            (path / 'blacklogic-storage.sh').write_text(
                'bl_storage_init() { :; }; bl_prepare_run() { :; }; bl_cleanup_run() { :; }\n')

            def stage(name, body=':', rc=0):
                script = path / f'blacklogic-{name}.sh'
                script.write_text(f'#!/bin/bash\necho called:{name}\n{body}\nexit {rc}\n')
                script.chmod(0o755)

            for name in ('keep-awake', '01-env', '02-format', 'pool-agent', 'fix-mount', '04-aftermath'):
                stage(name)
            stage('fix-network', rc=recovery)
            stage('03-install', f'if [[ ! -e "{tmp}/attempted" ]]; then\n'
                  f'  touch "{tmp}/attempted"\n  exit {first}\nfi', second)
            result = subprocess.run(['bash', str(entry)], cwd='/', text=True,
                                    capture_output=True, timeout=5)
            calls = [line.removeprefix('called:') for line in result.stdout.splitlines()
                     if line.startswith('called:')]
            return result, calls[calls.index('03-install'):]

    def test_normal_success_runs_aftermath(self):
        result, calls = self.run_pipeline()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, ['03-install', '04-aftermath'])

    def test_terminal_failures_do_not_invoke_unrelated_recovery(self):
        for status, diagnostic in [(20, 'storage'), (22, 'package'), (23, 'boot'),
                                   (24, 'configuration'), (2, 'canceled'), (1, 'unclassified')]:
            with self.subTest(status=status):
                result, calls = self.run_pipeline(first=status)
                self.assertEqual(calls, ['03-install'])
                self.assertEqual(result.returncode, status)
                self.assertIn(diagnostic, result.stdout.lower())

    def test_confirmed_network_recovery_allows_one_retry(self):
        result, calls = self.run_pipeline(first=21)
        self.assertEqual(calls, ['03-install', 'fix-network', '03-install', '04-aftermath'])
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_unconfirmed_network_recovery_prevents_retry(self):
        result, calls = self.run_pipeline(first=21, recovery=1)
        self.assertEqual(calls, ['03-install', 'fix-network'])
        self.assertEqual(result.returncode, 21)

    def test_network_retry_does_not_loop_or_hide_next_error(self):
        for status in (21, 23):
            with self.subTest(status=status):
                result, calls = self.run_pipeline(first=21, second=status)
                self.assertEqual(calls, ['03-install', 'fix-network', '03-install'])
                self.assertEqual(result.returncode, status)


if __name__ == '__main__':
    unittest.main()
