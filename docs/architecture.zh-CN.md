# Vela 代码地图

[English](architecture.md)

Flutter 管理界面里的选择、确认和应用状态。Rust 管理设备信任、连接和传输。原生层负责系统分享、通知、后台运行、文件访问和更新安装。

```mermaid
flowchart LR
    UI["Flutter 应用"] -->|"节点、配对、传输"| Rust["Rust / Iroh"]
    UI -->|"分享、通知、文件、安装"| Platform["平台接口"]
    UI -->|"设备、设置、接收记录"| Local["本机存储"]
    Rust -->|"待发送副本、回执、断点"| Local
    Platform <-->|"Android 待机与来件唤醒"| Rust
    Rust <-->|"加密连接"| Peer["另一台设备"]
```

第一次读代码，可以从 Rust 的双节点测试看一次发送怎样完成，再从 Dart 的 `receiveAcceptedContent` 看内容怎样保存。 [双节点收发测试](../rust/src/api/node_tests.rs) · [接收编排](../lib/received_content.dart)

## 从改动找入口

| 要改什么 | 先看这里 |
| --- | --- |
| 启动入口、首页、设备视图 | [main.dart](../lib/main.dart)、[home_page.dart](../lib/home_page.dart)、[home_toolbar.dart](../lib/home_toolbar.dart)、[device_presentation.dart](../lib/device_presentation.dart) |
| 系统事件、通知、诊断、中继设置 | [app_platform.dart](../lib/app_platform.dart)、[app_diagnostics.dart](../lib/app_diagnostics.dart)、[relay_configuration.dart](../lib/relay_configuration.dart) |
| 节点启动、交接与关闭 | [app_runtime.dart](../lib/app_runtime.dart)、[Rust runtime](../rust/src/api/node/runtime.rs)、[host.rs](../rust/src/api/node/host.rs)、[ReceiverHost.kt](../android/app/src/main/kotlin/com/example/vela/ReceiverHost.kt) |
| 配对、移除设备、信任同步 | [pairing_session.dart](../lib/pairing_session.dart)、[paired_devices.dart](../lib/paired_devices.dart)、[Rust trust](../rust/src/trust.rs) |
| 设备可达性、网络切换、唤醒 | [presence_controller.dart](../lib/presence_controller.dart)、[Rust presence](../rust/src/presence.rs)、[proof_clock.rs](../rust/src/proof_clock.rs) |
| 局域网发现与地址过期 | [lan.rs](../rust/src/api/node/lan.rs) |
| 系统分享、文件准备与取消 | [pending_share.dart](../lib/pending_share.dart)、[transfer_preparation.dart](../lib/transfer_preparation.dart)、[folder_transfer.dart](../lib/folder_transfer.dart)、[send_session.dart](../lib/send_session.dart) |
| 发件箱、回执与续传 | [outbox_page.dart](../lib/outbox_page.dart)、[delivery.rs](../rust/src/api/node/delivery.rs)、[outbox_store.rs](../rust/src/outbox_store.rs)、[inbox.rs](../rust/src/inbox.rs)、[partial.rs](../rust/src/partial.rs) |
| 接收确认、文件、剪贴板与记录 | [incoming_requests.dart](../lib/incoming_requests.dart)、[received_content.dart](../lib/received_content.dart)、[received_storage.dart](../lib/received_storage.dart)、[history_actions.dart](../lib/history_actions.dart) |
| 后台运行和系统事件 | [background_settings.dart](../lib/background_settings.dart)、[Android AppChannels](../android/app/src/main/kotlin/com/example/vela/AppChannels.kt)、[macOS AppDelegate](../macos/Runner/AppDelegate.swift)、[Windows 集成](../windows/runner/desktop_integration.cpp)、[Linux 集成](../linux/runner/desktop_integration.cc) |
| 检查、下载和安装更新 | [app_update.dart](../lib/app_update.dart)、[app_update_tile.dart](../lib/app_update_tile.dart)、[macOS 更新源](../lib/mac_update_feed.dart)、[发布工具](../tool/release/) |

