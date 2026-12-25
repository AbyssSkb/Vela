import unittest

from build_matrix import TARGETS, package_matrix


class BuildMatrixTests(unittest.TestCase):
    def test_manual_target_and_release_matrix(self):
        all_targets = package_matrix('all')
        self.assertEqual({entry['target'] for entry in all_targets}, {
            'macos-arm64', 'macos-x64', 'windows-x64', 'linux-x64',
            'android-arm64', 'android-x64'})
        self.assertEqual(len(all_targets), 6)
        for target, platform, arch, runner in TARGETS:
            with self.subTest(target=target):
                self.assertEqual(package_matrix(target), [dict(
                    target=target, platform=platform, arch=arch, runner=runner)])


if __name__ == '__main__':
    unittest.main()
