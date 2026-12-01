"""Select general CI checks; native builds are planned separately."""

import argparse
from pathlib import Path
import subprocess
import sys


CHECKS = ('flutter', 'desktop_data', 'rust', 'release')
ALL_CHECKS = frozenset(CHECKS)
DESKTOP_TESTS = frozenset({
    'test/peer_store_test.dart',
    'test/received_storage_desktop_test.dart',
    'test/background_settings_test.dart',
    'test/app_update_test.dart',
})


def select_checks(paths):
    checks = set()
    for path in paths:
        if (path in ('pubspec.yaml', 'pubspec.lock', 'flutter_rust_bridge.yaml',
                     '.github/workflows/ci.yml', '.metadata',
                     'tool/release/ci_checks.py', 'tool/release/test_ci_checks.py')
                or path.startswith('lib/src/rust/')
                or path == 'rust/src/frb_generated.rs'):
            return ALL_CHECKS
        if path.endswith('.md') or path.startswith('docs/'):
            continue
        if path.startswith(('lib/', 'assets/')) or path in ('analysis_options.yaml', 'l10n.yaml'):
            checks.update(('flutter', 'desktop_data'))
        elif path.startswith(('test/', 'test_driver/', 'integration_test/')):
            checks.add('flutter')
            if path in DESKTOP_TESTS or path.startswith('test/support/'):
                checks.add('desktop_data')
        elif path.startswith(('rust/', 'rust_builder/')):
            checks.add('rust')
        elif path.startswith(('tool/release/', 'packaging/', '.github/workflows/', 'shared/desktop/')):
            checks.add('release')
        elif path.startswith(('android/', 'ios/', 'macos/', 'windows/', 'linux/')):
            # Native validation is selected independently. Retain the standalone
            # desktop helper checks, which are not all included in runner builds.
            if path.startswith('linux/'):
                checks.add('release')
        elif path == 'tool/check_core_contracts.dart':
            checks.add('flutter')
        else:
            # A new path must not silently remove test coverage.
            return ALL_CHECKS
    return frozenset(checks)


def changed_checks(base):
    try:
        paths = subprocess.check_output([
            'git', 'diff', '--no-renames', '--name-only', '-z', base, 'HEAD',
        ]).decode('utf-8', errors='surrogateescape').split('\0')
    except subprocess.CalledProcessError:
        print('Unable to compare revisions; selecting complete CI.', file=sys.stderr)
        return ALL_CHECKS
    return select_checks(path for path in paths if path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--base')
    mode.add_argument('--full', action='store_true')
    parser.add_argument('--github-output', type=Path, required=True)
    args = parser.parse_args()
    checks = ALL_CHECKS if args.full else changed_checks(args.base)
    with args.github_output.open('a', encoding='utf-8') as output:
        for check in CHECKS:
            print(f'{check}={str(check in checks).lower()}', file=output)
    print('Selected general CI checks: ' + (', '.join(sorted(checks)) or 'none'))


if __name__ == '__main__':
    main()
