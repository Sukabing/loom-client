import 'package:flutter_test/flutter_test.dart';

import 'package:loom/data/api.dart';
import 'package:loom/data/server_status.dart';
import 'package:loom/state/server_status_controller.dart';

/// 状态页的字段映射、占位与过期判定。
///
/// 服务端（storage.go）只保证一部分字段；CPU / 在线人数 / 磁盘余量要看版本和
/// 身份。所以这里重点测「字段少了一半时会发生什么」，而不是表单填满时多好看。
void main() {
  final sampledAt = DateTime(2026, 11, 20, 12, 0, 0);
  final sampledMs = sampledAt.millisecondsSinceEpoch;

  Map<String, dynamic> fullStatus() => {
        'ok': true,
        'stale': false,
        'sampled_at': sampledMs,
        'version': '0.9.0',
        'uptime_seconds': 90061,
        'websocket_connections': 2,
        'online_accounts': 3,
        'message_count': 1234,
        'message_content_bytes': 2048,
        'sqlite_bytes': 4096,
        'attachment_bytes': 1536,
        'attachment_limit_bytes': 2048,
        'rss_bytes': 1048576,
        'cpu_percent_avg': 1.25,
        'host_cpu_percent': 12.5,
        'host_memory_used_bytes': 1073741824,
        'host_memory_total_bytes': 8589934592,
      };

  group('状态页字段映射', () {
    test('完整响应：四组指标、单位、在线人数和连接数分开', () {
      final snapshot = ServerStatusSnapshot.fromStatus(fullStatus(), fetchedAt: sampledAt);

      expect(snapshot.version, '0.9.0');
      expect(snapshot.uptimeSeconds, 90061);
      expect(snapshot.sampledAt, sampledAt);
      expect(snapshot.sampledAtProvided, isTrue);
      expect(snapshot.groups.map((g) => g.title), [
        '文件存储',
        '消息存储',
        'CPU / 内存',
        // 服务端上报的聚合值：组名带「服务端」，和状态页顶部的「本机网络」分开。
        '服务端网络',
      ]);

      String? valueOf(String group, String label) {
        final metrics = snapshot.groups.firstWhere((g) => g.title == group).metrics;
        return metrics.firstWhere((m) => m.label == label).value;
      }

      expect(valueOf('文件存储', '附件占用'), '1.5 KB');
      expect(valueOf('文件存储', '附件上限'), '2.0 KB');
      expect(valueOf('文件存储', '附件使用率'), '75.0%');
      expect(valueOf('消息存储', '消息条数'), '1,234');
      expect(valueOf('消息存储', '数据库大小'), '4.0 KB');
      expect(valueOf('CPU / 内存', '进程 CPU'), '1.3%');
      expect(valueOf('CPU / 内存', '宿主机 CPU'), '12.5%');
      expect(valueOf('CPU / 内存', '进程内存'), '1.0 MB');
      expect(valueOf('CPU / 内存', '宿主机内存'), '1.0 GB / 8.0 GB');
      expect(valueOf('服务端网络', 'WebSocket 连接数'), '2');
      expect(valueOf('服务端网络', '在线人数'), '3');
    });

    test('只有老服务端那部分字段：缺的显示占位，不伪造数字', () {
      final snapshot = ServerStatusSnapshot.fromStatus(
        {
          'ok': true,
          'sampled_at': sampledMs,
          'version': '0.8.0',
          'message_count': 42,
          'attachment_bytes': 0,
          'attachment_limit_bytes': 1024,
          'go_heap_bytes': 0,
        },
        fetchedAt: sampledAt,
      );

      final labels = {
        for (final group in snapshot.groups)
          for (final metric in group.metrics) metric.label: metric,
      };
      expect(labels['附件占用']?.value, '0 B', reason: '0 是有效值，不是缺失');
      expect(labels['消息条数']?.value, '42');
      expect(labels['消息正文占用']?.provided, isFalse);
      expect(labels['附件使用率']?.provided, isTrue);
      expect(labels['进程 CPU']?.provided, isFalse);
      expect(labels['宿主机 CPU']?.provided, isFalse);
      expect(labels['宿主机内存']?.provided, isFalse);
      expect(labels['WebSocket 连接数']?.provided, isFalse);
      expect(labels['在线人数']?.provided, isFalse);
    });

    test('sampled_at 缺失或为 null 时退回客户端时间，并标记不是服务端给的', () {
      final snapshot = ServerStatusSnapshot.fromStatus(
        {'ok': true, 'sampled_at': null},
        fetchedAt: sampledAt,
      );
      expect(snapshot.sampledAtProvided, isFalse);
      expect(snapshot.sampledAt, sampledAt);
    });

    test('管理员字段：没返回就不出现，返回了才出现', () {
      final normal = ServerStatusSnapshot.fromStatus(fullStatus(), fetchedAt: sampledAt);
      expect(normal.groups.any((g) => g.title.contains('管理员')), isFalse);

      final admin = ServerStatusSnapshot.fromStatus(
        {
          ...fullStatus(),
          'disk_free_bytes': 1073741824,
          'disk_total_bytes': 8589934592,
          'last_backup_at': sampledMs,
          'ops': {'备份': '正常'},
        },
        fetchedAt: sampledAt,
      );
      final group = admin.groups.firstWhere((g) => g.title.contains('管理员'));
      expect(group.metrics.map((m) => m.label),
          containsAll(['磁盘余量', '磁盘总量', '最近备份', '备份']));
    });

    test('服务端自报 stale=true：即使时间很新也标过期', () {
      final snapshot = ServerStatusSnapshot.fromStatus(
        {...fullStatus(), 'stale': true},
        fetchedAt: sampledAt,
      );
      expect(snapshot.serverStale, isTrue);
      expect(snapshot.isStale(sampledAt), isTrue);
    });

    test('宿主机指标与 cgroup 指标：有的才显示，没有就占位', () {
      final snapshot = ServerStatusSnapshot.fromStatus(
        {
          ...fullStatus(),
          'cgroup_memory_bytes': 2097152,
          'cgroup_memory_limit_bytes': 4294967296,
        },
        fetchedAt: sampledAt,
      );
      final metrics = {
        for (final group in snapshot.groups)
          for (final metric in group.metrics) metric.label: metric.value,
      };
      // 进程内存仍以 RSS 为准，不被 cgroup 数字顶掉。
      expect(metrics['进程内存'], '1.0 MB');
      expect(metrics['宿主机内存'], '1.0 GB / 8.0 GB');
    });

    test('通知：正常解析；字段缺失/接口失败时标为未提供', () {
      final withNotices = ServerStatusSnapshot.fromStatus(
        fullStatus(),
        noticesPayload: {
          'ok': true,
          'notices': [
            {'id': 1, 'kind': 'cleanup_planned', 'bytes': 1536, 'created_at': sampledMs},
            {'id': 2, 'kind': 'attachment_evicted', 'file_id': 'f_abcdefghijkl', 'bytes': 2048},
          ],
        },
        fetchedAt: sampledAt,
      );
      expect(withNotices.noticesProvided, isTrue);
      expect(withNotices.notices.length, 2);
      expect(withNotices.notices.first.title, '计划清理旧附件');
      expect(withNotices.notices.first.detail, contains('1.5 KB'));
      expect(withNotices.notices.last.title, '附件已被清理');

      final noNotices = ServerStatusSnapshot.fromStatus(fullStatus(), fetchedAt: sampledAt);
      expect(noNotices.noticesProvided, isFalse);
      expect(noNotices.notices, isEmpty);

      final noField = ServerStatusSnapshot.fromStatus(
        fullStatus(),
        noticesPayload: {'ok': true},
        fetchedAt: sampledAt,
      );
      expect(noField.noticesProvided, isFalse);
    });
  });

  group('过期标记', () {
    test('60 秒内新鲜，超过 90 秒过期，边界不算过期', () {
      final snapshot = ServerStatusSnapshot.fromStatus(fullStatus(), fetchedAt: sampledAt);
      expect(snapshot.isStale(sampledAt.add(const Duration(seconds: 60))), isFalse);
      expect(snapshot.isStale(sampledAt.add(const Duration(seconds: 90))), isFalse);
      expect(snapshot.isStale(sampledAt.add(const Duration(seconds: 91))), isTrue);
    });
  });

  group('格式化', () {
    test('容量单位', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(1023), '1023 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(1024 * 1024), '1.0 MB');
      expect(formatBytesOrNull(null), isNull);
      expect(formatBytesOrNull(-1), isNull);
    });

    test('百分比与千位分隔', () {
      expect(formatPercentOrNull(1.25), '1.3%');
      expect(formatPercentOrNull(100), '100%');
      expect(formatPercentOrNull(null), isNull);
      expect(formatCount(0), '0');
      expect(formatCount(1234), '1,234');
      expect(formatCount(1234567), '1,234,567');
    });

    test('运行时长', () {
      expect(formatUptime(30), '30 秒');
      expect(formatUptime(90), '1 分');
      expect(formatUptime(3661), '1 小时 1 分');
      expect(formatUptime(90061), '1 天 1 小时');
      expect(formatUptime(null), isNull);
    });
  });

  group('ServerStatusController', () {
    test('请求失败保留上一份数据，并标已过期', () async {
      var now = sampledAt;
      var fail = false;
      final controller = ServerStatusController(
        now: () => now,
        fetchStatus: () async => fail
            ? ApiResult.failure('状态暂不可用', 503, ApiErrorKind.business)
            : ApiResult.success(fullStatus()),
        fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
      );

      await controller.refresh();
      expect(controller.snapshot, isNotNull);
      expect(controller.failed, isFalse);
      expect(controller.stale, isFalse);

      fail = true;
      await controller.refresh();
      expect(controller.failed, isTrue);
      expect(controller.error, '状态暂不可用');
      expect(controller.snapshot, isNotNull, reason: '失败不能把页面清空');
      expect(controller.snapshot!.version, '0.9.0');
      expect(controller.stale, isTrue);
      controller.dispose();
    });

    test('数据超过 90 秒没刷新也算过期', () async {
      var now = sampledAt;
      final controller = ServerStatusController(
        now: () => now,
        fetchStatus: () async => ApiResult.success(fullStatus()),
        fetchNotices: () async => ApiResult.success({'notices': <dynamic>[]}),
      );
      await controller.refresh();
      expect(controller.stale, isFalse);
      now = sampledAt.add(const Duration(seconds: 91));
      expect(controller.stale, isTrue);
      controller.dispose();
    });

    test('通知请求失败：状态照常更新，通知沿用上一份并标 stale', () async {
      var noticesFail = false;
      final controller = ServerStatusController(
        now: () => sampledAt,
        fetchStatus: () async => ApiResult.success(fullStatus()),
        fetchNotices: () async => noticesFail
            ? ApiResult.failure('通知暂不可用', 503, ApiErrorKind.business)
            : ApiResult.success({
                'notices': [
                  {
                    'id': 1,
                    'kind': 'cleanup_planned',
                    'bytes': 1536,
                    'created_at': sampledMs,
                  }
                ],
              }),
      );

      await controller.refresh();
      expect(controller.snapshot!.notices, hasLength(1));
      expect(controller.snapshot!.noticesStale, isFalse);

      noticesFail = true;
      await controller.refresh();
      expect(controller.failed, isFalse, reason: '通知失败不该把整页标成失败');
      expect(controller.snapshot!.notices, hasLength(1));
      expect(controller.snapshot!.noticesStale, isTrue);
      controller.dispose();
    });
  });
}
