# Plaud Plus speech worker

The [project README](../README.md) covers setup, the external storage layout, optional model services and privacy. No models, virtual environments, account credentials, recordings or voiceprints ship with the source. See [Python dependencies](pyproject.toml) and [environment setup](scripts/setup_env.sh). Review third-party terms before downloading or using models.

For a configured development environment with pytest, NumPy, SciPy, soundfile, pydantic, httpx and FFmpeg, run from this directory:

~~~sh
python -m pytest -q
~~~

Tests use synthetic fixtures. They do not measure transcription quality or test real devices. The runtime uses local model caches. The optional text refinement service receives transcript text and speaker labels.

## 中文

请先阅读[项目说明](../README.md)，核对外置存储、模型服务和隐私设置。源码不含模型、虚拟环境、账号凭据、录音或声纹。请检查 [Python 依赖](pyproject.toml)和[安装脚本](scripts/setup_env.sh)，并在下载或使用模型前核对各自许可。

在已安装上述依赖的开发环境中，进入本目录运行上面的测试命令。测试使用合成样例，不能验证真实设备或转写质量。工作进程从本地缓存读取模型。可选的本机校对服务会接收转写文字和说话人标签。
