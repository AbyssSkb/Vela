# Release Vela

[简体中文](releasing.zh-CN.md)

Prepare a draft with signed packages, check its packages and upgrade behavior, then publish the draft the maintainer approved. [Release acceptance checklist](launch-checklist.md)

## Choose a version

Start when the maintainer asks to ship. Read the changes since the previous public release and propose the next version with the draft.

- During the `0.1.0` beta series, increment `N` in `0.1.0-beta.N`. Propose stable `0.1.0` after the acceptance checks pass and the maintainer is ready to ship it.
- After the first stable release, increment the patch version for compatible fixes and the minor version for a feature milestone. Explain compatibility breaks and migration in the release notes.
- Use a build number in `1..65535` greater than every published Vela build. A candidate written as `0.1.0-beta.3+8` in `pubspec.yaml` uses the tag `v0.1.0-beta.3`.

The prerelease channel keeps the existing `updates` rolling feed so installed beta clients continue to work, including versions predating channel separation. Stable builds use `updates-stable` exclusively. Versions increase within each channel; build numbers increase across both. A stable publication does not change the beta feed, nor does a beta publication change the stable feed.

## Prepare and review the draft

1. Merge the proposed `pubspec.yaml` version through the PR workflow. Push the matching `v*` tag to prepare a draft. For an existing tag, run **Release** manually with that tag as the workflow ref, `tag` set to the same value, and `publish=false`. Approve the protected release environment when prompted. [Repository workflow](../AGENTS.md)
2. Confirm the draft points to the intended tag and commit. Record the successful Release run from `candidate-build.json`, then run the packaged desktop smoke on the same tag with `run_id` set to that run and `target=all`. Check all five public installers, update feeds, payloads, and `SHA256SUMS`. Android x86_64 is a preview test target.
3. From a checkout of the candidate tag, sign in to `gh`, generate the acceptance record, and fill it with actual results according to the [release acceptance checklist](launch-checklist.md). Set `smokeRun` to the successful desktop smoke run ID.

   ```sh
   GH_REPO=AbyssSkb/Vela python3 tool/release/publication.py acceptance-template v0.1.0-beta.3 > /tmp/acceptance.json
   # Edit /tmp/acceptance.json using the recorded results before uploading it.
   gh release upload v0.1.0-beta.3 /tmp/acceptance.json --clobber
   ```

