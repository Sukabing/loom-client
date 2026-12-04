/// 客户端版本 —— 和 pubspec.yaml 的 version 保持一致。
///
/// 为什么不从 package_info_plus 读：那会多一个平台插件，
/// 而我们只需要在界面上显示一个字符串。构建时手动同步更省事。
///
/// 改版本时记得三处一起改：
///   1. 这个文件
///   2. pubspec.yaml 的 version: x.y.z+N（N 是 Android versionCode）
///   3. 服务端 main.go 的 AppVersion / Milestone
library;

const String appVersion = '1.4.1-fix1';
const String appMilestone = 'M8';

/// 一眼能看出版本的小字，用在登录页和「我的」卡片上
String get versionLabel => 'v$appVersion · $appMilestone';
