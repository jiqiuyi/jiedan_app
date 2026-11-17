import 'dart:async';
import '../l10n/l10n.dart';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api_client.dart';
import '../constants.dart';
import '../database.dart';
import 'error_reporter.dart';

/// 同步冲突处理策略（v1.20.0）。
enum SyncConflictPolicy {
  autoNewest('i18n_543', 'i18n_172'),
  askMe('i18n_434', 'i18n_092');

  const SyncConflictPolicy(this.labelKey, this.descKey);

  final String labelKey;
  final String descKey;

  String get label => L10n.instance.t(labelKey);
  String get desc => L10n.instance.t(descKey);
}

/// 一条待用户决策的同步冲突（云端更新将与本地不同版本冲突）。
class SyncConflict {
  const SyncConflict({
    required this.table,
    required this.id,
    required this.title,
    required this.localTs,
    required this.serverTs,
    required this.serverRow,
  });

  final String table;
  final int id;

  /// 面向用户展示的条目名称（客户名 / 项目名 / 报价标题等）。
  final String title;

  /// 本地更新时间（毫秒）。
  final int localTs;

  /// 服务器更新时间（毫秒）。
  final int serverTs;

  /// 服务器侧待采用的行数据（采用云端时直接落地）。
  final Map<String, Object?> serverRow;

  String get key => '$table:$id';
}

/// 云端业务数据同步服务（v1.14.0，存储方式三选一）。
///
/// 职责：
/// - 依据当前 [StorageMode] 决定是否访问云端业务接口：
///   * 仅本地：从不访问云端业务接口（隐私承诺），本地写入不触发任何同步；
///   * 仅服务器 / 本地+服务器：本地每次写入后后台异步推云端，登录/启动时拉取合并。
/// - 同步范围：customers / projects / payments / quotes / pending_collections /
///   milestones / contracts（客户/项目/收款/报价等核心表 + 关联表）。
/// - 增量：每行携带 `_ts`（毫秒，取业务时间与 updated_at 的较大者）与删除墓碑
///   `_deleted`；服务器按 `_ts` 合并，冲突以服务器最新为准（server-wins）。
/// - 隔离：后端按登录用户 uid 命名空间存储，用户间互不可见。
class SyncService extends ChangeNotifier {
  SyncService._() {
    // 挂接数据变更回调：本地每次写入后按需触发后台同步。
    AppDb.onDataChanged = onLocalChanged;
    // 按账号分库（v1.49.13）：切库前后做同步层止血 / 复位，见对应方法说明。
    AppDb.onBeforeSwitchAccount = _beforeAccountSwitch;
    AppDb.onAfterSwitchAccount = _afterAccountSwitch;
  }

  static final SyncService instance = SyncService._();

  /// 同步表定义（与后端契约一致）。
  static const List<String> tables = [
    'customers',
    'projects',
    'payments',
    'quotes',
    'pending_collections',
    'milestones',
    'contracts',
    'tags', // v1.45.0 客户分类标签上云：App 与网页端共享标签字典与颜色
    'customer_tags', // v21 客户挂标签关联上云：App 与网页端共享客户-标签多对多关系
    'tag_items', // v21 行业/来源标签字典上云：App 与网页端共享字典条目
    'ledger_entries', // v23 日常记账：三餐/交通/日用等日常开支（与项目收款解耦，可挂项目）
    'project_costs', // v24 项目成本：成本挂项目 + 看板本月成本/利润（三端同步）
    'attachments', // v25 附件：项目/合同备注+附件，文件本体在服务器 /opt/jiedan-attachments，本地只存元数据
    'records', // v26 通用记录：记录中心条目（模板由 /api/schema/records 下发，本地 values_json ↔ 云端 values）
  ];

  StorageMode _mode = StorageMode.local;
  StorageMode get mode => _mode;

  bool _syncing = false;
  bool get syncing => _syncing;

  String? _lastError;
  String? get lastError => _lastError;

  int? _lastSyncAt;
  int? get lastSyncAt => _lastSyncAt;

  /// 云端鉴权是否已失效（同步接口返回 401，token 失效 / 未授权）。
  /// 页面据此提示并引导用户重新登录。
  bool _authExpired = false;
  bool get authExpired => _authExpired;

  /// 冲突处理策略（v1.20.0）：autoNewest 自动保留较新；askMe 收集冲突由用户决策。
  SyncConflictPolicy _policy = SyncConflictPolicy.autoNewest;
  SyncConflictPolicy get conflictPolicy => _policy;
  set conflictPolicy(SyncConflictPolicy v) {
    if (_policy == v) return;
    _policy = v;
    AppDb.instance.setSetting(
      AppConfig.syncConflictPolicyKey,
      v == SyncConflictPolicy.askMe ? 'ask_me' : 'auto_newest',
    );
    // 全局镜像：冲突策略属于用户偏好，换账号 / 换库后保持一致。
    unawaited(_writePolicyMirror(v));
    notifyListeners();
    // 切回「自动保留较新」后，把仍在等待的冲突按较新策略自动收尾。
    if (v == SyncConflictPolicy.autoNewest && _pending.isNotEmpty) {
      unawaited(
        _runMutex(() async {
          for (final c in List.of(_pending)) {
            await _resolveAuto(c);
          }
        }, stage: 'resolve_pending'),
      );
    }
  }

