# Plaud Plus

**[Download for Mac · 下载 macOS 安装包（DMG）](https://github.com/johnqxu/plaud_plus/releases/download/v0.8.0/Plaud-Plus-0.8.0-11-universal.dmg)** · [SHA-256](https://github.com/johnqxu/plaud_plus/releases/download/v0.8.0/Plaud-Plus-0.8.0-11-universal.dmg.sha256) · [Release notes · 发行说明](https://github.com/johnqxu/plaud_plus/releases/tag/v0.8.0)

**v0.8.0** · 3.23 MB · macOS 14+ · Apple silicon & Intel (Universal 2)

Plaud Plus is an unofficial macOS app that syncs recordings from your PLAUD NotePin S and transcribes them locally with speaker labels.

[English guide](#english) · [中文安装步骤](#安装步骤) · [简体中文指南](#简体中文)

## Install on macOS

> **Before you install** · This app has an ad hoc signature and has not been notarized by Apple. Both the DMG and the app failed the Gatekeeper assessment, so macOS may block them. See [Apple’s safety guidance](https://support.apple.com/en-us/102445).

1. [Download the DMG](https://github.com/johnqxu/plaud_plus/releases/download/v0.8.0/Plaud-Plus-0.8.0-11-universal.dmg). You don’t need Xcode or the source code.
2. Open the DMG, drag **Plaud Plus** to **Applications**, then eject the disk image.
3. Open **Plaud Plus** from Applications. In **本地录音与转写** (Local recordings and transcription), click **选择文件夹** (Choose folder) and select the folder that directly contains your `.ogg` files.

You can browse local recordings without a PLAUD account. [Playback and voice enhancement](#open-local-recordings) require FFmpeg. [Transcription](#optional-local-transcription) requires additional tools and models. Device sync requires [existing authorization](#how-to-get-and-use-a-plaud-token). This build cannot import or renew it.

## 安装步骤

> **安装前请注意** · 此应用采用临时签名，未经 Apple 公证。DMG 和应用均未通过 Gatekeeper 评估，macOS 可能阻止打开。请先阅读 [Apple 安全说明](https://support.apple.com/zh-cn/102445)。

1. [下载 DMG 安装包](https://github.com/johnqxu/plaud_plus/releases/download/v0.8.0/Plaud-Plus-0.8.0-11-universal.dmg)。适用于运行 macOS 14 或更高版本的 Apple 芯片 Mac 和 Intel Mac，无需安装 Xcode 或下载源码。
2. 双击打开 DMG，把 **Plaud Plus** 拖到 **Applications（应用程序）**，复制完成后推出磁盘映像。
3. 从「应用程序」打开 **Plaud Plus**，在「本地录音与转写」中点击「选择文件夹」，选择直接存放 `.ogg` 录音的文件夹。

浏览本地录音无需 PLAUD 账号。[回放和人声增强](#打开本地录音)需另装 FFmpeg，[转写](#可选的本地转写)需另备工具和模型。同步设备录音需已有[有效授权](#如何获取和使用-plaud-token)，此版本无法导入或更新授权。

## English

> **Independent, unofficial project.** Plaud Plus is not affiliated with, authorized by, or endorsed by PLAUD. Personal device testing used a NotePin S with a mainland China account. Other models are unverified. Coverage of other regions and firmware versions is limited. These results are no guarantee of compatibility or official support.

Copy new recordings to your Mac, review a meeting or interview by speaker and time, and click a segment to hear the original audio. You can also work with existing `.ogg` files without connecting a recorder.

**Start with your own audio.** Build, package, and open the app without an account, device, transport configuration, or models. [Choose a folder of recordings](#open-local-recordings) and use FFmpeg for playback. Device authorization is separate. See [How to get and use a Plaud Token](#how-to-get-and-use-a-plaud-token).

### Build from source

| Goal | Requirements |
| --- | --- |
| Compile and run Swift tests | macOS 14 or later and Xcode with Swift 6. The Swift package has no third-party dependencies. |
| Package and open the app | The same macOS and Xcode tools. Browsing local recordings needs only folder access. Playback and voice enhancement need `ffmpeg`. |
| Sync a recorder | A NotePin S already linked to an authorized account, matching credentials, and permission to use Bluetooth and write to the destination. Initial import requires a separate transport configuration, a compatible session token, permission to use both, and internet access. |
| Transcribe locally | The default setup targets Apple Silicon and requires an external drive, Python environments, audio tools, and model weights. Models are not included. Skip this setup if you only need to sync. |

From the root of a fresh checkout, run these commands without a recorder, account, or speech models.

```sh
swift build --product PinLink
swift test
```

The first command builds the `PinLink` executable. The second runs Swift tests. Use `swift test -c release` to test the release build. The tests use simulated devices and fixtures. They cannot verify macOS permissions, real transfers, or model accuracy.

For a quick offline example, run `swift test --filter transcriptionStoreScansOggSavesCacheAndBatchRenamesSpeakers`. This test uses temporary files and a synthetic transcript to check file discovery, speaker renaming, and saving. It needs no models and does not transcribe audio.

### Open local recordings

If you installed the app from the DMG, go straight to step 1. To build from source, run these commands in the repository root.

```sh
./scripts/build-app.sh
open "dist/Plaud Plus.app"
```

1. Without transport configuration the app opens **本地录音与转写** (Local recordings and transcription). Click **选择文件夹** (Choose folder) and select a folder containing your own `.ogg` files. Only files at the top level appear. The folder also becomes the destination for future device sync. In local mode, select the folder again after relaunch.
2. Click **回放** (Playback), then play, seek, or toggle **人声增强** (Voice enhancement). No transcript or speech models are needed. If FFmpeg is missing, install it separately, for example with `brew install ffmpeg` if you use Homebrew.
3. For transcription, voiceprints, and meeting notes, follow [Optional local transcription](#optional-local-transcription). Click **检查环境并刷新** to check the speech environment and refresh the list. A missing speech environment does not block playback.

The [packaging script](scripts/build-app.sh) builds a fresh bundle, signs it locally with an ad hoc signature, and verifies it. Use `./scripts/build-app.sh --preview` or `./scripts/build-app.sh --voice-preview` for preview builds in `dist/preview/`. Each mode replaces its own previous output. Signing again may trigger new permission prompts.

For development, `swift run PinLink` opens the window without the bundle’s permission descriptions. Use the packaged app for Bluetooth. This is a real app with persistent settings. A configured launch or opening **扫描与同步** (Scan and sync) can read Keychain and the saved recording directory.

### How to get and use a Plaud Token

I do not provide instructions for extracting credentials from browser sessions or reusing them in other clients.

**Device import only.** Initial import and reimport need a separate local transport configuration. The repository omits it. If you already have an authorized copy, restore it from a trusted backup to `Resources/.local-transport/primary`, rebuild, and reopen the app. The script embeds a readable, nonempty file when present. **Never distribute a bundle containing this configuration.** To remove it from a build, rebuild that mode without the file. Keep account tokens and device keys out of this file.

**What the app needs.** In this project, `plaud-UT` refers to the personal account session token (JWT) used for initial authorization in earlier PLAUD web sign-in tests. An OAuth authorization code, verification code, workspace token, or output from MCP or CLI will not serve that purpose. The session token and `Resources/.local-transport/primary` are separate requirements. Neither can replace the other. Never write a token into that file.

**Is there a supported way to get one?** We found no public self-service process that issues a compatible token for Plaud Plus. Past tests do not establish official support. [PLAUD’s API guidance](https://support.plaud.ai/hc/en-us/articles/60726890231449-How-can-I-get-API-access-to-my-Plaud-data) describes MCP and CLI for accessing your own content. [Plaud Embedded](https://docs.plaud.ai/plaud-embedded/overview) uses its own developer integration. None of these is documented as a token issuer for this app.

1. Check the [international agreement](https://global.plaud.ai/pages/user-agreement) or [mainland China agreement](https://web.plaud.cn/terms-service/user-agreement-cn.html) for your account. The international agreement prohibits using service credentials to authenticate unauthorized third-party software. Owning the recorder alone does not grant this permission.
2. For mainland China, use **我的 → 帮助与支持** in the official app or contact `support@plaud.cn`. For international accounts, contact `support@plaud.ai`. State your account region, NotePin S model, and intended use. Ask “May I use the unofficial Plaud Plus macOS client to sync my own recordings? Is there a supported way to obtain compatible authorization for it?” Do not send secrets. If permission or compatible credentials are unavailable, skip device authorization and use the local options above.
3. **Only with explicit permission and a valid compatible credential**, use your own account and its linked device. In the configured public build, open **扫描与同步 → 导入账号授权**. Choose **中文版** or **海外版** for the account region. Enter the authorized value in **个人账号授权凭据** and select **导入并保存到钥匙串**. This online exchange stores the resulting device credentials in macOS Keychain. Check **钥匙串凭据已就绪**, the region, and the masked device identifier before scanning. Stop if they do not match.
4. Keep tokens out of chat, issues, screenshots, logs, and source control. If authorization expires or fails, verify the region and binding, request renewed authorization from PLAUD, then use **重新导入**. Choose **清除 → 确认清除** to remove the local device credentials. This leaves recordings intact and does not revoke a server session. If exposure is suspected, contact PLAUD about revocation immediately.

### Sync from a NotePin S

1. Choose a writable folder under **扫描与同步** (Scan and sync). **Automatic incremental sync and Wi-Fi preference are on by default.** Turn off automatic sync before scanning if you only want to look at nearby devices.
2. Confirm that the recorder is linked to a personal account you are authorized to use. Select the account region and import authorization in the app. Initial import and renewal contact the corresponding PLAUD service. Device credentials are stored in macOS Keychain. A Bluetooth connection alone does not authorize access to recordings.
3. Stop recording, disconnect the phone app if it holds the connection, grant Bluetooth access, and start a scan. Automatic sync can connect when it finds a device matching the saved credentials. For manual sync, independently verify ownership before confirming the connection, then choose a recording or sync all new recordings.
4. **Bluetooth** works without changing networks. **Wi-Fi fast transfer** starts over Bluetooth. Follow the prompts to join the recorder’s temporary hotspot, allow local network access and the necessary incoming connection, then switch back to your usual network when done. If fast transfer fails, the app can fall back to Bluetooth depending on your settings. Completed files stay on the Mac.

Sync keeps the originals on the recorder by default. A separate action can **permanently delete an individual recording even if it has never been synced**. Verify that your copy plays in full and make a separate backup before confirming deletion.

### Optional local transcription

For existing recordings, open **本地录音与转写 → 转写设置** (Transcription settings) and check the following before starting.

1. **Prepare tools and storage.** You need Git, `uv`, Python 3.11, `ffmpeg`, and `ffprobe`. Check the volume name in Transcription settings. The speech directory is `Models/speech` on that volume. Paths under your home directory are rejected. The worker requires at least 5 GiB free, in addition to space for packages and models.
2. **Review the installer.** [setup_env.sh](speech-worker/scripts/setup_env.sh) uses the network to install [dependencies](speech-worker/pyproject.toml), clone DiariZen, and create `venv` and `venv-diarizen`. Check the fixed mount point and Python path before running it. Setting `PLAUD_SPEECH_ROOT` alone does not change the mount check or app settings.
3. **Prepare the weights separately.** Obtain the following Hugging Face models from trusted sources under their respective terms. Populate `cache/hf/hub/` in the speech directory ahead of time. The launcher enables offline mode for model loading, so missing files can cause transcription to fail.
   - Speech recognition uses `mlx-community/Qwen3-ASR-1.7B-8bit`
   - Time alignment uses `mlx-community/Qwen3-ForcedAligner-0.6B-8bit`
   - Speaker diarization uses `BUT-FIT/diarizen-wavlm-large-s80-md-v2`
4. **Locate the launcher.** Standard and `--preview` bundles omit the worker. If detection fails, select [run_worker.sh](speech-worker/scripts/run_worker.sh) in settings and keep the worker source tree intact. Packaging with `--voice-preview` includes the launcher and Python sources. You still need the environments and models.

**Review two settings that are on by default before your first transcription.**

- **Voiceprint matching** compares speakers in new transcripts with the local registry. Disable matching and avoid enrollment without the speaker’s consent. Both operations require ERes2NetV2 weights in `cache/modelscope/` that pass the [version check](speech-worker/src/plaud_speech/voiceprint.py). Speaker segmentation works without voiceprint weights.
- **Proofreading and meeting notes** can send transcript text and speaker labels to a local OpenAI-compatible service. The worker checks `127.0.0.1:8003`, then `127.0.0.1:8002`. You provide the service and language model. Review how the service logs, stores, or forwards data. Disable this option if unneeded. The original transcript remains available if the service is unavailable.

Click **转写** to queue a recording. Each app process handles one transcription at a time. You can cancel jobs. The queue does not survive a restart. Automatic transcription after sync is off by default. Click a segment to play it back. Voice enhancement affects playback only, leaving the recording and model input unchanged.

Click a speaker label to rename it. **The rename dialog selects voiceprint enrollment by default. Uncheck it to change only the name.** With consent, you can also enroll a speaker from a transcribed recording in the voiceprint library. Use at least 1.5 seconds of clear speech without overlapping voices.

### Data flow and privacy

| Data | Location and handling |
| --- | --- |
| Audio and sync index | The default folder is `Plaud Plus` in Documents. It contains `.ogg` files and the hidden `.plaud-plus-sync-index.json`. |
| Transcripts, speaker labels, and notes | JSON files named after recordings in `.plaud-transcripts/` under the selected folder. |
| Voiceprints and temporary audio | In the speech directory, `voiceprints/` stores names and feature vectors. Processing uses `cache/tmp/`. Playback copies use that cache if the speech environment was ready at startup, otherwise the macOS temporary directory. An interrupted session may leave temporary copies. |
| Credentials and preferences | Keychain stores device credentials. macOS preferences store folders and switches. Clearing credentials does not delete recordings. |

Audio travels to the Mac over Bluetooth or the device hotspot. The default speech engine processes audio locally. Authorization, installing dependencies, and obtaining models may require internet access. How the optional proofreading service handles data depends on your deployment.

Select an archive folder in settings before exporting to Obsidian. After confirmation, the app writes source metadata, a transcript, and any available notes. Audio stays in place. Check the destination first. Other software may sync or share Documents, external drives, notes, or backups. Restrict access and manage each copy separately. Deleting one copy does not clear the others.

### FAQ

**Why is the recorder missing, or why do several devices look alike?**

Check Bluetooth permissions and allow about 15 seconds for scanning. Search by name or use **仅看 Plaud 线索** to filter. **静止对照** compares signals with and without passive shielding. Skip it if you have no shielding pouch. **移动辅助识别** compares signal changes as you move the device near, away, and back. Names, signal strength, and filters cannot prove identity.

**Why is account import unavailable?**

Missing or malformed transport configuration disables import and renewal. You can still open local audio. If valid device credentials were saved previously, the app can still use them for a matching device. Scanning alone never grants access to recordings.

**Why does transcription or playback fail after the readiness check passes?**

The check does not load every model. Verify that the external drive is writable, both Python environments and caches are complete, and the launcher can find the audio tools. Playback of `.ogg` also requires `ffmpeg`. Remove credentials, identifiers, file paths, and recording content from logs or screenshots before reporting issues.

### License

Original project source files marked `SPDX-License-Identifier: MPL-2.0` are licensed under the [Mozilla Public License 2.0](LICENSE). Its copyleft applies at file level. If you distribute covered source, including your changes to covered files, keep it under MPL 2.0, preserve required notices, and tell recipients how to obtain the license. If you distribute executables, make the corresponding covered source available under MPL 2.0 and tell recipients how to get it. Separate files containing no covered code may use other licenses. See [Mozilla’s FAQ](https://www.mozilla.org/en-US/MPL/2.0/FAQ/).

**Check model terms before commercial use.** DiariZen code uses MIT. Its default pretrained weights use CC BY-NC 4.0 and require separate permission for commercial use. Models are not bundled. See [third-party notices](THIRD_PARTY_NOTICES.md).

### Disclaimer

- Plaud Plus is an independent project with no affiliation, partnership, authorization, or endorsement from PLAUD or its affiliates. PLAUD, NotePin, and other marks and product names belong to their respective owners and are used only to identify compatible products.
- Use only devices, accounts, and recordings you are authorized to access. Follow applicable laws and service terms. Do not bypass access controls. Provide necessary notice and obtain required consent before recording, transcribing, enrolling or matching voiceprints, archiving, or sharing. Protect personal information and voiceprint data.
- Third-party code, weights, and services have their own terms. Check permitted uses, attribution, commercial use, and redistribution restrictions, particularly for DiariZen weights. The project license grants no rights to third-party materials, trademarks, accounts, or services.
- System, firmware, API, or dependency updates may break functionality. Sync, deletion, or storage failures can cause data loss. Keep independent backups. AI transcripts, speaker identification, and notes may be wrong. Verify them against the original audio and never rely on them alone for identity or important decisions.
- This project is provided as is, without express or implied warranties. To the extent permitted by applicable law, the authors and contributors disclaim liability for losses arising from use of, or inability to use, this project.

## 简体中文

> **独立非官方项目**，与 PLAUD 无隶属关系，未获其授权或背书。现有真机记录来自个人使用的 NotePin S 和中国区账号。其他型号未经验证，其他区域和固件的测试范围有限，实测结果不代表官方支持或兼容性承诺。

Plaud Plus 是一款非官方 macOS 应用，可将 PLAUD NotePin S 的录音增量同步到 Mac，在本地转写并标注说话人。你可以按时间查看会议或访谈记录，点击片段回听原声。已有 `.ogg` 文件也可以直接在本地处理，无需连接设备。

**先用自己的录音试试。** 无需账号、设备、传输配置或模型即可编译、打包和启动。可直接[打开本地录音](#打开本地录音)，安装 FFmpeg 后即可回放。真机授权另有条件，详见[如何获取和使用 Plaud Token](#如何获取和使用-plaud-token)。

### 从源码开始

| 目标 | 需要准备 |
| --- | --- |
| 编译 Swift 程序、运行测试 | macOS 14 或更高版本，带 Swift 6 的 Xcode。Swift 包没有第三方依赖。 |
| 打包和启动 | 使用上面的 macOS 和 Xcode 工具即可。浏览本地录音只需目录访问权限，回放和人声增强需要 `ffmpeg`。 |
| 从真机同步 | 已绑定的 NotePin S、匹配的账号授权、蓝牙和目录访问权限。首次导入需要独立的传输配置、兼容的账号会话令牌和相应使用许可，并需联网。 |
| 在 Mac 上转写 | 默认方案面向 Apple Silicon，另需外置盘、Python 环境、音频工具和模型权重。仓库不含模型，仅同步录音可以跳过。 |

首次检出源码后，在仓库根目录运行以下命令。无需连接设备、登录账号或安装语音模型。

```sh
swift build --product PinLink
swift test
```

第一条命令编译可执行文件 `PinLink`，第二条运行 Swift 测试。还可用 `swift test -c release` 测试发布构建。测试使用模拟设备和测试数据，不能验证系统授权、真机传输或语音模型效果。

想离线体验一项功能，可运行 `swift test --filter transcriptionStoreScansOggSavesCacheAndBatchRenamesSpeakers`。测试用临时文件和合成转写检查录音列表、说话人改名与保存，不加载模型，也不实际识别音频。

### 打开本地录音

通过 DMG 安装后，直接从第 1 步开始。若从源码打包，请先在仓库根目录运行以下命令。

```sh
./scripts/build-app.sh
open "dist/Plaud Plus.app"
```

1. 没有传输配置时，应用直接进入「本地录音与转写」。点击「选择文件夹」，打开存有本人 `.ogg` 录音的目录。列表只显示目录顶层的录音。这个目录也会成为以后真机同步的保存位置。本地模式下，重新启动后请再次选择目录。
2. 点击「回放」，即可播放、拖动进度条或切换「人声增强」。无需先转写或安装语音模型。若缺少 FFmpeg，请单独安装，使用 Homebrew 时可运行 `brew install ffmpeg`。
3. 如需转写、声纹和纪要，请参阅[可选的本地转写](#可选的本地转写)。点击「检查环境并刷新」可检查语音环境并刷新列表。语音环境缺失不影响回放。

[打包脚本](scripts/build-app.sh)会新建应用包，使用本机临时签名并验签。运行 `./scripts/build-app.sh --preview` 或 `./scripts/build-app.sh --voice-preview` 可在 `dist/preview/` 生成预览包。每种模式会替换自己上次生成的同名包。重新签名后，系统可能再次询问权限。

开发时可以用 `swift run PinLink` 直接打开窗口，但没有应用包中的权限说明。使用蓝牙请打开打包后的应用。应用会保存偏好设置。带配置启动或进入「扫描与同步」时，可能读取钥匙串和已保存的录音目录。

### 如何获取和使用 Plaud Token

我不会提供从浏览器会话中提取凭据，或将这些凭据转用于其他客户端的教程。

**仅导入设备授权需要传输配置。** 首次导入和重新导入都需要这份独立的本机配置，仓库未附带。若你已合法持有，可从可信备份恢复到 `Resources/.local-transport/primary`，重新打包并打开应用。打包脚本会嵌入存在且可读的非空配置文件。**请勿分发含本机配置的应用包。** 若要移除包内配置，请在没有该文件时重新打包对应模式。不要把账号令牌或设备密钥写入该文件。

**需要哪种令牌？** 本项目所说的 `plaud-UT` 是早期实测中登录 PLAUD 网页后用于客户端首次授权的个人账号会话令牌（JWT）。OAuth 授权码、验证码、工作区令牌以及 MCP 或 CLI 的输出都不能拿来替代。会话令牌和 `Resources/.local-transport/primary` 传输配置用途独立，不能互换。切勿把令牌写入该文件。

**有官方获取入口吗？** 目前未查到为 Plaud Plus 自助签发兼容令牌的公开入口。历史测试成功不代表官方支持。[PLAUD 官方 API 说明](https://support.plaud.ai/hc/en-us/articles/60726890231449-How-can-I-get-API-access-to-my-Plaud-data)介绍了通过 MCP 和 CLI 访问本人内容的方式。[Plaud Embedded](https://docs.plaud.ai/plaud-embedded/overview) 有独立的开发者接入流程。上述文档均未说明这些渠道能为本客户端签发令牌。

1. 根据账号区域查阅[国际版用户协议](https://global.plaud.ai/pages/user-agreement)或[中国大陆版用户协议](https://web.plaud.cn/terms-service/user-agreement-cn.html)。国际版协议禁止用服务凭据为未经授权的第三方软件认证。拥有设备本身并不授予这项权限。
2. 中国大陆账号可在官方应用中进入「我的 → 帮助与支持」，或联系 `support@plaud.cn`。海外账号可联系 `support@plaud.ai`。说明账号区域、NotePin S 型号及用途，可这样询问：“是否允许用非官方 macOS 客户端 Plaud Plus 同步我自己的录音？如允许，是否有官方支持的兼容授权获取方式？”请勿发送凭据。未获许可或没有兼容凭据时，请跳过真机授权，使用上面的本地功能。
3. **仅在明确获准且已有有效兼容凭据时操作**，限本人账号及已绑定的本人设备。在配置完毕的公开版中，打开「扫描与同步 → 导入账号授权」，按账号区域选择「中文版」或「海外版」。在「个人账号授权凭据」中输入获准使用的值，点击「导入并保存到钥匙串」。应用会联网换取设备凭据并存入 macOS 钥匙串。扫描前确认出现「钥匙串凭据已就绪」，核对区域和脱敏设备标识，不匹配请停止。
4. 不要在聊天、问题报告、截图、日志或代码仓库里留下令牌。授权过期或失败时，先核对区域和绑定关系，向 PLAUD 咨询更新授权，取得新授权后点「重新导入」。选择「清除 → 确认清除」可移除本机设备凭据，录音仍会保留，服务端会话也不会因此撤销。怀疑泄露时请立即联系 PLAUD 申请撤销。

### 从 NotePin S 同步

1. 在「扫描与同步」里选择可写的保存目录。**自动增量同步和优先使用 Wi-Fi 快传默认开启**。如果只想查看附近设备，请先关闭自动同步。
2. 确认设备已绑定到你有权使用的个人账号，在应用中选择账号区域并导入授权。首次导入或更新授权需要联网访问相应的 PLAUD 服务。应用将换取的设备凭据保存在 macOS 钥匙串中。能发现或连接设备不代表有权读取录音。
3. 停止设备录音，断开手机上占用设备的连接，允许 macOS 蓝牙访问并开始扫描。开启自动同步后，发现与已存凭据匹配的设备可自动连接同步。手动操作时，先独立核实归属，再确认连接并选择单条录音或同步全部新录音。
4. **蓝牙同步**无需切换网络。**Wi-Fi 快传**先通过蓝牙连接，再按提示将 Mac 切到设备的临时热点。允许本地网络访问和必要的入站连接，传完后切回原网络。快传失败时可按设置回退到蓝牙，已保存的录音会保留。

同步默认保留机身原件。应用也能单独删除机身录音，**尚未同步的录音也可能被永久删除**。确认删除前，先检查本地副本能否完整播放并另做备份。

### 可选的本地转写

使用已有录音时，请先打开「本地录音与转写 → 转写设置」，核对以下项目。

1. **准备工具和外置盘**。需要 Git、`uv`、Python 3.11、`ffmpeg` 和 `ffprobe`。请在「转写设置」中核对卷名。语音目录位于该卷的 `Models/speech` 下，不能放在用户主目录内。工作进程要求至少 5 GiB 剩余空间，安装依赖和模型还需另留空间。
2. **检查安装脚本**。[setup_env.sh](speech-worker/scripts/setup_env.sh) 会联网安装[依赖](speech-worker/pyproject.toml)、拉取 DiariZen，建立 `venv` 和 `venv-diarizen`。运行前请核对脚本中固定检查的挂载点和 Python 路径。单改 `PLAUD_SPEECH_ROOT` 不会取消挂载检查，也不会更改应用设置。
3. **另备模型权重**。默认引擎使用下列 Hugging Face 模型。请按各自许可从可信来源获取，预先备齐语音目录下的 `cache/hf/hub/` 缓存。启动脚本开启了离线模式，缺少权重时转写可能失败。
   - 语音识别用 `mlx-community/Qwen3-ASR-1.7B-8bit`
   - 时间对齐用 `mlx-community/Qwen3-ForcedAligner-0.6B-8bit`
   - 说话人分段用 `BUT-FIT/diarizen-wavlm-large-s80-md-v2`
4. **检查启动脚本**。普通包和 `--preview` 包不内置语音工作进程。若未自动定位，请在设置中选择仓库里的 [run_worker.sh](speech-worker/scripts/run_worker.sh)，并保留相邻源码。打包选项 `--voice-preview` 会附带脚本和 Python 源码，仍需另备环境和模型。

**首次转写前请检查两个默认开启的选项。**

- **声纹匹配**会将新转写中的说话人与本地声纹库比对。未经说话人同意，请关闭匹配并避免登记。登记和匹配需要 `cache/modelscope/` 下通过[版本校验](speech-worker/src/plaud_speech/voiceprint.py)的 ERes2NetV2 权重。缺少声纹权重仍可按说话人分段。
- **本机校对与纪要**会尝试将转写文字和说话人标签发给本机 OpenAI 兼容服务，依次检查 `127.0.0.1:8003` 和 `127.0.0.1:8002`。服务与语言模型需自行部署。请确认服务的日志、存储和转发方式。不需要时关闭此项，服务不可用时仍可查看原始转写。

点击「转写」即可排队，同一进程一次处理一条，可以取消，退出后队列不会恢复。「同步后自动转写」默认关闭。转写完成后可按片段回放。「人声增强」只影响回放，不修改原录音或模型输入。

点击说话人标签可以改名。**改名窗口默认勾选保存声纹，只改名时请取消勾选。** 经本人同意后，也可从声纹库选择已转写的录音登记，需至少 1.5 秒清晰、无重叠的单人发言。

### 数据流与隐私

| 数据 | 位置与注意事项 |
| --- | --- |
| 录音与同步索引 | 默认在「文稿」下的 `Plaud Plus` 目录，包含 `.ogg` 和隐藏文件 `.plaud-plus-sync-index.json`。 |
| 转写、说话人标签和纪要 | 保存目录下的 `.plaud-transcripts/`，按录音文件名保存 JSON。 |
| 声纹与临时音频 | 语音目录下的 `voiceprints/` 保存姓名和特征向量，`cache/tmp/` 用于处理音频。启动时语音环境已就绪，回放副本也存放于此，否则使用 macOS 临时目录。异常退出可能遗留副本。 |
| 设备凭据与偏好 | 设备凭据在钥匙串，目录和开关等偏好由 macOS 保存。清除凭据不会删除录音。 |

录音经蓝牙或设备热点传到 Mac。默认语音引擎在本机处理音频。账号授权、安装依赖和获取模型可能需要联网，校对服务的行为取决于你的部署。

请先在设置中选择归档目录。确认归档到 Obsidian 后，应用会另写来源、转写和可用的纪要，音频原件留在原处。请先核对归档目标。文稿、外置盘、笔记库及备份可能被其他软件同步或共享。限制访问并按需清理各处副本，删除一处不会自动清除其余数据。

### 常见问题

**为什么扫描不到，或出现多个相似设备？**

检查蓝牙权限，等待约 15 秒完成扫描。可搜索名称，或用「仅看 Plaud 线索」筛选。「静止对照」比较被动遮挡前后信号，「移动辅助识别」观察移近、移远、移回时的变化。没有屏蔽袋可跳过对照。名称、信号强度和筛选结果都不能证明设备身份。

**为什么不能导入账号授权？**

传输配置缺失或格式无效时，应用会停用导入和重新导入。本地音频仍可使用。若钥匙串已有有效设备凭据，仍可用于匹配的设备。仅扫描到设备无法获得录音访问权限。

**为什么环境显示就绪，转写或回放仍失败？**

环境检查不会逐一加载模型。请核对外置盘可写、两个 Python 环境和模型缓存齐全，且启动脚本能找到音频工具。回放 `.ogg` 也需要 `ffmpeg`。反馈问题时请移除日志和截图中的凭据、设备标识、路径及录音内容。

### 许可证

本项目中标有 `SPDX-License-Identifier: MPL-2.0` 的原创源文件采用 [Mozilla 公共许可证 2.0](LICENSE)。该许可的开源义务以文件为单位。分发受覆盖的源码（包括对这些文件的修改）时，须继续采用 MPL 2.0，保留必要声明，并告知接收者如何取得许可证。分发可执行文件时，须按 MPL 2.0 提供对应的受覆盖源码，并告知接收者获取方式。不含受覆盖代码的独立文件可以采用其他许可。详见 [Mozilla 常见问题](https://www.mozilla.org/en-US/MPL/2.0/FAQ/)。

**商用前请核对模型条款。** DiariZen 代码采用 MIT，默认使用的预训练权重采用 CC BY-NC 4.0，商用需另获许可。仓库不附模型。详见[第三方说明](THIRD_PARTY_NOTICES.md)。

### 免责声明

- 本项目独立开发，与 PLAUD 及其关联方无隶属、合作、授权或背书关系。PLAUD、NotePin 及其他商标和产品名称归各自权利人所有，仅用于说明兼容对象。
- 仅在有权使用相关设备、账号和录音时使用。请遵守适用法律及相关服务条款，不得绕过访问控制。录音、转写、登记或比对声纹、归档和分享前，应履行必要的告知义务并取得所需同意，妥善保护个人信息和声纹数据。
- 第三方代码、模型权重和服务各有许可或使用条款。使用前请分别核对用途、署名、商用及再分发限制，特别是 DiariZen 权重的使用限制。项目许可证不授予第三方材料、商标、账号或服务的使用权。
- 系统、固件、接口或依赖升级可能导致功能失效。同步、删除和存储故障可能造成数据丢失，请独立备份。AI 转写、说话人识别和纪要可能有误，请对照原录音人工核实，不要据此单独认定身份或作出重要决定。
- 本项目按现状提供，不作明示或默示担保。在适用法律允许的范围内，作者和贡献者不对使用或无法使用本项目所造成的损失承担责任。
