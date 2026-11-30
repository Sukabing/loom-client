import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 设备身份 —— 分成两层，别混。
///
/// **指纹（fingerprint）**：这把它锁在哪台设备上。
///   Android 用 Settings.Secure.ANDROID_ID（卸载重装不变，恢复出厂才变）。
///   其他平台退化为本地持久化的随机 UUID（卸载会丢，届时要管理员解绑）。
///   服务端只按指纹判断"是不是同一台设备"。
///
/// **设备类别（deviceClass）**：决定它占哪个登录格子。
///   phone / tablet / linux / windows / macos / web —— 每类只容一个在线登录，
///   所以手机+平板+桌面端可以同时跑，两台手机不行。
///
/// **设备 ID（deviceId）**：服务端分配并下发的一次性标识，只用于 token 绑定。
///   客户端只负责保存和回传，不参与"是否同一台设备"的判断。
///
/// 为什么这么分：本地随机 UUID 卸载就没了，拿它当设备身份会导致重装即锁死。
/// 硬件指纹不会。而服务端下发的 ID 可以随重装重新分配，反而更自由。
class DeviceIdentity {
  final String fingerprint;
  final String deviceId;
  final String name;
  final String platform;

  /// 登录位置类别。见类头注释。
  final String deviceClass;

  const DeviceIdentity({
    required this.fingerprint,
    required this.deviceId,
    required this.name,
    required this.platform,
    this.deviceClass = 'unknown',
  });

  /// 给人看的类别名
  String get classLabel => deviceClassLabel(deviceClass);

  String get shortFingerprint =>
      fingerprint.length > 10 ? fingerprint.substring(fingerprint.length - 10) : fingerprint;

  DeviceIdentity copyWith({String? deviceId, String? name}) => DeviceIdentity(
        fingerprint: fingerprint,
        deviceId: deviceId ?? this.deviceId,
        name: name ?? this.name,
        platform: platform,
        deviceClass: deviceClass,
      );

  static const _channel = MethodChannel('loom/device');

  static Future<DeviceIdentity> load() async {
    final prefs = await SharedPreferences.getInstance();

    final fp = await _resolveFingerprint(prefs);
    final deviceId = prefs.getString('device_id') ?? '';
    var name = prefs.getString('device_name');
    if (name == null || name.isEmpty) {
      name = _guessName();
      await prefs.setString('device_name', name);
    }

    return DeviceIdentity(
      fingerprint: fp,
      deviceId: deviceId,
      name: name,
      platform: _platformCode(),
      deviceClass: await _resolveClass(prefs),
    );
  }

  /// 服务端登录返回的 device_id 要立刻落盘，下次带着它走。
  static Future<void> saveDeviceId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('device_id', id);
  }

  static Future<void> rename(String name) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('device_name', name);
  }

  static Future<String> _resolveFingerprint(SharedPreferences prefs) async {
    final cached = prefs.getString('device_fp');
    if (cached != null && cached.isNotEmpty) return cached;

    String fp = '';
    if (Platform.isAndroid) {
      try {
        final hw = await _channel.invokeMethod<String>('hardwareFingerprint');
        if (hw != null && hw.isNotEmpty) fp = hw;
      } catch (_) {
        // 通道不可用（比如跑在测试环境）就退化
      }
    }
    if (fp.isEmpty) {
      // 非 Android 或拿不到硬件标识：用本地持久 UUID
      fp = 'uuid:${const Uuid().v4()}';
    }

    await prefs.setString('device_fp', fp);
    return fp;
  }

  /// 手机 / 平板按最短边判断（Android 和 iOS 都是这套阈值：
  /// 600dp 以上算平板）。桌面端直接按系统分，各自一格。
  ///
  /// 结果缓存起来：手机不会变成平板，而桌面端窗口尺寸是会变的，
  /// 每次登录都重算会把类别算飘。
  static Future<String> _resolveClass(SharedPreferences prefs) async {
    final cached = prefs.getString('device_class');
    if (cached != null && cached.isNotEmpty) return cached;

    String cls;
    if (Platform.isAndroid || Platform.isIOS) {
      double shortestDp = 0;
      try {
        final view = WidgetsBinding.instance.platformDispatcher.views.first;
        shortestDp = view.physicalSize.shortestSide / view.devicePixelRatio;
      } catch (_) {
        // 测试环境 / 无视图时拿不到尺寸
      }
      // 拿不到尺寸就按手机算 —— 手机是最常见也最严的那个格子
      cls = shortestDp >= 600 ? 'tablet' : 'phone';
    } else {
      cls = _platformCode();
      if (cls == 'unknown') cls = 'unknown';
    }
    await prefs.setString('device_class', cls);
    return cls;
  }

  static String deviceClassLabel(String cls) {
    switch (cls) {
      case 'phone':
        return '手机';
      case 'tablet':
        return '平板';
      case 'linux':
        return 'Linux';
      case 'windows':
        return 'Windows';
      case 'macos':
        return 'Mac';
      case 'web':
        return '网页';
    }
    return '未知';
  }

  /// 每个类别的名额只有一格，界面上要说清楚。
  static const String classRule = '手机 / 平板 / Windows / Linux / Mac 各占一格，同类第二台会接管第一台';

  static String _platformCode() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  static String _guessName() {
    if (Platform.isAndroid) return 'Android 设备';
    if (Platform.isIOS) return 'iPhone';
    if (Platform.isMacOS) return 'Mac';
    if (Platform.isWindows) return 'Windows PC';
    if (Platform.isLinux) return 'Linux 桌面';
    return '未知设备';
  }
}
