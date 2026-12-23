
## OpenMac Live 本地构建

This repository is a standalone macOS app. Open the Xcode project directly:

```sh
open openmac.xcodeproj
```

Build from the command line on macOS:

```sh
xcodebuild -project openmac.xcodeproj -scheme openmac -configuration Debug CODE_SIGNING_ALLOWED=NO build

~/Library/Developer/Xcode/DerivedData/openmac-*/Build/Products/Debug/openmac.app/Contents/MacOS/openmac
```

## 仓库与版本

日常开发使用 `origin/main`。原项目保留为 `upstream`，新克隆可运行 `git remote add upstream https://github.com/echosoar/openmac.git`。同步前先检查 `git log --left-right --oneline main...upstream/main`，按需引入上游改动。

## 验证与打包

使用 Xcode 26 或更新版本执行以下命令。GitHub Actions 在 Intel macOS 上运行回归测试，并交叉编译 arm64 安装包。安装包的实际运行和 Qwen 推理需要 Apple Silicon。首次构建需网络下载 Swift 包及 Whisper 框架，Qwen 需要 Metal 工具链。

```bash
bash scripts/test-live.sh
swift test --package-path Packages/WhisperRuntime
xcrun metal --version || xcodebuild -downloadComponent MetalToolchain
bash scripts/package-release.sh
(cd .build/dist && shasum -a 256 -c SHA256SUMS)
```

脚本从源码构建 Release 应用和 Qwen 辅助进程，将框架、资源与许可文件打包并验证临时签名，输出 `.build/dist/` 下的 ZIP、DMG 和校验文件。它不会替换已安装的应用。模型和用户数据不随包分发。真实模型测试所需输入见 [LIVE_MESSAGES.md](LIVE_MESSAGES.md)。

## GitHub 发布

1. 同步 `version.txt`、Debug 和 Release 的 `MARKETING_VERSION`，递增 `CURRENT_PROJECT_VERSION`，并更新 `CHANGELOG.md`。
2. 将提交推到 `main`，检查 Actions 的回归与构建结果。手动运行 OpenMac Live 工作流可预先生成测试包，不发布。
3. 在验证过的提交上创建并推送与版本一致的 `vX.Y.Z` 标签。标签工作流校验版本，再打包并发布到本仓库。只有发布任务具有仓库写权限。已发布的版本请使用新标签修订，避免覆盖既有资产。
