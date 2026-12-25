# Vela architecture

[简体中文](architecture.zh-CN.md)

Flutter manages UI choices, confirmations, and application state. Rust owns device trust, connections, and transfers. Native code integrates with system sharing, notifications, background execution, file access, and update installation.

```mermaid
flowchart LR
    UI["Flutter app"] -->|"Node, pairing, transfers"| Rust["Rust / Iroh"]
    UI -->|"Sharing, notifications, files, installation"| Platform["Platform interfaces"]
    UI -->|"Devices, settings, receive history"| Local["Local storage"]
    Rust -->|"Snapshots, receipts, checkpoints"| Local
    Platform <-->|"Android standby and offer wake"| Rust
    Rust <-->|"Encrypted connection"| Peer["Other device"]
```

Start with a two-node Rust test to see how a send completes, then follow Dart's `receiveAcceptedContent` to see how the receiver saves the content. [Two-node transfer tests](../rust/src/api/node_tests.rs) · [Receive flow](../lib/received_content.dart)

## Find the entry point for a change

| Change | Start here |
| --- | --- |
| Bootstrap, home screen, device views | [main.dart](../lib/main.dart), [home_page.dart](../lib/home_page.dart), [home_toolbar.dart](../lib/home_toolbar.dart), [device_presentation.dart](../lib/device_presentation.dart) |
| System events, notifications, diagnostics, relay settings | [app_platform.dart](../lib/app_platform.dart), [app_diagnostics.dart](../lib/app_diagnostics.dart), [relay_configuration.dart](../lib/relay_configuration.dart) |
| Node startup, handoff, shutdown | [app_runtime.dart](../lib/app_runtime.dart), [Rust runtime](../rust/src/api/node/runtime.rs), [host.rs](../rust/src/api/node/host.rs), [ReceiverHost.kt](../android/app/src/main/kotlin/com/example/vela/ReceiverHost.kt) |
| Pairing, device removal, trust sync | [pairing_session.dart](../lib/pairing_session.dart), [paired_devices.dart](../lib/paired_devices.dart), [Rust trust](../rust/src/trust.rs) |
| Reachability, network changes, wake | [presence_controller.dart](../lib/presence_controller.dart), [Rust presence](../rust/src/presence.rs), [proof_clock.rs](../rust/src/proof_clock.rs) |
| Local network discovery and route expiry | [lan.rs](../rust/src/api/node/lan.rs) |
| Shares, file preparation and cancellation | [pending_share.dart](../lib/pending_share.dart), [transfer_preparation.dart](../lib/transfer_preparation.dart), [folder_transfer.dart](../lib/folder_transfer.dart), [send_session.dart](../lib/send_session.dart) |
| Outbox, receipts, resumption | [outbox_page.dart](../lib/outbox_page.dart), [delivery.rs](../rust/src/api/node/delivery.rs), [outbox_store.rs](../rust/src/outbox_store.rs), [inbox.rs](../rust/src/inbox.rs), [partial.rs](../rust/src/partial.rs) |
| Receive approval, files, clipboard, history | [incoming_requests.dart](../lib/incoming_requests.dart), [received_content.dart](../lib/received_content.dart), [received_storage.dart](../lib/received_storage.dart), [history_actions.dart](../lib/history_actions.dart) |
| Background operation and system events | [background_settings.dart](../lib/background_settings.dart), [Android AppChannels](../android/app/src/main/kotlin/com/example/vela/AppChannels.kt), [macOS AppDelegate](../macos/Runner/AppDelegate.swift), [Windows integration](../windows/runner/desktop_integration.cpp), [Linux integration](../linux/runner/desktop_integration.cc) |
| Update checks, downloads, installation | [app_update.dart](../lib/app_update.dart), [app_update_tile.dart](../lib/app_update_tile.dart), [macOS update feed](../lib/mac_update_feed.dart), [release tools](../tool/release/) |

## Node and device relationships

`AppRuntime.start` reads the identity and paired-device snapshot, starts or reattaches to the node, opens the identity's delivery store, then synchronizes trust. The queue cannot send before trust is loaded. Flutter owns the UI subscriptions; Rust owns the endpoint, listener, and delivery worker. Final shutdown invalidates outstanding results, drains device transactions, and closes the node. A UI handoff is not a shutdown.

Each side confirms and commits its local pairing. The initiator waits for the receiver to approve. The receiver saves its pairing after user approval and then replies. The session remains isolated until incoming and outgoing pairing attempts for that device have both finished.

A change to the device set first revokes trust where needed, then saves the device snapshot, and finally grants new trust. A failed write restores the previous trust state. Pairing, receiving, and asynchronous revocation check the current relationship through `pairingRevisionFor`. Rust uses its trust session to decide whether a connection is still authorized.

## Reachability and background operation

Rust verifies reachability evidence and tracks expiry. Foreground visibility, pairing and manual refresh open short probe windows. Idle is distinct from a recent failed check. A closed window stops outbound probes, not the incoming listener. Wake handling invalidates stale evidence before recovering paths. Progress sampling runs only during content operations. Per-node diagnostics count traffic without requiring verbose logs.

Opt-in mDNS searches last 30 seconds. Foreground, pairing, manual refresh, sending, and network changes can open a search. A local address hint expires after 120 seconds and is usable only for a trusted peer or explicit pairing. Neither a route nor an open connection proves authorization.

On Android a cold start still uses Flutter to load secure settings. After 10 idle seconds with no attached Activity or pending platform work, `ReceiverHost` asks Dart to stop observers and drain offers. With receiving enabled the native host retains the node and can wake Flutter for an incoming offer. Reattachment checks identity, relay configuration and the delivery root. `IncomingRequests` waits for events rather than polling. macOS stays available in the menu bar; Windows and Linux use the tray.

