"""Prepare a release draft or publish the exact draft reviewed by the maintainer."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import acceptance
from feeds import required_artifacts, verify_file_signature, verify_manifest
from version import parse_version, precedence, read_version


RELEASE_FIELDS = "assets,body,id,isDraft,isPrerelease,name,tagName,targetCommitish"


def gh(*args: str) -> str:
    return subprocess.check_output(["gh", *args], text=True).strip()


def release_exists(tag: str) -> bool:
    return subprocess.run(["gh", "release", "view", tag], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def tag_commit(repo: str, tag: str) -> str:
    return gh("api", f"repos/{repo}/commits/{tag}", "--jq", ".sha")


def check_version(repo: str, tag: str, version: dict) -> None:
    public_tags = gh("api", "--paginate", f"repos/{repo}/releases?per_page=100",
                     "--jq", ".[] | select(.draft == false) | .tag_name").splitlines()
    already_published = tag in public_tags
    for published_tag in public_tags:
        if published_tag == tag or not re.fullmatch(r"v[0-9][0-9A-Za-z.-]*", published_tag):
            continue
        pubspec = gh("api", "--method", "GET", "-H", "Accept: application/vnd.github.raw+json",
                     f"repos/{repo}/contents/pubspec.yaml", "-f", f"ref={published_tag}")
        published = parse_version(pubspec)
        if published["tag"] != published_tag:
            raise ValueError(f"Published tag {published_tag} does not match its pubspec.yaml")
        same_channel = version["prerelease"] == published["prerelease"]
        if version["build"] <= published["build"] and (not already_published or same_channel):
            raise ValueError(f"Build must increase beyond {published_tag}+{published['build']}")
        if same_channel and precedence(version["version"]) <= precedence(published["version"]):
            raise ValueError(f"Version must increase within its channel beyond {published_tag}")


def draft_fingerprint(release: dict, commit: str) -> str:
    assets = sorted(
        ({field: asset[field] for field in ("name", "id", "size", "state", "digest")}
         for asset in release["assets"]), key=lambda asset: asset["name"],
    )
    draft = {field: release[field] for field in ("id", "body", "name", "tagName", "isPrerelease")}
    snapshot = json.dumps(dict(draft, commit=commit, assets=assets), sort_keys=True)
    return hashlib.sha256(snapshot.encode()).hexdigest()


def prepare(tag: str, commit: str, version: dict) -> None:
    if release_exists(tag):
        if not json.loads(gh("release", "view", tag, "--json", "isDraft"))["isDraft"]:
            raise ValueError("Refusing to replace assets of an already published version")
    else:
        flags = ["--draft", "--verify-tag", "--title", f"Vela {version['version']}", "--generate-notes"]
        if version["prerelease"]:
            flags.append("--prerelease")
        gh("release", "create", tag, *flags)
    acceptance.write_origin(tag, commit, version, int(os.environ["GITHUB_RUN_ID"]), Path("dist"), Path("feeds"))
    for directory in (Path("dist"), Path("feeds")):
        gh("release", "upload", tag, *map(str, sorted(directory.glob("*"))), "--clobber")


def verify_release_assets(repo: str, tag: str, version: dict, release: dict,
                          directory: Path) -> list[Path]:
    if release["tagName"] != tag or release["isPrerelease"] != version["prerelease"]:
        raise ValueError("The release metadata does not match its version")
    pinned_key = os.environ.get("VELA_UPDATE_PUBLIC_KEY", "")
    if not pinned_key:
        raise ValueError("VELA_UPDATE_PUBLIC_KEY is required to verify update manifests")
    targets = required_artifacts(version["version"])
    packages = [*targets.values(), *(f"Vela-{version['version']}-macos-{arch}.dmg"
                                     for arch in ("arm64", "x64"))]
    feeds = [f"{target}.json" for target in targets]
    assets = {asset["name"]: asset for asset in release["assets"]}
    for name in (*packages, *feeds, "SHA256SUMS"):
        asset = assets.get(name)
        if (not asset or asset["state"] != "uploaded" or
                type(asset["size"]) is not int or asset["size"] <= 0 or
                not re.fullmatch(r"sha256:[0-9a-f]{64}", asset["digest"] or "")):
            raise ValueError(f"Missing or incomplete release asset: {name}")

    patterns = [argument for name in (*feeds, "SHA256SUMS") for argument in ("--pattern", name)]
    gh("release", "download", tag, *patterns, "--dir", str(directory))
    paths = [directory / name for name in feeds]
    sums = directory / "SHA256SUMS"
    for path in (*paths, sums):
        if not path.is_file() or path.stat().st_size > 64 * 1024:
            raise ValueError(f"Missing or oversized metadata asset: {path.name}")
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if f"sha256:{digest}" != assets[path.name]["digest"]:
            raise ValueError(f"Downloaded asset changed: {path.name}")
    checksums = {}
    for line in sums.read_text().splitlines():
        digest, name = line.split(maxsplit=1)
        if name in checksums or not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise ValueError("Invalid or duplicate package checksum")
        checksums[name] = digest
    for name in packages:
        if assets[name]["digest"] != f"sha256:{checksums.get(name)}":
            raise ValueError(f"Package checksum mismatch: {name}")
    for target, name in targets.items():
        platform, arch = target.split("-")
        asset = assets[name]
        if asset["size"] > 1024 * 1024 * 1024:
            raise ValueError(f"Update asset exceeds the client size limit: {name}")
        archive_signature = verify_manifest(directory / f"{target}.json", pinned_key, {
            "version": version["version"], "build": version["build"],
            "platform": platform, "arch": arch,
            "url": f"https://github.com/{repo}/releases/download/{tag}/{name}",
            "sha256": checksums[name], "size": asset["size"],
        })
        if archive_signature is not None:
            gh("release", "download", tag, "--pattern", name, "--dir", str(directory))
            archive = directory / name
            if not archive.is_file() or archive.stat().st_size != asset["size"]:
                raise ValueError(f"Downloaded archive size mismatch: {name}")
            with archive.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
            if digest != checksums[name]:
                raise ValueError(f"Downloaded archive checksum mismatch: {name}")
            verify_file_signature(archive, pinned_key, archive_signature)
            archive.unlink()
    return paths


def publish(repo: str, tag: str, version: dict, commit: str) -> None:
    approved = os.environ.get("APPROVED_FINGERPRINT", "")
    if not re.fullmatch(r"[0-9a-f]{64}", approved):
        raise ValueError("Publication requires the approved release draft fingerprint")

    release = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
    if draft_fingerprint(release, commit) != approved:
        raise ValueError("The release differs from the approved draft")

    with tempfile.TemporaryDirectory(prefix="vela-publication-") as directory:
        paths = verify_release_assets(repo, tag, version, release, Path(directory))
        acceptance.verify(repo, tag, commit, version, release["assets"], Path(directory), gh)

        current = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
        if draft_fingerprint(current, tag_commit(repo, tag)) != approved:
            raise ValueError("The release changed during verification")
        if current["isDraft"]:
            gh("release", "edit", tag, "--draft=false")
        # Preserve the installed beta clients' legacy feed URL. Stable clients
        # never share that feed, and neither channel promotes the other.
        channel = "updates" if version["prerelease"] else "updates-stable"
        title = "Vela beta update feeds" if version["prerelease"] else "Vela stable update feeds"
        if not release_exists(channel):
            gh("release", "create", channel, "--target", commit, "--prerelease", "--latest=false",
               "--title", title, "--notes",
               "Machine-readable update feeds. Download installers from a versioned Vela release.")
        # Publish the installers before the rolling feeds advertise them.
        gh("release", "upload", channel, *map(str, paths), "--clobber")
        rolling = json.loads(gh("release", "view", channel, "--json", "assets"))
        rolling_assets = {asset["name"]: asset for asset in rolling["assets"]}
        for path in paths:
            asset = rolling_assets.get(path.name)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            if (not asset or asset["state"] != "uploaded" or
                    asset["size"] != path.stat().st_size or asset["digest"] != f"sha256:{digest}"):
                raise ValueError(f"Rolling feed verification failed: {path.name}; rerun approved publication")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("check-version", "prepare", "verify", "acceptance-template", "acceptance", "publish", "fingerprint"))
    parser.add_argument("tag")
    args = parser.parse_args()
    repo, tag = os.environ["GH_REPO"], args.tag
    if not re.fullmatch(r"v[0-9][0-9A-Za-z.-]*", tag):
        parser.error("expected a Vela version tag")
    commit = tag_commit(repo, tag)
    if args.operation == "fingerprint":
        release = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
        print(draft_fingerprint(release, commit))
        return

    version = read_version(Path("pubspec.yaml"))
    if version["tag"] != tag or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() != commit:
        raise ValueError("The checkout and pubspec.yaml must match the release tag")
    check_version(repo, tag, version)
    if args.operation == "prepare":
        prepare(tag, commit, version)
    elif args.operation == "verify":
        release = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
        with tempfile.TemporaryDirectory(prefix="vela-publication-") as directory:
            verify_release_assets(repo, tag, version, release, Path(directory))
        print(f"Verified all update manifests and package metadata for {tag}")
    elif args.operation == "acceptance-template":
        release = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
        with tempfile.TemporaryDirectory(prefix="vela-acceptance-") as directory:
            origin = acceptance.verified_origin(repo, tag, commit, version, release["assets"], Path(directory), gh)
        print(json.dumps(acceptance.template(origin), indent=2, sort_keys=True))
    elif args.operation == "acceptance":
        release = json.loads(gh("release", "view", tag, "--json", RELEASE_FIELDS))
        with tempfile.TemporaryDirectory(prefix="vela-acceptance-") as directory:
            verify_release_assets(repo, tag, version, release, Path(directory))
            acceptance.verify(repo, tag, commit, version, release["assets"], Path(directory), gh)
        print(f"Verified candidate acceptance record for {tag}")
    elif args.operation == "publish":
        publish(repo, tag, version, commit)


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        raise SystemExit(str(error)) from error
