# Loom Client 安装与使用

## 构建与安装

在目标平台上安装 Flutter 和对应工具链。仓库的 Dart SDK 约束为 3.8 或以上且低于 4，原发布流程使用 Flutter 3.32.8。运行 `flutter doctor -v` 并处理目标平台报告的问题。Android 需要 Android SDK 和 JDK，Linux 需要 C++、CMake、Ninja、pkg-config 和 GTK 开发库，Windows 需要 Visual Studio 的 C++ 桌面开发工具。

从仓库的 `app/` 目录运行 `flutter pub get`。按目标选一条命令。

| 平台 | 构建 | 安装或启动 |
| --- | --- | --- |
| Android | `flutter build apk --release` | 在手机安装 `build/app/outputs/flutter-apk/app-release.apk`，也可用 `adb install` 安装。 |
| Linux x64 | `flutter build linux --release` | 保留 `build/linux/x64/release/bundle/` 整个目录，运行其中的 `loom`。 |
| Windows x64 | `flutter build windows --release` | 保留 `build/windows/x64/runner/Release/` 整个目录，运行其中的 `loom.exe`。 |

开发时可在 `app/` 运行 `flutter run`。Android 本地构建默认用调试签名。如需正式分发，通过构建环境提供 `LOOM_ANDROID_KEYSTORE`、`LOOM_ANDROID_STORE_PASSWORD`、`LOOM_ANDROID_KEY_ALIAS` 和 `LOOM_ANDROID_KEY_PASSWORD`。覆盖安装需要沿用同一签名证书。

## 登录和聊天

1. 打开登录页的「服务器地址」，填写管理员提供的 HTTPS 地址。若服务器与客户端在同一台机器上调试，可填写 `http://127.0.0.1:18080`。在手机上填回环地址会连接手机自己。
2. 用管理员发的独立访问密钥登录。已完成密码设置的账号可以切换为「账号 ID + 密码」。一把访问密钥对应一个登录位置，同时测试两台设备时要用两把密钥。
3. 在「设置 → 账号 ID」设置或确认自己的账号 ID。在「好友」页点「加好友」，填对方账号 ID，等对方接受申请后打开私聊发消息。
4. 打开会话后，可通过聊天栏发送文字或附件。测试时请双方各发一条消息，确认即时收到，再重新打开会话检查历史记录。

登录失败时，先从相同网络访问服务器的 `/health`，再检查地址协议和端口。若提示密钥被收回或登录被接管，请管理员检查账号和设备状态。[服务端快速入门](https://github.com/Sukabing/loom-server/blob/main/docs/quickstart.md)

## 表情包与聊天状态

- 从聊天输入栏打开表情面板，选择「管理表情包」进入管理页。可导入自己的图片或在「浏览在线表情包」中选包下载。下载的表情会加入当前账号的本地库，可收藏或发送。
- 点击聊天输入栏上方自己的账号 ID 可编辑或清空状态，最多显示 10 个可见字符。状态默认保存在设备上的当前账号。在编辑框选择「连接 Longing」，输入支持 `/dsh-longing/api/life` 的 DSH Web 地址和 Longing 面板令牌。连接后，编辑和清空会读写该实例的手动任务。令牌随本次登录保存在内存中，远程地址使用 HTTPS。
