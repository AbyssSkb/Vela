# Vela release acceptance checklist

[简体中文](launch-checklist.zh-CN.md)

Record results for each candidate. For each check, note the devices, operating systems, app versions, networks, send direction, and actual result. Record installer checks and real-device transfers separately. [Release workflow](releasing.md)

Routine verification focuses on macOS and Android. For other platforms, record the release build and automated checks separately. Mark untested manual scenarios as such; a successful build does not establish device behavior.

## Check the candidate

- [ ] Confirm the tag, commit, and version in `pubspec.yaml` agree.
- [ ] Match the `candidate-build.json` commit, successful Release run and asset digests to the draft, and run desktop startup smoke for both Windows and Linux using that exact run ID.
- [ ] Confirm the build uses the existing Android signing key and update public key and can reuse application IDs and data locations.
- [ ] Check the draft's installers, signed update feeds, payloads, and SHA-256 checksums.
- [ ] Include steps for installation and upgrades. Android debug build users need to back up received files before uninstalling and installing the public build.
- [ ] Check sample files, screenshots, logs, and third-party license notices in public materials.

## Install and use Vela

| Platform | Check after installing |
| --- | --- |
| Android | Install the public ARM64 build. Pair, share from another app, receive through a background notification, and open what arrived. |
| macOS | Install the DMG on Apple silicon and Intel. Check the menu bar, Keychain, system sharing, launch at login, and system prompts. |
| Windows | Install as a normal user. Confirm a second launch opens the existing window, tray actions can open and quit Vela, and uninstall handles files and data as documented. |
| Linux | Run the AppImage in the desktop environment you record. Check Secret Service, tray, notifications, and clipboard behavior on X11 and Wayland. |
| iOS preview | Separately test iPhone and iPad foreground pairing, both transfer directions, permissions and network changes. The simulator preview is not a physical device or a signed install. |

When physical Android devices are unavailable, the on-demand Android emulator workflow can exercise the packaged APK on API 35. Record the artifact run, APK digest, lifecycle counts, and identity preservation separately from real-device acceptance.

## Transfer matrix

- [ ] Pair and transfer in both directions across supported device combinations. Cover a single file, a batch, an image, text, a link, clipboard content, and packaging and restoring a folder.
- [ ] Test the same network, different networks, a network switch, and a VPN. Record whether each transfer used a direct or relayed connection. Test custom relay authentication and discovery as needed.
- [ ] Stop the receiver, queue a file, move the original, restart the sender, and bring the receiver back. Check the hash, receipt, and exactly one saved file. Repeat with cancellation and unpairing; neither should deliver.
- [ ] Interrupt a large batch partway through the second file. Check resume after reconnection and recovery of a lost receipt. With an older receiver, verify that an uncertain final result does not trigger a duplicate send.
- [ ] On a trusted LAN without internet access, enable discovery on both devices and refresh within 30 seconds. Check delivery and confirm that discovering an unpaired device does not grant access.
- [ ] Cover pairing approval, rejection, and cancellation. Reconnect after revoking trust. Test transfer approval, rejection, automatic acceptance, and cancellation.
- [ ] Check duplicate file names, low disk space, and failed saves. Change the save location, open a received file, remove a record while keeping its file, and remove both.
- [ ] Test system sharing, drag and drop, and the file and image clipboard where supported.
- [ ] On Android, test the lock screen, accepting from a notification, process reclamation, reboot and unlock, and reopening after force-stop.
- [ ] On macOS, test closing the window, idle sleep, and wake. On Windows/Linux, test tray behavior, launch at login, a second launch, and recovery after sleep.

For each official platform, repeat the critical cancellation, shutdown and retry sequences at least **20 times**. Record the initial and final active jobs, notifications, temporary files and connection counts. For each receive boundary (transport committed, publishing, published before history, and history writing), terminate and restart the process at least **3 times**, and repeat recovery at least **2 times**. No lost confirmed file, overwrite, automatic duplicate send, false success or unresolved resource growth is acceptable.

## Upgrade and publish

- [ ] Pair and transfer in both directions with the previous public build sharing the current signing trust. Upgrade it in place and check local identity, pairings, settings, history and received files, including old records without batch IDs and existing path/URI references. For the first beta after an authorized key reset, record the clean install and migration limitations instead of claiming an in-place upgrade; it establishes the baseline for stable acceptance.
- [ ] Check that pairing, transfers, and folder operations block installation. Verify rejection of a tampered package and confirm the installed version remains usable after a controlled installation failure.
- [ ] Review the draft version, notes, assets, results, and fingerprint. Get the maintainer's approval to publish.
- [ ] After publishing, open the release page and download links. Check that the rolling feeds point to the new version.

The `acceptance-template` command creates `acceptance.json` from the exact candidate's build and asset digests. Each check records device, OS, network, direction, notes and `pass`, `fail` or `not-run`; never count an unexecuted test as passed. Record per-platform lifecycle counts and per-boundary recovery counts. Keep descriptions and evidence free of device IDs, credentials, private paths and personal files because the record becomes a release asset. The approved draft fingerprint includes the record. Rebuilt or replaced assets require fresh matching evidence and approval.

## User-facing materials

Use the actual candidate and sample files for demos. Show the send action, receipt, and result, and identify the devices and network used. Include the file size and test environment with speed figures.

When updating download links, instructions, and screenshots, check that they match the release. Reproduce reported problems against the install, pairing, sharing, or upgrade steps before deciding what to fix next. [Report a problem](../CONTRIBUTING.md#report-a-problem)