  /// 待用户决策的冲突列表（askMe 策略下收集）。
  final List<SyncConflict> _pending = [];
  List<SyncConflict> get pendingConflicts => List.unmodifiable(_pending);
  bool get hasPendingConflicts => _pending.isNotEmpty;

  /// 用户「保留本地」的忽略集缓存：键 <表名>:<云端id> -> 当时的服务器时间戳。
  final Map<String, int> _keepLocalCache = {};
  bool _keepLocalLoaded = false;

  /// 清除鉴权失效标记（页面完成登出 / 跳转登录后调用，避免重复触发）。
  void clearAuthExpired() {
    if (!_authExpired) return;
    _authExpired = false;
    notifyListeners();
  }

  bool _inited = false;

  // keep-alive 服务本身不被 UI 重建，用 _syncing 作为并发锁。
  Timer? _pushTimer;

  // v1.46.5 修复：周期增量同步定时器（保证网页端删除墓碑及时到达 App 端）。
  Timer? _periodicSyncTimer;

  // v1.47.0：回前台自动同步的防抖时间戳（10 秒内不重复触发）。
  DateTime? _lastResumeSyncAt;

  // v1.49.3：同步连续失败计数（成功时重置），用于失败降噪——前 1 次失败
  // 静默自动重试，连续失败 >= 2 次才向用户弹提示。
  int _consecutiveSyncFailures = 0;

  // v1.49.3：失败后静默重试的延迟定时器（3~5s 随机）。
  Timer? _retryTimer;

  // v1.49.13：切库止血标记。置 true 期间（账号库正在切换）禁止任何自动推送，
  // 否则「旧库数据 + 新账号 token」的组合一旦发出，就会把旧账号数据写进新账号
  // 的云端命名空间（这是本 bug 最严重的污染路径）。
  bool _accountSwitching = false;

  /// v1.49.14：本轮库（账号）是否已经完成过「首轮同步 + UI 刷新」通知。
  /// 切库 / init 时置 false，首轮 syncOnStart 成功后置 true 并触发一次 UI 重建，
  /// 避免周期同步把用户正在编辑的表单重建掉。
  bool _initialPullNotified = false;

