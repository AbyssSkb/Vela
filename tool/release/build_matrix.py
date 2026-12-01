"""Select native PR validation and explicitly requested installation packages."""

import argparse
import json
from pathlib import Path
import subprocess


TARGETS = (
    ('macos-arm64', 'macos', 'arm64', 'macos-15'),
    ('macos-x64', 'macos', 'x64', 'macos-15-intel'),
    ('windows-x64', 'windows', 'x64', 'windows-2022'),
    ('linux-x64', 'linux', 'x64', 'ubuntu-22.04'),
    ('android-arm64', 'android', 'arm64', 'ubuntu-24.04'),
    ('android-x64', 'android', 'x64', 'ubuntu-24.04'),
)
PRIMARY_TARGETS = ('macos-arm64', 'windows-x64', 'linux-x64', 'android-arm64')
PLATFORMS = ('macos', 'windows', 'linux', 'android')
COMMON_NATIVE_FILES = {
    '.github/workflows/build.yml',
    'flutter_rust_bridge.yaml',
    'pubspec.yaml',
    'pubspec.lock',
    'rust/Cargo.toml',
    'rust/Cargo.lock',
    'rust/cargokit.yaml',
    'rust/src/frb_generated.rs',
    'rust_builder/pubspec.yaml',
    'tool/release/build.sh',
    'tool/release/build_matrix.py',
}
COMMON_NATIVE_PREFIXES = ('lib/src/rust/', 'rust_builder/cargokit/')
COMMON_PACKAGE_FILES = {
    'LICENSE',
    'rust_builder/cargokit/LICENSE',
    'tool/release/notices.py',
    'tool/release/license_sources.json',
}


def matrix_entry(target, platform, arch, runner, package):
    return dict(target=target, platform=platform, arch=arch, runner=runner, package=package)


def package_matrix(target):
    return [matrix_entry(*entry, package=True) for entry in TARGETS
            if target == 'all' or entry[0] == target]


def pr_matrix(paths):
    native = set()
    packages = set()
    for path in paths:
        if path in COMMON_PACKAGE_FILES or path.startswith('tool/release/licenses/'):
            packages.update(PLATFORMS)
        elif path.endswith('.md') or path.startswith('docs/'):
            continue
        elif path in COMMON_NATIVE_FILES or path.startswith(COMMON_NATIVE_PREFIXES):
            native.update(PLATFORMS)
        elif path.startswith('shared/desktop/'):
            native.update(('windows', 'linux'))
        elif path in ('rust/src/android.rs', 'tool/release/android_signing.py'):
            native.add('android')
        elif path == 'tool/release/macos_entitlements.py':
            packages.add('macos')
        else:
            for platform in PLATFORMS:
                if path.startswith(f'packaging/{platform}/'):
                    packages.add(platform)
                elif path.startswith((f'{platform}/', f'rust_builder/{platform}/')):
                    native.add(platform)
    return [matrix_entry(*entry, package=entry[1] in packages) for entry in TARGETS
            if entry[0] in PRIMARY_TARGETS and entry[1] in (native | packages)]


def without_version(manifest):
    return b'\n'.join(line for line in manifest.splitlines() if not line.startswith(b'version:'))


def changed_paths(base):
    # Compare the PR merge commit to its base, including both sides of renames.
    paths = subprocess.check_output([
        'git', 'diff', '--no-renames', '--name-only', '-z', base, 'HEAD',
    ]).decode('utf-8', errors='surrogateescape').split('\0')
    if 'pubspec.yaml' in paths:
        previous = subprocess.run(['git', 'show', f'{base}:pubspec.yaml'], capture_output=True)
        current = subprocess.run(['git', 'show', 'HEAD:pubspec.yaml'], capture_output=True)
        if (previous.returncode == current.returncode == 0
                and without_version(previous.stdout) == without_version(current.stdout)):
            paths.remove('pubspec.yaml')
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--target', choices=['all', *(entry[0] for entry in TARGETS)])
    mode.add_argument('--changed-from')
    parser.add_argument('--github-output', type=Path)
    args = parser.parse_args()
    entries = (package_matrix(args.target) if args.target is not None
               else pr_matrix(changed_paths(args.changed_from)))
    matrix = json.dumps({'include': entries}, separators=(',', ':'))
    if args.github_output:
        with args.github_output.open('a', encoding='utf-8') as output:
            print(f'matrix={matrix}', file=output)
            print(f'has_targets={str(bool(entries)).lower()}', file=output)
    print(matrix)


if __name__ == '__main__':
    main()