## 节点与设备关系

`AppRuntime.start` 读取身份和配对快照，启动或重新接入节点，打开该身份的投递存储，再同步信任。加载信任前队列不能发送。Flutter 管理界面订阅，Rust 持有网络端点、监听器和投递任务。最终退出时先让旧任务的结果失效，等待设备事务收尾，再关闭节点。界面交接不等于退出。

配对两端分别确认和提交本机设备关系。发起端等接收端同意，接收端先经用户同意并持久化本机配对关系，再回复发起端。对同一设备的入站和出站配对都结束后才能解除会话隔离。

写入设备集合时，先收缩信任，再保存设备快照，最后授予新增信任。写入失败时恢复旧信任。配对、接收和异步撤销都用 `pairingRevisionFor` 复核当前设备关系。Rust 再用信任会话决定连接是否仍获授权。

## 可达性与后台运行

Rust 验证可达性证据并跟踪有效期。回到前台、完成配对或手动刷新时短暂开启探测。没有新证据时显示空闲，区别于近期检查失败。隐藏窗口后停止主动探测，不关闭来件监听。唤醒后先让旧证据失效，再恢复连接。仅在处理内容时采样进度。节点统计不依赖详细日志。

用户开启局域网发现后，回到前台、配对、手动刷新、发送和网络变化都能触发 30 秒的 mDNS 搜索。局域网地址提示 120 秒后失效，仅用于已信任设备或明确发起的配对。发现地址和建立连接都不意味着获得授权。

Android 冷启动仍通过 Flutter 加载安全存储中的设置。没有挂接的 Activity 和待处理的平台操作、连续空闲 10 秒后，`ReceiverHost` 请求 Dart 停止订阅并处理已取出的来件。开启后台接收时，原生层保留节点，收到请求再唤醒 Flutter。重新接入时核对身份、中继配置和投递目录。`IncomingRequests` 等待事件，不轮询。macOS 通过菜单栏继续运行，Windows 和 Linux 使用托盘。

## 发送与接收

`PreparedTransfer` 管理源文件引用和临时文件。`TransferJob.submit` 将内容复制到私有存储，生成 16 字节随机投递 ID，持久化清单后再发送。此后 `SendSession.release` 可释放平台访问权限和临时源文件。等待中的发送不占用交互收件名额。重试时间到、连接变化或用户操作会唤醒发送任务，重试沿用原 ID 和内容。解除配对会使会话失效，清理发往该设备的待发送任务。

`vela/file/3` 通过可选的 `delivery` 字段扩展协议，发送数据前由接收端的回复决定传输方式。收件端将发送方和投递 ID 与文件信息、内容摘要绑定。已保存的请求再次到达时返回原回执，内容冲突时拒绝。旧版接收端可能已保存、但最终回执丢失时，标记为未确认，不自动重发。

双方支持续传且总大小达到 1 MiB 时，接收端在私有目录保留未完成文件，按整批内容报告连续偏移量。最终保存前校验全部内容，包括保留的前缀。断点不能代替回执。 [协议类型](../rust/src/protocol.rs) · [发送端](../rust/src/api/node/outgoing_transfer.rs)

接收端在用户确认后和选好保存位置后分别复核配对版本。Rust 验证内容、刷新文件并回复发送方。Android 后续还要把暂存文件保存到所选位置。因此发送方看到传输成功时，接收端可能还在完成本地保存。保存失败会保留应用私有副本，取消保存则清理暂存。

历史里的 `fileReference` 可以是本地路径或 Android 文档 URI。打开、导出和删除都通过 `ReceivedStorage`。界面用 `displayPath` 展示位置，桌面文件操作使用 `directoryPath`。

## 应用更新

`AppUpdateController` 读取已签名的更新清单，核对目标、下载大小和 SHA-256。安装前需要用户确认，并等待传输、文件夹处理和配对结束。关闭节点前会先收尾持久化事务。

