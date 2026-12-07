# AGENTS.md

## 构建规则

### `vocechat-client` 代码更新后自动分架构编译客户端

- **触发条件**：每次修改 `vocechat-client` 仓库内的源码、资源或平台配置（如 `lib/`、`assets/`、`android/`、`pubspec.yaml` 等，纯文档修改除外）完成后，**必须自动执行分架构编译**。
- **编译命令**（在 `vocechat-client` 根目录执行）：
  ```bash
  flutter pub get
  flutter build apk --release --split-per-abi
  ```
- **预期产物**：位于 `build/app/outputs/flutter-apk/` 下的分架构安装包：
  - `app-armeabi-v7a-release.apk`
  - `app-arm64-v8a-release.apk`
  - `app-x86_64-release.apk`
- **汇报要求**：
  - 编译成功后，在回复中列出生成的分架构 APK 文件路径。
  - 若因 Flutter/Dart SDK 版本约束（见 `pubspec.yaml`）、缺少 `android/key.properties` 签名配置或环境依赖导致编译失败，必须如实说明失败原因与错误摘要，不得跳过或伪报成功。
