# Third-party notices · 第三方说明

[English](#english) · [简体中文](#简体中文)

## English

[Plaud Plus’s MPL 2.0](LICENSE) covers the project’s marked original files. Third-party software, models, trademarks, and services remain subject to their own terms. This source distribution contains no pretrained weights, external Python environments, DiariZen checkout, Apple SDK, FFmpeg binary, or PLAUD configuration. Downloading a component separately does not remove its conditions.

**Commercial use of the default transcription pipeline requires special attention.** The [DiariZen code][dz] is MIT. The [default pretrained checkpoint][dzw] is **CC BY-NC 4.0**. The code license does not authorize commercial use of those weights. Obtain separate permission or choose another appropriately licensed setup before commercial use.

### Models and data

| Use | Upstream source and terms |
| --- | --- |
| Default speaker diarization | BUT Speech@FIT, [diarizen-wavlm-large-s80-md-v2][dzw]. [CC BY-NC 4.0][nc] permits noncommercial use and sharing subject to its conditions. When sharing, give credit, link the license, and identify changes. |
| Default recognition and alignment | MLX Community conversions of Qwen’s [Qwen3-ASR-1.7B-8bit][asr] and [Qwen3-ForcedAligner-0.6B-8bit][align]. Both cards specify [Apache-2.0][apache]. |
| Optional voiceprints | ModelScope, [iic/speech_eres2netv2_sv_zh-cn_16k-common][eres]. [Registry metadata][eresmeta] lists Apache-2.0. Verify the exact checkpoint and any accompanying terms. Rights in voices and recordings require separate authorization. |
| Optional diarization | [pyannote/speaker-diarization-community-1][pyw] lists [CC BY 4.0][by]. Commercial use is permitted subject to the license. Give credit, link the license, and note changes when sharing. Access is gated and requires accepting the repository conditions. |
| Alternative transcription | [majentik’s MLX conversion][moss] and the [OpenMOSS original][mossbase] list Apache-2.0. |
| FunASR alternatives | The aliases `paraformer-zh`, `fsmn-vad`, `ct-punc`, and `cam++` can resolve to different revisions. For weights covered by the [FunASR model agreement][funweights], credit the source and authors and retain model names. The exact resolved revisions and their commercial and redistribution rights have not been verified. |
| Proofreading and notes | Users supply the local service and model. Check their licenses, logging, and data handling separately. No particular model license is assumed. |

### Software and distribution

The [Swift package](Package.swift) declares no external packages. The macOS application uses Swift, Xcode, and Apple system frameworks under [Apple’s applicable terms][apple]. Review the [worker manifest](speech-worker/pyproject.toml) and [setup script](speech-worker/scripts/setup_env.sh) for the Python dependencies and separately installed tools.

| Component | Upstream license or relevant condition |
| --- | --- |
| [DiariZen][dz] and its [custom pyannote-audio][fork] | MIT, copyright © 2024 BUT Speech@FIT and © 2020 CNRS respectively. The separate [pyannote.audio][pycode] package is also MIT. |
| [mlx-audio][mlx], [FunASR code][fun], [ONNX Runtime][ort] | MIT. [ModelScope][ms] uses Apache-2.0. |
| [PyTorch][torch], [TorchAudio][ta], [NumPy][np], [SciPy][scipy] | BSD-family core licenses. Binary packages can carry additional licenses for bundled libraries. Check the distribution you use. |
| Python libraries | Pydantic, toml, and PyYAML use MIT. HTTPX, SoundFile, and psutil use BSD-3-Clause. librosa uses ISC. Check [SoundFile][sf] wheels for bundled [libsndfile][snd] and its separate LGPL obligations. |
| Python and build tools | [Python][python] has its own license. [uv][uv] offers MIT or Apache-2.0. Hatchling and pytest use MIT. |
| [FFmpeg and ffprobe][ff] | Default FFmpeg licensing is LGPL-2.1-or-later. Build options may trigger GPL requirements or make a build nonredistributable. Check the actual build, notices, and source obligations before shipping binaries. |
| PLAUD | The [international][intl] and [mainland China][cn] terms govern their respective services. This project grants no service access or trademark rights. See the [authorization guide](README.md#how-to-get-and-use-a-plaud-token). |

MIT, BSD, ISC, and Apache-2.0 generally permit commercial use subject to their conditions. Preserve applicable copyright, license, and disclaimer notices when redistributing. For Apache-2.0, include the license, identify modified files, and retain required attributions from any upstream NOTICE file. These links do not replace the notices and license texts required when bundling third-party material.

This is a guide to major components, not a complete inventory of a particular installation. The installer uses version ranges and fetches upstream source. Check exact versions, model cards, transitive dependencies, and binary build options before redistribution. No commercial clearance is implied.

## 简体中文

[Plaud Plus 的 MPL 2.0](LICENSE) 适用于项目中标有该许可的原创文件。第三方软件、模型、商标和服务仍受各自条款约束。本源码发行版不含预训练权重、外部 Python 环境、DiariZen 源码副本、Apple SDK、FFmpeg 二进制文件或 PLAUD 配置。单独下载的组件同样受其许可约束。

**默认转写方案有商用限制。** [DiariZen 代码][dz]采用 MIT，[默认预训练权重][dzw]采用 **CC BY-NC 4.0**。代码许可不授予这些权重的商用权。商用前须另获许可，或选用许可适合该用途的其他方案。

### 模型与数据

| 用途 | 上游来源与条款 |
| --- | --- |
| 默认说话人分段 | BUT Speech@FIT 的 [diarizen-wavlm-large-s80-md-v2][dzw]。[CC BY-NC 4.0][nc] 允许按条款非商业使用和分享。分享时须署名、附许可链接并注明改动。 |
| 默认识别与时间对齐 | MLX Community 转换的 Qwen [Qwen3-ASR-1.7B-8bit][asr] 和 [Qwen3-ForcedAligner-0.6B-8bit][align]，两份模型卡均标注 [Apache-2.0][apache]。 |
| 可选声纹 | ModelScope 的 [iic/speech_eres2netv2_sv_zh-cn_16k-common][eres]，[平台元数据][eresmeta]标注 Apache-2.0。请核对实际权重版本和附带条款。处理声音与录音还须单独取得相关授权。 |
| 可选说话人分段 | [pyannote/speaker-diarization-community-1][pyw] 标注 [CC BY 4.0][by]，可按条款商用。分享时须署名、附许可链接并注明改动。访问该仓库须先接受其条件。 |
| 其他转写方案 | [majentik 的 MLX 转换版][moss]和 [OpenMOSS 原版][mossbase]均标注 Apache-2.0。 |
| FunASR 备选模型 | `paraformer-zh`、`fsmn-vad`、`ct-punc` 和 `cam++` 别名可能指向不同版本。适用 [FunASR 模型协议][funweights]的权重须注明来源和作者并保留模型名称。尚未核实各别名实际解析到的版本及其商用和再分发权限。 |
| 校对与纪要 | 本机服务与语言模型由用户提供。请单独核实许可、日志及数据处理方式，不能假定其适用某一特定模型许可。 |

### 软件与分发

[Swift 包](Package.swift)未声明外部包依赖。macOS 应用使用 Swift、Xcode 和 Apple 系统框架，请遵守 [Apple 适用条款][apple]。Python 依赖和另行安装的工具见[工作进程清单](speech-worker/pyproject.toml)及[安装脚本](speech-worker/scripts/setup_env.sh)。

| 组件 | 上游许可或相关条件 |
| --- | --- |
| [DiariZen][dz] 及其[定制 pyannote-audio][fork] | 均为 MIT，版权分别归 © 2024 BUT Speech@FIT 和 © 2020 CNRS 所有。独立的 [pyannote.audio][pycode] 包同样采用 MIT。 |
| [mlx-audio][mlx]、[FunASR 代码][fun]、[ONNX Runtime][ort] | 采用 MIT。[ModelScope][ms] 采用 Apache-2.0。 |
| [PyTorch][torch]、[TorchAudio][ta]、[NumPy][np]、[SciPy][scipy] | 核心代码采用 BSD 系列许可。二进制包可能附带其他库及额外许可，请核对实际发行包。 |
| Python 库 | Pydantic、toml 和 PyYAML 采用 MIT。HTTPX、SoundFile 和 psutil 采用 BSD-3-Clause。librosa 采用 ISC。请检查 [SoundFile][sf] 安装包是否包含 [libsndfile][snd] 并遵守其独立的 LGPL 义务。 |
| Python 和构建工具 | [Python][python] 有独立许可。[uv][uv] 可选 MIT 或 Apache-2.0。Hatchling 和 pytest 采用 MIT。 |
| [FFmpeg 与 ffprobe][ff] | FFmpeg 默认采用 LGPL-2.1-or-later。部分编译选项可能引入 GPL 义务或使构建产物不能再分发。分发二进制文件前须核实构建选项、声明和源码提供义务。 |
| PLAUD | [国际版][intl]与[中国大陆版][cn]服务各有协议。本项目不授予服务访问权或商标使用权。详见[授权说明](README.md#如何获取和使用-plaud-token)。 |

MIT、BSD、ISC 和 Apache-2.0 通常允许按条件商用。再分发时须保留适用的版权、许可及免责声明。采用 Apache-2.0 的组件还须附许可文本、标记改动过的文件，并保留上游 NOTICE 中要求的归属声明。打包第三方材料时，不能用本文链接代替必须随附的声明和许可文本。

本文列出主要组件，未穷尽某次安装的所有依赖。安装脚本使用版本范围并拉取上游源码。再分发前请核对具体版本、模型卡、间接依赖和二进制构建选项。本文不作商用许可保证。

[dz]: https://github.com/BUTSpeechFIT/DiariZen
[dzw]: https://huggingface.co/BUT-FIT/diarizen-wavlm-large-s80-md-v2
[nc]: https://creativecommons.org/licenses/by-nc/4.0/
[asr]: https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit
[align]: https://huggingface.co/mlx-community/Qwen3-ForcedAligner-0.6B-8bit
[apache]: https://www.apache.org/licenses/LICENSE-2.0
[eres]: https://modelscope.cn/models/iic/speech_eres2netv2_sv_zh-cn_16k-common
[eresmeta]: https://modelscope.cn/api/v1/models/iic/speech_eres2netv2_sv_zh-cn_16k-common
[pyw]: https://huggingface.co/pyannote/speaker-diarization-community-1
[by]: https://creativecommons.org/licenses/by/4.0/
[moss]: https://huggingface.co/majentik/MOSS-Transcribe-Diarize-MLX-8bit
[mossbase]: https://huggingface.co/OpenMOSS-Team/MOSS-Transcribe-Diarize
[funweights]: https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE
[apple]: https://developer.apple.com/support/terms/
[fork]: https://github.com/BUTSpeechFIT/DiariZen/blob/main/pyannote-audio/LICENSE
[pycode]: https://pypi.org/project/pyannote-audio/
[mlx]: https://pypi.org/project/mlx-audio/
[fun]: https://github.com/modelscope/FunASR/blob/main/LICENSE
[ort]: https://pypi.org/project/onnxruntime/
[ms]: https://pypi.org/project/modelscope/
[torch]: https://github.com/pytorch/pytorch/blob/main/LICENSE
[ta]: https://github.com/pytorch/audio/blob/main/LICENSE
[np]: https://pypi.org/project/numpy/
[scipy]: https://github.com/scipy/scipy/blob/main/LICENSE.txt
[sf]: https://pypi.org/project/soundfile/
[snd]: https://github.com/libsndfile/libsndfile/blob/master/COPYING
[python]: https://docs.python.org/3/license.html
[uv]: https://github.com/astral-sh/uv
[ff]: https://ffmpeg.org/legal.html
[intl]: https://global.plaud.ai/pages/user-agreement
[cn]: https://web.plaud.cn/terms-service/user-agreement-cn.html
