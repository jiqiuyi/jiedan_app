import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../api_client.dart';
import '../constants.dart';
import '../database.dart';
import 'error_reporter.dart';

/// App 端用户行为埋点上报：停留时长 + 功能使用事件。
///
/// 接口契约（后端已上线）：
/// - POST /api/track/user-stay   参数 { token, platform, durationMs }
/// - POST /api/track/user-event  参数 { token, platform, feature }
///
/// 设计说明（对齐网页版 console.js 埋点机制）：
/// - 停留时长：前后台切换兜底 + 10s 节流增量上报，仅已登录时发送，
///   失败静默丢弃（时长增量带实时性，丢几秒可接受，不阻塞业务）；
/// - 功能事件：feature 必须命中后端白名单 17 项语义，失败进本地重试队列
///   （复用 PayNoticeReporter 的 token 判登录态 + 持久化重试队列模式），
///   启动 / 登录成功后补发，不丢数据。
class TrackReporter {
  TrackReporter._();
  static final TrackReporter instance = TrackReporter._();

  /// App 端固定平台标识
  static const String platform = 'app';

  /// 后端 feature 白名单（17 项）：不命中直接丢弃，绝不新增非法值
  static const Set<String> featureWhitelist = {
    'dashboard', 'customers', 'quotes', 'projects', 'income', 'reconcile',
    'ledger', 'wallet', 'invite', 'pro', 'reports', 'settings', 'search',
    'export', 'theme', 'feedback', 'announce',
  };

  static const String _retryKey = 'track_event_retry';
  static const int _retryLimit = 200;

  /// 停留增量上报节流间隔（10 秒）
  static const Duration _stayInterval = Duration(seconds: 10);

  Timer? _stayTimer;
  DateTime? _stayStart; // 前台停留计时起点（null = 不在前台停留中）
  bool _tracking = false; // 已登录且处于前台会话中

  bool get _loggedIn => ApiClient.instance.token != null;

  /// 登录 / 注册成功后调用：开启停留计时，并补发失败事件队列。
  void onLoggedIn() {
    _tracking = true;
    _stayStart = DateTime.now();
    _ensureTimer();
    unawaited(retryPending());
  }

  /// 登出 / 清会话时调用：停止停留计时与定时器。
  void onLoggedOut() {
    _tracking = false;
    _stayTimer?.cancel();
    _stayTimer = null;
    _stayStart = null;
  }

  /// 回到前台：恢复停留计时（仅已登录时生效）。
  void onAppResumed() {
    if (!_loggedIn) return;
    _tracking = true;
    _stayStart ??= DateTime.now();
    _ensureTimer();
  }

  /// 退到后台：立即上报增量并暂停计时。
  void onAppPaused() {
    _flushStay();
    _stayTimer?.cancel();
    _stayTimer = null;
    _stayStart = null;
    _tracking = false;
  }

  void _ensureTimer() {
    if (_stayTimer != null) return;
    _stayTimer = Timer.periodic(_stayInterval, (_) => _flushStay());
  }

  /// 计算并上报自上次以来的停留增量（10s 节流 + 生命周期兜底）。
  void _flushStay() {
    final start = _stayStart;
    if (!_tracking || start == null) return;
    final now = DateTime.now();
    final ms = now.difference(start).inMilliseconds;
    if (ms < 1000) return; // 小于 1s 不上报，避免碎片数据
    _stayStart = now;
    unawaited(reportStay(ms));
  }

  /// 上报停留时长增量。未登录不发送；失败静默丢弃（不重试）。
  Future<void> reportStay(int durationMs) async {
    final t = ApiClient.instance.token;
    if (t == null) return;
    try {
      await http
          .post(
            Uri.parse('${AppConfig.apiBaseUrl}/api/track/user-stay'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'token': t,
              'platform': platform,
              'durationMs': durationMs,
            }),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      // 静默：埋点失败不影响业务，也不进重试队列（实时增量语义）
    }
  }

  /// 上报功能使用事件。feature 不在白名单时丢弃；失败进本地重试队列。
  Future<void> reportFeature(String feature) async {
    if (!featureWhitelist.contains(feature)) return;
    if (await _postFeature(feature)) return;
    await _pushRetry(feature);
  }

  /// 实际发送事件请求，返回是否成功。
  Future<bool> _postFeature(String feature) async {
    final t = ApiClient.instance.token;
    if (t == null) return false;
    try {
      await http
          .post(
            Uri.parse('${AppConfig.apiBaseUrl}/api/track/user-event'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'token': t,
              'platform': platform,
              'feature': feature,
            }),
          )
          .timeout(const Duration(seconds: 10));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 补发失败队列中的事件（启动 / 登录后调用，静默容错）。
  /// 本地 DB 偶发异常（三星等机型 SQLite）一律降级留日志，不冒泡。
  Future<void> retryPending() async {
    try {
      if (!_loggedIn) return;
      final raw = await AppDb.instance.getSetting(_retryKey);
      if (raw == null || raw.isEmpty) return;
      final List<dynamic> list;
      try {
        list = jsonDecode(raw) as List<dynamic>;
      } catch (_) {
        await AppDb.instance.setSetting(_retryKey, '');
        return;
      }
      final rest = <String>[];
      for (final r in list) {
        if (r is! String || !featureWhitelist.contains(r)) continue;
        if (await _postFeature(r)) continue;
        rest.add(r);
      }
      await AppDb.instance.setSetting(_retryKey, jsonEncode(rest));
    } catch (e, st) {
      ErrorReporter.instance.logError('track_retry_pending', e, st);
    }
  }

  Future<void> _pushRetry(String feature) async {
    try {
      final raw = await AppDb.instance.getSetting(_retryKey);
      List<dynamic> list = [];
      if (raw != null && raw.isNotEmpty) {
        try {
          list = jsonDecode(raw) as List<dynamic>;
        } catch (_) {
          list = [];
        }
      }
      if (list.contains(feature)) return; // 防重复入队
      list.add(feature);
      if (list.length > _retryLimit) list.removeAt(0);
      await AppDb.instance.setSetting(_retryKey, jsonEncode(list));
    } catch (e, st) {
      // 重试队列本地写入失败仅留日志（本次记录放弃，不冒泡）。
      ErrorReporter.instance.logError('track_push_retry', e, st);
    }
  }
}
