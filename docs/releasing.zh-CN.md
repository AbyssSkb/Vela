# 发布 Vela

[English](releasing.md)

先准备包含签名产物的草稿，检查安装包和升级行为，再发布维护者确认的草稿。 [发布验收清单](launch-checklist.zh-CN.md)

## 选择版本

维护者提出发布后，查看上一个公开版以来的改动，随草稿一并提出新版本。

- 在 `0.1.0` 测试阶段，递增 `0.1.0-beta.N` 中的 `N`。验收通过且维护者准备发布时，再提出稳定版 `0.1.0`。
- 首个稳定版之后，兼容修复递增补丁版本，功能里程碑递增次版本。兼容性变化和迁移步骤写入发布说明。
- 构建号在 `1..65535` 内，并且大于此前所有已发布的 Vela 构建号。例如，`pubspec.yaml` 中的 `0.1.0-beta.3+8` 对应标签 `v0.1.0-beta.3`。

测试版渠道继续使用已有的 `updates` 滚动更新源，兼容渠道分离前已安装的测试版。稳定版仅使用 `updates-stable`。版本号在各自渠道内递增，构建号跨两个渠道统一递增。发布稳定版不会改动测试版更新源，反之亦然。

## 准备和审阅草稿

1. 通过 PR 合并 `pubspec.yaml` 中的候选版本，再推送对应的 `v*` 标签生成草稿。已有标签可选择该标签作为工作流 ref 手动运行 **Release**，填写同名 `tag` 并令 `publish=false`。按提示批准受保护的发布环境。 [仓库工作流程](../AGENTS.zh-CN.md)
2. 核对草稿的标签和提交。记录 `candidate-build.json` 中成功的 Release run，在同一个标签上运行桌面安装启动测试，将 `run_id` 设为该 run、`target=all`。检查五个公开安装包、更新源、更新包和 `SHA256SUMS`。Android x86_64 用于预览测试。
3. 在候选标签对应的检出版本中登录 `gh`，生成验收记录，按[发布验收清单](launch-checklist.zh-CN.md)填写实际结果，并将 `smokeRun` 设为成功的桌面安装启动测试 run ID。

   ```sh
   GH_REPO=AbyssSkb/Vela python3 tool/release/publication.py acceptance-template v0.1.0-beta.3 > /tmp/acceptance.json
   # 按实际验收结果编辑 /tmp/acceptance.json 后上传。
   gh release upload v0.1.0-beta.3 /tmp/acceptance.json --clobber
   ```

