"""Select installation packages for releases and manual previews."""

import argparse
import json
from pathlib import Path


TARGETS = (
    ('macos-arm64', 'macos', 'arm64', 'macos-15'),
    ('macos-x64', 'macos', 'x64', 'macos-15-intel'),
    ('windows-x64', 'windows', 'x64', 'windows-2022'),
    ('linux-x64', 'linux', 'x64', 'ubuntu-22.04'),
    ('android-arm64', 'android', 'arm64', 'ubuntu-24.04'),
    ('android-x64', 'android', 'x64', 'ubuntu-24.04'),
)


def package_matrix(target):
    return [dict(target=name, platform=platform, arch=arch, runner=runner)
            for name, platform, arch, runner in TARGETS if target in ('all', name)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', required=True, choices=['all', *(entry[0] for entry in TARGETS)])
    parser.add_argument('--github-output', type=Path)
    args = parser.parse_args()
    entries = package_matrix(args.target)
    matrix = json.dumps({'include': entries}, separators=(',', ':'))
    if args.github_output:
        with args.github_output.open('a', encoding='utf-8') as output:
            print(f'matrix={matrix}', file=output)
    print(matrix)


if __name__ == '__main__':
    main()