## Send and receive

`PreparedTransfer` holds source references and temporary files. `TransferJob.submit` copies the content to private storage, assigns a random 16-byte delivery ID, and commits the manifest before sending. `SendSession.release` can then release platform access and temporary sources. Waiting jobs do not occupy the interactive receive slot. The sender wakes on a deadline, connectivity change, or explicit request; retries keep the same ID and content. Unpairing invalidates the session and removes pending sends to that device.

The optional `delivery` header extends `vela/file/3`. The receiver's response selects the protocol before any payload is sent. The inbox binds sender and delivery ID to the offer and content digest. A repeated saved offer returns the receipt; conflicting content is refused. A possibly completed legacy transfer without a final receipt becomes unconfirmed rather than being sent again.

For negotiated resumable transfers of at least 1 MiB, the receiver retains private partial files and reports a contiguous offset across the batch. It verifies the entire content, including the retained prefix, before publication. A checkpoint is not a receipt. [Wire types](../rust/src/protocol.rs) · [Sender](../rust/src/api/node/outgoing_transfer.rs)

The receiver rechecks the pairing revision after user approval and again after selecting the destination. Rust verifies the content, flushes the files, and replies to the sender. Android then saves the staged file to the chosen destination. The sender can see a successful transfer while that final local save is still in progress. A failed save keeps a private copy. Canceling the save removes the staged file.

A history record's `fileReference` can be a local path or an Android document URI. Open, export, and delete actions go through `ReceivedStorage`. The UI displays `displayPath`. Desktop file operations use `directoryPath`.

## App updates

`AppUpdateController` reads the signed update manifest and checks the target, download size, and SHA-256. Installing requires user confirmation and waits for transfers, folder operations, and pairing to finish. The app completes storage transactions before closing the node.

After confirmation, macOS passes the cached ZIP to Sparkle through a local appcast. Windows runs the verified installer, Linux uses a standalone helper to replace the AppImage, and Android hands off to the system installer. Publishing makes the version and its installers public before refreshing the rolling update feeds. [Release workflow](releasing.md)

## Data and interfaces

| Data or contract | Owner |
| --- | --- |
| Device identity keys and relay credentials | `AppRuntime` uses the system's secure storage |
| Paired devices, names, types, and local aliases | `PeerStore` saves per-profile snapshots in `peer_state_v2.sqlite3` |
| Settings and receive history | `SharedPreferences`, with receive history managed by `TransferHistoryStore` |
| Pending copies and partial receives | Separate per-identity limits of 128 transfers and 32 GiB, with 256 MiB disk headroom and seven-day expiry |
| Delivery decisions | `inbox.rs` keeps up to 4,096 entries for 14 days, separate from user-visible history |
| Received files and share staging | Files are saved to the user's chosen location. The preparation and transfer flows clean temporary files according to ownership |
| Network and history types | `TransferKind` and `HistoryKind` are translated in `content_kind.dart`. Preserve existing protocol and storage strings |
| Stable error codes and presence messages | Rust's `failure_code.rs` defines error prefixes, and Dart's `transfer_failure.dart` parses them. `protocol.rs` encodes and decodes presence messages |

Platform code reports window visibility, wake, network, and quit events through `vela/background`. It installs updates through `vela/update`. Linux sends clipboard images through `vela/clipboard`. macOS updates node status, transfer status, and incoming notifications independently. Finishing a transfer preserves a node error.

Generate `lib/src/rust/`, `rust/src/frb_generated.rs`, and `lib/l10n/generated/` from the Rust API or localization resources. [Generation and local checks](../CONTRIBUTING.md#make-a-change)

## Find tests by feature

| Change | First tests to run |
| --- | --- |
| Pairing and device writes | [paired_devices_test.dart](../test/paired_devices_test.dart), [pairing_session_test.dart](../test/pairing_session_test.dart) |
| Node lifecycle and reachability | [app_runtime_test.dart](../test/app_runtime_test.dart), [presence_controller_test.dart](../test/presence_controller_test.dart) |
| Content preparation, receiving, and saving | [prepared_transfer_test.dart](../test/prepared_transfer_test.dart), [received_content_test.dart](../test/received_content_test.dart), [received_storage_test.dart](../test/received_storage_test.dart) |
| Protocol, transfers, and cancellation | [node_tests.rs](../rust/src/api/node_tests.rs), [proof_clock_tests.rs](../rust/src/proof_clock_tests.rs) |
| Offline delivery and recovery | [outbox_test.dart](../test/outbox_test.dart), [delivery_tests.rs](../rust/src/api/node/delivery_tests.rs), [resume_tests.rs](../rust/src/api/node/resume_tests.rs) |
| Native standby and discovery | [incoming_requests_test.dart](../test/incoming_requests_test.dart), [host_tests.rs](../rust/src/api/node/host_tests.rs), [lan_tests.rs](../rust/src/api/node/lan_tests.rs) |
| Background behavior, desktop storage, and updates | [background_settings_test.dart](../test/background_settings_test.dart), [received_storage_desktop_test.dart](../test/received_storage_desktop_test.dart), [app_update_test.dart](../test/app_update_test.dart) |
| Platform integration and real devices | [Debug drivers](../test_driver/), [Release acceptance checklist](launch-checklist.md) |

Dart tests share [fakes.dart](../test/support/fakes.dart). Run the tests relevant to the change first. The contributing guide explains when to use CI, installers, or device testing. [Verification commands](../CONTRIBUTING.md#verify)
