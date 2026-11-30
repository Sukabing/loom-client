/// 服务器状态页的数据映射。
///
/// 复用服务端已有的两条只读接口：
///
///   GET /api/server/status
///   → {"ok":true,"stale":false,"sampled_at":ms,"version":"0.9.0",
///      "uptime_seconds":123,"websocket_connections":2,"online_accounts":2,
///      "message_count":42,"message_content_bytes":...,"sqlite_bytes":...,
///      "attachment_bytes":...,"attachment_limit_bytes":...,
///      "cpu_percent_avg":...,"rss_bytes":...,"go_heap_bytes":...}
///
///   GET /api/server/notices?after_id=0
///   → {"ok":true,"notices":[{"id","kind","file_id","bytes","created_at"}],
///      "next_after_id":0,"has_more":false}
///
/// 两个接口都可能"字段缺席"：老版本没有 CPU / 在线人数，管理员字段只有
/// 管理员才看得到。缺席不是错误，界面统一显示「当前版本未提供」。
///
/// 纯 Dart，不碰网络与时区，时间从参数进来，因此可单测。
library;

/// 缺失字段的占位文案。集中一处，避免界面上出现「暂无 / 未知 / 未提供」三种说法。
const String kServerStatusMissing = '当前版本未提供';

/// 一条指标。`value == null` 表示服务端没给这个字段。
class ServerMetric {
  const ServerMetric(this.label, this.value);

  final String label;
  final String? value;

  bool get provided => value != null;
}

/// 一组指标（文件存储 / 消息存储 / CPU 内存 / 网络）。
class ServerMetricGroup {
  const ServerMetricGroup(this.title, this.metrics);

  final String title;
  final List<ServerMetric> metrics;
}

/// 一条存储通知。
class ServerNotice {
  const ServerNotice({
    required this.id,
    required this.kind,
    this.fileId = '',
    this.bytes = 0,
    this.createdAt = 0,
  });

  final int id;
  final String kind;
  final String fileId;
  final int bytes;
  final int createdAt;

  /// 服务端的 kind 是机器码，界面要说人话。不认识的 kind 原样显示，
  /// 别把新服务端的通知吞掉。
  String get title => switch (kind) {
        'cleanup_planned' => '计划清理旧附件',
        'cleanup_completed' => '附件清理完成',
        'attachment_evicted' => '附件已被清理',
        'attachment_pinned' => '附件已保留',
        'backup_completed' => '备份完成',
        '' => '存储通知',
        _ => kind,
      };

  String get detail {
    final parts = <String>[
      if (bytes > 0) formatBytes(bytes),
      if (fileId.isNotEmpty) '文件 ${_shortId(fileId)}',
      if (createdAt > 0) formatServerTime(DateTime.fromMillisecondsSinceEpoch(createdAt)),
    ];
    return parts.join(' · ');
  }

  factory ServerNotice.fromJson(Map<String, dynamic> json) => ServerNotice(
        id: _asInt(json['id']) ?? 0,
        kind: json['kind'] is String ? json['kind'] as String : '',
        fileId: json['file_id'] is String ? json['file_id'] as String : '',
        bytes: _asInt(json['bytes']) ?? 0,
        createdAt: _asInt(json['created_at']) ?? 0,
      );
}

/// 状态页的一份快照。
class ServerStatusSnapshot {
  const ServerStatusSnapshot({
    required this.sampledAt,
    required this.fetchedAt,
    required this.groups,
    this.version,
    this.uptimeSeconds,
    this.sampledAtProvided = true,
    this.notices = const [],
    this.noticesProvided = false,
    this.noticesStale = false,
    this.serverStale = false,
  });

  /// 服务端的采样时间（`sampled_at`）；缺失时退回客户端收到响应的时刻。
  final DateTime sampledAt;
  final bool sampledAtProvided;

  /// 客户端拿到这份数据的时刻，用来兜底和诊断。
  final DateTime fetchedAt;

  final String? version;
  final int? uptimeSeconds;
  final List<ServerMetricGroup> groups;

  final List<ServerNotice> notices;

  /// 服务端返回了 `notices` 字段（哪怕是空列表）。
  final bool noticesProvided;

  /// 本次状态刷新成功、但通知请求失败，列表沿用上一份。
  final bool noticesStale;

  /// 服务端自己在 `stale` 里声明这份快照是降级缓存（统计超时/失败）。
  final bool serverStale;

  /// 数据超过这个年龄就算过期。30 秒刷新一次，留三倍余量给网络抖动。
  static const Duration defaultMaxAge = Duration(seconds: 90);

  bool isStale(DateTime now, {Duration maxAge = defaultMaxAge}) =>
      serverStale || now.difference(sampledAt) > maxAge;

