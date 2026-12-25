# Vela user guide

[简体中文](user-guide.zh-CN.md) · [Project overview](../README.md)

## Install a build

Download the package for your device from a versioned release. The release page lists the installers, installation notes, and SHA-256 checksums. [Download Vela](https://github.com/AbyssSkb/Vela/releases)

| Platform | Install |
| --- | --- |
| Android | Open the ARM64 APK and follow the system prompts. When switching from a debug-signed build or beta.12 and earlier to a new-key build, save received files and finish pending sends before uninstalling the old version. Uninstalling can remove your identity, pairings, history, and outbox. |
| macOS | Open the DMG for Apple silicon or Intel and copy Vela into a writable Applications folder. Follow the release notes for the system's first-open prompt. |
| Windows | Run the x64 setup EXE to install Vela for your user account. |
| Linux | Make the x64 AppImage executable and keep it in a writable location. Vela uses the desktop's Secret Service keyring for device identity. Keep the AppImage at the same path if you enable launch at login. |

The installation workflow also provides seven-day development previews. They use debug signing on Android and have app updates disabled. [Development builds](https://github.com/AbyssSkb/Vela/actions/workflows/build.yml)

Beta.12 and earlier cannot authenticate updates signed with the new update key. When a new-key release is available, download its installer manually rather than relying on the old in-app updater.

## Pair devices

1. Open Vela on both devices. On one device, choose **Device code**.
2. On the other device, choose **Add device** and enter the code, or scan the QR code on Android. Choose **Connect**.
3. Compare the requesting device's code through a trusted channel. Approve the request on the device displaying its code.

Vela opens in the list on narrow screens and the graph in a wide, tall window. Use the toolbar to switch views. You can give a device a local alias. Removing a device revokes trust on this device and closes its existing connections. A peer with online monitoring enabled can learn about the removal when it reconnects.

The outbox and resumable transfers work with existing pairings. Only builds using the previous pairing protocol require pairing again on upgrade. An in-place upgrade preserves device identity, received files, and history.

## Send content

Start in Vela, choose Vela from the system share menu on Android or macOS, or drop files into the desktop app.

On Android, choose **Vela** from a file's **Open with** menu or from the actions shown for selected text, then pick a device. If a document provider offers an export format for a virtual file, Vela can send that export. To send a folder, use **Folder** inside Vela.

On Android 10 and later, the system share menu can suggest paired Vela devices. Choose a device shortcut to send from your current app and follow progress in notifications. Choose the Vela app entry to see the device names and types before sending. Dismissing the picker sends nothing. If background sending is unavailable, Vela opens so you can continue.

On macOS, share files and text separately. Vela joins multiple shared text items into one message. A share that was staged but not completed can appear again after restarting Vela; confirm the recipient only if you still want to send it. If the previous transfer was interrupted near completion, check the receiving device before sending again.

To send from the Mac menu bar, click the Vela icon. If you have no paired devices, choose **Add a device…**. Otherwise, click a device under **Send files to**, select your files, and click **Send**. The file picker shows the destination; cancelling sends nothing. To pick files first, use **Send files…** instead.

| What you want to send | Choose |
| --- | --- |
| One file or a batch | **Files**. A batch supports up to 100 files. |
| A folder | **Folder**. Vela packages the folder for the receiver to restore. |
| A message or link | **Text → Choose recipient**. Check the preview above the device list, then select a device to send. Ctrl+Enter or ⌘Return opens the picker; Back or Esc returns to the full draft without sending. |
| Your current clipboard | **Clipboard**. Supports text, an image, or one file. |
| Photos or videos on Android | **Photos**. Select items in the system photo picker. |

On Linux, the clipboard image path limits encoded and decoded image data to 64 MiB. Send larger images as files; a received image remains in **Received** if copying it to the clipboard fails.

Check the destination before sending. If device names match, Vela adds a code to distinguish them. The recipient picker also shows the connection status and offers **Review content** for items such as a file batch or clipboard share.

**Idle** means Vela has no recent connection check, not that the device is offline. Send directly or refresh to check now. Vela stops active checks when you hide the window or leave the app. Background receiving works independently.

## Outbox

Send even if the other device is asleep. Open **Outbox** in the toolbar or its menu. When items are waiting, look for the pending transfer count. **Queued** means the sender has a copy, not that the recipient has accepted it.

- **Waiting to send:** Vela retries automatically. Both devices must eventually run Vela at the same time and be able to connect. Quitting pauses delivery; reopening resumes it. Choose **Retry now** to try sooner, or cancel to discard the pending copy. Removing a device stops its pending sends. Cancellation cannot recall content already received.
- **Waiting for receipt:** leave the item in the outbox. With current versions, the receiver can confirm a saved transfer without saving it twice. For interrupted transfers of at least 1 MiB, Vela can resume from a verified checkpoint. A missing or damaged checkpoint may require starting over.
- **Delivery unconfirmed:** check **Received** and the destination on the other device before sending again. If an older receiver cannot confirm the outcome, Vela does not automatically resend a possibly completed transfer. Sending the content again creates a separate transfer.
- **Declined, failed, or expired:** Vela stops retrying. Select the content again if you still want to send it. **Remove record** clears the status, not a file on the other device.

Vela takes a private local copy, including text and clipboard items. Changing or deleting the original after queuing does not change what will arrive. No cloud mailbox is involved. Pending sends expire after seven days. Up to 128 items totaling 32 GiB can wait, and the sender needs at least 256 MiB free after making the copy. The receiver also needs space for partial files and the final save. If the app is closed, cleanup resumes when it next runs.

## Receive and find content

The receiving device asks for approval by default. You can enable automatic acceptance in **Settings → Receiving**.

- **Files and links.** Open **Received** to find what arrived. Files go to Downloads by default. Change the destination in settings or choose **Copy files** in a received record when you want to paste files into another app.
- **Clipboard.** An accepted clipboard share replaces the receiving device's clipboard, including when automatic acceptance is on. You can also find the content in **Received**. Typed messages remain in history and leave the clipboard as it is.
- **Folders.** Open the received `.vela-folder.zip` record and choose **Restore folder** yourself. A folder archive supports up to 16 GiB uncompressed, 10,000 entries, and 64 levels of nesting. Use regular files and directories within the folder.
- **Remove a record.** Select the entries in **Received**, including from search results. You can clear a record and keep its file, or delete both.

If Vela closes after receiving verified data but before recording it, reopening Vela attempts to restore the missing entry in **Received**. On Android, an interrupted save to Downloads or a document provider may instead be restored from Vela's private copy. Vela does not automatically publish another copy or replace the clipboard during recovery. Check the receiving device before repeating a transfer whose final result was interrupted. Recovery covers application interruption, not sudden power loss or externally removed files.

## Receive in the background

Background receiving is on by default. Open **Settings → Receiving** to check this device and find the relevant system settings.

On macOS, choose **Vela → Settings…** or press **⌘,** to open the same settings as the gear. The shortcut also brings back a closed Vela window while the app is running.

| Platform | Keep Vela available |
| --- | --- |
| Android | The persistent notification shows the receiving service status in its title. Accept or decline an incoming request from its notification. When Android hides sensitive lock-screen previews, the sender and filename are not shown. After a reboot, unlock once for the enabled service to restart. Check battery optimization in **Settings → Background receiving**. |
| macOS | Close the window to leave Vela in the menu bar. **Settings → Receiving → Background receiving** keeps the Mac awake and available when the window is closed. Turn on **Settings → Notifications** to receive system alerts for incoming requests. Closing the lid and manual sleep still suspend the connection. On macOS 13 or later, use **Open at login** in the main settings page. |
| Windows and Linux | With background receiving enabled and a tray available, closing the window leaves Vela in the system tray. Open or quit it from the tray menu. If the tray is unavailable, keep the window open. Sleep or logout stops reception. |

On Android 13 and later, pair a device and tap **Allow alerts** on the home screen to get incoming requests in notifications. Vela asks only when you tap. If you decline, you can still open Vela to accept a pending request; automatic receiving does not require notification permission. To change your choice later, tap **Open settings** on the home reminder or turn on **Settings → Notifications → Incoming requests**. If only that notification channel is off, Vela opens it directly.

On Windows and Linux, Vela attempts to stop active work and close its connection when you quit or the system ends the session. It does not wait indefinitely for an unresponsive app. A system shutdown may end the process before cleanup completes; on Linux, logout and wake notifications also depend on the desktop session manager and system bus.

On Android, start with the default battery settings. First send a file with Vela on the home screen, then send one after switching apps. If only longer screen locks interrupt requests, try **Battery optimization exemption**. It affects Android Doze, may increase power use, and does not override manufacturer restrictions.

On **ColorOS**, **Background receiving → Open app settings** opens Vela’s app info. For screen-lock problems, check **Battery usage → Allow background activity**. For problems only after restarting, check **Auto launch**. Labels vary by firmware. [ColorOS settings walkthrough](https://gsxnj.cn/help/android/background-running-oppo/#设置后台运行)

On **HyperOS**, check the app’s battery saver for screen-lock problems and **Settings → Apps → Permissions → Background autostart** for restarts. On **One UI**, **Background usage limits** opens Samsung’s never-sleeping list when supported; otherwise use **Battery → Background usage limits** in system settings. Vela cannot confirm these vendor choices. [Xiaomi autostart](https://www.mi.com/global/support/faq/details/KA-507611/) · [Samsung app management](https://developer.samsung.com/mobile/app-management.html)

To verify receiving after reboot, restart and unlock the phone, then send a file to it before opening Vela. When no app window is attached and the app is idle, the service can keep listening without the Flutter interface. Simply pressing Home does not guarantee that Android has detached the window.

In **Settings → Background receiving**, choose **Balanced** (default) to listen without keeping the phone awake while waiting. **Battery saver** can disconnect relays when the screen is off and no transfer is running. Some requests may have to wait until you wake the phone. **Continuous** keeps the CPU awake with the screen off if you have paired devices. It uses more power and cannot bypass system restrictions.

On supported Android systems, transfer progress may appear in a status-bar capsule. If you only receive while Vela is open, turn off **Background receiving**. After a force-stop, reopen Vela. **Diagnostics** shows local activity counters, including probes and transfer bytes. Android also reports receiver wake-lock time and network callbacks. These are not battery measurements. [Android background receiving details](background-execution-research.md)

On desktop, the menu bar or tray icon shows transfer status. On macOS, click the menu bar icon to accept or decline a request. After receiving, the menu distinguishes opening a link or file, showing a batch in Finder, and copying the received content. On Windows and Linux, opening a request notification or tray icon only brings Vela forward; you still confirm in the window. Turn on **Settings → Receiving → Show window after receiving** to bring Vela forward after content has been saved. This setting starts off.

## Update Vela

In an update-enabled release, Vela checks for updates in the background. To check or install manually, open **Settings → About Vela → App updates**. When an update is ready, finish any transfer, pairing, or folder operation before confirming installation.

Beta and stable builds check their own channels. Existing beta installations keep receiving betas; to switch to stable, download a compatible stable installer with a newer build from the release page and follow its upgrade notes. Do not uninstall or downgrade without backing up received files and checking the compatibility notes.

Vela verifies the signed update and installer before handing off to the system. On Android, follow the system's installation and permission prompts. On Linux, move the AppImage to a writable location if the current one is read-only.

On Linux, versions with startup-confirmed updates retain the previous AppImage until the new version renders its window and initializes its local node. If startup fails, Vela attempts to restore the previous package and reports the rollback in **App updates**. An update started by an older Vela version still uses that version's updater.

## Connections and local data

For delivery, keep Vela running on both devices. Vela connects directly when it can and uses a relay when needed. Traffic is encrypted between the devices on either path. Vela uses Iroh's public discovery and relay services by default. An enabled, nonempty custom relay list in **Settings → Troubleshooting** replaces the default relay list.

**Without internet access:** on both devices, enable **Settings → Troubleshooting → Local network discovery** on the same trusted network. Open Vela or refresh both device lists within 30 seconds of each other. Allow local network access if prompted. Guest networks that isolate clients or block multicast may prevent discovery.

Discovery is off by default. During a search, others on the network can see your stable device ID and local addresses. Discovery does not pair devices or approve transfers. Turn it off before joining an untrusted network.

**Relay servers** shows the effective mode above the preference. If custom relays are enabled but the list is empty, Vela still uses public relays. This is a routing preference, not a connection test. For live connection status, open **Diagnostics**.

Pairings, app settings, and receive history stay on your device. Device identity keys and relay credentials are stored in the system's secure storage.

## Troubleshooting

| Problem | What to try |
| --- | --- |
| Vela won't start | Retry from the error screen or open **Diagnostics** there. |
| Pairing fails | Open Vela on both devices, use matching current versions, and confirm the request on the device displaying the code. |
| A device is temporarily unreachable | Check that Vela is running on the other device and both devices have network access. Refresh device status. If you use custom relays, test the relay from settings. |
| A send is still pending | Open the [Outbox](#outbox) on the sender. Wake the receiver, check that both apps are running, and choose **Retry now** instead of submitting a second copy. |
| Background requests stop | Check the device's **Receiving** settings. Look at notification permissions and battery restrictions on Android, menu-bar and sleep state on macOS, or tray and sleep state on Windows/Linux. |
| Vela does not open when signing in to Windows | **Open at login** registers Vela with Windows. Open **Startup Apps** in Vela's settings and check that Windows also allows it. |
| A received file is missing or won't paste | Open its record in **Received**, check the save location, and try opening the saved file. Apps differ in which clipboard types they accept. |
| Too many pending receive recoveries | Restart Vela to recover completed files. If receiving still fails, export diagnostics and contact support. Vela does not delete uncertain recovery records or their files to make room for new transfers. |
| A folder archive is rejected | Check the uncompressed size, entry count, nesting depth, and whether the folder contains symbolic links. |
| The update can't install | Check app-installation permission on Android or the AppImage location on Linux. Try again from **About Vela**. |

For intermittent failures, enable recording in **Diagnostics** (off by default for new installations), reproduce the problem, and choose **Copy report**. Up to 128 KiB of recent local operation events survive restarts. The report omits device names, addresses, file paths, content, credentials, and raw error messages. Recording can be disabled without deleting existing events; use **Clear events** to remove them. Inspect the report before sharing it.

Include both app versions, device models, operating systems, network, and transfer direction in a bug report. Add the steps that reproduce the problem and remove device codes, credentials, and private content from logs or screenshots. [Report a problem](../CONTRIBUTING.md#report-a-problem)
