"""Validate the maintainer's candidate evidence, not merely a CI badge."""

import hashlib
import json
from pathlib import Path
import re
from typing import Callable

from feeds import required_artifacts

EVIDENCE_NAME = "acceptance.json"
ORIGIN_NAME = "candidate-build.json"
PLATFORMS = ("android", "macos-arm64", "macos-x64", "windows", "linux-x11", "linux-wayland")
PREVIEWS = ("iphone", "ipad")
RECOVERY = ("transport-committed", "publishing", "published-before-history", "history-write")
SCENARIOS = ("bidirectional-transfer", "network", "authorization-and-storage", "system-integration",
             "previous-version-interop", "previous-version-upgrade", "rejected-update-and-rollback")


def asset_names(version: str) -> set[str]:
    targets = required_artifacts(version)
    return {*targets.values(), *(f"{target}.json" for target in targets), "SHA256SUMS",
            *(f"Vela-{version}-macos-{arch}.dmg" for arch in ("arm64", "x64"))}


def asset_digests(version: str, assets: list[dict]) -> dict[str, str]:
    names = asset_names(version)
    return {asset["name"]: asset["digest"] for asset in assets if asset["name"] in names}


def write_origin(tag: str, commit: str, version: dict, run: int, dist: Path, feeds: Path) -> None:
    if run <= 0:
        raise ValueError("Candidate preparation must identify its Release workflow run")
    digests = {}
    for name in sorted(asset_names(version['version'])):
        path = feeds / name if name.endswith('.json') else dist / name
        with path.open('rb') as stream:
            digests[name] = 'sha256:' + hashlib.file_digest(stream, 'sha256').hexdigest()
    origin = dict(schema=1, tag=tag, commit=commit, build=version['build'], buildRun=run, assets=digests)
    (dist / ORIGIN_NAME).write_text(json.dumps(origin, indent=2, sort_keys=True) + '\n')


