import 'dart:convert';
import '../l10n/l10n.dart';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants.dart';
import 'app_updater.dart';

/// 远端版本清单字段
class UpdateInfo {
  final String version; // 版本名，如 1.35.0
  final int build; // 构建号
  final List<String> changelog; // 更新内容
  final String url; // 安装包地址
  final bool force; // 是否强制更新

  UpdateInfo({
    required this.version,
    required this.build,
    required this.changelog,
    required this.url,
    required this.force,
  });

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    final rawLog = json['changelog'];
    final version = (json['version'] ?? '').toString();
    final all = rawLog is List
        ? rawLog.map((e) => e.toString()).toList()
        : const <String>[];
    return UpdateInfo(
      version: version,
      build: (json['build'] as num?)?.toInt() ?? 0,
      changelog: _onlyCurrentVersion(all, version),
      url: (json['url'] ?? '').toString(),
      force: json['force'] == true,
    );
  }

  /// 形如「本次更新（v1.49.8）：……」里的版本号，用于定位条目属于哪一版。
  static final RegExp _verTag = RegExp(r'[vV](\d+\.\d+\.\d+)');

  /// 条目开头的「本次更新（vX.Y.Z）：」前缀。弹窗标题已显示「发现新版本 X.Y.Z」，
  /// 正文再带一遍版本号属于重复，展示前统一剥掉。
  static final RegExp _prefixTag =
      RegExp(r'^本次更新[（(][vV]\d+\.\d+\.\d+[）)][：:]\s*');

  /// 兜底：把「1）xx；2）yy」这类序号统一成「1、xx」，只在序号位置生效，
  /// 不误伤正文里的普通括号数字。
  static final RegExp _inlineIndex = RegExp(r'(^|；)\s*(\d)[）)]');

  static String _stripPrefix(String raw) {
    var s = raw.trim();
    s = s.replaceFirst(_prefixTag, '');
    s = s.replaceAllMapped(_inlineIndex, (m) => '${m.group(1)}${m.group(2)}、');
    return s;
  }

  /// 更新公告只显示「本次要更新到的那一版」的内容：
  /// - 条目带版本号且等于远端 version → 只保留这些；
  /// - 条目带了版本号但都不是当前版本（清单混入历史）→ 一条都不显示，避免误导；
  /// - 条目都没有版本号（现行格式，清单只放当前版）→ 全部展示，每条独占一行。
  static List<String> _onlyCurrentVersion(List<String> all, String version) {
    if (all.isEmpty) return const <String>[];
    final cleaned = all.map(_stripPrefix).where((e) => e.isNotEmpty).toList();
    if (cleaned.isEmpty) return const <String>[];
    final tagged = <String>[];
    var hasAnyTag = false;
    for (final item in all) {
      final m = _verTag.firstMatch(item);
      if (m == null) continue;
      hasAnyTag = true;
      if (m.group(1) == version) {
        final c = _stripPrefix(item);
        if (c.isNotEmpty) tagged.add(c);
      }
    }
    if (tagged.isNotEmpty) return tagged;
    if (hasAnyTag && version.isNotEmpty) return const <String>[];
    return cleaned;
  }
}

/// 版本更新检查：启动时静默检查一次（非强制、可忽略）；设置页可手动检查。
class UpdateService {
  UpdateService._();
  static final UpdateService instance = UpdateService._();

  // 用户选择“以后再说”的版本号，同一版本不再自动弹出
  static const String _skipKey = 'update_skip_version';
  // 最近一次自动检查时间，避免短时间重复请求
  static const String _lastCheckKey = 'update_last_check_at';
  static const Duration _autoInterval = Duration(hours: 4);

  /// 拉取远端清单并与本地版本比较；无新版 / 请求失败均返回 null。
  Future<UpdateInfo?> _fetchLatest({bool ignoreInterval = false}) async {
    final prefs = await SharedPreferences.getInstance();
    if (!ignoreInterval) {
      final last = prefs.getInt(_lastCheckKey) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - last < _autoInterval.inMilliseconds) return null;
    }