4. Write English notes in the draft. Use the release layout and link the English and Chinese user guides at the release tag. Check that the download links lead to the uploaded assets. Verify the candidate evidence and calculate the fingerprint. [Release notes layout](../AGENTS.md#github-releases)

   ```sh
   GH_REPO=AbyssSkb/Vela VELA_UPDATE_PUBLIC_KEY="$(gh variable get VELA_UPDATE_PUBLIC_KEY)" \
     python3 tool/release/publication.py acceptance v0.1.0-beta.3
   GH_REPO=AbyssSkb/Vela python3 tool/release/publication.py fingerprint v0.1.0-beta.3
   ```

5. Ask the maintainer to approve the version, draft, tag, commit, asset digests, verification results, and fingerprint together. If the reviewed draft changes, calculate the new fingerprint and request approval again.

## Publish the approved draft

Run **Release** manually with the reviewed `tag`, `publish=true`, and the approved `approved_fingerprint`. The workflow checks the fingerprint, candidate build, smoke run, and acceptance record before publication. Stable publication requires passing applicable official-platform, recovery and compatibility checks; previews may explicitly record failed or unexecuted device checks with the maintainer's acceptance of their limitations. It publishes the same draft and assets, then refreshes the corresponding beta (`updates`) or stable (`updates-stable`) feed. Open the public version and check that its channel points to it.

If the version is public and refreshing the feeds failed, rerun with the same tag and approved fingerprint while it is still the latest version in its own channel. Publication verifies every manifest against the pinned key and the versioned asset's target, build, URL, size, and SHA-256, then checks each rolling feed after uploading; refreshing multiple feeds is not atomic. Publish a new version and tag to replace a broken installer.

## Workflows

| Workflow | When to use it |
| --- | --- |
| [CI](../.github/workflows/ci.yml) | PRs and main pushes select checks by changed paths. Manual runs and release candidates run the complete test matrix. |
| [Installation packages](../.github/workflows/build.yml) | PRs validate the affected native platforms; packaging changes build the affected preview installers. Run manually and select one target or `all` to get preview installers. The release workflow always builds the complete signed matrix. |
| [iOS and iPadOS preview](../.github/workflows/ios-preview.yml) | PRs affecting iOS or shared application/Rust code, dependencies, or build configuration run the iPad simulator startup and recovery test. Manual runs also archive the simulator app. |
| [Release](../.github/workflows/release.yml) | A version tag or manual run prepares the draft. A separate manual run publishes it after approval. |
| [Packaged desktop startup smoke](../.github/workflows/package-smoke.yml) | Supply the package run ID and select Windows, Linux, or both to test the corresponding installation and startup on hosted runners. |
| [Android packaged emulator smoke](../.github/workflows/android-emulator-smoke.yml) | Supply an existing successful Android x64 package run to test actual installation, 20 foreground/background cycles (10 activity destructions), and three force-stop/restart cycles without rebuilding. This is not physical-device acceptance. |
| [External relay tests](../.github/workflows/relay-tests.yml) | Choose `public` or `private` to test relay behavior separately from PR CI. |

Ordinary Dart and Rust changes use CI tests without producing installers. Native PR validation uses one representative architecture per affected platform; shared dependencies, FFI, and build configuration can require validation on all four platforms. Version-only changes do not trigger native builds. New commits cancel superseded PR builds, but manual and signed release builds are independent. Preview packages are available for Android ARM64 and x86_64, macOS Apple silicon and Intel, Windows x64, and Linux x64. Preview artifacts expire after seven days. Android previews use a debug key. App updates require release configuration and are disabled in preview packages.

General CI selects Flutter checks for Dart changes, desktop data tests for shared application code and relevant test changes, Rust tests on Linux/macOS/Windows for Rust changes, and script checks for release, workflow, and applicable desktop helper changes. Documentation-only changes skip these expensive jobs. Unknown paths, shared dependencies, bridge changes, CI policy changes, and missing comparison bases use the full general CI matrix. The `CI result`, `Native validation result`, and `iOS preview result` jobs report whether their selected checks passed, including explicitly skipped builds. Rust dependencies are cached per runner; only successful main-branch pushes save the cache. Release preparation must pass the full general test matrix and iPad simulator startup and recovery on the candidate commit before building signed installers.

## Configure release credentials once

Set the secrets under **Repository Settings → Environments → release → Environment secrets**, not repository-wide Actions secrets. Store the keys and passwords in a secure location outside the checkout and reuse them for subsequent versions.

| Secret | Value |
| --- | --- |
| `UPDATE_PRIVATE_KEY_PEM` | Ed25519 private key, PKCS#8 PEM |
| `ANDROID_KEYSTORE_BASE64` | Base64 of the Android release keystore on a single line |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Release signing key alias |
| `ANDROID_KEY_PASSWORD` | Key password |

Set `VELA_UPDATE_PUBLIC_KEY` to the raw 32-byte Ed25519 public key encoded in Base64. The release workflow checks that this value matches the private key. Protect the `release` environment and keep signing material outside PR jobs.

If repository-wide secrets are used, migrate the same original values to the protected environment. Deliberately rotating either signing identity breaks upgrade compatibility; only do so with maintainer authorization and a new trust baseline. Run the **Release credentials** workflow on `main` after configuring secrets; it validates both signing keys and proves the reusable package job can access the protected Android key, without compiling or publishing anything. Remove repository-wide copies only after the protected credentials pass. `main` requires the three Actions aggregate checks and PRs; version tags are immutable. The `release` environment allows `main` and `v*` tags only and requires maintainer approval.

For the first release, create the keys in a private directory outside the checkout.

```sh
umask 077
openssl genpkey -algorithm Ed25519 -out vela-update.pem
keytool -genkeypair -keystore vela-release.jks -alias vela -keyalg RSA -keysize 3072 -validity 10000
```

From the checkout, derive the value for the public variable.

```sh
python3 tool/release/feeds.py --key /path/to/private/vela-update.pem --print-public-key
```

Existing installations rely on the same application IDs, Android signing key, and pinned update key. The signing trust was deliberately reset after beta.12; beta.12 and older cannot authenticate updates signed by the new key, and Android requires uninstalling before installing a new-key APK. Back up received files first. Publish the first new-key build as a beta to establish the new baseline before requiring stable in-place upgrade acceptance.

## Build and update configuration

`tool/release/build.sh` passes `VELA_VERSION`, `VELA_BUILD_NUMBER`, `VELA_UPDATE_ARCH`, `VELA_UPDATE_REPOSITORY`, and `VELA_UPDATE_PUBLIC_KEY` as Dart build values. `VELA_PREVIEW_BUILD=true` permits Android debug signing for preview packages. Signed Android packaging requires release credentials.

Public desktop builds use ad-hoc macOS signing and a Windows installer without Authenticode. The Ed25519 update key verifies Vela update feeds and payloads. The macOS build retains the app sandbox and Windows bundles its compiler runtime DLLs with the app.

See [release signing and publisher trust](release-signing.md) for platform registration, signing, and installation checks.

Clients verify manifest targets, signatures, file sizes, and SHA-256 before installing. macOS hands Sparkle the verified ZIP through a local appcast after the user confirms. Windows runs the verified installer after shutdown. The Linux helper replaces the full AppImage. Android hands the APK to the system installer.

## Verify networking separately

The public relay test checks traffic through a public relay. Private mode uses `VELA_RELAY_TEST_URL` and `VELA_RELAY_TEST_TOKEN` from the `relay-tests` environment. The workflow uses a temporary token file and removes it after the run. The custom-discovery test permits a direct path. The relay-only cases verify traffic with direct transport disabled.

Use contribution checks for small local changes and target runners for compilation and packages. Record actual transfer, background, and upgrade results separately from CI. [Local checks](../CONTRIBUTING.md#verify)