  ServerStatusSnapshot copyWithNotices(
    List<ServerNotice> notices, {
    required bool provided,
    bool stale = false,
  }) =>
      ServerStatusSnapshot(
        sampledAt: sampledAt,
        sampledAtProvided: sampledAtProvided,
        fetchedAt: fetchedAt,
        version: version,
        uptimeSeconds: uptimeSeconds,
        groups: groups,
        notices: notices,
        noticesProvided: provided,
        noticesStale: stale,
        serverStale: serverStale,
      );

  /// 把 `/api/server/status`（和可选的 notices 响应）映射成页面要的形状。
  factory ServerStatusSnapshot.fromStatus(
    Map<String, dynamic> status, {
    Map<String, dynamic>? noticesPayload,
    DateTime? fetchedAt,
  }) {
    final receivedAt = fetchedAt ?? DateTime.now();
    final sampledRaw = _asNum(status['sampled_at']);
    final sampledProvided = sampledRaw != null && sampledRaw > 0;
    final sampledAt = sampledProvided
        ? DateTime.fromMillisecondsSinceEpoch(_epochMs(sampledRaw))
        : receivedAt;

    final attachmentBytes = _asNum(status['attachment_bytes']);
    final attachmentLimit = _asNum(status['attachment_limit_bytes']);
    final usage = (attachmentBytes != null && attachmentLimit != null && attachmentLimit > 0)
        ? attachmentBytes / attachmentLimit * 100
        : null;

    final hostMemoryUsed = _asNum(status['host_memory_used_bytes']);
    final hostMemoryTotal = _asNum(status['host_memory_total_bytes']);

    final groups = <ServerMetricGroup>[
      ServerMetricGroup('文件存储', [
        ServerMetric('附件占用', formatBytesOrNull(attachmentBytes)),
        ServerMetric('附件上限', formatBytesOrNull(attachmentLimit)),
        ServerMetric('附件使用率', formatPercentOrNull(usage)),
      ]),
      ServerMetricGroup('消息存储', [
        ServerMetric('消息条数', formatCountOrNull(_asNum(status['message_count']))),
        ServerMetric('消息正文占用', formatBytesOrNull(_asNum(status['message_content_bytes']))),
        ServerMetric('数据库大小', formatBytesOrNull(_asNum(status['sqlite_bytes']))),
      ]),
      ServerMetricGroup('CPU / 内存', [
        // 进程与宿主机分开标：混在一行会让人以为 12% 是整台机器。
        ServerMetric(
          '进程 CPU',
          formatPercentOrNull(_firstNum(
            status,
            ['process_cpu_percent', 'cpu_percent_avg', 'cpu_percent'],
          )),
        ),
        ServerMetric('宿主机 CPU', formatPercentOrNull(_firstNum(status, ['host_cpu_percent']))),
        ServerMetric(
          '进程内存',
          formatBytesOrNull(_firstNum(
            status,
            ['rss_bytes', 'process_memory_bytes', 'process_rss_bytes', 'go_heap_bytes'],
          )),
        ),
        ServerMetric('宿主机内存', _hostMemory(hostMemoryUsed, hostMemoryTotal)),
      ]),
      // 这一组全是**服务端上报的聚合值**，和状态页顶部的「本机网络」不是一回事：
      // 本机长连接断了，这里照样可能有别的设备的连接。所以组名带「服务端」，
      // 不给"两个连接数是不是一回事"留歧义。
      ServerMetricGroup('服务端网络', [
        // 连接数 ≠ 在线人数：一人可能多台设备，反过来也可能一人零连接。
        ServerMetric(
          'WebSocket 连接数',
          formatCountOrNull(_firstNum(status, ['websocket_connections', 'connection_count'])),
        ),
        ServerMetric(
          '在线人数',
          formatCountOrNull(_firstNum(status, ['online_accounts', 'online_users', 'online_count'])),
        ),
      ]),
    ];

    // 管理员专属：服务端没返回就整组不出现，普通客户端看不到"半个空表"。
    final admin = <ServerMetric>[];
    final diskFree = _firstNum(status, ['disk_free_bytes', 'disk_available_bytes']);
    final diskTotal = _firstNum(status, ['disk_total_bytes']);
    if (diskFree != null) admin.add(ServerMetric('磁盘余量', formatBytes(diskFree)));
    if (diskTotal != null) admin.add(ServerMetric('磁盘总量', formatBytes(diskTotal)));
    final lastBackup = _firstNum(status, ['last_backup_at']);
    if (lastBackup != null && lastBackup > 0) {
      admin.add(ServerMetric(
        '最近备份',
        formatServerTime(DateTime.fromMillisecondsSinceEpoch(_epochMs(lastBackup))),
      ));
    }
    final ops = status['ops'] ?? status['admin'];
    if (ops is Map) {
      for (final entry in ops.entries) {
        final value = entry.value;
        if (value is num || value is String || value is bool) {
          admin.add(ServerMetric(entry.key.toString(), value.toString()));
        }
      }
    }
    if (admin.isNotEmpty) {
      groups.add(ServerMetricGroup('磁盘与运维（管理员）', admin));
    }

    final (notices, noticesProvided) = _parseNotices(noticesPayload);

    return ServerStatusSnapshot(
      sampledAt: sampledAt,
      sampledAtProvided: sampledProvided,
      fetchedAt: receivedAt,
      version: status['version'] is String ? status['version'] as String : null,
      uptimeSeconds: _asInt(status['uptime_seconds']),
      groups: groups,
      notices: notices,
      noticesProvided: noticesProvided,
      serverStale: status['stale'] == true,
    );
  }
}

