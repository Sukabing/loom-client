# Loom Client 安装与使用

## 使用发布包安装

从 [GitHub Releases](https://github.com/Sukabing/loom-client/releases) 下载带安装脚本的版本。先把压缩包完整解压到一个单独的目录。

| 平台 | 安装和升级 | 卸载 |
| --- | --- | --- |
| Windows x64 | 双击 `install.cmd`，然后从开始菜单打开 Loom。 | 从开始菜单选择「Uninstall Loom」，或双击 `uninstall.cmd`。 |
| Linux x64 | 在解压目录运行 `bash install.sh`，然后从应用菜单打开 Loom。 | 运行 `bash ~/.local/opt/loom-client/uninstall.sh`。 |
| Android | 安装发布页上的 APK。覆盖安装需要使用同一签名证书。 | 从系统的应用设置卸载。 |

Windows 和 Linux 都安装到当前用户目录。Windows 使用 `%LOCALAPPDATA%\Programs\Loom Client`，Linux 使用 `~/.local/opt/loom-client`。升级时先完全退出 Loom（包括托盘），再运行新版安装脚本。已有便携版可以同时保留。卸载脚本清理程序和菜单入口，保留本机聊天数据和设置。

## 从源码构建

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
- 私聊标题下方的账号 ID 旁显示对方主页已公开的签名，最多 10 个可见字符。打开会话、从主页返回或应用回到前台时刷新。
- 输入框上方显示自己的状态。点击可手动编辑或清空，最多 10 个可见字符，按设备上的当前账号保存。
- 表情在断网时会显示为待发送，并在重新连接后自动补发。长时间无法发送时可检查聊天页的连接提示。若待发图片已被从本地表情库删除，消息会显示发送失败。

## 导出调试日志

在设置中选择「导出调试日志」。文件包含本次运行的连接事件、当前 Flutter 界面的可操作控件结构、位置、状态，以及触摸和无障碍操作记录。未加载的页面与系统弹窗不在采集范围。控件标签、输入框内容、聊天正文和访问密钥不会写入控件日志。

每份导出文件最多 10 MB。内存日志达到上限后整批清空、重新记录，重启客户端也会清空。已导出到磁盘的文件由用户自行管理。

## 编辑消息与搜索

- 在手机长按消息，或在桌面右击消息，打开操作菜单。选中的气泡会变深。撤回或复制时，输入栏保留现有草稿和键盘焦点。
- 对自己已发送且未撤回的文本选择「编辑消息」。保存后原消息会显示「已编辑」。引用关系及原发送时间保留。
- 点击聊天标题栏的搜索图标。「聊天记录」搜索当前会话的文本，「附件」搜索当前会话的图片和文件名或说明，留空可浏览全部附件。点击搜索结果可回到原消息。
- 编辑和搜索需要配套的 Loom Server 版本。安装新版客户端后，旧服务端仍可用于普通收发。

Windows 上重复启动 Loom 会询问打开已有窗口还是另开一个实例。已有窗口缩到托盘时也可以恢复。
