import unittest
from unittest.mock import patch
from subprocess import CompletedProcess

from build_matrix import TARGETS, changed_paths, package_matrix, pr_matrix


class BuildMatrixTests(unittest.TestCase):
    def selected(self, *paths):
        return {entry['target']: entry['package'] for entry in pr_matrix(paths)}

    def test_ordinary_business_logic_and_docs_need_no_native_build(self):
        self.assertEqual(self.selected('lib/main.dart', 'lib/app_runtime.dart',
                                       'rust/src/api/node.rs', 'test/app_runtime_test.dart',
                                       'README.md', 'docs/architecture.md'), {})

    def test_platform_changes_use_one_native_target(self):
        for path, target in (
            ('android/app/src/main/AndroidManifest.xml', 'android-arm64'),
            ('rust/src/android.rs', 'android-arm64'),
            ('rust_builder/android/build.gradle', 'android-arm64'),
            ('macos/Shared/ShareInbox.swift', 'macos-arm64'),
            ('windows/runner/desktop_integration.cpp', 'windows-x64'),
            ('rust_builder/linux/CMakeLists.txt', 'linux-x64'),
        ):
            with self.subTest(path=path):
                self.assertEqual(self.selected(path), {target: False})

    def test_shared_desktop_changes_select_both_native_runners(self):
        self.assertEqual(self.selected('shared/desktop/tray_activity.h'),
                         {'windows-x64': False, 'linux-x64': False})

    def test_common_dependencies_and_build_configuration_use_primary_targets(self):
        expected = {target: False for target in (
            'macos-arm64', 'windows-x64', 'linux-x64', 'android-arm64')}
        for path in ('pubspec.yaml', 'pubspec.lock', 'rust/Cargo.lock',
                     'rust/src/frb_generated.rs', 'lib/src/rust/frb_generated.dart',
                     'rust_builder/cargokit/cmake/cargokit.cmake',
                     '.github/workflows/build.yml', 'tool/release/build.sh'):
            with self.subTest(path=path):
                self.assertEqual(self.selected(path), expected)

    def test_packaging_changes_build_only_affected_packages(self):
        self.assertEqual(self.selected('packaging/windows/vela.iss',
                                       'linux/runner/desktop_integration.cc',
                                       'packaging/macos/package.sh'),
                         {'windows-x64': True, 'linux-x64': False, 'macos-arm64': True})
        self.assertEqual(self.selected('tool/release/license_sources.json'),
                         {target: True for target in (
                             'macos-arm64', 'windows-x64', 'linux-x64', 'android-arm64')})

    def test_manual_target_and_release_matrix(self):
        all_targets = package_matrix('all')
        self.assertEqual({entry['target'] for entry in all_targets}, {
            'macos-arm64', 'macos-x64', 'windows-x64', 'linux-x64',
            'android-arm64', 'android-x64'})
        self.assertEqual(len(all_targets), 6)
        self.assertTrue(all(entry['package'] for entry in all_targets))
        for target, platform, arch, runner in TARGETS:
            with self.subTest(target=target):
                self.assertEqual(package_matrix(target), [dict(
                    target=target, platform=platform, arch=arch, runner=runner, package=True)])

    @patch('build_matrix.subprocess.run')
    @patch('build_matrix.subprocess.check_output', return_value=b'pubspec.yaml\0')
    def test_version_only_diff_does_not_trigger_native_build(self, diff, show):
        before = b'name: vela\nversion: 0.1.0+1\ndependencies:\n  foo: ^1.0\n'
        after = before.replace(b'0.1.0+1', b'0.1.1+2')
        show.side_effect = [CompletedProcess([], 0, before), CompletedProcess([], 0, after)]
        self.assertEqual(pr_matrix(changed_paths('base')), [])
        self.assertIn('--no-renames', diff.call_args.args[0])
        show.side_effect = [CompletedProcess([], 0, before),
                            CompletedProcess([], 0, after.replace(b'^1.0', b'^2.0'))]
        self.assertEqual(len(pr_matrix(changed_paths('base'))), 4)
        show.side_effect = [CompletedProcess([], 128, b''), CompletedProcess([], 0, after)]
        self.assertEqual(len(pr_matrix(changed_paths('base'))), 4)


if __name__ == '__main__':
    unittest.main()