// ─── 格式化（纯函数，测试直接打）────────────────────────────

/// `1536` → `1.5 KB`。null 原样返回 null（调用方据此显示占位）。
String? formatBytesOrNull(num? raw) {
  if (raw == null) return null;
  final value = raw.toDouble();
  if (value.isNaN || value.isInfinite || value < 0) return null;
  return formatBytes(value);
}

String formatBytes(num raw) {
  final value = raw.toDouble();
  if (value.isNaN || value.isInfinite || value < 0) return '';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var size = value;
  var unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit++;
  }
  // 字节不带小数；MB/GB 保留一位，但别显示 "1024.0 MB" 这种。
  final text = unit == 0
      ? size.toStringAsFixed(0)
      : (size >= 100 ? size.toStringAsFixed(0) : size.toStringAsFixed(1));
  return '$text ${units[unit]}';
}

String? formatPercentOrNull(num? raw) {
  if (raw == null) return null;
  final value = raw.toDouble();
  if (value.isNaN || value.isInfinite || value < 0) return null;
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)}%';
}

String? formatCountOrNull(num? raw) {
  if (raw == null) return null;
  final value = raw.toInt();
  if (value < 0) return null;
  return formatCount(value);
}

/// 千位分隔。消息条数上万之后不加分隔很难读。
String formatCount(int value) {
  final text = value.abs().toString();
  final buffer = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < text.length; i++) {
    if (i > 0 && (text.length - i) % 3 == 0) buffer.write(',');
    buffer.write(text[i]);
  }
  return buffer.toString();
}

/// `90061` → `1 天 1 小时`。不够一分钟就显示秒，别显示 "0 天 0 小时"。
String? formatUptime(int? seconds) {
  if (seconds == null || seconds < 0) return null;
  if (seconds < 60) return '$seconds 秒';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) {
    return hours > 0 ? '$days 天 $hours 小时' : '$days 天';
  }
  if (hours > 0) {
    return minutes > 0 ? '$hours 小时 $minutes 分' : '$hours 小时';
  }
  return '$minutes 分';
}

/// 本地时间 `MM-dd HH:mm:ss`。状态页的「采样时间」用它。
String formatServerTime(DateTime time) {
  String two(int n) => n.toString().padLeft(2, '0');
  final local = time.toLocal();
  return '${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

// ─── 内部工具 ──────────────────────────────────────────────

String? _hostMemory(num? used, num? total) {
  if (used != null && total != null) {
    return '${formatBytes(used)} / ${formatBytes(total)}';
  }
  if (used != null) return formatBytes(used);
  if (total != null) return '总量 ${formatBytes(total)}';
  return null;
}

(List<ServerNotice>, bool) _parseNotices(Map<String, dynamic>? payload) {
  if (payload == null) return (const <ServerNotice>[], false);
  final raw = payload['notices'];
  if (raw is! List) return (const <ServerNotice>[], false);
  final notices = <ServerNotice>[
    for (final item in raw)
      if (item is Map) ServerNotice.fromJson(item.cast<String, dynamic>()),
  ];
  return (notices, true);
}

num? _firstNum(Map<String, dynamic> json, List<String> keys) {
  for (final key in keys) {
    final value = _asNum(json[key]);
    if (value != null) return value;
  }
  return null;
}

num? _asNum(Object? raw) {
  if (raw is num) return raw;
  if (raw is String) return num.tryParse(raw);
  return null;
}

int? _asInt(Object? raw) {
  final value = _asNum(raw);
  return value?.toInt();
}

int _epochMs(num value) {
  final v = value.toInt();
  // 毫秒时间戳在 2001 年之后都 > 1e11；更小的按秒处理。
  return v < 100000000000 ? v * 1000 : v;
}

String _shortId(String id) => id.length <= 10 ? id : '${id.substring(0, 8)}…';