  /// 切库前止血（由 AppDb.switchAccount 在关闭旧库之前调用）：
  /// 1) 置止血标记，期间 onLocalChanged / syncOnStart / _pushNow 全部短路；
  /// 2) 取消推送防抖定时器与失败重试定时器；
  /// 3) 等待正在执行的同步任务结束（最多 20s），确保没有请求带着旧库数据在飞。
  Future<void> _beforeAccountSwitch() async {
    _accountSwitching = true;
    _pushTimer?.cancel();
    _pushTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (_syncing && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    // 兜底：等不到就让旧任务自然结束，切库继续（新库文件是另一个文件，
    // 旧任务最多写回旧库，不会污染新账号）。
  }

  /// 切库后复位（由 AppDb.switchAccount 在打开新库之后调用）：
  /// 清掉与新库无关的内存态（冲突 / 忽略集 / 失败计数 / 鉴权标记 / 最近同步时间），
  /// 并把「存储方式」「冲突策略」等用户级偏好带进新库 —— 新库 sync_lwm 天然为 0，
  /// 下一次 syncOnStart 会自动走 mergeSync 全量对账，不会裸推送本机数据。
  Future<void> _afterAccountSwitch() async {
    _pending.clear();
    _keepLocalCache.clear();
    _keepLocalLoaded = false;
    _lastSyncAt = null;
    _lastError = null;
    _authExpired = false;
    _consecutiveSyncFailures = 0;
    _lastResumeSyncAt = null;
    _accountSwitching = false;
    // 新库还没拉过云端数据：允许首轮同步完成后再刷新一次界面。
    _initialPullNotified = false;
    notifyListeners();
    try {
      // 存储方式：新库里没有该键时，用全局镜像 / 当前内存值回填（避免换账号后
      // 同步模式莫名退回「仅本地」）；新库已有值则沿用新库的值。
      final rawMode = await AppDb.instance.getSetting(AppConfig.storageModeKey);
      final parsed = await _resolveStorageMode(rawMode);
      _mode = parsed;
      if (rawMode == null || rawMode.isEmpty) {
        await AppDb.instance.setSetting(
          AppConfig.storageModeKey,
          parsed.name,
        );
      }
      await _writeModeMirror(parsed);
      // 冲突策略：同上，全局偏好不随账号变化。
      final rawPolicy = await AppDb.instance.getSetting(
        AppConfig.syncConflictPolicyKey,
      );
      if (rawPolicy == null || rawPolicy.isEmpty) {
        _policy = await _readPolicyMirror() ?? _policy;
        await AppDb.instance.setSetting(
          AppConfig.syncConflictPolicyKey,
          _policy == SyncConflictPolicy.askMe ? 'ask_me' : 'auto_newest',
        );
      } else {
        _policy = rawPolicy == 'ask_me'
            ? SyncConflictPolicy.askMe
            : SyncConflictPolicy.autoNewest;
      }
      unawaited(_writePolicyMirror(_policy));
    } catch (e, st) {
      // 读新库偏好失败也必须把模式对齐好：否则 _mode 残留「仅本地」会让
      // 登录后的首轮全量拉取被 canSync 判死（界面全空白）。
      _mode = await _resolveStorageMode(null);
      await ErrorReporter.instance
          .logError('sync_account_switch_prefs_failed', e, st);
    }
    notifyListeners();
  }

  /// 解析存储方式字符串（未知 / 空返回 null，交由调用方兜底）。
  static StorageMode? _parseMode(String? raw) {
    switch (raw) {
      case 'server':
        return StorageMode.server;
      case 'both':
        return StorageMode.both;
      case 'local':
        return StorageMode.local;
      default:
        return null;
    }
  }

  /// 写存储方式的全局镜像（shared_preferences，不随库隔离）。
  Future<void> _writeModeMirror(StorageMode m) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(AppConfig.storageModeMirrorPref, m.name);
    } catch (_) {
      // 镜像失败不影响业务：下次启动仍以库内 settings 为准。
    }
  }

  /// 读存储方式的全局镜像。
  Future<StorageMode?> _readModeMirror() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return _parseMode(sp.getString(AppConfig.storageModeMirrorPref));
    } catch (_) {
      return null;
    }
  }

  /// 写「存储方式已被用户显式选择」标记（shared_preferences，不随库隔离）。
  Future<void> _writeModeExplicit() async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(AppConfig.storageModeExplicitPref, true);
    } catch (_) {
      // 标记失败不影响业务：下次空库仍按显式镜像兜底。
    }
  }

  /// 读「存储方式已被用户显式选择」标记。
  Future<bool> _readModeExplicit() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return sp.getBool(AppConfig.storageModeExplicitPref) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 解析「当前库实际应采用的存储方式」（v1.49.14 修复登录后界面全空白）。
  ///
  /// 背景：分库后每个新账号库 settings 为空，若一律退回「仅本地」，
  /// [canSync] 恒为 false —— login() 不会触发首轮全量合并，周期定时器也不启动，
  /// 表现为「登录成功后界面全部空白，云端数据完好却拉不下来」。
  ///
  /// 判定顺序（越靠前优先级越高）：
  /// 1) 库内已是云端模式（server / both）：直接采用；
  /// 2) 用户显式选择过存储方式：沿用全局镜像 / 库内值，尊重「仅本地」承诺；
  /// 3) 库内是 local（多为空库兜底写入）但库内确有业务数据：视为真实「仅本地」用户，保持 local；
  /// 4) 其余（库内无值，或是空库兜底写入的 local）：默认 [StorageMode.server]，
  ///    保证登录即可拉取云端数据 —— 真实的「仅本地」用户库内不可能没有任何业务数据。
  Future<StorageMode> _resolveStorageMode(String? raw) async {
    final parsed = _parseMode(raw);
    if (parsed != null && parsed.involvesServer) return parsed;
    if (await _readModeExplicit()) {
      final mirror = await _readModeMirror();
      if (mirror != null) return mirror;
      if (parsed != null) return parsed;
    }
    if (parsed == StorageMode.local && await _dbHasBusinessData()) {
      return StorageMode.local;
    }
    return StorageMode.server;
  }

  /// 当前库是否已有业务数据（用于区分「真实仅本地用户」与「空库兜底误判」）。
  /// 查询异常时保守返回 true：宁可不动用户的「仅本地」设置，也不误触发上传。
  Future<bool> _dbHasBusinessData() async {
    const probes = [
      'customers',
      'projects',
      'payments',
      'quotes',
      'pending_collections',
      'ledger_entries',
      'records',
    ];
    try {
      final d = await AppDb.instance.db;
      for (final t in probes) {
        final rows = await d.rawQuery('SELECT 1 FROM $t LIMIT 1');
        if (rows.isNotEmpty) return true;
      }
      return false;
    } catch (_) {
      return true;
    }
  }

  /// 登录 / 注册成功后的同步就绪兜底（v1.49.14）：
  /// 1) 当前库被误判成「仅本地」时重新对齐为云端模式并落库；
  /// 2) 对齐后立即跑一次 syncOnStart（新库 lwm=0 → mergeSync 全量拉取云端数据）。
  Future<void> ensureSyncReadyAfterLogin() async {
    // 切库尚未收尾：由 _afterAccountSwitch 统一复位，避免与切库竞态。
    if (_accountSwitching) return;
    if (!_mode.involvesServer) {
      final raw = await AppDb.instance.getSetting(AppConfig.storageModeKey);
      final resolved = await _resolveStorageMode(raw);
      if (resolved.involvesServer) {
        _mode = resolved;
        await AppDb.instance.setSetting(
          AppConfig.storageModeKey,
          resolved.name,
        );
        unawaited(_writeModeMirror(resolved));
        notifyListeners();
      }
    }
    if (!canSync) return;
    // 首轮拉取失败不冒泡到登录流程（登录本身已成功），由内部状态与日志记录。
    try {
      await _runMutex(() => syncOnStart(), stage: 'login_ready');
    } catch (e, st) {
      await ErrorReporter.instance.logError(
        'sync_failed',
        e,
        st,
        module: LogModule.sync,
        context: {'stage': 'login_ready'},
      );
    }
  }

  /// 写冲突策略的全局镜像（shared_preferences，不随库隔离）。
  Future<void> _writePolicyMirror(SyncConflictPolicy v) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(
        AppConfig.conflictPolicyMirrorPref,
        v == SyncConflictPolicy.askMe ? 'ask_me' : 'auto_newest',
      );
    } catch (_) {
      // 镜像失败不影响业务：下次启动仍以库内 settings 为准。
    }
  }

  /// 读冲突策略的全局镜像。
  Future<SyncConflictPolicy?> _readPolicyMirror() async {
    try {
      final sp = await SharedPreferences.getInstance();
      final raw = sp.getString(AppConfig.conflictPolicyMirrorPref);
      if (raw == null) return null;
      return raw == 'ask_me'
          ? SyncConflictPolicy.askMe
          : SyncConflictPolicy.autoNewest;
    } catch (_) {
      return null;
    }
  }

  /// 应用启动时调用：读取持久化存储方式并立即执行一次首次合并（仅含服务器模式）。
  /// 必须在 AppDb 可用后调用。
  Future<void> init() async {
    if (_inited) return;
    _inited = true;
    final raw = await AppDb.instance.getSetting(AppConfig.storageModeKey);
    // v1.49.13：分库后新库 settings 可能为空（首次升级 / 首次登录该账号），
    // 此时回落到全局镜像，避免「换库后同步模式退回仅本地」。
    // v1.49.14：空库不得再默认「仅本地」，否则 canSync 恒 false 拉不到云端数据。
    final parsed = await _resolveStorageMode(raw);
    _mode = parsed;
    if (raw == null || raw.isEmpty || raw != parsed.name) {
      await AppDb.instance.setSetting(AppConfig.storageModeKey, parsed.name);
    }
    unawaited(_writeModeMirror(parsed));
    // 读取冲突处理策略（默认自动保留较新）；分库后新库为空时回落到全局镜像。
    final policy = await AppDb.instance.getSetting(
      AppConfig.syncConflictPolicyKey,
    );
    if (policy == null || policy.isEmpty) {
      _policy = await _readPolicyMirror() ?? SyncConflictPolicy.autoNewest;
      await AppDb.instance.setSetting(
        AppConfig.syncConflictPolicyKey,
        _policy == SyncConflictPolicy.askMe ? 'ask_me' : 'auto_newest',
      );
    } else {
      _policy = policy == 'ask_me'
          ? SyncConflictPolicy.askMe
          : SyncConflictPolicy.autoNewest;
      unawaited(_writePolicyMirror(_policy));
    }
    notifyListeners();
    // 仅本地模式：绝不访问云端业务接口。
    if (_mode.involvesServer) {
      unawaited(_runMutex(() => syncOnStart(), stage: 'init'));
    }
    // v1.46.5 修复：周期性增量同步（30s），App 无需重启/手动操作即可收到云端删除墓碑。
    _periodicSyncTimer?.cancel();
    _periodicSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_accountSwitching) return; // 切库中：暂停周期同步
      if (_mode.involvesServer && canSync) {
        unawaited(_runMutex(() => syncOnStart(), stage: 'periodic'));
      }
    });
  }

  /// 当前是否具备同步条件（模式含服务器 + 已登录拿到 token）。
  bool get canSync => _mode.involvesServer && ApiClient.instance.token != null;

  /// 切换存储方式。[silent] 为 true 时不触发首次全量合并（用于 UI 仅展示）。
  /// 返回切换结果描述供页面提示（首次切到含服务器模式会做一次性全量上传）。
  Future<String> setMode(StorageMode m, {bool silent = false}) async {
    if (m == _mode) return L10n.instance.t('i18n_282');
    final wasInvolvesServer = _mode.involvesServer;
    final from = _mode;
    _mode = m;
    await AppDb.instance.setSetting(AppConfig.storageModeKey, m.name);
    unawaited(_writeModeExplicit()); // 用户显式选择：以后空库兜底要尊重该选择
    unawaited(_writeModeMirror(m)); // 全局镜像：换账号后仍沿用同一存储方式
    notifyListeners();
    if (m.involvesServer && !silent && !wasInvolvesServer) {
      // 存量数据首次切到含服务器模式：一次性全量上传 + 合并（要求 #5）。
      unawaited(_runMutex(() => syncOnStart(), stage: 'set_mode'));
      return switch (from) {
        StorageMode.local =>
          L10n.instance.t('i18n_261', args: {'v0': m.label}) +
              L10n.instance.t('i18n_067'),
        _ => L10n.instance.t('i18n_262', args: {'v0': m.label}),
      };
    }
    if (!m.involvesServer) {
      // 切回仅本地：不再访问云端业务接口，最近一次同步结果保留在本地。
      _lastError = null;
      notifyListeners();
    }
    return L10n.instance.t('i18n_260', args: {'v0': m.label});
  }

  /// 登录/启动时执行的同步：
  /// - 首次（本地无同步水位）：全量 merge，先推送本地（含墓碑）再落地服务器权威快照，
  ///   完成存量数据一次性全量上传（要求 #5）与双向对账；
  /// - 后续：按同步水位（sync_lwm）增量 pull，只拉取服务器上更新时间大于水位的行；
  ///   双向模式下同时把本地新改动推上去。
  /// 冲突以服务器最新为准；命中服务器删除墓碑则应用删除。
  Future<void> syncOnStart() async {
    if (!canSync) return;
    // v1.49.13 止血：账号库正在切换（旧库已关 / 新库未就绪）时一律不同步，
    // 否则可能把旧库数据按新账号的 token 推上去。
    if (_accountSwitching) return;
    // 切号 / 登出后本机水位必须先从库里读到真实值：读不到（异常 / 库正被替换）
    // 就放弃本次同步，绝不按 lwm=0 的假象去走 merge 把本地全表推上云端。
    if (!await _lwmReady()) return;
    // v1.49.11：records 表首次接入本端，补拉一次历史记录。
    await _bootstrapRecordsOnce();
    if (_accountSwitching) return;
    final lwm = await _lwm();
    var applied = 0;
    if (lwm > 0) {
      // 增量拉取：_ts > lwm 的行（含墓碑）
      try {
        final res = await ApiClient.instance.pullSync(lwm);
        final serverTables = res['tables'];
        if (serverTables is Map) {
          applied = await _applyServerTables(serverTables);
        }
        final ts = (res['serverTs'] as num?)?.toInt() ?? 0;
        if (ts > lwm) await _setLwm(ts);
      } catch (e, st) {
        // 拉取阶段失败：记录 stage 后继续上抛（由 _runMutex 兜底）。
        await ErrorReporter.instance.logError(
          'sync_failed',
          e,
          st,
          module: LogModule.sync,
          context: {'stage': 'pull', 'lwm': lwm},
        );
        rethrow;
      }
      // v1.46.5 修复：server 模式也推送本地墓碑/变更，确保删除墓碑一定上传云端。
      try {
        await _pushNow();
      } catch (e, st) {
        // 拉取后推送阶段失败：记录 stage 后继续上抛。
        await ErrorReporter.instance.logError(
          'sync_failed',
          e,
          st,
          module: LogModule.sync,
          context: {'stage': 'push_after_pull'},
        );
        rethrow;
      }
    } else {
      // 首次：全量双向合并
      try {
        final tables = await _buildTables();
        final res = await ApiClient.instance.mergeSync(tables);
        final serverTables = res['tables'];
        if (serverTables is Map) {
          // 首次合并不收集冲突（刚上传的本地快照与服务器快照时间戳一致，
          // 视为同一版本），直接以服务器权威快照落地。
          applied = await _applyServerTables(
            serverTables,
            collectConflicts: false,
          );
        }
        await AppDb.instance.clearTombstones();
        await _setLwm((res['serverTs'] as num?)?.toInt() ?? now());
      } catch (e, st) {
        // 合并阶段失败：记录 stage 后继续上抛（由 _runMutex 兜底）。
        await ErrorReporter.instance.logError(
          'sync_failed',
          e,
          st,
          module: LogModule.sync,
          context: {'stage': 'merge', 'lwm': lwm},
        );
        rethrow;
      }
    }
    _lastSyncAt = now();
    _lastError = null;
    notifyListeners();
    // v1.49.14：切号 / 登录后的**首轮**同步完成后通知 UI 重读数据库。
    // 此前只在切库瞬间 bump 一次 dataEpoch（那时云端数据还没落地），
    // 拉取完成后页面并不监听 SyncService，导致「数据已到本地但界面全空白」。
    if (!_initialPullNotified && (applied > 0 || lwm == 0)) {
      _initialPullNotified = true;
      onInitialPullDone?.call();
    }
  }

  /// 首轮同步（切号 / 登录后的首拉）落地后的一次性 UI 刷新钩子。
  /// 由 AppState 挂接为 dataEpoch 自增，驱动 home_shell 用新 Key 重建数据页。
  static void Function()? onInitialPullDone;

  /// 本地数据发生变化后的回调（写入路径已统一注入 updated_at 与墓碑）。
  /// 仅本地模式：直接忽略，不访问云端。
  void onLocalChanged() {
    if (_mode == StorageMode.local) return;
    if (!canSync) return;
    // v1.49.13 止血：切库过程中禁止自动推送（旧库数据 + 新账号 token = 云端污染）。
    if (_accountSwitching) return;
    _pushTimer?.cancel();
    _pushTimer = Timer(const Duration(seconds: 2), () {
      if (_accountSwitching) return;
      unawaited(_runMutex(() => _pushNow(), stage: 'local_change'));
    });
  }

  /// 立即后台推送本地全部数据（含墓碑）到云端。供页面「立即同步」调用。
  Future<void> pushNow() => _runMutex(() => _pushNow(), stage: 'manual_push');

  /// 手动触发完整双向同步（先拉取服务器最新数据并落地、再推送本地变更），
  /// 供页面「立即同步」调用。v1.47.0：由原 pushNow 只上传升级为与 syncOnStart
  /// 一致的全量对齐流程，点「立即同步」即可同时拉取网页端/其他端新增数据。
  Future<void> syncNow() => _runMutex(() => syncOnStart(), stage: 'manual');

  /// App 回到前台时调用：立即与服务器对齐一次（拉取+推送），
  /// 确保切回 App 时能看到网页端最新数据。带 10 秒防抖，避免频繁前后台
  /// 切换触发无谓请求。
  void onAppResumed() {
    if (!canSync) return;
    final nowDt = DateTime.now();
    final last = _lastResumeSyncAt;
    if (last != null && nowDt.difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _lastResumeSyncAt = nowDt;
    unawaited(_runMutex(() => syncOnStart(), stage: 'resume'));
  }

  /// 删除服务器上本账号的全部同步数据（存储方式切回「仅本地」时的可选项）。
  /// 仅清除云端命名空间，本地数据保持不变；同时清空本地同步水位，
  /// 之后再次切回含服务器模式时会按首次全量重新上传。
  /// 返回服务器返回的被删除行数。
  Future<int> deleteServerData() async {
    if (!canSync) return 0;
    final res = await ApiClient.instance.deleteServerSync();
    final rows = (res['deletedRows'] as num?)?.toInt() ?? 0;
    await _setLwm(0);
    _lastSyncAt = now();
    _lastError = null;
    notifyListeners();
    return rows;
  }

  Future<void> _pushNow() async {
    if (!canSync) return;
    // v1.49.13 止血：切库中禁止推送；水位读不到时也禁止推送（避免把
    // 「本地全表」当成新账号的存量数据整体推上去）。
    if (_accountSwitching) return;
    if (!await _lwmReady()) return;
    // v1.49.13：本库还没有同步水位（刚切号 / 首次登录该账号 / 水位被重置）时，
    // 禁止「只推不拉」。必须先走 syncOnStart 的 mergeSync 全量对账路径：
    // 先把云端该账号已有数据合并下来，再按服务器时间戳落地本地，避免把本地
    // 存量当成新账号的增量数据整体推上去、覆盖云端。
    if (await _lwm() <= 0) {
      await syncOnStart();
      return;
    }
    try {
      final tables = await _buildTables();
      final res = await ApiClient.instance.pushSync(tables);
      await AppDb.instance.clearTombstones();
      final ts = (res['serverTs'] as num?)?.toInt() ?? 0;
      if (ts > (await _lwm())) {
        await _setLwm(ts);
      }
    } catch (e, st) {
      // 推送阶段失败：记录 stage 后继续上抛（由 _runMutex 兜底）。
      await ErrorReporter.instance.logError(
        'sync_failed',
        e,
        st,
        module: LogModule.sync,
        context: {'stage': 'push'},
      );
      rethrow;
    }
    _lastSyncAt = now();
    _lastError = null;
    notifyListeners();
  }

  /// 组装同步负载：各同步表全部行（附加 _ts）+ 删除墓碑（混入对应表列表）。
  Future<Map<String, dynamic>> _buildTables() async {
    final tombs = <String, List<Map<String, dynamic>>>{};
    for (final tb in await AppDb.instance.getTombstones()) {
      final t = '${tb['table_name'] ?? ''}';
      if (!tables.contains(t)) continue;
      final list = tombs.putIfAbsent(t, () => []);
      list.add({
        'id': tb['row_id'],
        '_deleted': true,
        '_ts': tb['deleted_at'] ?? 0,
      });
    }
    final out = <String, dynamic>{};
    for (final t in tables) {
      try {
        final rows = <Map<String, dynamic>>[];
        for (final r in await AppDb.instance.syncRows(t)) {
          final m = Map<String, dynamic>.from(r);
          m['_ts'] = _rowTs(t, m);
          rows.add(m);
        }
        rows.addAll(tombs[t] ?? const []);
        out[t] = rows;
      } catch (e, st) {
        // 单表读取失败：记录表维度日志后以空表继续，避免整轮同步中断。
        await ErrorReporter.instance.logError(
          'sync_build_table_failed',
          e,
          st,
          module: LogModule.sync,
          context: {
            'table': t,
            'label': _tableLabel(t),
            'stage': 'build_tables',
          },
        );
        out[t] = <Map<String, dynamic>>[];
      }
    }
    return out;
  }

  /// v1.49.11「records 首次接入」一次性补偿拉取。
  ///
  /// 背景：1.49.x 及更早版本的 tables 白名单不含 records，拉取时命中「未知表跳过」，
  /// 但同步水位线照常前推——那段时间里其它端（小程序/网页）产生的记录会落到水位线
  /// 以下，升级后按增量拉取永远取不回来。这里在升级后首次同步时做一次 records 全量
  /// 补拉：只认服务器返回中的 records 表，其余表一律不落地、水位线保持原值，因此不会
  /// 干扰既有 14 张表的同步时序，也避开了全量 merge 的行数上限风险。
  Future<void> _bootstrapRecordsOnce() async {
    const flagKey = 'record_boot_v1';
    try {
      final done = await AppDb.instance.getSetting(flagKey);
      if (done == '1') return;
      final res = await ApiClient.instance.pullSync(0);
      final all = res['tables'];
      if (all is Map && all['records'] is List) {
        await _applyServerTables(
          {'records': all['records']},
          collectConflicts: false,
        );
      }
      await AppDb.instance.setSetting(flagKey, '1');
    } catch (e, st) {
      // 补拉失败不阻断正常同步：标记不落盘，下次启动重试。
      await ErrorReporter.instance.logError(
        'sync_failed',
        e,
        st,
        module: LogModule.sync,
        context: {'stage': 'records_bootstrap'},
      );
    }
  }

  /// 落地服务器数据到本地。冲突处理：
  /// - 同一行比较 `_ts`，服务器更新才覆盖；
  /// - 本地更新更晚（尚未推送）的行保留，等待下一轮推送合并；
  /// - 墓碑按更晚时间删除；
  /// - [collectConflicts]：askMe 策略下把「将被覆盖」的行收集为待决策冲突，
  ///   由用户选择采用云端还是保留本地（默认开启；首次全量合并关闭）。
  Future<int> _applyServerTables(
    Map<dynamic, dynamic> serverTables, {
    bool collectConflicts = true,
  }) async {
    var applied = 0;
    for (final entry in serverTables.entries) {
      final t = '${entry.key}';
      if (!tables.contains(t)) continue;
      final rows = entry.value;
      if (rows is! List) continue;
      try {
        for (final raw in rows) {
          if (raw is! Map) continue;
          final id = raw['id'];
          if (id is! int) continue;
          final serverTs = _int(raw['_ts']);
          final local = await AppDb.instance.syncRowById(t, id);
          if (raw['_deleted'] == true) {
            // 服务器删除墓碑：仅当本地行不更新于墓碑时才删除。
            if (local != null && _rowTs(t, local) <= serverTs) {
              await AppDb.instance.deleteRowSilently(t, id);
              applied++;
            }
            continue;
          }
          if (local != null && _rowTs(t, local) > serverTs) {
            continue; // 本地更新，保留并在下一轮推送
          }
          if (_policy == SyncConflictPolicy.askMe &&
              collectConflicts &&
              local != null &&
              !await _wasDismissed(t, id, serverTs)) {
            // 云端版本更新、本地也有版本：收集为待决策冲突，本轮先不覆盖本地。
            await _queueConflict(
              t,
              id,
              local,
              serverTs,
              Map<String, Object?>.from(raw),
            );
            continue;
          }
          await AppDb.instance.upsertSyncRow(t, Map<String, Object?>.from(raw));
          applied++;
        }
      } catch (e, st) {
        // 单表落地失败不阻断其它表：记录表维度日志后继续下一张。
        await ErrorReporter.instance.logError(
          'sync_table_failed',
          e,
          st,
          module: LogModule.sync,
          context: {
            'table': t,
            'label': _tableLabel(t),
            'rows': rows.length,
            'stage': 'apply_server',
          },
        );
      }
    }
    return applied;
  }

  /// 收集一条冲突（同一行去重：后到的同类冲突覆盖先前的）。
  Future<void> _queueConflict(
    String t,
    int id,
    Map<String, Object?> local,
    int serverTs,
    Map<String, Object?> serverRow,
  ) async {
    await _ensureKeepLocalCache();
    SyncConflict item = SyncConflict(
      table: t,
      id: id,
      title: _titleOf(t, local),
      localTs: _rowTs(t, local),
      serverTs: serverTs,
      serverRow: serverRow,
    );
    final idx = _pending.indexWhere((c) => c.key == item.key);
    if (idx >= 0) {
      _pending[idx] = item;
    } else {
      _pending.add(item);
    }
    notifyListeners();
  }

  /// 采用云端版本（覆盖本地）：批量解决给定冲突。
  Future<void> applyServerVersions(List<SyncConflict> items) =>
      _runMutex(() async {
        if (items.isEmpty) return;
        for (final c in items) {
          await AppDb.instance.upsertSyncRow(c.table, c.serverRow);
        }
        _pending.removeWhere((x) => items.any((i) => i.key == x.key));
        notifyListeners();
      }, stage: 'apply_server');

  /// 保留本地版本：批量解决给定冲突，并把该行加入忽略集（同版本不再重复提示）。
  Future<void> keepLocalVersions(List<SyncConflict> items) =>
      _runMutex(() async {
        if (items.isEmpty) return;
        for (final c in items) {
          _keepLocalCache[c.key] = c.serverTs;
        }
        await _persistKeepLocalCache();
        _pending.removeWhere((x) => items.any((i) => i.key == x.key));
        notifyListeners();
      }, stage: 'keep_local');

  /// 清空待处理冲突（不做数据变更，仅丢弃提示）。
  void clearPendingConflicts() {
    if (_pending.isEmpty) return;
    _pending.clear();
    notifyListeners();
  }

  /// 按「保留较新」策略自动解决一条冲突（autoNewest 收尾用）。
  Future<void> _resolveAuto(SyncConflict c) async {
    final local = await AppDb.instance.syncRowById(c.table, c.id);
    if (local == null || _rowTs(c.table, local) <= c.serverTs) {
      await AppDb.instance.upsertSyncRow(c.table, c.serverRow);
    }
    _pending.removeWhere((x) => x.key == c.key);
    notifyListeners();
  }

  /// 该行是否命中用户「保留本地」忽略集（同服务器版本不再重复收集）。
  Future<bool> _wasDismissed(String t, int id, int serverTs) async {
    await _ensureKeepLocalCache();
    return _keepLocalCache['$t:$id'] == serverTs;
  }

  Future<void> _ensureKeepLocalCache() async {
    if (_keepLocalLoaded) return;
    _keepLocalLoaded = true;
    try {
      final s = await AppDb.instance.getSetting(AppConfig.syncKeepLocalKey);
      if (s != null && s.isNotEmpty) {
        final m = jsonDecode(s);
        if (m is Map) {
          for (final e in m.entries) {
            _keepLocalCache['${e.key}'] = (e.value as num).toInt();
          }
        }
      }
    } catch (_) {
      // 忽略集解析失败按空处理。
    }
  }

  Future<void> _persistKeepLocalCache() async {
    await AppDb.instance.setSetting(
      AppConfig.syncKeepLocalKey,
      jsonEncode(_keepLocalCache),
    );
  }

  /// 表的中文名（面向用户展示用）。
  static String _tableLabel(String t) => switch (t) {
    'customers' => L10n.instance.t('common_customer'),
    'projects' => L10n.instance.t('common_project'),
    'payments' => L10n.instance.t('sync_service_collect'),
    'quotes' => L10n.instance.t('common_quote'),
    'pending_collections' => L10n.instance.t('constants_pending_collection'),
    'milestones' => L10n.instance.t('common_milestone'),
    'contracts' => L10n.instance.t('common_contract'),
    'attachments' => L10n.instance.t('common_attachment'),
    'customer_tags' => L10n.instance.t('i18n_229'),
    'tag_items' => L10n.instance.t('i18n_551'),
    'ledger_entries' => L10n.instance.t('sync_service_ledger'),
    'records' => L10n.instance.t('common_record'),
    _ => t,
  };

  /// 冲突条目的展示名称：客户名 / 项目名 / 报价标题等；无名称时回退为「表名 #id」。
  static String _titleOf(String t, Map<String, Object?> row) {
    final name = row['name'] ?? row['title'] ?? '';
    final s = '$name'.trim();
    if (s.isNotEmpty) return s;
    return '${_tableLabel(t)} #${row['id']}';
  }

  /// 行时间戳：updated_at 与业务时间（paid_at/settled_at/signed_at/created_at）
  /// 的最大者，作为该行的权威修改时间参与冲突比较。
  static int _rowTs(String t, Map<String, Object?> m) {
    var ts = _int(m['updated_at']);
    if (ts <= 0) ts = _int(m['created_at']);
    if (t == 'payments') ts = math.max(ts, _int(m['paid_at']));
    if (t == 'pending_collections') ts = math.max(ts, _int(m['settled_at']));
    if (t == 'contracts') ts = math.max(ts, _int(m['signed_at']));
    return ts;
  }

  static int _int(Object? v) =>
      v is num ? v.toInt() : (int.tryParse('$v') ?? 0);

  Future<int> _lwm() async =>
      int.tryParse(
        await AppDb.instance.getSetting(AppConfig.syncLwmKey) ?? '',
      ) ??
      0;

  /// v1.49.13：确认「水位可读」——即当前库真实可读（不是切库空窗）。
  /// 返回 false 时调用方必须放弃本次同步/推送：宁可这一轮不同步，
  /// 也不能把「库刚被换掉、settings 读不出」误判成 lwm=0 而触发全量 merge。
  Future<bool> _lwmReady() async {
    if (_accountSwitching) return false;
    try {
      await AppDb.instance.getSetting(AppConfig.syncLwmKey);
      return !_accountSwitching;
    } catch (e, st) {
      await ErrorReporter.instance.logError(
        'sync_lwm_not_ready',
        e,
        st,
        module: LogModule.sync,
        context: {'stage': 'lwm_ready'},
      );
      return false;
    }
  }

  Future<void> _setLwm(int v) =>
      AppDb.instance.setSetting(AppConfig.syncLwmKey, '$v');

  static int now() => DateTime.now().millisecondsSinceEpoch;

  /// 简易互斥：同一时刻只允许一个同步任务执行。
  /// [stage] 标识任务入口阶段（init / periodic / set_mode / push / apply_server
  /// / keep_local / resolve_pending 等），失败日志通过 context 携带，便于定位。
  Future<void> _runMutex(Future<void> Function() fn, {String? stage}) async {
    if (_syncing) return;
    _syncing = true;
    notifyListeners();
    try {
      await fn();
      // v1.49.3：同步成功重置连续失败计数（供失败降噪判定），并清理
      // 未触发的重试定时器（若重试已入队则 _syncing 锁会拦截重复执行）。
      _consecutiveSyncFailures = 0;
      _retryTimer?.cancel();
      _retryTimer = null;
    } catch (e, st) {
      // 同步失败落盘（异常类型 + 具体信息 + 来源模块 + 关键 context），
      // 替换原「仅内存态 + SnackBar」的静默路径，开发者可复制完整堆栈。
      await ErrorReporter.instance.logError(
        'sync_failed',
        e,
        st,
        module: LogModule.sync,
        context: {
          'stage': stage ?? 'unknown',
          'mode': _mode.name,
          'canSync': canSync,
          'consecutiveFailures': _consecutiveSyncFailures + 1,
        },
      );
      // token 失效独立分支：不是普通网络错误，标记鉴权失效供页面跳转登录。
      if (e is TokenInvalidException) {
        _authExpired = true;
        _lastError = L10n.instance.t('common_session_expired');
        notifyListeners();
      } else {
        _consecutiveSyncFailures++;
        if (_consecutiveSyncFailures < 2) {
          // v1.49.3：网络类失败后静默自动重试（3~5s，重试 1 次），
          // 不设置 _lastError、不弹提示，避免瞬时抖动打扰用户。
          _retryTimer?.cancel();
          _retryTimer = Timer(
            Duration(seconds: 3 + math.Random().nextInt(3)),
            () {
              if (_mode.involvesServer && canSync) {
                unawaited(_runMutex(() => syncOnStart(), stage: 'retry'));
              }
            },
          );
        } else {
          // v1.49.3：连续失败 >= 2 次才提示，文案引导「稍后自动重试」。
          _lastError = L10n.instance.t('i18n_171', args: {'v0': '$e'});
          // 全局友好提示（错误文本变化时才提示一次，避免刷屏）。
          ErrorReporter.instance.notify(
            L10n.instance.t('sync_failed_retry_in_settings'),
          );
          notifyListeners();
        }
      }
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }
}