    try {
      final resp = await http
          .get(Uri.parse(AppConfig.updateManifestUrl))
          .timeout(Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      // 仅在成功拿到清单后才记录检查时间：请求失败不更新，下次启动可自动重试，
      // 避免一次断网把自动检查「锁」在间隔期内不再尝试。
      await prefs.setInt(
          _lastCheckKey, DateTime.now().millisecondsSinceEpoch);
      final info = UpdateInfo.fromJson(
          jsonDecode(resp.body) as Map<String, dynamic>);
      if (info.version.isEmpty || info.url.isEmpty) return null;

      final local = await PackageInfo.fromPlatform();
      final localBuild = int.tryParse(local.buildNumber) ?? 0;
      return _isNewer(info, local.version, localBuild) ? info : null;
    } catch (_) {
      // 断网 / 超时 / 解析失败：检查更新不应影响正常使用
      return null;
    }
  }

  /// 启动后自动检查：发现新版且未被跳过则弹窗（非强制，可关闭）。
  Future<void> checkAuto(BuildContext context) async {
    final info = await _fetchLatest();
    if (info == null || !context.mounted) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_skipKey) == info.version) return;
    if (!context.mounted) return;
    _showDialog(context, info);
  }

  /// 手动检查：带 loading，并明确反馈“已是最新版本”。
  Future<void> checkManual(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => Center(
        child: Card(
          child: Padding(
            padding: EdgeInsets.all(20),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5)),
                SizedBox(width: 14),
                Text(L10n.instance.t('update_checking')),
              ],
            ),
          ),
        ),
      ),
    );
    final info = await _fetchLatest(ignoreInterval: true);
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // 关闭 loading

    if (info == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(L10n.instance.t('update_latest'))),
      );
      return;
    }
    if (!context.mounted) return;
    _showDialog(context, info);
  }

  void _showDialog(BuildContext context, UpdateInfo info) {
    // 用户是否点了「立即更新」；点了就不记“跳过”，以免下载失败后再也不提醒
    var downloadStarted = false;
    showDialog<void>(
      context: context,
      barrierDismissible: !info.force,
      builder: (ctx) {
        return AlertDialog(
          title: Text(L10n.instance.t('update_found', args: {'info.version': info.version})),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (info.changelog.isEmpty)
                Text(L10n.instance.t('update_desc'))
              else ...[
                Text(L10n.instance.t('update_changelog')),
                SizedBox(height: 6),
                // 内容过多时限制高度并可滚动，避免正文溢出弹窗区域
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 公告条目原样展示：前面不加「·」圆点，
                        // 版本号信息只在弹窗标题出现。
                        ...info.changelog.map((e) => Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(e),
                            )),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            // 非强制更新才提供“以后再说”
            if (!info.force)
              TextButton(
                onPressed: () async {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.setString(_skipKey, info.version);
                  if (ctx.mounted) Navigator.pop(ctx);
                },
                child: Text(L10n.instance.t('update_later')),
              ),
            FilledButton.icon(
              onPressed: () {
                // v1.46.2：改为 App 内后台下载并自动拉起安装，不再跳转浏览器
                downloadStarted = true;
                AppUpdater.instance.startDownload(info.url, info.version);
                Navigator.pop(ctx);
              },
              icon: Icon(Icons.download_outlined, size: 18),
              label: Text(L10n.instance.t('update_now')),
            ),
          ],
        );
      },
    ).then((_) async {
      // 无论用户是点「以后再说」、点弹窗外面还是按返回键关闭，都记住该版本；
      // 只有点了「立即更新」（downloadStarted）或强制更新才不记，避免下载失败后不再提醒。
      if (downloadStarted || info.force) return;
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getString(_skipKey) == info.version) return;
        await prefs.setString(_skipKey, info.version);
      } catch (_) {
        // 写偏好失败不影响使用，下次启动最多再提示一次
      }
    });
  }

  /// 远端是否比本地新：先比版本名各段，相同再比构建号。
  bool _isNewer(UpdateInfo info, String localVersion, int localBuild) {
    final cmp = _compareVersion(info.version, localVersion);
    if (cmp != 0) return cmp > 0;
    return info.build > localBuild;
  }

  int _compareVersion(String a, String b) {
    List<int> parts(String s) => s
        .split('.')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .toList();
    final pa = parts(a);
    final pb = parts(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x > y ? 1 : -1;
    }
    return 0;
  }
}
