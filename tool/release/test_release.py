import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from textwrap import dedent
import unittest
from unittest.mock import patch

from acceptance import PLATFORMS, PREVIEWS, RECOVERY, SCENARIOS
from feeds import generate, public_key, required_artifacts, signed_json
from android_signing import RELEASE_CERT_SHA256, configure, verify_release_signer
from macos_entitlements import validate as validate_macos_entitlements
from version import precedence, read_version
from verify_signing import verify_credentials


class ReleaseTests(unittest.TestCase):
    def test_android_release_requires_only_the_configured_signer(self):
        report = f"Signer #1 certificate SHA-256 digest: {RELEASE_CERT_SHA256}\n"
        verify_release_signer(report)
        v2_report = report.replace("Signer #1", "V2 Signer:")
        verify_release_signer(v2_report)
        verify_release_signer(v2_report + v2_report.replace("V2", "V3.0"))
        source_stamp = report.replace("Signer #1", "Source Stamp Signer:")
        verify_release_signer(v2_report + source_stamp.replace(RELEASE_CERT_SHA256, "0" * 64))
        other_signer = report.replace(RELEASE_CERT_SHA256, "0" * 64)
        for invalid in (
            "", source_stamp, other_signer, report + other_signer.replace("#1", "#2"),
            v2_report + other_signer.replace("Signer #1", "V3.0 Signer:"),
        ):
            with self.assertRaises(ValueError):
                verify_release_signer(invalid)

    @unittest.skipUnless(shutil.which('keytool'), 'Java keytool required')
    def test_credential_check_verifies_actual_signing_keys(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / 'update.pem'
            subprocess.run(['openssl', 'genpkey', '-algorithm', 'Ed25519',
                            '-out', str(key)], check=True)
            keystore = root / 'fixture.p12'
            password = 'fixture-password'
            java_env = os.environ | {'FIXTURE_PASSWORD': password}
            args = ['keytool', '-storetype', 'PKCS12', '-keystore', str(keystore),
                    '-alias', 'fixture', '-storepass:env', 'FIXTURE_PASSWORD']
            subprocess.run([*args, '-genkeypair', '-keyalg', 'RSA', '-keysize',
                            '2048', '-validity', '10', '-dname', 'CN=Test Fixture',
                            '-keypass:env', 'FIXTURE_PASSWORD', '-noprompt'],
                           env=java_env, check=True, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL)
            cert = subprocess.check_output([*args, '-exportcert'], env=java_env)
            expected = public_key(key)
            environment = {
                'UPDATE_PRIVATE_KEY_PEM': key.read_text(),
                'EXPECTED_PUBLIC_KEY': expected,
                'ANDROID_KEYSTORE_BASE64': base64.b64encode(keystore.read_bytes()).decode(),
                'ANDROID_KEYSTORE_PASSWORD': password,
                'ANDROID_KEY_ALIAS': 'fixture',
                'ANDROID_KEY_PASSWORD': password,
            }
            with patch('verify_signing.RELEASE_CERT_SHA256', hashlib.sha256(cert).hexdigest()):
                self.assertEqual(verify_credentials(environment), expected)
                with self.assertRaisesRegex(ValueError, 'must match'):
                    verify_credentials(environment | {'EXPECTED_PUBLIC_KEY': 'wrong'})
                with self.assertRaisesRegex(ValueError, 'cannot be accessed'):
                    verify_credentials(environment | {'ANDROID_KEYSTORE_PASSWORD': 'wrong-password'})
                with self.assertRaisesRegex(ValueError, 'cannot be accessed'):
                    verify_credentials(environment | {'ANDROID_KEY_PASSWORD': 'wrong-password'})
                with self.assertRaises(ValueError):
                    verify_credentials(environment | {'ANDROID_KEY_ALIAS': ''})
            with patch('verify_signing.RELEASE_CERT_SHA256', '0' * 64):
                with self.assertRaisesRegex(ValueError, 'certificate does not match'):
                    verify_credentials(environment)

    def test_macos_package_rejects_unexpanded_or_missing_sandbox_entitlements(self):
        info = {'CFBundleIdentifier': 'com.example.vela'}
        entitlements = {
            'com.apple.security.app-sandbox': True,
            'com.apple.security.temporary-exception.mach-lookup.global-name':
                ['com.example.vela-spks', 'com.example.vela-spki'],
        }
        validate_macos_entitlements(info, entitlements)
        for invalid in (
            entitlements | {'com.apple.security.app-sandbox': False},
            entitlements | {'com.apple.security.temporary-exception.mach-lookup.global-name':
                            ['$(PRODUCT_BUNDLE_IDENTIFIER)-spks', '$(PRODUCT_BUNDLE_IDENTIFIER)-spki']},
            entitlements | {'unexpanded': '$(OTHER_SETTING)'},
        ):
            with self.assertRaises(ValueError):
                validate_macos_entitlements(info, invalid)

    def test_draft_does_not_publish_or_change_live_feeds(self):
        result, commands = self.run_publication(publish=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(command[:3] == ['release', 'create', 'v1.2.3'] and '--draft' in command
                            for command in commands))
        self.assertTrue(any(command[:3] == ['release', 'upload', 'v1.2.3'] for command in commands))
        self.assertFalse(any(command[:2] == ['release', 'edit'] for command in commands))
        self.assertFalse(any(any(argument.startswith('updates') for argument in command)
                             for command in commands))

    def test_live_feeds_follow_completed_version_publication(self):
        result, commands = self.run_publication(publish=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        publish = next(i for i, command in enumerate(commands) if command[:2] == ['release', 'edit'])
        feeds, upload = next((i, command) for i, command in enumerate(commands)
                             if command[:3] == ['release', 'upload', 'updates-stable'])
        self.assertLess(publish, feeds)
        self.assertFalse(any(command[:3] == ['release', 'upload', 'v1.2.3'] for command in commands))
        self.assertEqual({Path(argument).name for argument in upload[3:] if not argument.startswith('-')},
                         {f'{target}.json' for target in required_artifacts('1.2.3')})

    def test_publish_retry_keeps_the_versioned_release_intact(self):
        result, commands = self.run_publication(publish=True, change='already published')
        self.assertEqual(result.returncode, 0, result.stderr)
        mutations = [command[:3] for command in commands if command[1] in ('create', 'edit', 'upload')]
        self.assertEqual(mutations, [['release', 'upload', 'updates-stable']])

    def test_review_verifies_assets_without_publishing(self):
        result, commands = self.run_publication(publish=True, verify_only=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Verified all update manifests', result.stdout)
        self.assertFalse(any(command[1] in ('create', 'edit', 'upload') for command in commands))

    def test_publish_rejects_missing_approval_or_changes_to_reviewed_draft(self):
        for change in ('no approval', 'changed notes', 'missing asset', 'bad checksum',
                       'changed download', 'moved tag', 'bad signature', 'wrong target',
                       'wrong version', 'wrong URL', 'wrong size', 'wrong digest',
                       'missing archive signature', 'wrong archive signature', 'wrong key'):
            with self.subTest(change=change):
                result, commands = self.run_publication(publish=True, change=change)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(any(command[1] in ('create', 'edit', 'upload') for command in commands))

    def test_partial_feed_refresh_is_detected_after_publication(self):
        result, commands = self.run_publication(publish=True, change='partial feed refresh')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Rolling feed verification failed', result.stderr)
        self.assertTrue(any(command[:2] == ['release', 'edit'] for command in commands))
        self.assertTrue(any(command[:3] == ['release', 'upload', 'updates-stable'] for command in commands))

    def test_older_versions_or_reused_build_numbers_cannot_be_released(self):
        for publish in (False, True):
            for prior in ('1.2.2+42', '1.2.4+41'):
                with self.subTest(publish=publish, prior=prior):
                    result, commands = self.run_publication(publish=publish, prior=prior)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(any(command[1] in ('create', 'edit', 'upload') for command in commands))

    def test_publication_requires_candidate_bound_acceptance(self):
        for change in ('missing acceptance', 'wrong acceptance commit', 'wrong acceptance digest',
                       'short lifecycle', 'short recovery', 'stable untested', 'wrong build run',
                       'wrong acceptance run', 'wrong smoke source'):
            with self.subTest(change=change):
                result, commands = self.run_publication(True, change=change)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(any(command[1] in ('create', 'edit', 'upload') for command in commands))
        result, _ = self.run_publication(True, candidate='1.2.3-beta.2', change='stable untested')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_beta_and_stable_publication_only_refresh_their_own_channel(self):
        cases = (
            ('1.2.3-beta.2', '1.2.3-beta.1+41', 'updates'),
            ('1.2.3', '2.0.0-beta.1+41', 'updates-stable'),
        )
        for candidate, prior, channel in cases:
            with self.subTest(channel=channel):
                result, commands = self.run_publication(True, candidate=candidate, prior=prior)
                self.assertEqual(result.returncode, 0, result.stderr)
                uploads = [command[2] for command in commands if command[:2] == ['release', 'upload']]
                self.assertEqual(uploads, [channel])
        result, _ = self.run_publication(True, candidate='1.2.3', prior='2.0.0-beta.1+42')
        self.assertNotEqual(result.returncode, 0)

    def test_published_channel_refresh_can_retry_after_another_channel_advances(self):
        result, commands = self.run_publication(
            True, candidate='1.2.3-beta.2', prior='1.2.3+43', change='already published')
        self.assertEqual(result.returncode, 0, result.stderr)
        mutations = [command[:3] for command in commands if command[1] in ('create', 'edit', 'upload')]
        self.assertEqual(mutations, [['release', 'upload', 'updates']])
        result, commands = self.run_publication(
            True, candidate='1.2.3-beta.2', prior='1.2.3-beta.3+43', change='already published')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(command[1] in ('create', 'edit', 'upload') for command in commands))

    def run_publication(self, publish, *, change=None, prior='1.2.2+41', verify_only=False,
                        candidate='1.2.3'):
        source = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / 'tool' / 'release'
            scripts.mkdir(parents=True)
            for name in ('version.py', 'publish.sh', 'feeds.py', 'publication.py', 'acceptance.py'):
                shutil.copyfile(source / name, scripts / name)
            tag = f'v{candidate}'
            channel = 'updates' if '-' in candidate else 'updates-stable'
            (root / 'pubspec.yaml').write_text(f'version: {candidate}+42\n')
            (root / 'bin').mkdir()
            targets = required_artifacts(candidate)
            packages = [*targets.values(), f'Vela-{candidate}-macos-arm64.dmg', f'Vela-{candidate}-macos-x64.dmg']
            manifests = [f'{target}.json' for target in targets]
            contents = {name: f'fixture {name}\n' for name in packages}
            key = root / 'signing.pem'
            subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", str(key)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            artifacts, feeds = root / 'fixture-dist', root / 'fixture-feeds'
            artifacts.mkdir()
            for name, data in contents.items():
                (artifacts / name).write_text(data)
            generate(artifacts, feeds, key, "owner/Vela", read_version(root / 'pubspec.yaml'))
            contents.update({path.name: path.read_text() for path in feeds.iterdir()})
            contents['SHA256SUMS'] = (artifacts / 'SHA256SUMS').read_text()
            if change == 'bad checksum':
                contents['SHA256SUMS'] = contents['SHA256SUMS'].replace(
                    hashlib.sha256(contents[packages[0]].encode()).hexdigest(), '0' * 64)
            target = 'macos-arm64.json' if change in ('missing archive signature', 'wrong archive signature') else 'android-arm64.json'
            envelope = json.loads(contents[target])
            if change == 'bad signature':
                envelope['signature'] = base64.b64encode(bytes(64)).decode()
            else:
                payload = json.loads(base64.b64decode(envelope['payload']))
                changes = {
                    'wrong target': ('arch', 'x64'),
                    'wrong version': ('version', '1.2.4'),
                    'wrong URL': ('url', 'https://github.com/owner/Vela/releases/download/v1.2.3/other.apk'),
                    'wrong size': ('size', 12345),
                    'wrong digest': ('sha256', '0' * 64),
                }
                if change in changes:
                    field, value = changes[change]
                    payload[field] = value
                    envelope = signed_json(key, payload)
                if change == 'missing archive signature':
                    del payload['edSignature']
                    envelope = signed_json(key, payload)
                if change == 'wrong archive signature':
                    payload['edSignature'] = base64.b64encode(bytes(64)).decode()
                    envelope = signed_json(key, payload)
            contents[target] = json.dumps(envelope)
            if change == 'missing asset':
                del contents['android-arm64.json']
            if not publish:
                for folder, names in (('dist', [*packages, 'SHA256SUMS']), ('feeds', manifests)):
                    (root / folder).mkdir()
                    for name in names:
                        (root / folder / name).write_text(contents[name])

            commit = 'a' * 40
            digests = {name: 'sha256:' + hashlib.sha256(data.encode()).hexdigest()
                       for name, data in contents.items()}
            contents['candidate-build.json'] = json.dumps(dict(
                schema=1, tag=tag, commit=commit, build=42, buildRun=123, assets=digests))
            if change != 'missing acceptance':
                row = dict(device='fixture device', os='fixture OS', network='same and different',
                           direction='both', notes='reviewed fixture', result='pass',
                           lifecycleCycles=20, processRestarts=3, recoveryRepeats=2,
                           unresolvedRegressions=0)
                evidence = dict(schema=1, tag=tag, commit=commit, build=42, buildRun=123,
                                smokeRun=124,
                                assets=digests.copy(),
                                checks={'platforms': {name: row.copy() for name in (*PLATFORMS, *PREVIEWS)},
                                        'recovery': {name: row.copy() for name in RECOVERY},
                                        'scenarios': {name: row.copy() for name in SCENARIOS}})
                if change == 'wrong acceptance commit':
                    evidence['commit'] = 'b' * 40
                elif change == 'wrong acceptance digest':
                    evidence['assets'][packages[0]] = 'sha256:' + '0' * 64
                elif change == 'short lifecycle':
                    evidence['checks']['platforms']['android']['lifecycleCycles'] = 19
                elif change == 'short recovery':
                    evidence['checks']['recovery'][RECOVERY[0]]['processRestarts'] = 2
                elif change == 'stable untested':
                    evidence['checks']['platforms']['android']['result'] = 'not-run'
                elif change == 'wrong acceptance run':
                    evidence['buildRun'] = 999
                contents['acceptance.json'] = json.dumps(evidence)
            release = {
                'assets': [{'name': name, 'id': str(i), 'state': 'uploaded', 'size': len(data),
                            'digest': 'sha256:' + hashlib.sha256(data.encode()).hexdigest()}
                           for i, (name, data) in enumerate(contents.items())],
                'body': 'Reviewed release notes', 'id': 'release-id', 'isDraft': True,
                'isPrerelease': '-' in candidate, 'name': f'Vela {candidate}', 'tagName': tag,
                'targetCommitish': commit,
            }
            fixture = {'commit': commit, 'prior': prior, 'release': release if publish else None,
                       'contents': contents, 'partial_feed_refresh': change == 'partial feed refresh',
                       'rolling_channel': channel}
            fixture['run'] = dict(head_sha='b' * 40 if change == 'wrong build run' else commit,
                                  path='.github/workflows/release.yml', conclusion='success',
                                  head_branch=tag, event='push')
            fixture['smoke'] = dict(head_sha=commit, path='.github/workflows/package-smoke.yml',
                                    conclusion='success', head_branch=tag, event='workflow_dispatch',
                                    display_title=f"Packaged desktop smoke for {999 if change == 'wrong smoke source' else 123} (all)")
            (root / 'release.json').write_text(json.dumps(fixture))
            gh = root / 'bin' / 'gh'
            gh.write_text('#!/usr/bin/env python3\n' + dedent(r'''
                import hashlib, json, os, sys
                from pathlib import Path

                args = sys.argv[1:]
                tag = os.environ['TAG']
                fixture = json.loads(Path('release.json').read_text())
                with open(os.environ['COMMANDS'], 'a') as log:
                    log.write(json.dumps(args) + '\n')

                if args[:2] == ['api', '--paginate']:
                    print('v' + fixture['prior'].partition('+')[0])
                    print('updates')
                    if fixture['release'] and not fixture['release']['isDraft']:
                        print(tag)
                elif any('/contents/pubspec.yaml' in argument for argument in args):
                    print(f"version: {fixture['prior']}")
                elif any('/commits/' in argument for argument in args):
                    print(fixture['commit'])
                elif any('/actions/runs/' in argument for argument in args):
                    print(json.dumps(fixture['smoke'] if args[1].endswith('/124') else fixture['run']))
                elif args[:3] == ['release', 'view', tag] and fixture['release']:
                    print(json.dumps(fixture['release']))
                elif args[:3] == ['release', 'view', fixture['rolling_channel']] and fixture.get('rolling_exists'):
                    print(json.dumps({'assets': fixture.get('rolling_assets', [])})
                          if '--json' in args else 'Vela update feeds')
                elif args[:3] == ['release', 'download', tag]:
                    directory = Path(args[args.index('--dir') + 1])
                    for name, data in fixture['contents'].items():
                        patterns = [args[i + 1] for i, arg in enumerate(args) if arg == '--pattern']
                        if name in patterns or ('*.json' in patterns and name.endswith('.json')):
                            (directory / name).write_text(data)
                elif args[:3] == ['release', 'upload', fixture['rolling_channel']]:
                    paths = [Path(argument) for argument in args[3:] if not argument.startswith('-')]
                    if fixture['partial_feed_refresh']:
                        paths.pop()
                    fixture['rolling_exists'] = True
                    fixture['rolling_assets'] = [
                        {'name': path.name, 'state': 'uploaded', 'size': path.stat().st_size,
                         'digest': 'sha256:' + hashlib.sha256(path.read_bytes()).hexdigest()}
                        for path in paths]
                    Path('release.json').write_text(json.dumps(fixture))
                elif args[0] != 'release' or args[1] not in ('create', 'edit', 'upload'):
                    sys.exit(1)
            '''))
            gh.chmod(0o755)
            git = root / 'bin' / 'git'
            git.write_text(f'#!/bin/sh\nprintf "%s\\n" "{commit}"\n')
            git.chmod(0o755)
            commands = root / 'commands.jsonl'
            commands.touch()
            environment = os.environ | {
                'PATH': str(root / 'bin') + os.pathsep + os.environ['PATH'],
                'RUNNER_TEMP': str(root), 'GH_REPO': 'owner/Vela', 'TAG': tag,
                'PUBLISH': str(publish).lower(), 'COMMANDS': str(commands),
                'APPROVED_FINGERPRINT': '',
                'GITHUB_RUN_ID': '123',
                'VELA_UPDATE_PUBLIC_KEY': (base64.b64encode(bytes(32)).decode()
                                           if change == 'wrong key' else public_key(key)),
            }
            if publish and change != 'no approval':
                reviewed = subprocess.run(['python3', str(scripts / 'publication.py'), 'fingerprint', tag],
                                          cwd=root, env=environment, capture_output=True, text=True)
                self.assertEqual(reviewed.returncode, 0, reviewed.stderr)
                environment['APPROVED_FINGERPRINT'] = reviewed.stdout.strip()
                commands.write_text('')
            if change == 'already published':
                release['isDraft'] = False
                fixture['rolling_exists'] = True
            elif change == 'changed notes':
                release['body'] = 'Unreviewed release notes'
            elif change == 'changed download':
                contents['android-arm64.json'] = 'unreviewed feed\n'
            elif change == 'moved tag':
                fixture['commit'] = 'b' * 40
            (root / 'release.json').write_text(json.dumps(fixture))
            command = (['python3', str(scripts / 'publication.py'), 'verify', tag]
                       if verify_only else ['bash', str(scripts / 'publish.sh')])
            result = subprocess.run(command, cwd=root, env=environment,
                                    capture_output=True, text=True)
            return result, [json.loads(line) for line in commands.read_text().splitlines()]

    def test_android_release_signing_has_no_debug_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            android = Path(directory)
            with self.assertRaises(ValueError):
                configure({}, android)
            self.assertFalse((android / 'key.properties').exists())
            configure({
                'ANDROID_KEYSTORE_BASE64': base64.b64encode(b'fixture-key').decode(),
                'ANDROID_KEYSTORE_PASSWORD': 'secret=one',
                'ANDROID_KEY_ALIAS': 'vela',
                'ANDROID_KEY_PASSWORD': 'secret:two',
            }, android)
            self.assertEqual((android / 'release.keystore').read_bytes(), b'fixture-key')
            properties = (android / 'key.properties').read_text()
            self.assertIn('storePassword=secret\\=one', properties)
            self.assertIn('keyPassword=secret\\:two', properties)

    def test_version_keeps_prerelease_and_validates_installer_bounds(self):
        with tempfile.TemporaryDirectory() as directory:
            spec = Path(directory) / "pubspec.yaml"
            spec.write_text("version: 1.2.3-beta.1+42\n")
            version = read_version(spec)
            self.assertEqual(version["tag"], "v1.2.3-beta.1")
            self.assertEqual(version["windows"], "1.2.3.42")
            self.assertTrue(version["prerelease"])
            for invalid in ("1.2.3", "1.2.3+0", "1.2.3+65536", "1.2.3+4;evil",
                            "01.2.3+4", "1.2.3-beta..1+4", "1.2.3-beta.01+4", "1.2.3-+4"):
                spec.write_text(f"version: {invalid}\n")
                with self.assertRaises(ValueError):
                    read_version(spec)

    def test_version_precedence_compares_beta_numbers_numerically(self):
        versions = ['0.1.0-beta.9', '0.1.0-beta.10', '0.1.0', '0.2.0-beta.1']
        self.assertEqual(sorted(reversed(versions), key=precedence), versions)

    def test_feeds_verify_real_signatures_and_require_complete_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / "key.pem"
            subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", str(key)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            pub = root / "public.pem"
            subprocess.run(["openssl", "pkey", "-in", str(key), "-pubout", "-out", str(pub)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.assertEqual(len(base64.b64decode(public_key(key))), 32)
            artifacts, feeds = root / "dist", root / "feeds"
            artifacts.mkdir()
            version = {"version": "1.2.3", "build": 42, "tag": "v1.2.3"}
            with self.assertRaisesRegex(ValueError, "missing or empty"):
                generate(artifacts, feeds, key, "owner/Vela", version)
            for name in [*required_artifacts("1.2.3").values(),
                         "Vela-1.2.3-macos-arm64.dmg", "Vela-1.2.3-macos-x64.dmg"]:
                (artifacts / name).write_bytes(b"fixture-" + name.encode())
            generate(artifacts, feeds, key, "owner/Vela", version)
            for target in required_artifacts('1.2.3'):
                envelope = json.loads((feeds / f"{target}.json").read_text())
                payload = base64.b64decode(envelope["payload"])
                document = json.loads(payload)
                self.assertEqual(document["build"], 42)
                self.assertTrue(document["url"].startswith("https://github.com/owner/Vela/releases/download/v1.2.3/"))
                self.verify_signature(root, pub, payload, envelope["signature"])
                self.verify_signature(root, pub, payload + b"tampered", envelope["signature"], valid=False)
                if target.startswith('macos-'):
                    source = artifacts / required_artifacts('1.2.3')[target]
                    self.verify_signature(root, pub, source.read_bytes(), document['edSignature'])
            self.assertEqual(len((artifacts / "SHA256SUMS").read_text().splitlines()), 7)

    def verify_signature(self, root, public, payload, signature, valid=True):
        source, sig = root / "source", root / "signature"
        source.write_bytes(payload)
        sig.write_bytes(base64.b64decode(signature))
        result = subprocess.run(["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey",
                                 str(public), "-in", str(source), "-sigfile", str(sig)],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.assertEqual(result.returncode == 0, valid)


if __name__ == "__main__":
    unittest.main()
