"""Generate signed update manifests from complete, versioned release artifacts."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

from version import read_version

ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


def public_key(key: Path) -> str:
    der = subprocess.check_output(
        ["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"],
        stderr=subprocess.DEVNULL,
    )
    if len(der) != 44 or not der.startswith(ED25519_SPKI_PREFIX):
        raise ValueError("UPDATE_PRIVATE_KEY_PEM must be an Ed25519 PKCS8 PEM key")
    return base64.b64encode(der[len(ED25519_SPKI_PREFIX):]).decode("ascii")


def sign_file(key: Path, source: Path) -> str:
    signature = subprocess.check_output(
        ["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", str(key), "-in", str(source)],
        stderr=subprocess.DEVNULL,
    )
    if len(signature) != 64:
        raise ValueError("unexpected Ed25519 signature length")
    return base64.b64encode(signature).decode("ascii")


def signed_json(key: Path, payload: dict) -> dict:
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    with tempfile.TemporaryDirectory(prefix="vela-sign-") as directory:
        path = Path(directory) / "payload.json"
        path.write_bytes(encoded)
        signature = sign_file(key, path)
    return {"payload": base64.b64encode(encoded).decode("ascii"), "signature": signature}

def verify_file_signature(path: Path, pinned_key: str, signature: bytes) -> None:
    key = base64.b64decode(pinned_key, validate=True)
    if len(key) != 32 or len(signature) != 64:
        raise ValueError("invalid Ed25519 key or signature size")
    with tempfile.TemporaryDirectory(prefix="vela-verify-") as directory:
        root = Path(directory)
        (root / "pub.der").write_bytes(ED25519_SPKI_PREFIX + key)
        (root / "signature").write_bytes(signature)
        result = subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-rawin", "-pubin",
             "-keyform", "DER", "-inkey", str(root / "pub.der"),
             "-in", str(path), "-sigfile", str(root / "signature")],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if result.returncode:
            raise ValueError("signature verification failed")


def verify_manifest(path: Path, pinned_key: str, expected: dict) -> bytes | None:
    if path.stat().st_size > 64 * 1024:
        raise ValueError(f"Update manifest is too large: {path.name}")
    try:
        envelope = json.loads(path.read_bytes())
        if not isinstance(envelope, dict) or set(envelope) != {"payload", "signature"}:
            raise ValueError("invalid envelope")
        payload = base64.b64decode(envelope["payload"], validate=True)
        signature = base64.b64decode(envelope["signature"], validate=True)
        if len(payload) > 48 * 1024:
            raise ValueError("invalid payload size")
        with tempfile.TemporaryDirectory(prefix="vela-manifest-") as directory:
            source = Path(directory) / "payload"
            source.write_bytes(payload)
            verify_file_signature(source, pinned_key, signature)
        document = json.loads(payload)
        if not isinstance(document, dict):
            raise ValueError("invalid payload")
        archive_signature = None
        if expected["platform"] == "macos":
            value = document.pop("edSignature", None)
            if not isinstance(value, str):
                raise ValueError("missing archive signature")
            archive_signature = base64.b64decode(value, validate=True)
            if len(archive_signature) != 64:
                raise ValueError("invalid archive signature")
        if (document != expected or type(document.get("build")) is not int or
                type(document.get("size")) is not int):
            raise ValueError("payload does not match the versioned asset")
        return archive_signature
    except (TypeError, ValueError, KeyError) as error:
        raise ValueError(f"Invalid update manifest {path.name}: {error}") from error


def required_artifacts(version: str) -> dict:
    prefix = f"Vela-{version}"
    return {
        "macos-arm64": f"{prefix}-macos-arm64.zip",
        "macos-x64": f"{prefix}-macos-x64.zip",
        "windows-x64": f"{prefix}-windows-x64-setup.exe",
        "linux-x64": f"{prefix}-linux-x64.AppImage",
        "android-arm64": f"{prefix}-android-arm64.apk",
    }


def generate(artifacts: Path, output: Path, key: Path, repository: str, version: dict) -> None:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("invalid GitHub repository")
    public_key(key)
    assets = required_artifacts(version["version"])
    installation = [f"Vela-{version['version']}-macos-{arch}.dmg" for arch in ("arm64", "x64")]
    for name in [*assets.values(), *installation]:
        path = artifacts / name
        if not path.is_file() or path.stat().st_size == 0:
            raise ValueError(f"missing or empty release artifact: {name}")
    output.mkdir(parents=True, exist_ok=True)
    base_url = f"https://github.com/{repository}/releases/download/{version['tag']}"
    for target, name in assets.items():
        platform, arch = target.split("-")
        path = artifacts / name
        url = f"{base_url}/{name}"
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        payload = {
            "version": version["version"], "build": version["build"],
            "platform": platform, "arch": arch, "url": url,
            "sha256": digest, "size": path.stat().st_size,
        }
        if platform == "macos":
            payload["edSignature"] = sign_file(key, path)
        envelope = signed_json(key, payload)
        (output / f"{target}.json").write_text(json.dumps(envelope, separators=(",", ":")) + "\n")
    with (artifacts / "SHA256SUMS").open("w") as checksums:
        for path in sorted(artifacts.iterdir()):
            if path.is_file() and path.name != "SHA256SUMS":
                with path.open("rb") as stream:
                    digest = hashlib.file_digest(stream, "sha256").hexdigest()
                checksums.write(f"{digest}  {path.name}\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--print-public-key", action="store_true")
    parser.add_argument("--artifacts", type=Path, default=Path("dist"))
    parser.add_argument("--output", type=Path, default=Path("feeds"))
    parser.add_argument("--repository")
    parser.add_argument("--tag")
    args = parser.parse_args()
    if args.print_public_key:
        print(public_key(args.key))
        return
    version = read_version(Path("pubspec.yaml"))
    if args.tag != version["tag"]:
        raise SystemExit("release tag must exactly match pubspec.yaml version")
    if not args.repository:
        parser.error("--repository is required when generating feeds")
    generate(args.artifacts, args.output, args.key, args.repository, version)


if __name__ == "__main__":
    main()
