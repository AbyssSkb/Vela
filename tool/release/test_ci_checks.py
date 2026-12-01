import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from ci_checks import ALL_CHECKS, changed_checks, changed_ios_preview, select_checks, select_ios_preview


class CiChecksTests(unittest.TestCase):
    def test_docs_and_native_only_do_not_trigger_unrelated_checks(self):
        for path in ('README.md', 'docs/releasing.md',
                     'android/app/src/main/MainActivity.kt',
                     'macos/Runner/AppDelegate.swift',
                     'windows/runner/desktop_integration.cpp',
                     'ios/Runner/AppDelegate.swift'):
            with self.subTest(path=path):
                self.assertEqual(select_checks([path]), set())
        self.assertEqual(select_checks(['linux/runner/desktop_entry.cc']), {'release'})
        self.assertEqual(select_checks(['shared/desktop/tray_activity.h']), {'release'})

    def test_dart_changes_keep_desktop_regression_coverage(self):
        for path in ('lib/app_runtime.dart', 'lib/l10n/app_en.arb',
                     'assets/icon.png', 'analysis_options.yaml',
                     'test/peer_store_test.dart', 'test/support/fakes.dart'):
            with self.subTest(path=path):
                self.assertEqual(select_checks([path]), {'flutter', 'desktop_data'})
        self.assertEqual(select_checks(['test/pairing_session_test.dart']), {'flutter'})
        self.assertEqual(select_checks(['tool/check_core_contracts.dart']), {'flutter'})

    def test_rust_and_release_changes_run_their_own_checks(self):
        self.assertEqual(select_checks(['rust/src/api/node.rs']), {'rust'})
        self.assertEqual(select_checks(['rust/Cargo.lock']), {'rust'})
        self.assertEqual(select_checks(['tool/release/build.sh']), {'release'})
        self.assertEqual(select_checks(['.github/workflows/release.yml']), {'release'})
        self.assertEqual(select_checks(['packaging/windows/vela.iss']), {'release'})

    def test_mixed_changes_take_union(self):
        self.assertEqual(select_checks(['README.md', 'test/pairing_session_test.dart',
                                        'rust/src/api/node.rs', 'packaging/linux/package.sh']),
                         {'flutter', 'rust', 'release'})

    def test_shared_contracts_and_unknown_paths_fail_open(self):
        for path in ('pubspec.yaml', 'pubspec.lock', 'flutter_rust_bridge.yaml',
                     'lib/src/rust/api/node.dart', 'rust/src/frb_generated.rs',
                     '.github/workflows/ci.yml', 'tool/release/ci_checks.py',
                     'tool/release/test_ci_checks.py', 'new_subsystem/config.toml'):
            with self.subTest(path=path):
                self.assertEqual(select_checks([path]), ALL_CHECKS)

    @patch('ci_checks.subprocess.check_output', side_effect=subprocess.CalledProcessError(128, 'git'))
    def test_missing_base_runs_full_ci(self, _):
        self.assertEqual(changed_checks('missing'), ALL_CHECKS)

    def test_ios_preview_includes_shared_runtime_and_dependencies(self):
        for path in ('lib/main.dart', 'lib/l10n/app_en.arb', 'assets/icon.png',
                     'rust/src/api/node.rs', 'rust/Cargo.lock', 'rust_builder/cargokit/build.sh',
                     'pubspec.yaml', 'pubspec.lock', 'flutter_rust_bridge.yaml',
                     'integration_test/ios_startup_test.dart', 'ios/Runner/AppDelegate.swift',
                     '.github/workflows/ios-preview.yml'):
            with self.subTest(path=path):
                self.assertTrue(select_ios_preview([path]))
        for path in ('docs/guide.md', 'README.md', 'android/app/MainActivity.kt',
                     'linux/runner/my_application.cc', 'test/transfer_history_test.dart',
                     'tool/release/publication.py'):
            with self.subTest(path=path):
                self.assertFalse(select_ios_preview([path]))
        self.assertTrue(select_ios_preview(['docs/guide.md', 'rust/src/lib.rs']))

    @patch('ci_checks.subprocess.check_output', side_effect=subprocess.CalledProcessError(128, 'git'))
    def test_missing_base_runs_ios_preview(self, _):
        self.assertTrue(changed_ios_preview('missing'))

    def test_real_git_comparison_covers_multiple_commits_deletions_and_renames(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(*args):
                return subprocess.run(['git', '-C', directory, *args],
                                      check=True, stdout=subprocess.PIPE).stdout
            git('init', '-q')
            git('config', 'user.name', 'CI Test')
            git('config', 'user.email', 'ci@example.invalid')
            for name in ('lib/main.dart', 'rust/src/lib.rs', 'docs/guide.md'):
                file = root / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text('before\n', encoding='utf-8')
            git('add', '.')
            git('commit', '-qm', 'base')
            base = git('rev-parse', 'HEAD').decode().strip()
            git('rm', 'rust/src/lib.rs')
            git('commit', '-qm', 'delete Rust')
            git('mv', 'lib/main.dart', 'docs/main.md')
            git('commit', '-qm', 'rename Dart into docs')
            with patch('ci_checks.subprocess.check_output',
                       side_effect=lambda args: git(*args[1:])):
                self.assertEqual(changed_checks(base), {'flutter', 'desktop_data', 'rust'})
                self.assertEqual(changed_checks('HEAD^'), {'flutter', 'desktop_data'})
                self.assertEqual(changed_checks('HEAD'), set())

    def test_cli_manual_full_outputs_all_flags(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'output'
            script = Path(__file__).with_name('ci_checks.py')
            subprocess.run(['python3', str(script), '--full', '--github-output', str(output)],
                           check=True, capture_output=True)
            self.assertEqual(dict(line.split('=') for line in output.read_text().splitlines()),
                             {name: 'true' for name in ALL_CHECKS})

    def test_ios_preview_cli_manual_run_selects_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'output'
            script = Path(__file__).with_name('ci_checks.py')
            subprocess.run(['python3', str(script), '--full', '--ios-preview',
                            '--github-output', str(output)], check=True, capture_output=True)
            self.assertEqual(output.read_text(), 'ios=true\n')


if __name__ == '__main__':
    unittest.main()
