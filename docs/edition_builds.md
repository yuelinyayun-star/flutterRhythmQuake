# Edition builds

## 首次构建

使用 Flutter 3.47.7（Dart 3.13.5），原生端还需要 Rust 和 Cargo。
Windows 建议选择较短的英文目录，开启开发者模式以支持插件符号链接。
首次构建需要联网下载依赖。在仓库根目录执行以下命令。

```powershell
flutter --version
flutter doctor -v
flutter pub get --enforce-lockfile
```

Windows x64 需要 Visual Studio 的「使用 C++ 的桌面开发」工作负载和
Rust MSVC 工具链。仅生成应用时运行以下命令，制作安装包还需要 Inno Setup 6。

```powershell
.\build_windows.ps1 -Release -Edition personal -SkipProcessCleanup
```

Android 需要配置 Android SDK、NDK 和 JDK。生成三个架构的 APK 时执行以下命令。

```powershell
rustup target add armv7-linux-androideabi aarch64-linux-android x86_64-linux-android
.\build_android_split_edition.ps1 -Edition personal
```

Web 公开版可在仓库根目录执行 `flutter build web --release --dart-define=RQ_EDITION=public`。

## Editions

The codebase produces two editions from the same version and commit. The
compile-time `RQ_EDITION` value is `personal` by default. Use the explicit
`public` value for a public release.

| Edition | P-Alert stations and source estimate | GlobalQuake EEW | ICL EEW (Jian and China EEW) |
| --- | --- | --- | --- |
| `personal` | Available under existing settings | Available under existing settings | Available under existing settings |
| `public` | Disabled and hidden | Disabled and hidden | Disabled and hidden |

Windows installers:

```powershell
.\package_windows.ps1 -Edition public
.\package_windows.ps1 -Edition personal
```

Android APKs:

```powershell
.\build_android_edition.ps1 -Edition public
.\build_android_edition.ps1 -Edition personal
```

Linux x64 bundles (run with the Linux Flutter SDK):

```bash
flutter pub get
bash build_linux_edition.sh public
bash build_linux_edition.sh personal
```

The manual `Flutter Linux build` GitHub Actions workflow builds with Flutter
3.47.7 on Ubuntu 22.04 and saves the complete bundle as a `.tar.gz` archive with
a SHA-256 checksum. It does not publish a GitHub Release automatically.
Extract the entire archive, including `lib` and `data`, before running the
`flutterrhythmquake` executable. Runtime validation requires a Linux graphical
session; WSL 2 with WSLg can be used for local smoke tests. Compilation alone
does not validate text-to-speech, authentication, notifications, or OBS capture.
See [Linux runtime](linux_runtime.md) for dependencies, launch instructions,
and the current WSL validation limits.

The edition is part of the output filename. The two Windows builds currently
share one installer app ID, and the two Android builds share one application ID.
They replace each other when installed; they cannot coexist on one device.
The public edition is a feature-limited client build, not a way to keep private
code or credentials secret from someone inspecting the binary.