def _nonempty(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _row(group: dict, name: str, required: bool, thresholds: dict[str, int] | None = None) -> None:
    row = group.get(name)
    if not isinstance(row, dict) or not all(_nonempty(row.get(key))
                                           for key in ('device', 'os', 'network', 'direction', 'notes')):
        raise ValueError(f"Acceptance evidence missing device, OS, network, direction or notes: {name}")
    if row.get('result') not in ('pass', 'fail', 'not-run'):
        raise ValueError(f"Acceptance evidence missing a valid result: {name}")
    if row['result'] == 'pass' and any(row[key] == 'not-run' for key in ('device', 'os', 'network', 'direction', 'notes')):
        raise ValueError(f"Acceptance pass requires actual evidence: {name}")
    if required and row['result'] != 'pass':
        raise ValueError(f"Stable acceptance is not passed: {name}")
    if row['result'] == 'pass' and thresholds:
        for field, minimum in thresholds.items():
            value = row.get(field)
            if type(value) is not int or value < minimum:
                raise ValueError(f"Acceptance threshold not met: {name}/{field}")
        if type(row.get('unresolvedRegressions')) is not int or row['unresolvedRegressions'] != 0:
            raise ValueError(f"Acceptance has unresolved regressions: {name}")


def validate_identity(record: dict, tag: str, commit: str, version: dict, assets: list[dict]) -> int:
    if (not isinstance(record, dict) or type(record.get('schema')) is not int or record['schema'] != 1 or
            record.get('tag') != tag or record.get('commit') != commit or record.get('build') != version['build']):
        raise ValueError("Acceptance evidence does not identify this candidate")
    run = record.get('buildRun')
    if type(run) is not int or run <= 0:
        raise ValueError("Acceptance evidence must identify the candidate build run")
    digests = asset_digests(version['version'], assets)
    if set(digests) != asset_names(version['version']) or record.get('assets') != digests:
        raise ValueError("Acceptance evidence does not match this candidate's asset digests")
    return run


def validate(record: dict, tag: str, commit: str, version: dict, assets: list[dict]) -> int:
    run = validate_identity(record, tag, commit, version, assets)
    smoke = record.get('smokeRun')
    if type(smoke) is not int or smoke <= 0:
        raise ValueError("Acceptance must identify the packaged desktop smoke run")
    stable = not version['prerelease']
    groups = record.get('checks')
    if not isinstance(groups, dict) or not all(isinstance(groups.get(key), dict)
                                               for key in ('platforms', 'recovery', 'scenarios')):
        raise ValueError("Acceptance evidence is missing its check groups")
    for name in PLATFORMS:
        _row(groups['platforms'], name, stable, {'lifecycleCycles': 20})
    for name in PREVIEWS:
        _row(groups['platforms'], name, False)
    for name in RECOVERY:
        _row(groups['recovery'], name, stable, {'processRestarts': 3, 'recoveryRepeats': 2})
    for name in SCENARIOS:
        _row(groups['scenarios'], name, stable)
    return run


def _download(tag: str, name: str, assets: list[dict], directory: Path, gh: Callable[..., str]) -> dict:
    asset = next((asset for asset in assets if asset['name'] == name), None)
    if (not asset or asset['state'] != 'uploaded' or type(asset['size']) is not int or
            not 0 < asset['size'] <= 64 * 1024 or not re.fullmatch(r'sha256:[0-9a-f]{64}', asset['digest'] or '')):
        raise ValueError(f"Missing or incomplete candidate evidence: {name}")
    gh('release', 'download', tag, '--pattern', name, '--dir', str(directory))
    path = directory / name
    if not path.is_file() or path.stat().st_size != asset['size']:
        raise ValueError(f"Downloaded candidate evidence size mismatch: {name}")
    data = path.read_bytes()
    if 'sha256:' + hashlib.sha256(data).hexdigest() != asset['digest']:
        raise ValueError(f"Downloaded candidate evidence digest mismatch: {name}")
    return json.loads(data)


def verified_origin(repo: str, tag: str, commit: str, version: dict, assets: list[dict], directory: Path,
                    gh: Callable[..., str]) -> dict:
    record = _download(tag, ORIGIN_NAME, assets, directory, gh)
    run_id = validate_identity(record, tag, commit, version, assets)
    run = json.loads(gh('api', f'repos/{repo}/actions/runs/{run_id}'))
    if (run.get('head_sha') != commit or run.get('path') != '.github/workflows/release.yml' or
            run.get('conclusion') != 'success' or run.get('head_branch') != tag or
            run.get('event') not in ('push', 'workflow_dispatch')):
        raise ValueError('Acceptance build run is not a successful Release run for this exact tag and commit')
    return record


def template(origin: dict) -> dict:
    base = dict(device='not-run', os='not-run', network='not-run', direction='not-run',
                notes='not-run', result='not-run')
    return dict(origin, smokeRun=0, checks={
        'platforms': {name: dict(base, lifecycleCycles=0, unresolvedRegressions=0)
                      for name in (*PLATFORMS, *PREVIEWS)},
        'recovery': {name: dict(base, processRestarts=0, recoveryRepeats=0, unresolvedRegressions=0)
                     for name in RECOVERY},
        'scenarios': {name: base.copy() for name in SCENARIOS},
    })


def verify(repo: str, tag: str, commit: str, version: dict, assets: list[dict], directory: Path,
           gh: Callable[..., str]) -> None:
    origin = verified_origin(repo, tag, commit, version, assets, directory, gh)
    record = _download(tag, EVIDENCE_NAME, assets, directory, gh)
    if validate(record, tag, commit, version, assets) != origin['buildRun']:
        raise ValueError("Acceptance evidence refers to a different Release build run")
    smoke = json.loads(gh('api', f"repos/{repo}/actions/runs/{record['smokeRun']}"))
    expected_title = f"Packaged desktop smoke for {origin['buildRun']} (all)"
    if (smoke.get('head_sha') != commit or smoke.get('path') != '.github/workflows/package-smoke.yml' or
            smoke.get('conclusion') != 'success' or smoke.get('head_branch') != tag or
            smoke.get('event') != 'workflow_dispatch' or smoke.get('display_title') != expected_title):
        raise ValueError('Acceptance desktop smoke did not pass for both packages from the exact candidate build')
