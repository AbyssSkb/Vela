"""Validate the protected signing material without building or publishing a release."""

import base64
import os
from pathlib import Path
import subprocess
import tempfile

from android_signing import RELEASE_CERT_SHA256, configure
from feeds import public_key, sign_file, verify_file_signature


def verify_credentials(environment: dict) -> str:
    if not environment.get('UPDATE_PRIVATE_KEY_PEM') or not environment.get('EXPECTED_PUBLIC_KEY'):
        raise ValueError('Configure the update signing key and its pinned public key')
    with tempfile.TemporaryDirectory(prefix='vela-signing-') as directory:
        root = Path(directory)
        key = root / 'update.pem'
        key.write_text(environment['UPDATE_PRIVATE_KEY_PEM'])
        key.chmod(0o600)
        try:
            actual = public_key(key)
        except (OSError, subprocess.CalledProcessError, ValueError):
            raise ValueError('Invalid Ed25519 update signing key') from None
        if actual != environment['EXPECTED_PUBLIC_KEY']:
            raise ValueError('VELA_UPDATE_PUBLIC_KEY must match the release signing key')
        probe = root / 'probe'
        probe.write_bytes(b'Vela release signing credentials check')
        verify_file_signature(probe, actual, base64.b64decode(sign_file(key, probe)))
        configure(environment, root)
        process_environment = dict(os.environ)
        for name in ('UPDATE_PRIVATE_KEY_PEM', 'ANDROID_KEYSTORE_BASE64'):
            process_environment.pop(name, None)
        for name in ('ANDROID_KEYSTORE_PASSWORD', 'ANDROID_KEY_PASSWORD', 'ANDROID_KEY_ALIAS'):
            process_environment[name] = environment[name]
        try:
            digest = subprocess.check_output(
                ['java', str(Path(__file__).with_name('VerifyAndroidKey.java')),
                 str(root / 'release.keystore')],
                env=process_environment, stderr=subprocess.DEVNULL, text=True).strip()
        except (OSError, subprocess.CalledProcessError):
            raise ValueError('Android signing keystore or private key cannot be accessed') from None
        if digest != RELEASE_CERT_SHA256:
            raise ValueError('Android keystore certificate does not match the configured release signer')
        return actual


if __name__ == '__main__':
    try:
        actual = verify_credentials(dict(os.environ))
        if output := os.environ.get('GITHUB_OUTPUT'):
            with Path(output).open('a') as stream:
                stream.write(f'public_key={actual}\n')
        print('Android signing certificate and private key verified; Ed25519 update signing verified.')
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from None