4. 在草稿中写英文发布说明，按格式链接该标签下的中英文使用指南，核对下载链接确实指向已上传的安装包。验证候选验收记录并计算指纹。 [发布说明格式](../AGENTS.zh-CN.md#github-发行)

   ```sh
   GH_REPO=AbyssSkb/Vela VELA_UPDATE_PUBLIC_KEY="$(gh variable get VELA_UPDATE_PUBLIC_KEY)" \
     python3 tool/release/publication.py acceptance v0.1.0-beta.3
   GH_REPO=AbyssSkb/Vela python3 tool/release/publication.py fingerprint v0.1.0-beta.3
   ```

5. 把版本、草稿、标签、提交、资源摘要、验收结果和指纹一起交给维护者确认。草稿变动时重新计算指纹并重新确认。

## 发布已确认的草稿

手动运行 **Release**，填入审阅过的 `tag`、`publish=true` 和已确认的 `approved_fingerprint`。工作流会在发布前核对指纹、候选构建、安装启动测试和验收记录。稳定版要求正式平台适用的设备检查、恢复及兼容性检查全部通过；预览版可明确记录失败或尚未执行的真机检查，由维护者接受其限制。工作流发布该草稿和资源，再刷新对应的测试版（`updates`）或稳定版（`updates-stable`）更新源。打开公开版本页，并检查对应渠道是否指向该版本。

如果版本已公开但更新源刷新失败，只要它仍是本渠道最新版，就可以用相同的标签和指纹重跑。发布时会用固定公钥校验每份更新清单的签名，并与版本资源的目标、构建号、URL、大小和 SHA-256 比对。刷新多个更新源不是原子操作，上传后会逐项核验。安装包有问题时，用新版本和新标签发布修复。

## 工作流

| 工作流 | 什么时候用 |
| --- | --- |
| [CI](../.github/workflows/ci.yml) | PR 和推送到 main 时按改动文件选择检查；手动运行和发布候选执行完整测试矩阵。 |
| [Installation packages](../.github/workflows/build.yml) | PR 验证受影响的原生平台；打包相关变更构建对应的预览安装包。手动运行时选择单个目标或 `all` 获取预览包。发布流程始终构建完整的签名安装包矩阵。 |
| [iOS and iPadOS preview](../.github/workflows/ios-preview.yml) | 影响 iOS、共享 Dart/Rust 代码、依赖或构建配置的 PR 运行 iPad 模拟器启动与恢复测试；手动运行另外生成模拟器预览包。 |
| [Release](../.github/workflows/release.yml) | 版本标签或手动运行可以准备草稿。确认后另行手动发布。 |
| [Packaged desktop startup smoke](../.github/workflows/package-smoke.yml) | 提供打包运行 ID 并选择 Windows、Linux 或两者，在托管 runner 上验证对应安装包的安装和启动。 |
| [Android packaged emulator smoke](../.github/workflows/android-emulator-smoke.yml) | 提供已经成功的 Android x64 打包运行 ID，无需重新构建，在模拟器中实际安装并验证 20 次前后台切换（其中 10 次 Activity 销毁）及三次强制停止重启；不计为真机验收。 |
| [External relay tests](../.github/workflows/relay-tests.yml) | 选择 `public` 或 `private`，独立于 PR CI 验证中继行为。 |

普通 Dart 和 Rust 改动通过 CI 测试验证，不生成安装包。PR 原生验证每个受影响的平台选择一种代表性架构；共享依赖、FFI 和构建配置可能需要验证四个平台。仅修改版本号不触发原生构建。新提交会取消同一 PR 的旧构建，手动构建和签名发布构建则彼此独立。预览包支持 Android ARM64 和 x86_64、macOS Apple 芯片和 Intel、Windows x64、Linux x64。产物保留七天，Android 预览使用调试签名。应用内更新需要发行配置，预览包关闭更新。

通用 CI 为 Dart 改动选择 Flutter 检查，为应用共享代码和相关测试改动选择桌面数据测试，为 Rust 改动执行 Linux、macOS 和 Windows 上的 Rust 测试，为发布脚本、工作流及相关桌面辅助代码改动选择脚本检查。纯文档改动跳过这些耗时任务。未知路径、共享依赖、桥接代码、CI 策略改动或无法比较基准时，运行完整通用 CI 矩阵。`CI result`、`Native validation result` 和 `iOS preview result` 分别汇总对应的检查，包括明确无需运行的任务。Rust 依赖按 runner 缓存，仅 main 分支推送成功时保存缓存。发布流程在构建签名安装包前，必须在候选提交上通过完整通用测试矩阵以及 iPad 模拟器启动与恢复测试。

## 初次配置发布凭据

到仓库的 **Settings → Environments → release → Environment secrets** 设置以下秘密变量，不使用仓库级 Actions secrets。密钥和密码保存在仓库外的安全位置，后续版本继续使用同一份。

| 秘密变量 | 值 |
| --- | --- |
| `UPDATE_PRIVATE_KEY_PEM` | PKCS#8 PEM 格式的 Ed25519 私钥 |
| `ANDROID_KEYSTORE_BASE64` | Android 发行密钥库的单行 Base64 |
| `ANDROID_KEYSTORE_PASSWORD` | 密钥库密码 |
| `ANDROID_KEY_ALIAS` | 发行签名密钥的别名 |
| `ANDROID_KEY_PASSWORD` | 密钥密码 |

将 `VELA_UPDATE_PUBLIC_KEY` 设为原始 32 字节 Ed25519 公钥的 Base64。发布工作流会核对它与私钥是否对应。保护 `release` 环境，PR 工作流使用预览配置。

若仍使用仓库级 secrets，应将原值迁移到受保护的环境。主动轮换任何签名身份都会破坏升级兼容性，仅在维护者明确授权且建立新信任基线时执行。配置后在 `main` 手动运行 **Release credentials** 工作流；它会验证两套签名密钥，并验证可复用打包任务能取得受保护的 Android 密钥，不编译、不发布。验证通过后再删除仓库级副本。`main` 要求通过三个 Actions 汇总检查及 PR，版本标签不可改写。`release` 环境只允许 `main` 和 `v*` 标签，且需维护者批准。

首个版本的密钥在仓库之外的私密目录生成。

```sh
umask 077
openssl genpkey -algorithm Ed25519 -out vela-update.pem
keytool -genkeypair -keystore vela-release.jks -alias vela -keyalg RSA -keysize 3072 -validity 10000
```

回到仓库目录，生成公钥变量的值。

```sh
python3 tool/release/feeds.py --key /path/to/private/vela-update.pem --print-public-key
```

覆盖升级依赖相同的应用标识、Android 签名密钥和固定更新公钥。beta.12 之后有意重置了签名信任：beta.12 及更早版本无法验证新密钥签名的更新，Android 必须先卸载旧版再安装新签名 APK。先备份已收到的文件。首个新签名版本应作为 beta 发布，建立后续稳定版覆盖升级验收的新基线。

## 构建和更新配置

`tool/release/build.sh` 将 `VELA_VERSION`、`VELA_BUILD_NUMBER`、`VELA_UPDATE_ARCH`、`VELA_UPDATE_REPOSITORY` 和 `VELA_UPDATE_PUBLIC_KEY` 传给 Dart。设置 `VELA_PREVIEW_BUILD=true` 时，Android 预览包可使用调试签名。签名发行包需要配置发行凭据。

公开桌面构建使用 macOS 临时签名和无 Authenticode 签名的 Windows 安装程序。Ed25519 更新密钥用于校验 Vela 的更新源与更新包。macOS 发行包保留应用沙盒，Windows 将编译器运行库随应用打包。

各平台的开发者注册、签名和安装验收见[发布签名与开发者验证](release-signing.zh-CN.md)。

客户端在安装前核对清单目标、签名、文件大小和 SHA-256。用户确认后，macOS 通过本机 appcast 将已验证的 ZIP 交给 Sparkle。Windows 退出应用后运行已验证的安装程序，Linux 通过辅助程序替换完整 AppImage，Android 把 APK 交给系统安装器。

## 单独验证联网

公开中继测试检查经过公共中继的流量。私有模式从 `relay-tests` 环境读取 `VELA_RELAY_TEST_URL` 和 `VELA_RELAY_TEST_TOKEN`。工作流使用临时 token 文件，运行结束后删除。自定义发现测试允许直连。其余中继测试关闭直连来验证中继流量。

小改动可先用贡献指南中的检查命令，完整编译和打包交给目标平台的 runner。真实收发、后台和升级结果单独记录。 [本地检查](../CONTRIBUTING.zh-CN.md#验证)