macOS 在确认后把缓存的 ZIP 通过本机 appcast 交给 Sparkle。Windows 运行已验证的安装器，Linux 通过独立 helper 替换 AppImage，Android 交给系统安装器。发布时先公开版本和安装包，再刷新滚动更新源。 [发布流程](releasing.zh-CN.md)

## 数据与接口

| 数据或约定 | 所有者 |
| --- | --- |
| 设备身份密钥和中继凭据 | `AppRuntime` 使用系统安全存储 |
| 已配对设备、名称、类型和本机别名 | `PeerStore` 在 `peer_state_v2.sqlite3` 内按 profile 保存快照 |
| 普通设置与接收记录 | `SharedPreferences`，接收记录由 `TransferHistoryStore` 管理 |
| 待发送副本与接收断点 | 按本机身份分别限 128 项、32 GiB，保留 256 MiB 可用空间，7 天过期 |
| 投递结果 | `inbox.rs` 最多保留 4,096 项、14 天，与用户可见的接收记录分开 |
| 接收文件与分享暂存 | 接收文件位于用户选择的位置。临时分享文件由准备和传输流程按所有权清理 |
| 网络类型与历史类型 | `TransferKind` 和 `HistoryKind` 在 `content_kind.dart` 转换。保留已有协议和存储字符串 |
| 稳定错误码与在线报文 | Rust 的 `failure_code.rs` 定义错误前缀，Dart 的 `transfer_failure.dart` 解析。在线报文由 `protocol.rs` 编解码 |

平台通过 `vela/background` 通知窗口可见性、唤醒、网络和退出，通过 `vela/update` 安装更新。Linux 图片剪贴板使用 `vela/clipboard`。macOS 的节点状态、传输状态和入站通知分别更新，传输结束时保留节点错误。

`lib/src/rust/`、`rust/src/frb_generated.rs` 和 `lib/l10n/generated/` 从 Rust API 或语言资源生成。 [生成命令与本地检查](../CONTRIBUTING.zh-CN.md#修改代码)

## 按功能找测试

| 改动 | 首选测试 |
| --- | --- |
| 配对与设备写入 | [paired_devices_test.dart](../test/paired_devices_test.dart)、[pairing_session_test.dart](../test/pairing_session_test.dart) |
| 节点生命周期与在线状态 | [app_runtime_test.dart](../test/app_runtime_test.dart)、[presence_controller_test.dart](../test/presence_controller_test.dart) |
| 内容准备、接收与保存 | [prepared_transfer_test.dart](../test/prepared_transfer_test.dart)、[received_content_test.dart](../test/received_content_test.dart)、[received_storage_test.dart](../test/received_storage_test.dart) |
| 协议、收发与取消 | [node_tests.rs](../rust/src/api/node_tests.rs)、[proof_clock_tests.rs](../rust/src/proof_clock_tests.rs) |
| 离线投递与恢复 | [outbox_test.dart](../test/outbox_test.dart)、[delivery_tests.rs](../rust/src/api/node/delivery_tests.rs)、[resume_tests.rs](../rust/src/api/node/resume_tests.rs) |
| 原生待机与局域网发现 | [incoming_requests_test.dart](../test/incoming_requests_test.dart)、[host_tests.rs](../rust/src/api/node/host_tests.rs)、[lan_tests.rs](../rust/src/api/node/lan_tests.rs) |
| 后台、桌面存储、更新 | [background_settings_test.dart](../test/background_settings_test.dart)、[received_storage_desktop_test.dart](../test/received_storage_desktop_test.dart)、[app_update_test.dart](../test/app_update_test.dart) |
| 平台集成与真实设备 | [调试驱动](../test_driver/)、[发布验收清单](launch-checklist.zh-CN.md) |

Dart 测试共用 [fakes.dart](../test/support/fakes.dart)。先运行与改动直接相关的测试，再按贡献指南选择 CI、安装包或实机验证。 [验证命令](../CONTRIBUTING.zh-CN.md#验证)
