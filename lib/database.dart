import 'package:sqflite/sqflite.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'l10n/l10n.dart';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'constants.dart';
import 'models.dart';
import 'services/error_reporter.dart';

// ============================================================
// 金额口径（全库统一约束）
// 本系统所有金额字段一律以「分」为单位，用 INTEGER 整数存储、运算，
// 禁止使用 double 浮点类型（防止精度丢失）；仅 UI 展示层按 元+两位小数 格式化。
// 涉及字段（均存分）：projects.amount_total、payments.amount、
// quotes.total、pending_collections.amount、milestones.amount、
// contracts.amount、withdrawals.amount、recharges.amount、
// invitees.pay_amount / rebate。
// ============================================================

// 数据库读写异常体系（业务可识别，按异常原因拆 4 类）：
//  - 数据库文件损坏 / 无法打开
//  - 约束冲突（主键 / 唯一键冲突）
//  - 写入权限不足（只读 / 磁盘满 / 无法写入）
//  - 记录不存在（按 id 更新或删除时影响行数为 0）
// 其余未知异常走 DbException 通用兜底。上层可直接 catch 并展示 message（中文）。
class DbException implements Exception {
  final String message;
  DbException(this.message);
  @override
  String toString() => message;
}

class DbCorruptException extends DbException {
  DbCorruptException() : super(L10n.instance.t('i18n_403'));
}

class DbConstraintException extends DbException {
  DbConstraintException() : super(L10n.instance.t('i18n_395'));
}

class DbPermissionException extends DbException {
  DbPermissionException() : super(L10n.instance.t('i18n_212'));
}

class DbNotFoundException extends DbException {
  DbNotFoundException() : super(L10n.instance.t('i18n_499'));
}

// 密码哈希（固定盐+手机号+明文，sha256）：本地版防明文落盘；上云后换服务端方案。
String hashPassword(String phone, String raw) {
  final bytes = utf8.encode('jiedan@2026|$phone|$raw');
  return sha256.convert(bytes).toString();
}

class AppDb {
  AppDb._();
  static final AppDb instance = AppDb._();

  // 业务数据（同步范围表）发生本地写入/删除时回调，由 SyncService 挂接做异步推送。
  static void Function()? onDataChanged;

  // 记账数据变更回调（v1.46.1 桌面小组件桥）：由 main.dart 启动时挂接
  // LedgerWidgetBridge.refresh，记账增删改成功后自动刷新小组件数据。
  static Future<void> Function()? onLedgerChanged;

  void _notify() {
    onDataChanged?.call();
  }

  // 当前写入时间戳，供 updated_at 使用。
  static int now() => DateTime.now().millisecondsSinceEpoch;

  // 首次打开的 in-flight Future：并发访问（看板/项目/报价页 IndexedStack 同帧
  // initState + Ticker 周期 + 启动后台任务）只允许一路执行 _open()。
  // 若不单例化，sqflite 会对同一路径并发执行 openDatabase，onOpen/_ensureSchema
  // 里「探测后 ALTER」存在竞态（两路同时发现缺列都执行 ALTER → duplicate column），
  // 导致三星等设备上 DB 打开失败、所有查询抛异常、页面永远 loading。
  Future<Database>? _opening;

  Future<Database> get db async {
    // 切库闸门：切库过程中（旧库已关、新库尚未就绪）到达的访问先等闸门打开，
    // 否则会把刚关掉的旧库重新打开一遍，导致切库后仍读写到旧账号数据。
    final gate = _switchGate;
    if (gate != null) {
      try {
        await gate.future;
      } catch (_) {
        // 闸门异常不阻断访问，继续走正常打开流程。
      }
    }
    return _currentDb();
  }

  Future<Database> _currentDb() async {
    final opening = _opening ??= _openWithRecovery();
    try {
      final d = await opening;
      return d;
    } catch (_) {
      // 打开失败重置 in-flight，允许下个请求重试（避免一次性失败后整个会话全挂）。
      _opening = null;
      rethrow;
    }
  }

  // ============================================================
  // 按账号分库（v1.49.13 账号数据隔离修复）
  // 旧版全端共用一个 jiedan_guanjia.db：切号 / 登出后旧账号数据仍在本地被读取，
  // 且同步水位（sync_lwm）为全局单值，切号后会把旧账号数据整体推入新账号云端。
  // 此处把「打开哪个库文件」做成可切换状态：每个账号一个独立库文件，
  // 同步水位 / 记录标记（record_boot_v1）随库自然隔离。
  // ============================================================

  /// 当前库对应的账号分库键（null = 游客库）。
  int? _accountUid;
  int? get accountUid => _accountUid;

  /// 当前库文件名（含 .db）。打开 / 备份 / 诊断统一取此值，避免路径漂移。
  String _fileName = 'jiedan_guanjia_guest.db';
  String get dbFileName => _fileName;

  /// 切库闸门：非空表示正处于切库过程（见 [db] getter 与 [switchAccount]）。
  Completer<void>? _switchGate;
  bool get switchingAccount => _switchGate != null;

  /// 切库前钩子（由 SyncService 挂接）：取消推送 / 周期定时器、置止血标记、
  /// 等待当前同步任务跑完。必须在关闭旧库之前完成，否则旧库数据可能被推走。
  static Future<void> Function()? onBeforeSwitchAccount;

  /// 切库后钩子（由 SyncService 挂接）：重置内存同步态（冲突 / 失败计数 / 鉴权标记），
  /// 让「存储方式」「冲突策略」等用户级偏好在新的库文件里延续。
  static Future<void> Function()? onAfterSwitchAccount;

  /// 启动第一步调用（必须先于任何 DB 访问与 SyncService.init）：
  /// 1) 读取上次登录账号的分库键 —— 登录过就继续用它的库（退出登录不清盘）；
  /// 2) 首次升级迁移：老版本单库 jiedan_guanjia.db 仍在时，复制一份给当前库名，
  ///    复制方式不删除、不改名，原文件原样保留作为回滚点。
  Future<void> initAccount() async {
    int? key;
    try {
      final sp = await SharedPreferences.getInstance();
      final stored = sp.getInt(AppConfig.dbAccountKeyPref);
      if (stored != null && stored != 0) key = stored;
    } catch (e, st) {
      await ErrorReporter.instance
          .logError('db_account_key_read_failed', e, st);
    }
    _accountUid = key;
    _fileName = AppConfig.dbFileNameFor(key);
    await _migrateLegacyOnce(key);
  }

  /// 首次升级迁移：把旧版单库复制成按账号归属的新库文件名（源文件保留）。
  /// 关键顺序约定：
  /// - 启动时已知账号（[AppConfig.dbAccountKeyPref] 有值）→ 直接复制到该账号库，
  ///   并标记「旧库已被该账号接管」；
  /// - 启动时未知账号（升级后第一次启动、pref 尚无值）→ **不**复制到游客库。
  ///   否则游客库里会凭空出现上一个账号的全部数据，退出登录后又会全部显示出来，
  ///   等于把「数据不随账号切换」的 bug 换个位置复现。此时改为等登录成功后由
  ///   [_adoptForAccount] 把旧库复制给该账号。
  Future<void> _migrateLegacyOnce(int? key) async {
    final from = AppConfig.dbName;
    final to = _fileName;
    try {
      final dir = await getDatabasesPath().timeout(const Duration(seconds: 8));
      final legacyPath = p.join(dir, from);
      final targetPath = p.join(dir, to);
      final legacyExists = await File(legacyPath).exists();
      // copied：true=本次新复制 / false=目标库已存在或无需复制 / null=未复制
      bool? copied;
      if (legacyExists && key != null) {
        copied = await _copyDbFiles(legacyPath, targetPath);
        if (copied) await _markLegacyAdopted(key);
      }
      // 迁移结果写入远程日志（真机排查用），字段可区分「没有旧库 / 已迁移过 /
      // 本次复制成功 / 复制失败 / 等登录后接管」等状态。
      await ErrorReporter.instance.logError(
        'db_account_migrate',
        'legacy=${legacyExists ? 'present' : 'absent'}',
        null,
        context: {
          'dbVersion': AppConfig.dbVersion,
          'fromFile': from,
          'toFile': to,
          'accountKey': key ?? 0,
          'copied': '$copied',
          'mode': key == null ? 'defer_to_login' : 'copy_to_account',
          'targetExists': await File(targetPath).exists(),
          'sourceKept': legacyExists,
        },
      );
    } catch (e, st) {
      await ErrorReporter.instance.logError('db_account_migrate_failed', e, st);
    }
  }

  /// 标记旧版单库已被 [key] 账号接管（此后不再复制给其他账号）。
  Future<void> _markLegacyAdopted(int key) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setInt(AppConfig.dbLegacyAdoptedPref, key);
    } catch (e, st) {
      await ErrorReporter.instance.logError('db_legacy_adopt_flag', e, st);
    }
  }

  /// 读取旧版单库的接管标记（0 表示尚未被任何账号接管）。
  Future<int> _legacyAdoptedKey() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return sp.getInt(AppConfig.dbLegacyAdoptedPref) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 游客库是否已被接管过一次（同 [AppConfig.dbGuestAdoptedPref]）。
  Future<bool> _guestAdopted() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return sp.getBool(AppConfig.dbGuestAdoptedPref) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 标记游客库已被某个账号库接管（只允许接管一次）。
  Future<void> _markGuestAdopted() async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setBool(AppConfig.dbGuestAdoptedPref, true);
    } catch (e, st) {
      await ErrorReporter.instance.logError('db_guest_adopt_flag', e, st);
    }
  }

  /// 切换账号分库（方案 A：按账号分库 + 水位绑定账号）。
  /// [uid] 账号分库键（[AppConfig.accountKeyForPhone] 派生；null = 退出登录 → 游客库）。
  /// 返回 true 表示确实发生了切库；false 表示目标就是当前库（无需切换）。
  ///
  /// 步骤：① 通知同步层止血并等当前同步任务跑完 → ② 关闭旧库（等 in-flight 打开
  /// 完成，close 会把 -wal/-shm 归并清理）→ ③ 必要时把本机「未归属」数据
  /// （游客库 / 旧单库）复制给目标账号 → ④ 重置 in-flight Future 并按新路径重开 →
  /// ⑤ 通知同步层：新库 sync_lwm=0，下一次同步自动走 mergeSync 全量对账。
  Future<bool> switchAccount(int? uid) async {
    final targetName = AppConfig.dbFileNameFor(uid);
    if (targetName == _fileName) {
      // 已是目标库：仅同步内存键（例如键来源不同但文件名一致的情况）。
      if (uid != _accountUid) {
        _accountUid = uid;
        await _persistAccountKey(uid);
      }
      return false;
    }
    final oldName = _fileName;
    final oldKey = _accountUid;
    final gate = Completer<void>();
    var adoptResult = 'skip';
    var openResult = 'skip';
    try {
      // ① 止血：同步层取消定时器 + 置切库标记 + 等互斥锁空闲。
      //    必须放在挂闸门之前：此刻旧库仍然可读写，若先挂闸门，正在执行的
      //    同步任务在 db getter 上会被闸门挂住，止血等待要白等满 20 秒。
      try {
        await onBeforeSwitchAccount?.call();
      } catch (e, st) {
        await ErrorReporter.instance
            .logError('db_switch_before_hook_failed', e, st);
      }
      // 闸门：止血完成后才开始拦截 db 访问，直到新库就绪。
      _switchGate = gate;
      // ② 关闭旧库：必须等 in-flight 打开完成再 close，否则新库打开时旧的
      //    原生句柄仍持有文件，-wal 无法归并、后续 rename/备份都可能失败。
      await _closeCurrent();
      // ③ 首次接管：仅当目标库不存在且当前库是「未归属」库时才复制，
      //    账号库 → 账号库 一律不复制（防串号），既有目标库绝不覆盖。
      try {
        adoptResult = await _adoptForAccount(targetName, oldName, uid);
      } catch (e, st) {
        adoptResult = 'fail';
        await ErrorReporter.instance.logError('db_switch_adopt_failed', e, st);
      }
      // ④ 切到新路径：重置 in-flight Future（否则仍指向旧库），持久化账号键。
      _accountUid = uid;
      _fileName = targetName;
      _opening = null;
      await _persistAccountKey(uid);
      // ⑤ 提前打开新库（onCreate 建表 / onUpgrade 逐版本迁移）；失败不阻断，
      //    db getter 自带「重试一次 + 现场备份后重建空库」兜底。
      try {
        await _currentDb();
        openResult = 'ok';
      } catch (e, st) {
        openResult = 'fail';
        await ErrorReporter.instance.logError(
          'db_switch_open_failed',
          e,
          st,
          context: {'toFile': targetName},
        );
      }
    } finally {
      // 先放开闸门：⑥ 的同步层复位本身要读新库 settings，闸门未开会导致自锁。
      _switchGate = null;
      if (!gate.isCompleted) gate.complete();
      // ⑥ 解除止血必须无条件执行：关闭旧库 / 接管复制 / 持久化账号键 / 预开新库
      //    任何一步抛异常，都不能把同步层的 _accountSwitching 永久留在 true，
      //    否则 syncOnStart / _pushNow / 周期同步会被永久短路，表现为登录后全空白。
      try {
        await onAfterSwitchAccount?.call();
      } catch (e, st) {
        await ErrorReporter.instance
            .logError('db_switch_after_hook_failed', e, st);
      }
    }
    await ErrorReporter.instance.logError(
      'db_account_switched',
      'switch',
      null,
      context: {
        'dbVersion': AppConfig.dbVersion,
        'fromKey': oldKey ?? 0,
        'toKey': uid ?? 0,
        'fromFile': oldName,
        'toFile': targetName,
        'adopt': adoptResult,
        'open': openResult,
      },
    );
    return true;
  }

  /// 关闭当前库：等 in-flight 打开结果并 close（WAL 归并、释放文件句柄）。
  /// 关闭失败不阻断切库：新库是另一个文件，旧句柄由进程后续回收，此处仅留痕。
  Future<void> _closeCurrent() async {
    final opening = _opening;
    _opening = null;
    if (opening == null) return;
    try {
      final d = await opening.timeout(const Duration(seconds: 20));
      await d.close().timeout(const Duration(seconds: 10));
    } catch (e, st) {
      await ErrorReporter.instance.logError('db_switch_close_failed', e, st);
    }
  }

  /// 目标账号库首次建立时，用「未归属」数据接管一份副本。
  /// 复制顺序与一次性约束：
  /// 1) 旧版单库（升级前的历史数据）优先，且只允许被一个账号接管一次；
  /// 2) 其次才是游客库（登录前录的数据），同样只允许接管一次；
  /// 3) 账号库 → 账号库 一律不复制，避免把 A 的数据带进 B。
  Future<String> _adoptForAccount(
      String targetName, String sourceName, int? targetUid) async {
    final guestName = AppConfig.dbFileNameFor(null);
    final unowned =
        sourceName == guestName || sourceName == AppConfig.dbName;
    if (!unowned) return 'skip_account_db';
    final dir = await getDatabasesPath().timeout(const Duration(seconds: 8));
    final targetPath = p.join(dir, targetName);
    if (await File(targetPath).exists()) return 'skip_target_exists';

    // ① 旧版单库优先：仅当尚未被任何账号接管时复制，并置接管标记。
    final legacyPath = p.join(dir, AppConfig.dbName);
    if (await File(legacyPath).exists()) {
      final adoptedBy = await _legacyAdoptedKey();
      if (adoptedBy == 0) {
        final ok = await _copyDbFiles(legacyPath, targetPath);
        if (ok) {
          final key = targetUid;
          if (key != null) await _markLegacyAdopted(key);
          return 'copied_legacy';
        }
        return 'skip_copy_failed';
      }
    }

    // ② 其次接管游客库（只允许一次）。
    if (await _guestAdopted()) return 'skip_already_adopted';
    final sourcePath = p.join(dir, sourceName);
    if (!await File(sourcePath).exists()) return 'skip_no_source';
    final ok = await _copyDbFiles(sourcePath, targetPath);
    if (ok) await _markGuestAdopted();
    return ok ? 'copied:$sourceName' : 'skip_copy_failed';
  }

  /// 复制库文件（主文件 + -wal/-journal）。只复制，源文件始终保留（回滚点）；
  /// 目标已存在时直接跳过，绝不覆盖任何既有库文件。
  Future<bool> _copyDbFiles(String sourcePath, String targetPath) async {
    if (p.equals(sourcePath, targetPath)) return false;
    final src = File(sourcePath);
    if (!await src.exists()) return false;
    final dst = File(targetPath);
    if (await dst.exists()) return false;
    await dst.parent.create(recursive: true);
    await src.copy(targetPath);
    for (final suffix in ['-wal', '-journal']) {
      final side = File('$sourcePath$suffix');
      if (await side.exists()) {
        try {
          await side.copy('$targetPath$suffix');
        } catch (_) {
          // 附属文件复制失败不影响主文件可用（仅可能丢最后若干未合并页）。
        }
      }
    }
    return true;
  }

  /// 持久化「上次登录账号的分库键」：退出登录时移除，启动时据此选择库文件。
  Future<void> _persistAccountKey(int? uid) async {
    try {
      final sp = await SharedPreferences.getInstance();
      if (uid == null || uid == 0) {
        await sp.remove(AppConfig.dbAccountKeyPref);
      } else {
        await sp.setInt(AppConfig.dbAccountKeyPref, uid);
      }
    } catch (e, st) {
      await ErrorReporter.instance
          .logError('db_account_key_write_failed', e, st);
    }
  }

  // DB 打开统一入口：一次成功返回；失败时先短暂等待（让原生 SQLite 释放文件锁 /
  // 平台通道残留调用收敛）重试一次，仍失败再备份现场重建空库兜底。
  // 覆盖三星 Android 16 上：1) 平台通道挂起（openDatabase 永不返回）——
  //    用 timeout 打断；2) 数据库文件损坏 / CANTOPEN——rename 备份后重建；
  //    3) 迁移失败——原文件备份保留，重建新库后应用可继续使用。
  // 注意：Dart 侧 timeout 只是打断 Future，原生 open 可能仍在执行并持有文件锁，
  // 立刻 rename 会失败。因此先 sleep 再重试一次，仍失败才进入 _recoverDb。
  Future<Database> _openWithRecovery() async {
    try {
      return await _open();
    } catch (e, st) {
      ErrorReporter.instance.logError('db_open_failed', e, st,
          context: await _dbDiagContext(L10n.instance.t('database_failed_to')));
      try {
        // 给原生 SQLite 释放锁 / 平台通道收敛留时间，三星上偶发一次可恢复。
        await Future.delayed(Duration(milliseconds: 800));
        return await _open();
      } catch (e2, st2) {
        ErrorReporter.instance.logError('db_open_failed_retry', e2, st2,
            context: await _dbDiagContext(L10n.instance.t('database_retry_failed')));
        final recovered = await _recoverDb(e2);
        if (recovered != null) return recovered;
        rethrow;
      }
    }
  }

  // 收集 DB 诊断上下文：getDatabasesPath 值、主文件与 -wal/-shm/-journal 的
  // 存在性与大小、当前 dbVersion、DB 目录是否存在。供 db_open_failed /
  // db_recover_failed / db_query_failed 日志远程定位使用。
  // 任何一步失败都不抛异常，仅返回已收集到的字段。
  Future<Map<String, Object?>> _dbDiagContext(String note) async {
    final ctx = <String, Object?>{
      'note': note,
      'dbVersion': AppConfig.dbVersion,
      'accountUid': _accountUid ?? 0,
      'dbFile': _fileName,
    };
    try {
      final dir = await getDatabasesPath().timeout(Duration(seconds: 8));
      ctx['databasesPath'] = dir;
      final dbPath = p.join(dir, _fileName);
      ctx['dbPath'] = dbPath;
      final f = File(dbPath);
      ctx['dbExists'] = await f.exists();
      if (ctx['dbExists'] == true) {
        ctx['dbSizeBytes'] = (await f.length()).toString();
      }
      for (final suffix in ['-wal', '-shm', '-journal']) {
        final side = File('$dbPath$suffix');
        final exists = await side.exists();
        ctx['side$suffix'] = exists;
        if (exists) ctx['side${suffix}SizeBytes'] = (await side.length()).toString();
      }
    } catch (e, st) {
      ctx['diagCollectError'] = '$e';
      ctx['diagCollectStack'] =
          st.toString().split('\n').take(3).join('\n');
    }
    return ctx;
  }

  // 重建兜底：把当前 DB 文件（含 -wal/-shm/-journal）改名保留现场（.corrupt_<ts>），
  // 再重新 _open() 让 onCreate 全量建表，得到可用的全新空库。
  // 原数据仍留在同目录 .corrupt_ 文件内，可通过「数据管理 → 导入备份」恢复。
  // rename 失败（原生句柄未释放 / 只读）时按文件逐个重试，并如实记录失败项，
  // 让远程日志能区分「备份未生成」与「重建失败」两个阶段。
  Future<Database?> _recoverDb(Object cause) async {
    var backupPath = '';
    final renameResults = <String, String>{};
    try {
      final dir = await getDatabasesPath().timeout(Duration(seconds: 8));
      final dbPath = p.join(dir, _fileName);
      final ts = DateTime.now().millisecondsSinceEpoch;
      backupPath = '$dbPath.corrupt_$ts';
      final f = File(dbPath);
      if (await f.exists()) {
        // 备份（rename 即备份：SQLite 打开新库前旧文件被移走，现场完整保留）
        // 失败则等待重试：三星上原生 open 可能刚被 timeout 打断但句柄未释放。
        renameResults['main'] = await _renameWithRetry(f, backupPath);
        for (final suffix in ['-wal', '-shm', '-journal']) {
          final side = File('$dbPath$suffix');
          if (await side.exists()) {
            renameResults[suffix] =
                await _renameWithRetry(side, '$backupPath$suffix');
          }
        }
      }
      // 重建空库（onCreate 全量建表，保证后续查询可用）；重建后立即验证可查询。
      final sw = Stopwatch()..start();
      final rebuilt = await _open();
      sw.stop();
      try {
        await rebuilt.rawQuery('SELECT 1');
      } catch (ve, vst) {
        ErrorReporter.instance.logError('db_recover_verify_failed', ve, vst,
            context: await _dbDiagContext(L10n.instance.t('database_verify_after_rebuild_failed')));
        rethrow;
      }
      ErrorReporter.instance.logError('db_recover_ok', 'recovered', null,
          context: {
        'cause': '$cause',
        'backupPath': backupPath,
        'renameResults': renameResults.toString(),
        'rebuiltMs': sw.elapsedMilliseconds,
        'dbVersion': AppConfig.dbVersion,
      });
      return rebuilt;
    } catch (e2, st2) {
      ErrorReporter.instance.logError('db_recover_failed', e2, st2,
          context: await _dbDiagContext(L10n.instance.t('database_fallback_rebuild')));
      return null;
    }
  }

  // rename 带重试：文件可能被原生 SQLite 句柄短暂占用（三星 openDatabase 被
  // timeout 打断后原生调用尚未释放），失败等待 500ms 重试，最多 3 次。
  Future<String> _renameWithRetry(File f, String target) async {
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        await f.rename(target);
        return 'ok(attempt=$attempt)';
      } catch (e) {
        if (attempt == 3) return 'fail: $e';
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }
    return 'fail';
  }

  // ============================================================
  // 异常分类：把 sqflite 抛出的 DatabaseException 归入 4 类业务异常。
  // SQLite 原生错误码：11=CORRUPT 26=NOTADB（损坏）；
  // 19=CONSTRAINT（约束冲突）；8=READONLY 13=FULL 14=CANTOPEN（权限/空间）。
  // ============================================================
  DbException _classify(DatabaseException e) {
    final code = e.getResultCode();
    if (code != null) {
      if (code == 11 || code == 26) return DbCorruptException();
      if (code == 19) return DbConstraintException();
      if (code == 8 || code == 13 || code == 14) return DbPermissionException();
    }
    final msg = e.toString();
    if (msg.contains('corrupt') ||
        msg.contains('not a database') ||
        msg.contains('database is malformed')) {
      return DbCorruptException();
    }
    if (msg.contains('constraint') || msg.contains('UNIQUE')) {
      return DbConstraintException();
    }
    if (msg.contains('readonly') ||
        msg.contains('full') ||
        msg.contains('permission') ||
        msg.contains('disk I/O')) {
      return DbPermissionException();
    }
    return DbException(L10n.instance.t('database_op_failed', args: {'v0': msg}));
  }

  // 统一执行入口：捕获 DatabaseException 并分类抛出中文业务异常。
  // 诊断增强：任何查询失败都留痕 db_query_failed（含表名 / 结果码 / 堆栈 /
  // dbVersion）；对非约束类错误（三星偶发 readonly / disk I/O / 瞬时锁等）
  // 自动间隔 200ms 重试一次，尽量在业务层消化瞬时抖动，减少页面报错。
  Future<T> _guard<T>(Future<T> Function() action, {String? table}) async {
    try {
      return await action();
    } on DatabaseException catch (e) {
      final code = e.getResultCode();
      // 约束冲突（用户输入问题）与损坏（重试无意义）不重试，直接分类抛出。
      final transient = code != 11 && code != 26 && code != 19;
      if (transient) {
        try {
          await Future.delayed(const Duration(milliseconds: 200));
          return await action();
        } on DatabaseException catch (e2) {
          ErrorReporter.instance.logError('db_query_failed', e2, null,
              context: {
            'table': table ?? '-',
            'resultCode': '${e2.getResultCode()}',
            'dbVersion': AppConfig.dbVersion,
            'retried': true,
          });
          throw _classify(e2);
        } catch (other) {
          rethrow;
        }
      }
      ErrorReporter.instance.logError('db_query_failed', e, null,
          context: {
            'table': table ?? '-',
            'resultCode': '$code',
            'dbVersion': AppConfig.dbVersion,
            'retried': false,
          });
      throw _classify(e);
    }
  }

  // ============================================================
  // 公共 CRUD 工具函数：把重复的 查/增/改/删 样板收敛到这里。
  //  - _all / _one：通用查询
  //  - _insert / _insertSync：插入（Sync 版补 updated_at + 触发同步通知）
  //  - _updateById / _updateByWhere / _updateSyncById：更新（0 行按需报记录不存在）
  //  - _deleteById / _deleteByWhere / _deleteSyncById：删除（级联删除用 ByWhere，允许 0 行）
  // 同步范围表（带 updated_at/tombstone/notify）：customers/projects/payments/
  // quotes/pending_collections/milestones/contracts，务必走 Sync 版。
  // ============================================================

  Future<List<Map<String, Object?>>> _all(
    String table, {
    String? where,
    List<Object?>? whereArgs,
    String? orderBy,
    int? limit,
  }) async {
    final d = await db;
    return _guard(
      () => d.query(table,
          where: where, whereArgs: whereArgs, orderBy: orderBy, limit: limit),
      table: table,
    );
  }

  Future<Map<String, Object?>?> _one(
    String table, {
    String? where,
    List<Object?>? whereArgs,
  }) async {
    final rows = await _all(table, where: where, whereArgs: whereArgs, limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  // 普通插入（无 updated_at / 无同步通知），返回自增 id。
  Future<int> _insert(String table, Map<String, Object?> data) async {
    final d = await db;
    return _guard(() => d.insert(table, data), table: table);
  }

  // 同步表插入：自动补 updated_at 并触发同步通知。
  Future<int> _insertSync(String table, Map<String, Object?> data) async {
    final id = await _insert(table, {...data, 'updated_at': now()});
    _notify();
    return id;
  }

  // 普通按 id 更新；影响 0 行时按 strict 决定是否抛「记录不存在」。
  Future<void> _updateById(
    String table,
    Map<String, Object?> data,
    int id, {
    bool strict = true,
  }) async {
    final d = await db;
    final n = await _guard(
        () => d.update(table, data, where: 'id=?', whereArgs: [id]),
        table: table);
    if (n == 0 && strict) throw DbNotFoundException();
  }

  // 按条件更新（settle / 回复合并等场景，允许命中 0 行不报错）。
  Future<void> _updateByWhere(
    String table,
    Map<String, Object?> data, {
    required String where,
    required List<Object?> whereArgs,
  }) async {
    final d = await db;
    await _guard(() => d.update(table, data, where: where, whereArgs: whereArgs),
        table: table);
  }

  // 同步表更新：补 updated_at 并触发同步通知。
  Future<void> _updateSyncById(
      String table, Map<String, Object?> data, int id) async {
    await _updateById(table, {...data, 'updated_at': now()}, id);
    _notify();
  }

  // 普通按 id 删除；影响 0 行时按 strict 决定是否抛「记录不存在」。
  Future<void> _deleteById(
    String table,
    int id, {
    bool strict = true,
  }) async {
    final d = await db;
    final n = await _guard(() => d.delete(table,
        where: 'id=?', whereArgs: [id]), table: table);
    if (n == 0 && strict) throw DbNotFoundException();
  }

  // 按条件删除（级联清理用，允许命中 0 行不报错）。
  Future<void> _deleteByWhere(
    String table, {
    required String where,
    required List<Object?> whereArgs,
  }) async {
    final d = await db;
    await _guard(() => d.delete(table, where: where, whereArgs: whereArgs),
        table: table);
  }

  // 同步表删除：删除 + 记墓碑 + 触发同步通知。
  Future<void> _deleteSyncById(String table, int id) async {
    await _deleteById(table, id);
    await addTombstone(table, id);
    _notify();
  }

  // ============================================================
  // 打开 / 建库 / 版本迁移
  // ============================================================
  Future<Database> _open() async {
    final sw = Stopwatch()..start();
    // getDatabasesPath 也是平台通道调用，三星上同样可能挂起，必须与 openDatabase
    // 一样有超时保护；否则页面会停留在无限加载（三态兜底无法触发）。
    final dir = await getDatabasesPath().timeout(const Duration(seconds: 8));
    final path = p.join(dir, _fileName);
    try {
      final d = await openDatabase(
      path,
      version: AppConfig.dbVersion,
      onCreate: (db, version) async {
        await _createCoreTables(db);
        await _createUsers(db);
        await _createFeedbacks(db);
        await _createInvitees(db);
        await _createWithdrawals(db);
        await _createRecharges(db);
        await _createQuotes(db);
        await _createPendingCollections(db);
        await _createMilestones(db);
        await _createLedgerEntries(db);
        await _createContracts(db);
        await _createSubscriptionOrders(db);
        await _createTags(db);
        // tag_items 行业 / 来源标签字典表（v1.43.5）：v19 迁移建表，初始建表必须同步，
        // 否则全新安装（onCreate 不走 onUpgrade）的库缺表，同步通道查询抛 no such table。
        await _createTagItems(db);
        // project_costs 项目成本表（v1.47.4 / db v24）：v24 迁移建表，初始建表必须同步，
        // 否则全新安装的库缺表，看板成本统计 / 同步通道查询抛 no such table。
        await _createProjectCosts(db);
        // attachments 附件表（v1.48.0 / db v25）：v25 迁移建表，初始建表必须同步，
        // 否则全新安装的库缺表，项目/合同附件查询与同步通道抛 no such table。
        await _createAttachments(db);
        await _ensureSchema(db);
      },
      // 打开数据库后的幂等结构自愈（v1.43.2）：历史版本的 onCreate 建表语句未与
      // 迁移链最终结构同步，全新安装（onCreate 不走 onUpgrade）的库会缺
      // sync_tombstones 墓碑表，且 payments / pending_collections / milestones /
      // contracts 缺 updated_at 列。删除客户 / 项目要写墓碑，直接抛「表不存在」
      // 使整个删除失败，表现为「操作未能完成，请稍后重试」。此处每次打开都补齐，
      // 存量库与新库一并修复，无需提升 dbVersion。
      onOpen: (db) async {
        await _ensureSchema(db);
      },
      // 逐版本迁移（if(oldVersion<X) 保证老用户数据不丢、每个版本只补差量）：
      // 新增未来版本时，只需在下方追加 if(oldVersion<N+1){ await _migrateToVN+1(db); }，
      // 并在对应迁移函数内用 PRAGMA table_info 探测列后再 ALTER。
      // 迁移统一走 _runMigration：集中管理全部历史版本差量路径 + 事务回滚保护 + 日志留痕。
      onUpgrade: (db, oldVersion, newVersion) async {
        await _runMigration(db, oldVersion, newVersion);
      },
      // 降级保护（v1.23.0）：本地数据库版本高于当前应用可处理版本（例如用户回退安装
      // 旧 APK）时，绝不执行任何 DDL / 数据改动，直接拒绝打开，避免新版数据结构被
      // 旧版代码误操作破坏。用户如需回退旧版，应先在新版「数据管理」导出备份。
      onDowngrade: (db, oldVersion, newVersion) async {
        throw DbException(
          L10n.instance.t('i18n_470', args: {'v0':'$oldVersion', 'v1':'$newVersion'}) +
          L10n.instance.t('i18n_087'),
        );
      },
      ).timeout(const Duration(seconds: 12));
      sw.stop();
      ErrorReporter.instance.logError('db_open_ok', 'opened', null,
          context: {
            'openMs': sw.elapsedMilliseconds,
            'dbPath': path,
            'dbVersion': AppConfig.dbVersion,
          });
      return d;
    } catch (e, st) {
      sw.stop();
      ErrorReporter.instance.logError('db_open_failed_inner', e, st,
          context: {
            'openMs': sw.elapsedMilliseconds,
            'dbVersion': AppConfig.dbVersion,
            'dbPath': path,
          });
      rethrow;
    }
  }

  // 迁移成功/失败日志的 settings 键（保留最近若干条，便于排查版本升级问题）。
  static const String _kDbMigrationLogKey = 'db_migration_log';

  // 迁移统一入口：按 oldVersion 逐级补齐到 newVersion，保证「任意历史版本（v1~v13…）
  // 升级到当前版本」都有对应的差量迁移路径，绝不会因跨多个版本而跳版本。
  // 迁移在 Android SQLiteOpenHelper 为 onUpgrade 包裹的事务内执行：任一步骤失败会
  // 整体回滚，schema 保持升级前版本、业务数据完好，应用下次打开可再次重试；
  // 成功/失败都会写入 settings 留痕（db_migration_log）。
  Future<void> _runMigration(Database db, int oldVersion, int newVersion) async {
    try {
      if (oldVersion < 2) await _createUsers(db);
      if (oldVersion < 3) await _createFeedbacks(db);
      if (oldVersion < 4) await _createInvitees(db);
      if (oldVersion < 5) await _createWithdrawals(db);
      if (oldVersion < 6) await _createRecharges(db);
      if (oldVersion < 7) await _migrateToV7(db);
      if (oldVersion < 8) await _migrateToV8(db);
      if (oldVersion < 9) await _migrateToV9(db);
      if (oldVersion < 10) await _migrateToV10(db);
      if (oldVersion < 11) await _migrateToV11(db);
      if (oldVersion < 12) await _migrateToV12(db);
      if (oldVersion < 13) await _migrateToV13(db);
      if (oldVersion < 14) await _migrateToV14(db);
      if (oldVersion < 15) await _migrateToV15(db);
      if (oldVersion < 16) await _migrateToV16(db);
      if (oldVersion < 17) await _migrateToV17(db);
      if (oldVersion < 18) await _migrateToV18(db);
      if (oldVersion < 19) await _migrateToV19(db);
      if (oldVersion < 20) await _migrateToV20(db);
      if (oldVersion < 21) await _migrateToV21(db);
      if (oldVersion < 22) await _migrateToV22(db);
      if (oldVersion < 23) await _migrateToV23(db);
      if (oldVersion < 24) await _migrateToV24(db);
      if (oldVersion < 25) await _migrateToV25(db);
      if (oldVersion < 26) await _migrateToV26(db);
      await _appendMigrationLog(db, L10n.instance.t('i18n_333', args: {'v0':'$oldVersion', 'v1':'$newVersion', 'v2':'$now'}));
    } catch (e, st) {
      // 记录失败日志后抛出统一中文异常；平台事务回滚后数据库保持旧版本与全部数据，
      // 上层（AppState.load）可感知并提示用户重试，不会静默损坏数据。
      try {
        await _appendMigrationLog(db, L10n.instance.t('i18n_205', args: {'v0':'$oldVersion', 'v1':'$newVersion', 'v2':'$now', 'v3':'$e', 'v4':'$st'}));
      } catch (_) {}
      throw DbException(
        L10n.instance.t('i18n_401', args: {'v0':'$oldVersion', 'v1':'$newVersion'}) +
        L10n.instance.t('i18n_585', args: {'v0':'$e'}),
      );
    }
  }

  Future<void> _appendMigrationLog(Database db, String line) async {
    final rows = await db.query('settings',
        where: 'key=?', whereArgs: [_kDbMigrationLogKey], orderBy: 'rowid DESC', limit: 5);
    final prev = rows.isEmpty ? '' : '${rows.first['value']}\n';
    await db.insert('settings', {'key': _kDbMigrationLogKey, 'value': '$prev$line'},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // 核心业务表（customers / projects / payments / settings）。
  // onCreate 与 onOpen 的幂等结构自愈共用：全部使用 CREATE TABLE IF NOT EXISTS，
  // 表已存在时零副作用，表缺失时按当前最新结构建表。
  Future<void> _createCoreTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS customers(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        contact TEXT,
        note TEXT,
        industry TEXT,
        source TEXT,
        location TEXT,
        last_contact_at INTEGER DEFAULT 0,
        created_at INTEGER,
        updated_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS projects(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER,
        title TEXT,
        status INTEGER,
        note TEXT,
        amount_total INTEGER DEFAULT 0,
        created_at INTEGER,
        updated_at INTEGER,
        due_date INTEGER DEFAULT 0,
        remind_at INTEGER DEFAULT 0,
        progress INTEGER DEFAULT 0,
        deliver_date INTEGER DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS payments(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        type INTEGER,
        type_label TEXT,
        paid_at INTEGER,
        note TEXT,
        reconciled INTEGER DEFAULT 0, -- 已/未对账标记（0 未对账 / 1 已对账，默认 0）
        quote_id INTEGER -- 关联报价单 id（可空，未关联时为 NULL）
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS settings(
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
  }

  // v2 新增：本地账号表
  Future<void> _createUsers(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS users(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        phone TEXT UNIQUE NOT NULL,
        pass_hash TEXT NOT NULL,
        nickname TEXT,
        is_pro INTEGER DEFAULT 0,
        pro_expire_at INTEGER,
        created_at INTEGER
      )
    ''');
  }

  // v3 新增：意见反馈表（Bug / 建议 / 其他）
  Future<void> _createFeedbacks(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS feedbacks(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        type INTEGER,
        content TEXT,
        contact TEXT,
        created_at INTEGER,
        server_id INTEGER,
        reply TEXT,
        replied_at INTEGER,
        synced INTEGER DEFAULT 1
      )
    ''');
  }

  // v4 新增：推广活动 - 被邀请人表（本地记账，手动确认）
  Future<void> _createInvitees(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS invitees(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        inviter_user_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        phone TEXT,
        invited_at INTEGER,
        paid INTEGER DEFAULT 0,
        pay_amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        rebate INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        paid_at INTEGER
      )
    ''');
  }

  // v5 新增：钱包提现记录表（申请登记 + 人工/自动打款）
  Future<void> _createWithdrawals(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS withdrawals(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER NOT NULL DEFAULT 0, -- 金额单位：分，禁止 double
        method INTEGER NOT NULL,
        account_name TEXT,
        account_no TEXT,
        status INTEGER DEFAULT 0,
        created_at INTEGER,
        note TEXT
      )
    ''');
  }

  // v6 新增：钱包充值记录表（出示收款码 + 手动确认到账 / 自动回调）
  Future<void> _createRecharges(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS recharges(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER NOT NULL DEFAULT 0, -- 金额单位：分，禁止 double
        method INTEGER NOT NULL,
        status INTEGER DEFAULT 0,
        created_at INTEGER,
        note TEXT
      )
    ''');
  }

  // v7 新增：报价单历史表；v8 扩展 simple/full 类型三列；v9 新增 customer_id 列 + 金额改分；
  // v1.21.0 状态流转（status）+ 模板（is_template）+ 同步 updated_at。
  Future<void> _createQuotes(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS quotes(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        customer_id INTEGER,
        title TEXT,
        tax_rate REAL DEFAULT 0,
        lines_json TEXT,
        total INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        created_at INTEGER,
        quote_type TEXT DEFAULT 'full',
        note TEXT,
        tax_include INTEGER DEFAULT 1,
        status INTEGER DEFAULT 0,
        is_template INTEGER DEFAULT 0,
        updated_at INTEGER,
        image_path TEXT
      )
    ''');
  }

  // v9 新增：待收款记录表（报价转待收款 / 项目待收尾款）
  Future<void> _createPendingCollections(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_collections(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        quote_id INTEGER,
        customer_id INTEGER,
        title TEXT,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        due_date INTEGER DEFAULT 0,
        status INTEGER DEFAULT 0,
        created_at INTEGER,
        settled_at INTEGER
      )
    ''');
  }

  // v9 新增：项目里程碑 / 阶段表
  Future<void> _createMilestones(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS milestones(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        name TEXT,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        due_date INTEGER DEFAULT 0, -- 到期日期（ms 时间戳，0=未设置）
        done INTEGER DEFAULT 0,
        created_at INTEGER
      )
    ''');
  }

  // v23 新增：日常记账表（与项目收款解耦，但「项目支出」可挂 project_id）。
  Future<void> _createLedgerEntries(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ledger_entries(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        kind INTEGER DEFAULT 0, -- 0=支出 / 1=收入
        category TEXT,
        note TEXT,
        project_id INTEGER DEFAULT 0, -- 关联项目 id，0=未挂项目
        entry_date INTEGER, -- 记账日期（ms，当天 0 点时间戳）
        created_at INTEGER,
        updated_at INTEGER DEFAULT 0,
        _deleted INTEGER DEFAULT 0
      )
    ''');
  }

  // v9 新增：发票记录表（v10 起被 contracts 替代，仅 v9 迁移阶段使用）
  Future<void> _createInvoices(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS invoices(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        target TEXT,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        project_id INTEGER,
        status INTEGER DEFAULT 0,
        issued_at INTEGER,
        invoice_no TEXT,
        note TEXT
      )
    ''');
  }

  // v10 新增：合同/协议记录表（替代 v9 的 invoices）
  Future<void> _createContracts(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS contracts(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        target TEXT,
        amount INTEGER DEFAULT 0, -- 金额单位：分，禁止 double
        project_id INTEGER,
        status INTEGER DEFAULT 0,
        signed_at INTEGER,
        contract_no TEXT,
        note TEXT
      )
    ''');
  }

  // v10 迁移：invoices 废弃→contracts 替换。状态映射（draft→草稿/issued→已签/voided→完成），
  // 存量行拷入后删旧表。注意迁移期金额为旧「元」，到 v9 已统一为「分」。
  Future<void> _migrateToV10(Database db) async {
    await _createContracts(db);
    final rows = await db.query('invoices');
    if (rows.isNotEmpty) {
      final b = db.batch();
      for (final r in rows) {
        final oldStatus = (r['status'] as int?) ?? 0;
        final newStatus = switch (oldStatus) {
          1 => 1, // issued -> signed
          2 => 2, // voided -> done
          _ => 0, // draft -> draft
        };
        b.insert('contracts', {
          'id': r['id'],
          'target': r['target'],
          'amount': r['amount'],
          'project_id': r['project_id'],
          'status': newStatus,
          'signed_at': r['issued_at'],
          'contract_no': r['invoice_no'],
          'note': r['note'],
        });
      }
      await b.commit(noResult: true);
    }
    await db.execute('DROP TABLE IF EXISTS invoices');
  }

  // v11 迁移：核心同步表补 updated_at 列 + 新增 sync_tombstones 墓碑表
  // （table + row_id + deleted_at，供增量同步回传删除操作）。
  Future<void> _migrateToV11(Database db) async {
    for (final t in ['customers', 'payments', 'quotes', 'pending_collections', 'milestones', 'contracts']) {
      final cols = await db.rawQuery('PRAGMA table_info($t)');
      if (!cols.any((c) => c['name'] == 'updated_at')) {
        await db.execute('ALTER TABLE $t ADD COLUMN updated_at INTEGER');
      }
    }
    await _createSyncTombstones(db);
  }

  // 墓碑表（sync_tombstones）：记录本地删除操作，供增量同步回传删除。
  // 幂等创建，供 onCreate / onOpen 自愈 / v11 迁移共用；此前只写在 v11 迁移里，
  // 导致全新安装（onCreate 不走 onUpgrade）的库缺表，删除客户 / 项目必失败。
  Future<void> _createSyncTombstones(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_tombstones(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        table_name TEXT NOT NULL,
        row_id INTEGER NOT NULL,
        deleted_at INTEGER
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_tomb_table ON sync_tombstones(table_name)');
  }

  // ═══ Schema 审计清单（防复发机制）════════════════════════════════════════
  // 核心原则：新装库只走 onCreate + _ensureSchema（不触发 onUpgrade），因此迁移链里
  // CREATE / ALTER 出的结构必须同时在 onCreate 建表路径或 _ensureSchema 自愈路径存在，
  // 否则新库结构落后于老升级库（同类历史问题：tag_items 缺表 / tags 缺 updated_at /
  // v14 索引缺失）。
  //
  // 表 → 建表函数 → 覆盖路径：
  //   customers/projects/payments/settings  _createCoreTables   onCreate + _ensureSchema②
  //   users                                 _createUsers        onCreate + _ensureSchema②
  //   feedbacks                             _createFeedbacks    onCreate + _ensureSchema②
  //   invitees                              _createInvitees     onCreate + _ensureSchema②
  //   withdrawals                           _createWithdrawals  onCreate + _ensureSchema②
  //   recharges                             _createRecharges    onCreate + _ensureSchema②
  //   quotes                                _createQuotes       onCreate + _ensureSchema②
  //   pending_collections                   _createPendingCollections onCreate + _ensureSchema②
  //   milestones                            _createMilestones   onCreate + _ensureSchema②
  //   contracts                             _createContracts    onCreate + _ensureSchema②
  //   subscription_orders                   _createSubscriptionOrders onCreate + _ensureSchema②
  //   tags / customer_tags                  _createTags         onCreate + _ensureSchema②
  //   tag_items                             _createTagItems     onCreate + _ensureSchema②（曾漏：只存在于 _migrateToV19）
  //   ledger_entries                        _createLedgerEntries onCreate + _ensureSchema②
  //   sync_tombstones                       _createSyncTombstones _ensureSchema①（onCreate 经由 _ensureSchema）
  //   invoices                              仅 v9 建 / v10 删（历史残留，新库不建）
  //
  // 列补丁（迁移链 ALTER → 新库兜底）：
  //   v7  payments.type_label                       → _createCoreTables 已含
  //   v8  quotes.quote_type/note/tax_include        → _createQuotes 已含
  //   v9  x100 重建 + quotes.customer_id + projects.due_date/remind_at → 建表函数已含
  //   v11 customers/payments/quotes/pending_collections/milestones/contracts.updated_at
  //       → payments/pending_collections/milestones/contracts 由 needUpdatedAt 自愈兜底
  //   v12 feedbacks.server_id/reply/replied_at/synced → _createFeedbacks 已含
  //   v13 customers.industry/source/location/last_contact_at/updated_at；
  //       quotes.updated_at/status/is_template       → 建表函数已含
  //   v15 projects.progress/deliver_date；quotes.image_path → 建表函数已含
  //   v16 payments.reconciled/quote_id               → _createCoreTables 已含
  //   v20 tags.updated_at                            → _createTags 已含
  //   v21 tag_items.updated_at                       → _createTagItems 已含；
  //       customer_tags 重建（补 id 列）              → 建表已含 + _ensureSchema④ 自愈
  //   v22 milestones.due_date                        → _createMilestones 已含
  //
  // 索引：
  //   v11 idx_tomb_table  → _createSyncTombstones 已含（_ensureSchema①）
  //   v14 8 个高频查询索引 → _ensureSchema 幂等补建（曾漏：新库缺索引仅损失性能）
  //
  // 种子：
  //   v18/v20 tags 预设 6 条 → _createTags → _seedTags（onCreate 与自愈均执行，幂等）
  //
  // 新增版本自检清单（对照本清单）：
  //   1) 新表：加建表函数，并同步加入 onCreate 列表与 _ensureSchema 第 2 步；
  //   2) 新列：建表 SQL 同步补列；历史列若由迁移 ALTER 引入，需确认新库兜底
  //      （建表 SQL 含 / needUpdatedAt 自愈 / 显式探测补列），缺一即复发；
  //   3) 新索引：_migrateToV* 与 _ensureSchema 同步 CREATE INDEX IF NOT EXISTS；
  //   4) 种子：_seed 类在 onCreate 与迁移链均执行且幂等。
  // ═══════════════════════════════════════════════════════════════════════

  // 关键列补丁契约（结构自愈第 3 步基准）：表名 -> {列名: ALTER ADD 的 DDL 类型}。
  // 覆盖历史上所有由迁移链 ALTER 引入、但可能因「onCreate 未同步 / user_version 已到
  // 顶不再触发 onUpgrade」而缺失的列。逐项幂等：先探测列存在再 ADD，重复执行零副作用。
  static const Map<String, Map<String, String>> _patchColumns = {
    'customers': {
      'industry': 'TEXT',
      'source': 'TEXT',
      'location': 'TEXT',
      'last_contact_at': 'INTEGER DEFAULT 0',
      'updated_at': 'INTEGER',
    },
    'projects': {
      'note': 'TEXT',
      'updated_at': 'INTEGER',
      'progress': 'INTEGER DEFAULT 0',
      'deliver_date': 'INTEGER DEFAULT 0',
    },
    'payments': {
      'type_label': 'TEXT',
      'updated_at': 'INTEGER',
      'reconciled': 'INTEGER DEFAULT 0',
      'quote_id': 'INTEGER',
    },
    'quotes': {
      'customer_id': 'INTEGER',
      'quote_type': "TEXT DEFAULT 'full'",
      'note': 'TEXT',
      'tax_include': 'INTEGER DEFAULT 1',
      'status': 'INTEGER DEFAULT 0',
      'is_template': 'INTEGER DEFAULT 0',
      'updated_at': 'INTEGER',
      'image_path': 'TEXT',
    },
    'pending_collections': {'updated_at': 'INTEGER'},
    'milestones': {'updated_at': 'INTEGER', 'due_date': 'INTEGER DEFAULT 0'},
    'contracts': {'updated_at': 'INTEGER'},
    'tag_items': {'updated_at': 'INTEGER'},
    'tags': {'updated_at': 'INTEGER'},
  };

  // 结构自愈（v1.43.2）：统一保证「只在迁移链里增补过」的表 / 列在任意来源的库上
  // 都存在。历史遗留根因：onCreate 的建表语句未与迁移链最终结构保持同步，而全新
  // 安装只走 onCreate（不触发 onUpgrade 的 ALTER / CREATE），于是新库缺
  // sync_tombstones 表，且 payments / pending_collections / milestones / contracts
  // 缺 updated_at 列。前者让删除客户 / 项目（删除链写墓碑）必然失败，后者让这些表
  // 经同步通道写入时报「no such column: updated_at」。
  // 幂等：先探测再补，重复执行无副作用；同时覆盖存量老库与全新库。
  Future<void> _ensureSchema(Database db) async {
    // 1) 墓碑表：删除客户 / 项目 / 报价时写入。历史版本的 onCreate 建表语句漏建该表，
    //    导致删除整链在写墓碑时抛「no such table」，表现为「操作未能完成，请稍后重试」。
    await _createSyncTombstones(db);
    // 2) 核心业务表 + 其余业务表：各建表函数内部均为 CREATE TABLE IF NOT EXISTS，
    //    表已存在时零副作用；表缺失时按当前最新结构补齐（历史版本 onCreate 曾漏建
    //    tags / customer_tags / subscription_orders 等表，会让删除 / 同步链同样失败）。
    await _createCoreTables(db);
    await _createUsers(db);
    await _createFeedbacks(db);
    await _createInvitees(db);
    await _createWithdrawals(db);
    await _createRecharges(db);
    await _createQuotes(db);
    await _createPendingCollections(db);
    await _createMilestones(db);
    await _createLedgerEntries(db);
    await _createContracts(db);
    await _createSubscriptionOrders(db);
    // attachments 附件表（v1.48.0 / db v25）：v25 迁移建表，初始建表必须同步，
    // 否则老库经迁移链建表、新装库经 onCreate 建表后，此处幂等补建兜底，
    // 保证任意来源的库都具备该表（同步通道查询不抛 no such table）。
    await _createAttachments(db);
    // records 通用记录表（v1.49.11 / db v26）：幂等补建兜底，保证任意来源的库都具备该表。
    await _createRecords(db);
    // 3) 补齐历史库缺失的关键列（同步写入路径会引用这些列）。以 _patchColumns
    //    契约为基准全量遍历：先 PRAGMA 探测表存在性（表缺失时交由对应建表函数负责，
    //    绝不 ALTER 不存在的表），再逐列探测缺失后 ALTER 补列；单表补列失败不吞错，
    //    落 ErrorReporter 日志后继续其它表 / 其它列，保证坏库也能尽可能自愈。
    //    覆盖 tags.updated_at（v20）、tag_items.updated_at（v21）、projects.note
    //    （服务器契约列）等全部历史迁移 ALTER 引入的列，避免「磁盘 user_version 已
    //    到 23 但 schema 停留在旧版」的设备因 onUpgrade 不再触发而永远缺列。
    for (final entry in _patchColumns.entries) {
      final table = entry.key;
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      if (cols.isEmpty) continue; // 表尚未创建，交由对应建表 / 迁移负责
      final existing = cols.map((c) => c['name']).toSet();
      for (final col in entry.value.entries) {
        if (existing.contains(col.key)) continue;
        try {
          await db.execute('ALTER TABLE $table ADD COLUMN ${col.key} ${col.value}');
          ErrorReporter.instance.logError('db_schema_repair', 'repaired', null,
              context: {'table': table, 'column': col.key, 'dbVersion': AppConfig.dbVersion});
        } catch (e, st) {
          ErrorReporter.instance.logError('db_schema_repair_failed', e, st,
              context: {'table': table, 'column': col.key, 'dbVersion': AppConfig.dbVersion});
        }
      }
    }
    // 注意：tags 种子数据（_seedTags）会写入 updated_at，坏库必须先补列再执行
    // _createTags 建表 + 种子，否则又抛「table tags has no column named updated_at」。
    await _createTags(db);
    // tag_items 行业/来源标签字典表：v1.43.5 曾只在 _migrateToV19 建表，全新安装
    // （onCreate 不走 onUpgrade）的库缺该表，同步查询 SELECT * FROM tag_items 抛
    // 「no such table: tag_items」。此处幂等补建（CREATE TABLE IF NOT EXISTS），
    // 结构与 _createTagItems / _migrateToV19 完全一致，老库与新装库均自愈。
    await _createTagItems(db);
    // v14 高频查询索引：只在迁移链 _migrateToV14 建过，新装库缺索引仅损失查询性能，
    // 此处幂等补建（CREATE INDEX IF NOT EXISTS），与老库迁移后结构保持一致。
    await db.execute('CREATE INDEX IF NOT EXISTS idx_projects_customer ON projects(customer_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_payments_project ON payments(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_payments_paid_at ON payments(paid_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_quotes_project ON quotes(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_quotes_customer ON quotes(customer_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_pending_collections_project ON pending_collections(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_milestones_project ON milestones(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_contracts_project ON contracts(project_id)');
    // 4) customer_tags 同步化自愈：缺 id 列的老库（v20 及以前结构）按 v21 重建，
    //    幂等：已有 id 列则跳过；表缺失时交由 _createTags 按最新结构创建。
    final ctCols = await db.rawQuery('PRAGMA table_info(customer_tags)');
    if (ctCols.isNotEmpty && !ctCols.any((c) => c['name'] == 'id')) {
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.execute('ALTER TABLE customer_tags RENAME TO customer_tags_old');
      await db.execute('''
        CREATE TABLE customer_tags(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_id INTEGER NOT NULL,
          tag_id INTEGER NOT NULL,
          created_at INTEGER,
          updated_at INTEGER,
          UNIQUE(customer_id, tag_id)
        )
      ''');
      await db.execute('''
        INSERT INTO customer_tags(customer_id, tag_id, created_at, updated_at)
        SELECT customer_id, tag_id, ?, ? FROM customer_tags_old
      ''', [now, now]);
      await db.execute('DROP TABLE customer_tags_old');
    }
  }

  // v12 迁移：feedbacks 补作者回复字段。
  // server_id 服务器反馈 id；reply/replied_at 作者回复；synced 1=已同步 0=本地草稿。
  Future<void> _migrateToV12(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(feedbacks)');
    if (!cols.any((c) => c['name'] == 'server_id')) {
      await db.execute('ALTER TABLE feedbacks ADD COLUMN server_id INTEGER');
    }
    if (!cols.any((c) => c['name'] == 'reply')) {
      await db.execute('ALTER TABLE feedbacks ADD COLUMN reply TEXT');
    }
    if (!cols.any((c) => c['name'] == 'replied_at')) {
      await db.execute('ALTER TABLE feedbacks ADD COLUMN replied_at INTEGER');
    }
    if (!cols.any((c) => c['name'] == 'synced')) {
      await db.execute('ALTER TABLE feedbacks ADD COLUMN synced INTEGER DEFAULT 1');
    }
  }

  // v13 迁移（v1.21.0）：客户档案补全 + 报价状态流转与模板。
  // customers 补 industry/source/location/last_contact_at/updated_at；
  // quotes 补 status/is_template/updated_at。均 PRAGMA 探测防重复。
  Future<void> _migrateToV13(Database db) async {
    final custCols = await db.rawQuery('PRAGMA table_info(customers)');
    if (!custCols.any((c) => c['name'] == 'industry')) {
      await db.execute('ALTER TABLE customers ADD COLUMN industry TEXT');
    }
    if (!custCols.any((c) => c['name'] == 'source')) {
      await db.execute('ALTER TABLE customers ADD COLUMN source TEXT');
    }
    if (!custCols.any((c) => c['name'] == 'location')) {
      await db.execute('ALTER TABLE customers ADD COLUMN location TEXT');
    }
    if (!custCols.any((c) => c['name'] == 'last_contact_at')) {
      await db.execute('ALTER TABLE customers ADD COLUMN last_contact_at INTEGER DEFAULT 0');
    }
    if (!custCols.any((c) => c['name'] == 'updated_at')) {
      await db.execute('ALTER TABLE customers ADD COLUMN updated_at INTEGER');
    }

    final quoteCols = await db.rawQuery('PRAGMA table_info(quotes)');
    if (!quoteCols.any((c) => c['name'] == 'updated_at')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN updated_at INTEGER');
    }
    if (!quoteCols.any((c) => c['name'] == 'status')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN status INTEGER DEFAULT 0');
    }
    if (!quoteCols.any((c) => c['name'] == 'is_template')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN is_template INTEGER DEFAULT 0');
    }
  }

  // v14 迁移（v1.23.0）：迁移机制完善——为高频查询建立索引，提升列表 / 统计看板性能。
  // 全部使用 CREATE INDEX IF NOT EXISTS，幂等且不触碰任何业务数据（不删表、不改行、
  // 不覆盖字段），符合「不得破坏现有业务数据」约束。
  Future<void> _migrateToV14(Database db) async {
    await db.execute('CREATE INDEX IF NOT EXISTS idx_projects_customer ON projects(customer_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_payments_project ON payments(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_payments_paid_at ON payments(paid_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_quotes_project ON quotes(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_quotes_customer ON quotes(customer_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_pending_collections_project ON pending_collections(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_milestones_project ON milestones(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_contracts_project ON contracts(project_id)');
  }

  // v15 迁移（v1.24.0）：任务/项目跟进 + 报价参考图。
  // projects 补 progress（进度 %）/ deliver_date（交付时间）；quotes 补 image_path（本地参考图路径，
  // 业务数据不上传）。均用 PRAGMA table_info 探测后 ALTER，旧库跨版本升级不重删不丢数。
  Future<void> _migrateToV15(Database db) async {
    final projCols = await db.rawQuery('PRAGMA table_info(projects)');
    if (!projCols.any((c) => c['name'] == 'progress')) {
      await db.execute('ALTER TABLE projects ADD COLUMN progress INTEGER DEFAULT 0');
    }
    if (!projCols.any((c) => c['name'] == 'deliver_date')) {
      await db.execute('ALTER TABLE projects ADD COLUMN deliver_date INTEGER DEFAULT 0');
    }
    final quoteCols = await db.rawQuery('PRAGMA table_info(quotes)');
    if (!quoteCols.any((c) => c['name'] == 'image_path')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN image_path TEXT');
    }
  }

  // v16 迁移（第17批 收款对账）：payments 同时补两列——
  // reconciled：已/未对账标记（0 未对账 / 1 已对账，默认 0）；
  // quote_id：关联报价单 id（可空，未关联时为 NULL）。
  // 沿用 PRAGMA 探测后幂等 ALTER，兼容任意历史版本直接升到 v16。
  Future<void> _migrateToV16(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(payments)');
    if (!cols.any((c) => c['name'] == 'reconciled')) {
      await db
          .execute('ALTER TABLE payments ADD COLUMN reconciled INTEGER DEFAULT 0');
    }
    if (!cols.any((c) => c['name'] == 'quote_id')) {
      await db.execute('ALTER TABLE payments ADD COLUMN quote_id INTEGER');
    }
  }

  // v17 建表：subscription_orders（第15批 订阅订单表，过渡期纯本地闭环）。
  // 记录订阅订单/兑换码激活/邀请送月三类记录，预留云端同步字段 synced / ref_no。
  Future<void> _createSubscriptionOrders(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS subscription_orders(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id INTEGER NOT NULL,
        phone TEXT,
        plan_key TEXT,
        plan_name TEXT,
        amount INTEGER DEFAULT 0, -- 金额单位：分（兑换码/邀请奖励为 0）
        channel TEXT, -- payment 购买 / redeem 兑换码 / invite 邀请送月
        status TEXT, -- pending 待确认 / paid 已开通 / granted 已发放
        ref_no TEXT, -- 云端订单号 / 兑换码 / 邀请批次（预留）
        synced INTEGER DEFAULT 0, -- 云端同步标记（0 未同步 / 1 已同步，预留）
        created_at INTEGER,
        updated_at INTEGER
      )
    ''');
  }

  // v17 迁移（第15批 订阅裂变）：新增 subscription_orders 表。
  // 幂等：PRAGMA table_info 探测表不存在才 CREATE（兼容 v16 老用户直接升级，
  // 以及 CREATE TABLE IF NOT EXISTS 的双重保险；新装走 onCreate 已同步建表）。
  Future<void> _migrateToV17(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(subscription_orders)');
    if (cols.isEmpty) {
      await _createSubscriptionOrders(db);
    }
  }

  // v18 建表：tags 标签表 + customer_tags 客户-标签多对多关联表（第19批 标签系统）。
  // tags 为标签池（预设种子 + 用户自定义）；customer_tags 用 (customer_id, tag_id)
  // 复合主键防重复关联。color 存 ARGB int（Material Color.value），UI 端 Color(x) 直接用。
  Future<void> _createTags(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tags(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE,
        color INTEGER NOT NULL DEFAULT 0xFF4C9AFF,
        created_at INTEGER,
        updated_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS customer_tags(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER NOT NULL,
        tag_id INTEGER NOT NULL,
        created_at INTEGER,
        updated_at INTEGER,
        UNIQUE(customer_id, tag_id)
      )
    ''');
    await _seedTags(db);
  }

  // 行业 / 来源标签字典表（v1.43.5 标签维护）：kind='industry' 或 'source'，
  // 同一 kind 内 name 唯一；不预置种子，由用户在「标签维护」页自定义维护。
  Future<void> _createTagItems(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tag_items(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        created_at INTEGER,
        updated_at INTEGER,
        UNIQUE(kind, name)
      )
    ''');
  }

  // v24 新增：项目成本表（v1.47.4 成本挂项目 + 看板利润）。
  // 同步表：id / project_id / name（成本标签名快照）/ amount（分）/
  // created_at（归属当月成本统计）/ updated_at。
  Future<void> _createProjectCosts(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS project_costs(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER NOT NULL,
        name TEXT,
        amount INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER,
        updated_at INTEGER
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_project_costs_project ON project_costs(project_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_project_costs_created ON project_costs(created_at)');
  }

  // v25 新增：附件表（v1.48.0 项目/合同备注+附件）。
  // 同步表：id / owner_type('project'|'contract') / owner_id / filename / mime /
  // size / server_path（服务器落盘路径，仅服务器写入；本地无实际文件）/
  // created_at / updated_at。owner_id 为项目或合同的本地/服务器 id。
  Future<void> _createAttachments(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS attachments(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_type TEXT NOT NULL,
        owner_id INTEGER NOT NULL,
        filename TEXT,
        mime TEXT,
        size INTEGER DEFAULT 0,
        server_path TEXT,
        created_at INTEGER,
        updated_at INTEGER,
        _ts INTEGER DEFAULT 0,
        _deleted INTEGER DEFAULT 0
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_attachments_owner ON attachments(owner_type, owner_id)');
  }

  // v26 新增：通用记录表（v1.49.11 / 记录中心）。
  // 同步表：id / template_id（服务端 /api/schema/records 下发的模板 id）/
  // title（列表标题）/ values_json（字段值 JSON 字符串，跨端同步时映射为 values 对象）/
  // created_at / updated_at。模板定义始终由服务端下发，App 不硬编码业务字段。
  // 注意：列名不能用 SQL 保留字 values，故本地落 values_json，同步层做 values ↔ values_json 映射。
  Future<void> _createRecords(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS records(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        template_id TEXT NOT NULL,
        title TEXT,
        values_json TEXT,
        created_at INTEGER,
        updated_at INTEGER,
        _ts INTEGER DEFAULT 0,
        _deleted INTEGER DEFAULT 0
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_records_tpl ON records(template_id, created_at)');
  }

  // 预设标签池种子（第19批）：6 个常用标签 + 各自默认颜色，随建表/迁移落库。
  // 幂等：name 有 UNIQUE 约束，INSERT OR IGNORE 保证重复执行不产生重复数据；
  // 用户可后续自定义新增 / 改色 / 删除，本批不重置已存在的同名标签。
  Future<void> _seedTags(Database db) async {
    final seed = <Map<String, Object?>>[
      {'name': L10n.instance.t('constants_tag_vip'), 'color': 0xFFE53935},
      {'name': L10n.instance.t('constants_tag_returning'), 'color': 0xFFFB8C00},
      {'name': L10n.instance.t('constants_tag_prospect'), 'color': 0xFF1E88E5},
      {'name': L10n.instance.t('constants_deal'), 'color': 0xFF43A047},
      {'name': L10n.instance.t('constants_tag_hard_to_reach'), 'color': 0xFF8E24AA},
      {'name': L10n.instance.t('constants_tag_follow_up'), 'color': 0xFF00897B},
    ];
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final s in seed) {
      await db.insert('tags',
          {'name': s['name'], 'color': s['color'], 'created_at': now, 'updated_at': now},
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  // v18 迁移（第19批 标签系统）：新增 tags + customer_tags 两表。
  // 幂等：PRAGMA table_info 探测表不存在才 CREATE（兼容 v17 老用户升级，
  // 以及 CREATE TABLE IF NOT EXISTS 双重保险；新装走 onCreate 已同步建表）。
  Future<void> _migrateToV18(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(tags)');
    if (cols.isEmpty) {
      await _createTags(db);
    }
  }

  // v19 迁移（v1.43.5 标签维护）：新增 tag_items 行业 / 来源标签字典表。
  // 与第19批客户标签（tags + customer_tags 多对多）语义独立，专门承载
  // 「新增客户表单行业 / 来源下拉」与「客户列表筛选下拉」共用的标签选项。
  Future<void> _migrateToV19(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(tag_items)');
    if (cols.isEmpty) {
      await _createTagItems(db);
    }
  }

  // v20 迁移（v1.45.0 客户分类标签上云）：tags 表补 updated_at 列。
  // 存量标签的 updated_at 统一回填为 created_at（视为首次同步水位），
  // 种子标签再次 INSERT OR IGNORE 幂等补写 updated_at（老库种子行无该列值）。
  Future<void> _migrateToV20(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(tags)');
    if (cols.isEmpty) {
      // 防御异常库：tags 表缺失时按最新结构建表 + 种子，避免 ALTER 不存在的表抛错。
      await _createTags(db);
      return;
    }
    if (!cols.any((c) => c['name'] == 'updated_at')) {
      await db.execute('ALTER TABLE tags ADD COLUMN updated_at INTEGER');
    }
    await db.execute(
        'UPDATE tags SET updated_at = COALESCE(updated_at, created_at, 0) WHERE updated_at IS NULL OR updated_at = 0');
    await _seedTags(db);
  }

  // v21 迁移（三端互联）：customer_tags / tag_items 上云。
  // 同步契约要求每张同步表都含 id 与 updated_at（索引层按 id 读写、墓碑按 id 删）。
  // ① customer_tags 原为 (customer_id, tag_id) 复合主键、无 id/updated_at，SQLite 无法
  //    ALTER 加主键，故用「新表 + 拷贝 + 换名」重建：保留业务唯一约束 UNIQUE(customer_id, tag_id)，
  //    存量关联行统一回填 created_at/updated_at = 当前时间（视为首次同步水位）。
  // ② tag_items 已含 id/created_at，仅缺 updated_at，ALTER 补列并回填 created_at。
  Future<void> _migrateToV21(Database db) async {
    // 1) tag_items 补 updated_at
    final tiCols = await db.rawQuery('PRAGMA table_info(tag_items)');
    if (tiCols.isNotEmpty && !tiCols.any((c) => c['name'] == 'updated_at')) {
      await db.execute('ALTER TABLE tag_items ADD COLUMN updated_at INTEGER');
    }
    await db.execute(
        'UPDATE tag_items SET updated_at = COALESCE(updated_at, created_at, 0) WHERE updated_at IS NULL OR updated_at = 0');
    // 2) customer_tags 重建：老表无 id / created_at / updated_at
    final ctCols = await db.rawQuery('PRAGMA table_info(customer_tags)');
    if (ctCols.isNotEmpty && !ctCols.any((c) => c['name'] == 'id')) {
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.execute('ALTER TABLE customer_tags RENAME TO customer_tags_old');
      await db.execute('''
        CREATE TABLE customer_tags(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          customer_id INTEGER NOT NULL,
          tag_id INTEGER NOT NULL,
          created_at INTEGER,
          updated_at INTEGER,
          UNIQUE(customer_id, tag_id)
        )
      ''');
      await db.execute('''
        INSERT INTO customer_tags(customer_id, tag_id, created_at, updated_at)
        SELECT customer_id, tag_id, ?, ? FROM customer_tags_old
      ''', [now, now]);
      await db.execute('DROP TABLE customer_tags_old');
    }
  }

  // v22 迁移（里程碑到期日）：milestones 表补 due_date 列（ms 时间戳，0=未设置）。
  Future<void> _migrateToV22(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(milestones)');
    if (cols.isEmpty) {
      // 防御异常库：milestones 表缺失时按最新结构建表，避免 ALTER 不存在的表抛错。
      await _createMilestones(db);
      return;
    }
    if (!cols.any((c) => c['name'] == 'due_date')) {
      await db.execute('ALTER TABLE milestones ADD COLUMN due_date INTEGER DEFAULT 0');
    }
  }

  // v23 迁移（日常记账表）：PRAGMA 防重入，幂等建表（参考 _createMilestones）。
  Future<void> _migrateToV23(Database db) async {
    final cols = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='ledger_entries'");
    if (cols.isEmpty) {
      await _createLedgerEntries(db);
    }
  }

  // v24 迁移（项目成本表）：PRAGMA 防重入，幂等建表。
  Future<void> _migrateToV24(Database db) async {
    final cols = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='project_costs'");
    if (cols.isEmpty) {
      await _createProjectCosts(db);
    }
  }

  // v25 迁移（附件表）：PRAGMA 防重入，幂等建表。
  Future<void> _migrateToV25(Database db) async {
    final cols = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='attachments'");
    if (cols.isEmpty) {
      await _createAttachments(db);
    }
  }

  // v26 迁移（通用记录表 records，v1.49.11）：PRAGMA 防重入，幂等建表。
  Future<void> _migrateToV26(Database db) async {
    final cols = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='records'");
    if (cols.isEmpty) {
      await _createRecords(db);
    }
  }

  // v7 迁移：payments 补 type_label 列（存量置空）+ 新增 quotes 表。
  Future<void> _migrateToV7(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(payments)');
    final hasTypeLabel = cols.any((c) => c['name'] == 'type_label');
    if (!hasTypeLabel) {
      await db.execute('ALTER TABLE payments ADD COLUMN type_label TEXT');
    }
    await _createQuotes(db);
  }

  // v8 迁移：quotes 补 quote_type / note / tax_include 三列。
  // 存量报价单统一标记 'full'（详细报价），tax_include 默认 1，note 置空。
  Future<void> _migrateToV8(Database db) async {
    final cols = await db.rawQuery('PRAGMA table_info(quotes)');
    if (!cols.any((c) => c['name'] == 'quote_type')) {
      await db
          .execute("ALTER TABLE quotes ADD COLUMN quote_type TEXT DEFAULT 'full'");
    }
    if (!cols.any((c) => c['name'] == 'note')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN note TEXT');
    }
    if (!cols.any((c) => c['name'] == 'tax_include')) {
      await db.execute('ALTER TABLE quotes ADD COLUMN tax_include INTEGER DEFAULT 1');
    }
  }

  // v9 迁移（金额改分 + 新功能表 + 新列）。
  // SQLite 不支持 ALTER COLUMN 改类型，用「新表 + 复制 x100 + 换名」重建金额表。
  // 涉及金额表：projects / payments / quotes / withdrawals / recharges / invitees；
  // 新增表：pending_collections / milestones / invoices；
  // quotes 增 customer_id，projects 增 due_date / remind_at。
  // 迁移后所有金额字段统一为「分」整数（INTEGER），严禁 double。
  Future<void> _migrateToV9(Database db) async {
    // 1) projects：amount_total 元→分（x100），新增 due_date / remind_at
    final pCols = await db.rawQuery('PRAGMA table_info(projects)');
    final hasDue = pCols.any((c) => c['name'] == 'due_date');
    final hasRemind = pCols.any((c) => c['name'] == 'remind_at');
    await db.execute('''
      CREATE TABLE projects_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER,
        title TEXT,
        status INTEGER,
        amount_total INTEGER DEFAULT 0,
        created_at INTEGER,
        updated_at INTEGER,
        due_date INTEGER DEFAULT 0,
        remind_at INTEGER DEFAULT 0
      )
    ''');
    await db.execute('''
      INSERT INTO projects_new(id, customer_id, title, status, amount_total, created_at, updated_at, due_date, remind_at)
      SELECT id, customer_id, title, status, CAST(ROUND(amount_total*100) AS INTEGER), created_at, updated_at,
        ${hasDue ? 'due_date' : '0'}, ${hasRemind ? 'remind_at' : '0'}
      FROM projects
    ''');
    await db.execute('DROP TABLE projects');
    await db.execute('ALTER TABLE projects_new RENAME TO projects');

    // 2) payments：amount 元→分（x100）
    await db.execute('''
      CREATE TABLE payments_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        amount INTEGER DEFAULT 0,
        type INTEGER,
        type_label TEXT,
        paid_at INTEGER,
        note TEXT
      )
    ''');
    await db.execute('''
      INSERT INTO payments_new(id, project_id, amount, type, type_label, paid_at, note)
      SELECT id, project_id, CAST(ROUND(amount*100) AS INTEGER), type, type_label, paid_at, note
      FROM payments
    ''');
    await db.execute('DROP TABLE payments');
    await db.execute('ALTER TABLE payments_new RENAME TO payments');

    // 3) quotes：total 元→分（x100），新增 customer_id 列
    await db.execute('''
      CREATE TABLE quotes_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project_id INTEGER,
        customer_id INTEGER,
        title TEXT,
        tax_rate REAL DEFAULT 0,
        lines_json TEXT,
        total INTEGER DEFAULT 0,
        created_at INTEGER,
        quote_type TEXT DEFAULT 'full',
        note TEXT,
        tax_include INTEGER DEFAULT 1
      )
    ''');
    await db.execute('''
      INSERT INTO quotes_new(id, project_id, customer_id, title, tax_rate, lines_json, total, created_at, quote_type, note, tax_include)
      SELECT id, project_id, NULL, title, tax_rate, lines_json, CAST(ROUND(total*100) AS INTEGER), created_at, quote_type, note, tax_include
      FROM quotes
    ''');
    await db.execute('DROP TABLE quotes');
    await db.execute('ALTER TABLE quotes_new RENAME TO quotes');

    // 4) withdrawals：amount 元→分（x100）
    await db.execute('''
      CREATE TABLE withdrawals_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER NOT NULL DEFAULT 0,
        method INTEGER NOT NULL,
        account_name TEXT,
        account_no TEXT,
        status INTEGER DEFAULT 0,
        created_at INTEGER,
        note TEXT
      )
    ''');
    await db.execute('''
      INSERT INTO withdrawals_new(id, amount, method, account_name, account_no, status, created_at, note)
      SELECT id, CAST(ROUND(amount*100) AS INTEGER), method, account_name, account_no, status, created_at, note
      FROM withdrawals
    ''');
    await db.execute('DROP TABLE withdrawals');
    await db.execute('ALTER TABLE withdrawals_new RENAME TO withdrawals');

    // 5) recharges：amount 元→分（x100）
    await db.execute('''
      CREATE TABLE recharges_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER NOT NULL DEFAULT 0,
        method INTEGER NOT NULL,
        status INTEGER DEFAULT 0,
        created_at INTEGER,
        note TEXT
      )
    ''');
    await db.execute('''
      INSERT INTO recharges_new(id, amount, method, status, created_at, note)
      SELECT id, CAST(ROUND(amount*100) AS INTEGER), method, status, created_at, note
      FROM recharges
    ''');
    await db.execute('DROP TABLE recharges');
    await db.execute('ALTER TABLE recharges_new RENAME TO recharges');

    // 6) invitees：pay_amount / rebate 元→分（x100）
    await db.execute('''
      CREATE TABLE invitees_new(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        inviter_user_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        phone TEXT,
        invited_at INTEGER,
        paid INTEGER DEFAULT 0,
        pay_amount INTEGER DEFAULT 0,
        rebate INTEGER DEFAULT 0,
        paid_at INTEGER
      )
    ''');
    await db.execute('''
      INSERT INTO invitees_new(id, inviter_user_id, name, phone, invited_at, paid, pay_amount, rebate, paid_at)
      SELECT id, inviter_user_id, name, phone, invited_at, paid, CAST(ROUND(pay_amount*100) AS INTEGER), CAST(ROUND(rebate*100) AS INTEGER), paid_at
      FROM invitees
    ''');
    await db.execute('DROP TABLE invitees');
    await db.execute('ALTER TABLE invitees_new RENAME TO invitees');

    // 7) 新增表
    await _createPendingCollections(db);
    await _createMilestones(db);
    await _createInvoices(db);
  }

  // ---------- settings ----------
  Future<String?> getSetting(String key) async {
    final rows = await _all('settings', where: 'key=?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setSetting(String key, String value) async {
    final d = await db;
    await _guard(() => d.insert(
          'settings',
          {'key': key, 'value': value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        ));
  }

  // ============================================================
  // 数据库自检（v1.23.0）：表结构完整性 + 数据可恢复性提示
  //  - 结构完整性：把每张业务表的 PRAGMA table_info 实测列与预期列集合比对，
  //    缺列 / 多余列即告警（不修改任何表结构）；
  //  - 数据可恢复性：integrity_check 检查库文件完整性、foreign_key_check 检查
  //    外键引用合法性，并统计各表行数供用户评估备份必要性。
  // 自检为只读操作，绝不写入业务数据，结果可持久化到 settings 留痕。
  // ============================================================
  static const String kHealthReportKey = 'db_health_last_report';

  Future<DbHealthReport> healthCheck() async {
    final d = await db;
    final report = await _guard(() async {
      final integrityRows = await d.rawQuery('PRAGMA integrity_check(1)');
      final integrityCheck = integrityRows.isEmpty
          ? 'unknown'
          : integrityRows.first.values.first.toString();

      final tables = <TableIntegrity>[];
      final rowCounts = <String, int>{};
      for (final entry in expectedColumns.entries) {
        final cols = await d.rawQuery('PRAGMA table_info(${entry.key})');
        if (cols.isEmpty) {
          tables.add(TableIntegrity(table: entry.key, exists: false));
          continue;
        }
        final actual = cols.map((c) => c['name'].toString()).toSet();
        final missing =
            entry.value.difference(actual).toList()..sort();
        final extra = actual.difference(entry.value).toList()..sort();
        if (missing.isNotEmpty || extra.isNotEmpty) {
          tables.add(TableIntegrity(
            table: entry.key,
            exists: true,
            missingColumns: missing,
            extraColumns: extra,
          ));
        }
        final cnt = await d
            .rawQuery('SELECT COUNT(*) AS c FROM ${entry.key}');
        rowCounts[entry.key] = (cnt.first['c'] as num?)?.toInt() ?? 0;
      }

      final fkRows = await d.rawQuery('PRAGMA foreign_key_check');
      final foreignKeyIssues = fkRows.isEmpty
          ? <String>[]
          : fkRows
              .map((r) =>
                  '${r['table']}#${r['rowid']} -> ${r['parent']}.${r['fkid']}')
              .toList();

      return DbHealthReport(
        checkedAt: DateTime.now(),
        integrityCheck: integrityCheck,
        tables: tables,
        foreignKeyIssues: foreignKeyIssues,
        rowCounts: rowCounts,
      );
    });

    // 留痕最近一次自检结果，供「数据管理」页展示与事后排查。
    try {
      await setSetting(
        kHealthReportKey,
        jsonEncode({
          'checkedAt': report.checkedAt.millisecondsSinceEpoch,
          'healthy': report.healthy,
          'integrity': report.integrityCheck,
          'tables': report.tables
              .map((t) => {
                    'table': t.table,
                    'ok': t.ok,
                    'missing': t.missingColumns,
                    'extra': t.extraColumns,
                  })
              .toList(),
          'rows': report.rowCounts,
        }),
      );
    } catch (_) {
      // 留痕失败不影响自检结果返回。
    }
    return report;
  }

  /// 启动后静默自检：不抛异常、不阻塞启动流程，仅留痕供界面查看。
  Future<void> backgroundHealthCheck() async {
    try {
      await healthCheck();
    } catch (_) {
      // 自检失败不打断启动。
    }
  }

  // ---------- users（本地账号）----------
  Future<UserAccount?> getUserByPhone(String phone) async {
    final r = await _one('users', where: 'phone=?', whereArgs: [phone]);
    return r == null ? null : UserAccount.fromMap(r);
  }

  Future<int> insertUser(UserAccount u) async {
    return _insert('users', u.toMap()..remove('id'));
  }

  Future<void> updateUser(UserAccount u) async {
    await _updateById('users', u.toMap(), u.id!);
  }

  // 当前登录账号（本地会话）
  Future<UserAccount?> getCurrentUser() async {
    final idStr = await getSetting('current_user_id');
    if (idStr == null || idStr.isEmpty) return null;
    final r = await _one('users', where: 'id=?', whereArgs: [int.tryParse(idStr)]);
    return r == null ? null : UserAccount.fromMap(r);
  }

  Future<void> setCurrentUser(int? id) async {
    if (id == null) {
      await setSetting('current_user_id', '');
    } else {
      await setSetting('current_user_id', '$id');
    }
  }

  // ---------- customers（同步表）----------
  Future<List<Customer>> getCustomers() async {
    final rows = await _all('customers', orderBy: 'created_at DESC');
    return rows.map(Customer.fromMap).toList();
  }

  Future<int> insertCustomer(Customer c) async {
    return _insertSync('customers', c.toMap()..remove('id'));
  }

  Future<void> updateCustomer(Customer c) async {
    await _updateSyncById('customers', c.toMap(), c.id!);
  }

  // v1.21.0 客户累计收款统计（payments join projects 按客户聚合）。
  // 返回 Map<customerId, 累计收款额(分)>；无项目或未入款的客户不计入。
  Future<Map<int, int>> customerPaidTotals() async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT pr.customer_id AS cid, COALESCE(SUM(py.amount), 0) AS amt
      FROM payments py
      JOIN projects pr ON py.project_id = pr.id
      WHERE pr.customer_id IS NOT NULL
      GROUP BY pr.customer_id
    ''');
    final result = <int, int>{};
    for (final r in rows) {
      final cid = r['cid'] as int?;
      final amt = r['amt'] as num?;
      if (cid != null) result[cid] = amt?.toInt() ?? 0;
    }
    return result;
  }

  // 单个客户累计收款（分）。
  Future<int> customerPaidTotal(int customerId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT COALESCE(SUM(py.amount), 0) AS amt
      FROM payments py
      JOIN projects pr ON py.project_id = pr.id
      WHERE pr.customer_id = ?
    ''', [customerId]);
    return ((rows.isNotEmpty ? rows.first['amt'] : 0) as num?)?.toInt() ?? 0;
  }

  // 级联删除：先删该客户全部项目（deleteProject 已级联子表），再删待收/报价，最后删客户。
  Future<void> deleteCustomer(int id) async {
    final links = await _all('customer_tags',
        where: 'customer_id=?', whereArgs: [id]);
    for (final r in links) {
      await _deleteSyncById('customer_tags', r['id'] as int);
    }
    final projects =
        await _all('projects', where: 'customer_id=?', whereArgs: [id]);
    for (final pr in projects) {
      await deleteProject(pr['id'] as int);
    }
    final pendings =
        await _all('pending_collections', where: 'customer_id=?', whereArgs: [id]);
    for (final pc in pendings) {
      await addTombstone('pending_collections', pc['id'] as int);
    }
    final quotes = await _all('quotes', where: 'customer_id=?', whereArgs: [id]);
    for (final q in quotes) {
      await addTombstone('quotes', q['id'] as int);
    }
    await _deleteByWhere('pending_collections',
        where: 'customer_id=?', whereArgs: [id]);
    await _deleteByWhere('quotes', where: 'customer_id=?', whereArgs: [id]);
    await _deleteById('customers', id, strict: false);
    await addTombstone('customers', id);
    _notify();
  }

  // ---------- tags / customer_tags（第19批 标签系统，仅本地语义）----------
  // 标签池全量标签
  Future<List<Tag>> getTags() async {
    final rows = await _all('tags', orderBy: 'created_at ASC');
    return rows.map(Tag.fromMap).toList();
  }

  // ---- 标签维护（行业 / 来源标签字典） ----
  Future<List<String>> getTagItems(String kind) async {
    final rows = await _all('tag_items',
        where: 'kind=?', whereArgs: [kind], orderBy: 'created_at ASC');
    return rows.map((r) => (r['name'] ?? '').toString()).toList();
  }

  // 行业 / 来源标签字典（tag_items）v21 起并入云同步通道：
  // 以 (kind, name) 为业务唯一键，存在则复用 id 更新（updated_at 刷新触发同步），
  // 不存在则 _insertSync 新建；两端按同键去重，保证跨端同一标签同一 id。
  Future<bool> addTagItem(String kind, String name) async {
    final t = name.trim();
    if (t.isEmpty) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    final exist =
        await _one('tag_items', where: 'kind=? AND name=?', whereArgs: [kind, t]);
    try {
      if (exist != null) {
        await _updateSyncById('tag_items', {'kind': kind, 'name': t}, exist['id'] as int);
        return true;
      }
      await _insertSync('tag_items', {'kind': kind, 'name': t, 'created_at': now});
      return true;
    } on DbConstraintException {
      return false; // 同名标签已存在，忽略重复
    } on DatabaseException {
      return false;
    }
  }

  // 删除行业 / 来源标签：按 (kind, name) 定位行 id，走同步删除（写墓碑，云端联动）。
  Future<void> deleteTagItem(String kind, String name) async {
    final exist =
        await _one('tag_items', where: 'kind=? AND name=?', whereArgs: [kind, name]);
    if (exist != null) {
      await _deleteSyncById('tag_items', exist['id'] as int);
    }
  }

  // 客户分类标签（tags）v1.45.0 起并入云同步通道：
  // insertTag / updateTag / deleteTag 走 _insertSync / _updateSyncById / _deleteSyncById，
  // 自动补 updated_at 并触发同步，App 端改色/增删会推送到网页端（共享 DATA.tags 行）。
  Future<int> insertTag(String name, int color) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    return _insertSync('tags',
        {'name': name.trim(), 'color': color, 'created_at': now});
  }

  Future<void> updateTag(Tag t) async {
    await _updateSyncById('tags', t.toMap()..remove('id'), t.id!);
  }

  // 删除标签：同时移除该标签与全部客户的关联（级联清理 customer_tags，v21 起逐行走
  // 同步删除写墓碑，云端关联行联动删除）。
  Future<void> deleteTag(int id) async {
    final links = await _all('customer_tags',
        where: 'tag_id=?', whereArgs: [id]);
    for (final r in links) {
      await _deleteSyncById('customer_tags', r['id'] as int);
    }
    await _deleteSyncById('tags', id);
  }

  // 单客户的已打标签
  Future<List<Tag>> getCustomerTags(int customerId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT t.* FROM tags t
      JOIN customer_tags ct ON ct.tag_id = t.id
      WHERE ct.customer_id = ?
      ORDER BY t.created_at ASC
    ''', [customerId]);
    return rows.map(Tag.fromMap).toList();
  }

  // 一次取全部客户 -> 标签映射（供客户列表批量展示，避免 N+1 查询）。
  Future<Map<int, List<Tag>>> tagsByCustomers() async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT ct.customer_id AS cid, t.* FROM customer_tags ct
      JOIN tags t ON ct.tag_id = t.id
      ORDER BY t.created_at ASC
    ''');
    final map = <int, List<Tag>>{};
    for (final r in rows) {
      final cid = r['cid'] as int?;
      if (cid == null) continue;
      map.putIfAbsent(cid, () => []).add(Tag.fromMap(r));
    }
    return map;
  }

  // 覆盖式保存客户标签（v21 起 diff 走同步通道）：
  // 以 (customer_id, tag_id) 为业务唯一键，删除侧逐行 _deleteSyncById 写墓碑，
  // 新增侧复用云端已有行 id（_updateSyncById 刷新 updated_at），两端按同键去重，
  // 保证跨端同一关联同一 id；不做整表清空，避免误伤云端同步下来的关联行。
  Future<void> setCustomerTags(int customerId, List<int> tagIds) async {
    final existing = await _all('customer_tags',
        where: 'customer_id=?', whereArgs: [customerId]);
    final existIds = existing.map((r) => r['tag_id'] as int).toSet();
    final wantIds = tagIds.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;
    // 移除侧：本地有但目标没有
    for (final r in existing) {
      if (!wantIds.contains(r['tag_id'])) {
        await _deleteSyncById('customer_tags', r['id'] as int);
      }
    }
    // 新增侧：目标有但本地没有（含本地从未建立、或云端同步来的同键行）
    for (final tid in wantIds) {
      if (existIds.contains(tid)) continue;
      final dup = await _one('customer_tags',
          where: 'customer_id=? AND tag_id=?', whereArgs: [customerId, tid]);
      if (dup != null) {
        await _updateSyncById('customer_tags', {'customer_id': customerId, 'tag_id': tid},
            dup['id'] as int);
      } else {
        await _insertSync('customer_tags',
            {'customer_id': customerId, 'tag_id': tid, 'created_at': now});
      }
    }
  }

  // 标签维度汇总（轻量，第19批）：每标签下客户数 + 标签下客户累计收款合计（分）。
  // 复用现有客户累计收款口径（payments join projects），不做对账模块深度联动。
  Future<List<Map<String, Object?>>> tagSummaries() async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT t.id AS tag_id, t.name AS tag_name, t.color AS tag_color,
             COUNT(DISTINCT ct.customer_id) AS customer_count,
             COALESCE(SUM(m.amt), 0) AS paid_total
      FROM tags t
      LEFT JOIN customer_tags ct ON ct.tag_id = t.id
      LEFT JOIN (
        SELECT pr.customer_id AS cid, COALESCE(SUM(py.amount), 0) AS amt
        FROM payments py
        JOIN projects pr ON py.project_id = pr.id
        WHERE pr.customer_id IS NOT NULL
        GROUP BY pr.customer_id
      ) m ON m.cid = ct.customer_id
      GROUP BY t.id
      ORDER BY t.created_at ASC
    ''');
    return rows;
  }

  // ---------- projects（同步表）----------
  Future<List<Project>> getProjects() async {
    final rows = await _all('projects', orderBy: 'updated_at DESC');
    return rows.map(Project.fromMap).toList();
  }

  Future<List<Project>> getProjectsByCustomer(int customerId) async {
    final rows = await _all('projects',
        where: 'customer_id=?', whereArgs: [customerId]);
    return rows.map(Project.fromMap).toList();
  }

  Future<int> insertProject(Project pr) async {
    return _insertSync('projects', pr.toMap()..remove('id'));
  }

  Future<void> updateProject(Project pr) async {
    await _updateSyncById('projects', pr.toMap(), pr.id!);
  }

  // 级联删除：删 payments/里程碑/待收/发票/合同/报价，再删项目本身。
  Future<void> deleteProject(int id) async {
    final pms =
        await _all('payments', where: 'project_id=?', whereArgs: [id]);
    for (final r in pms) {
      await addTombstone('payments', r['id'] as int);
    }
    final ms =
        await _all('milestones', where: 'project_id=?', whereArgs: [id]);
    for (final r in ms) {
      await addTombstone('milestones', r['id'] as int);
    }
    final pcs = await _all('pending_collections',
        where: 'project_id=?', whereArgs: [id]);
    for (final r in pcs) {
      await addTombstone('pending_collections', r['id'] as int);
    }
    final cts =
        await _all('contracts', where: 'project_id=?', whereArgs: [id]);
    for (final r in cts) {
      await addTombstone('contracts', r['id'] as int);
    }
    final qs = await _all('quotes', where: 'project_id=?', whereArgs: [id]);
    for (final r in qs) {
      await addTombstone('quotes', r['id'] as int);
    }
    // v24：项目成本项随项目级联删除（同步表，写墓碑 + 物理删）。
    final csts = await _all('project_costs', where: 'project_id=?', whereArgs: [id]);
    for (final r in csts) {
      await addTombstone('project_costs', r['id'] as int);
    }
    await _deleteByWhere('payments', where: 'project_id=?', whereArgs: [id]);
    await _deleteByWhere('milestones', where: 'project_id=?', whereArgs: [id]);
    await _deleteByWhere('pending_collections',
        where: 'project_id=?', whereArgs: [id]);
    // v10 起 invoices 表已被 contracts 替代并 DROP，此处不得再引用该表
    // （否则新版数据库删除项目时会因表不存在抛异常，导致删除中断）。
    await _deleteByWhere('contracts', where: 'project_id=?', whereArgs: [id]);
    await _deleteByWhere('quotes', where: 'project_id=?', whereArgs: [id]);
    await _deleteByWhere('project_costs', where: 'project_id=?', whereArgs: [id]);
    await _deleteById('projects', id, strict: false);
    await addTombstone('projects', id);
    _notify();
  }

  // ---------- payments（同步表）----------
  Future<List<Payment>> getPayments(int projectId) async {
    final rows = await _all('payments',
        where: 'project_id=?',
        whereArgs: [projectId],
        orderBy: 'paid_at ASC');
    return rows.map(Payment.fromMap).toList();
  }

  Future<int> insertPayment(Payment pay) async {
    return _insertSync('payments', pay.toMap()..remove('id'));
  }

  Future<void> deletePayment(int id) async {
    await _deleteSyncById('payments', id);
  }

  // 项目已收总额，单位分
  Future<int> projectPaidTotal(int projectId) async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(amount),0) AS t FROM payments WHERE project_id=?',
          [projectId],
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 全部项目已收总额（列表页一次取齐，避免逐项目查询），值单位分
  Future<Map<int, int>> projectPaidTotals() async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT project_id, COALESCE(SUM(amount),0) AS t FROM payments GROUP BY project_id'));
    return {
      for (final r in rows)
        r['project_id'] as int: (r['t'] as num?)?.toInt() ?? 0,
    };
  }

  // 本月收入，单位分
  Future<int> monthPaidTotal(int year, int month) async {
    final d = await db;
    final start = DateTime(year, month, 1).millisecondsSinceEpoch;
    final end = DateTime(year, month + 1, 1).millisecondsSinceEpoch;
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(amount),0) AS t FROM payments WHERE paid_at>=? AND paid_at<?',
          [start, end],
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // ---------- project_costs（同步表，v1.47.4 / db v24）----------
  // 项目成本列表（按创建时间倒序）
  Future<List<ProjectCost>> getProjectCosts(int projectId) async {
    final rows = await _all('project_costs',
        where: 'project_id=?',
        whereArgs: [projectId],
        orderBy: 'created_at ASC');
    return rows.map(ProjectCost.fromMap).toList();
  }

  // 插入一条项目成本（同步表：自动补 updated_at + 触发同步通知）
  Future<int> insertProjectCost(ProjectCost c) async {
    return _insertSync('project_costs', c.toMap()..remove('id'));
  }

  Future<void> deleteProjectCost(int id) async {
    await _deleteSyncById('project_costs', id);
  }

  // 全部项目成本合计（看板「累计成本」），单位分
  Future<int> allCostTotal() async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT COALESCE(SUM(amount),0) AS t FROM project_costs'));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 本月成本（当月新增 project_costs 合计，按 created_at 归属当月），单位分
  Future<int> monthCostTotal(int year, int month) async {
    final d = await db;
    final start = DateTime(year, month, 1).millisecondsSinceEpoch;
    final end = DateTime(year, month + 1, 1).millisecondsSinceEpoch;
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(amount),0) AS t FROM project_costs WHERE created_at>=? AND created_at<?',
          [start, end],
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 各项目成本合计（项目列表页一次取齐，避免逐项目查询），值单位分
  Future<Map<int, int>> projectCostTotals() async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT project_id, COALESCE(SUM(amount),0) AS t FROM project_costs GROUP BY project_id'));
    return {
      for (final r in rows)
        r['project_id'] as int: (r['t'] as num?)?.toInt() ?? 0,
    };
  }

  // 指定月份全部收款明细（含项目标题），按收款时间倒序
  Future<List<Map<String, Object?>>> monthPayments(int year, int month) async {
    final start = DateTime(year, month, 1).millisecondsSinceEpoch;
    final end = DateTime(year, month + 1, 1).millisecondsSinceEpoch;
    return paymentsInRange(start, end);
  }

  // 任意时间段收入合计（年/月/周/自定义区间共用），值单位分
  Future<int> paidTotalInRange(int startMs, int endMs) async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(amount),0) AS t FROM payments WHERE paid_at>=? AND paid_at<?',
          [startMs, endMs],
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 任意时间段全部收款明细（含项目标题），按收款时间倒序
  Future<List<Map<String, Object?>>> paymentsInRange(
      int startMs, int endMs) async {
    final d = await db;
    return _guard(() => d.rawQuery(
          'SELECT p.*, COALESCE(pr.title, \'\') AS project_title '
          'FROM payments p LEFT JOIN projects pr ON pr.id = p.project_id '
          'WHERE p.paid_at>=? AND p.paid_at<? '
          'ORDER BY p.paid_at DESC',
          [startMs, endMs],
        ));
  }

  // 近 12 个月每月收入（分），返回 [(年, 月, 金额)]
  Future<List<Map<String, int>>> monthlyIncomeLast12() async {
    final d = await db;
    final now = DateTime.now();
    final list = <Map<String, int>>[];
    for (int i = 11; i >= 0; i--) {
      final m = DateTime(now.year, now.month - i, 1);
      final start = m.millisecondsSinceEpoch;
      final end = DateTime(now.year, now.month - i + 1, 1).millisecondsSinceEpoch;
      final rows = await _guard(() => d.rawQuery(
            'SELECT COALESCE(SUM(amount),0) AS t FROM payments WHERE paid_at>=? AND paid_at<?',
            [start, end],
          ));
      list.add({
        'year': m.year,
        'month': m.month,
        'amount': (rows.first['t'] as num?)?.toInt() ?? 0,
      });
    }
    return list;
  }

  // 客户贡献排行（分）：按项目归属客户汇总已收金额，返回 [(customerName, totalFen)]
  Future<List<Map<String, Object?>>> customerContribution() async {
    final d = await db;
    return _guard(() => d.rawQuery('''
      SELECT COALESCE(c.name, '') AS customer_name,
             COALESCE(SUM(p.amount),0) AS total
      FROM payments p
      LEFT JOIN projects pr ON pr.id = p.project_id
      LEFT JOIN customers c ON c.id = pr.customer_id
      GROUP BY COALESCE(c.name, '')
      ORDER BY total DESC
    '''));
  }

  // 待收总额（分）：所有 status=pending 的待收款合计
  Future<int> pendingTotal() async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT COALESCE(SUM(amount),0) AS t FROM pending_collections WHERE status=?',
        [PendingStatus.pending.index]));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 收款 / 待收构成：已收总额 与 待收总额，均单位分
  Future<Map<String, int>> paidVsPendingSummary() async {
    final paid = await allPaidTotal();
    final pending = await pendingTotal();
    return {'paid': paid, 'pending': pending};
  }

  // v1.22.0 有效报价总额（分）：仅统计 已发送/客户确认/已成交 三个业务态，
  // 草稿(draft)与作废(voided)不参与收入统计，模板(is_template=1)也不参与。
  // 可选时间范围（按报价创建时间 created_at，startMs/endMs 传 0 表示不限）。
  Future<int> quotesTotalInRange({int startMs = 0, int endMs = 0}) async {
    final d = await db;
    final cond = StringBuffer('WHERE is_template=0 AND status IN (?,?,?)');
    final args = <Object?>[
      QuoteStatus.sent.index,
      QuoteStatus.confirmed.index,
      QuoteStatus.deal.index,
    ];
    if (startMs > 0) {
      cond.write(' AND created_at>=?');
      args.add(startMs);
    }
    if (endMs > 0) {
      cond.write(' AND created_at<?');
      args.add(endMs);
    }
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(total),0) AS t FROM quotes $cond',
          args,
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // v1.22.0 按报价类型分类汇总有效报价金额（简单 simple / 详细 full），
  // 分类汇总口径同 quotesTotalInRange：排除草稿/作废/模板。
  Future<List<Map<String, Object?>>> quotesByTypeInRange(
      {int startMs = 0, int endMs = 0}) async {
    final d = await db;
    final cond = StringBuffer('is_template=0 AND status IN (?,?,?)');
    final args = <Object?>[
      QuoteStatus.sent.index,
      QuoteStatus.confirmed.index,
      QuoteStatus.deal.index,
    ];
    if (startMs > 0) {
      cond.write(' AND created_at>=?');
      args.add(startMs);
    }
    if (endMs > 0) {
      cond.write(' AND created_at<?');
      args.add(endMs);
    }
    return _guard(() => d.rawQuery(
          'SELECT quote_type AS type, COALESCE(SUM(total),0) AS total '
          'FROM quotes WHERE $cond GROUP BY quote_type',
          args,
        ));
  }

  // v1.22.0 指定时间段内收入按客户分类汇总（分）。
  // 基于 payments.paid_at 过滤，客户归属沿用「收款→项目→客户」链路。
  Future<List<Map<String, Object?>>> customerContributionInRange(
      int startMs, int endMs) async {
    final d = await db;
    return _guard(() => d.rawQuery('''
      SELECT COALESCE(c.name, '') AS customer_name,
             COALESCE(SUM(p.amount),0) AS total
      FROM payments p
      LEFT JOIN projects pr ON pr.id = p.project_id
      LEFT JOIN customers c ON c.id = pr.customer_id
      WHERE p.paid_at>=? AND p.paid_at<?
      GROUP BY COALESCE(c.name, '')
      ORDER BY total DESC
    ''', [startMs, endMs]));
  }

  // v1.22.0 指定时间段内收入按项目阶段分类汇总（分）。
  // 项目阶段取 projects.status（接单/制作中/待收尾款/完结），已删除项目归「其他」，
  // 作为统计看板「按项目」分类汇总维度（项目目前无独立类型字段）。
  Future<List<Map<String, Object?>>> incomeByProjectStatus(
      int startMs, int endMs) async {
    final d = await db;
    return _guard(() => d.rawQuery('''
      SELECT pr.status AS status, COALESCE(SUM(p.amount),0) AS total
      FROM payments p
      LEFT JOIN projects pr ON pr.id = p.project_id
      WHERE p.paid_at>=? AND p.paid_at<?
      GROUP BY pr.status
      ORDER BY total DESC
    ''', [startMs, endMs]));
  }

  // 对账汇总：每个项目 约定总额/已收/待收（均分）
  Future<List<Map<String, Object?>>> reconciliationSummary() async {
    final d = await db;
    return _guard(() => d.rawQuery('''
      SELECT pr.id AS project_id,
             COALESCE(pr.title, '') AS project_title,
             COALESCE(c.name, '') AS customer_name,
             COALESCE(pr.amount_total,0) AS amount_total,
             COALESCE((SELECT SUM(p.amount) FROM payments p WHERE p.project_id = pr.id),0) AS paid_total,
             COALESCE((SELECT SUM(pc.amount) FROM pending_collections pc WHERE pc.project_id = pr.id AND pc.status = 0),0) AS pending_total
      FROM projects pr
      LEFT JOIN customers c ON c.id = pr.customer_id
      ORDER BY pr.updated_at DESC
    '''));
  }

  // ---------- 第17批 收款对账增强（v1.28.0 / db v16）----------
  // 全量收款流水明细（含项目/客户/关联报价标题），按收款时间倒序。
  // reconciled 传 null=全部、true=仅未对账、false=仅已对账。
  Future<List<Map<String, Object?>>> reconciliationFlows(
      {bool? reconciled}) async {
    final d = await db;
    final sb = StringBuffer(
      'SELECT p.*, '
      "COALESCE(pr.title, '') AS project_title, "
      "COALESCE(c.name, '') AS customer_name, "
      "COALESCE(q.title, '') AS quote_title "
      'FROM payments p '
      'LEFT JOIN projects pr ON pr.id = p.project_id '
      'LEFT JOIN customers c ON c.id = pr.customer_id '
      'LEFT JOIN quotes q ON q.id = p.quote_id',
    );
    final args = <Object?>[];
    if (reconciled != null) {
      sb.write(' WHERE p.reconciled = ?');
      args.add(reconciled ? 1 : 0);
    }
    sb.write(' ORDER BY p.paid_at DESC');
    return _guard(() => d.rawQuery(sb.toString(), args));
  }

  // 指定报价单关联的全部收款流水（从报价单看已收），按收款时间倒序。
  Future<List<Map<String, Object?>>> paymentsByQuote(int quoteId) async {
    final d = await db;
    return _guard(() => d.rawQuery(
          'SELECT p.*, '
          "COALESCE(pr.title, '') AS project_title "
          'FROM payments p LEFT JOIN projects pr ON pr.id = p.project_id '
          'WHERE p.quote_id=? ORDER BY p.paid_at DESC',
          [quoteId],
        ));
  }

  // 指定报价单已收合计（分）：基于 quote_id 精确关联。
  Future<int> quotePaidTotal(int quoteId) async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
          'SELECT COALESCE(SUM(amount),0) AS t FROM payments WHERE quote_id=?',
          [quoteId],
        ));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 切换收款流水对账标记（0 未对账 / 1 已对账）。
  Future<void> setPaymentReconciled(int id, bool reconciled) async {
    await _updateByWhere(
      'payments',
      {'reconciled': reconciled ? 1 : 0},
      where: 'id=?',
      whereArgs: [id],
    );
  }

  // 有待收提醒设置的项目（due_date>0 且存在未结清待收）
  Future<List<Map<String, Object?>>> projectsWithPendingReminder() async {
    final d = await db;
    return _guard(() => d.rawQuery('''
      SELECT pr.id AS project_id, pr.title AS project_title, pr.due_date,
             COALESCE((SELECT SUM(pc.amount) FROM pending_collections pc WHERE pc.project_id = pr.id AND pc.status = 0),0) AS pending_total
      FROM projects pr
      WHERE pr.due_date > 0
        AND EXISTS(SELECT 1 FROM pending_collections pc WHERE pc.project_id = pr.id AND pc.status = 0)
    '''));
  }

  // ---------- quotes（报价单历史 v7，同步表）----------
  // v1.21.0 起业务列表与统计默认不含模板（is_template=1 的仅用于模板套用）。
  Future<List<Quote>> getQuotes() async {
    final rows = await _all('quotes',
        where: 'is_template=?', whereArgs: [0], orderBy: 'created_at DESC');
    return rows.map(Quote.fromMap).toList();
  }

  Future<List<Quote>> getQuotesByCustomer(int customerId) async {
    final rows = await _all('quotes',
        where: 'customer_id=?',
        whereArgs: [customerId],
        orderBy: 'created_at DESC');
    return rows.map(Quote.fromMap).toList();
  }

  Future<List<Quote>> getQuotesByProject(int projectId) async {
    final rows = await _all('quotes',
        where: 'project_id=?',
        whereArgs: [projectId],
        orderBy: 'created_at DESC');
    return rows.map(Quote.fromMap).toList();
  }

  // v1.21.0 模板列表：仅返回 is_template=1 的模板（不含普通报价单）。
  Future<List<Quote>> getQuoteTemplates() async {
    final rows = await _all('quotes',
        where: 'is_template=?', whereArgs: [1], orderBy: 'created_at DESC');
    return rows.map(Quote.fromMap).toList();
  }

  // v1.21.0 快速状态流转：仅改 status 与 updated_at，走同步通道通知刷新。
  Future<void> updateQuoteStatus(int id, QuoteStatus status) async {
    await _updateByWhere(
      'quotes',
      {
        'status': status.index,
        'updated_at': now(),
      },
      where: 'id=?',
      whereArgs: [id],
    );
    _notify();
  }

  Future<int> insertQuote(Quote q) async {
    return _insertSync('quotes', q.toMap()..remove('id'));
  }

  Future<void> updateQuote(Quote q) async {
    await _updateSyncById('quotes', q.toMap(), q.id!);
  }

  Future<void> deleteQuote(int id) async {
    await _deleteSyncById('quotes', id);
  }

  // ---------- pending_collections（待收款 v9，同步表）----------
  Future<List<PendingCollection>> getPendingCollections(
      {bool onlyPending = false}) async {
    final rows = onlyPending
        ? await _all('pending_collections',
            where: 'status=?',
            whereArgs: [PendingStatus.pending.index],
            orderBy: 'created_at DESC')
        : await _all('pending_collections', orderBy: 'created_at DESC');
    return rows.map(PendingCollection.fromMap).toList();
  }

  Future<int> insertPendingCollection(PendingCollection pc) async {
    return _insertSync('pending_collections', pc.toMap()..remove('id'));
  }

  Future<void> updatePendingCollection(PendingCollection pc) async {
    await _updateSyncById('pending_collections', pc.toMap(), pc.id!);
  }

  Future<void> settlePending(int id) async {
    await _updateByWhere(
      'pending_collections',
      {
        'status': PendingStatus.done.index,
        'settled_at': now(),
        'updated_at': now(),
      },
      where: 'id=?',
      whereArgs: [id],
    );
    _notify();
  }

  Future<void> deletePendingCollection(int id) async {
    await _deleteSyncById('pending_collections', id);
  }

  // ---------- milestones（项目里程碑 v9，同步表）----------
  Future<List<Milestone>> getMilestones(int projectId) async {
    final rows = await _all('milestones',
        where: 'project_id=?', whereArgs: [projectId], orderBy: 'created_at ASC');
    return rows.map(Milestone.fromMap).toList();
  }

  Future<int> insertMilestone(Milestone ms) async {
    return _insertSync('milestones', ms.toMap()..remove('id'));
  }

  Future<void> updateMilestone(Milestone ms) async {
    await _updateSyncById('milestones', ms.toMap(), ms.id!);
  }

  Future<void> deleteMilestone(int id) async {
    await _deleteSyncById('milestones', id);
  }

  // ---------- ledger_entries（日常记账 v23，同步表）----------
  Future<List<LedgerEntry>> getLedgerEntries() async {
    final rows = await _all('ledger_entries', orderBy: 'entry_date DESC, id DESC');
    return rows.map(LedgerEntry.fromMap).toList();
  }

  Future<int> insertLedgerEntry(LedgerEntry entry) async {
    final id = await _insertSync('ledger_entries', entry.toMap()..remove('id'));
    _notifyLedgerChanged();
    return id;
  }

  Future<void> updateLedgerEntry(LedgerEntry entry) async {
    await _updateSyncById('ledger_entries', entry.toMap(), entry.id!);
    _notifyLedgerChanged();
  }

  Future<void> deleteLedgerEntry(int id) async {
    await _deleteSyncById('ledger_entries', id);
    _notifyLedgerChanged();
  }

  /// 记账数据变更后触发桌面小组件刷新（v1.46.1，静默，失败不影响主流程）。
  void _notifyLedgerChanged() {
    final cb = onLedgerChanged;
    if (cb != null) unawaited(cb());
  }

  // ---------- contracts（合同/协议 v10，同步表）----------
  Future<List<Contract>> getContracts() async {
    final rows = await _all('contracts', orderBy: 'signed_at DESC');
    return rows.map(Contract.fromMap).toList();
  }

  Future<int> insertContract(Contract c) async {
    return _insertSync('contracts', c.toMap()..remove('id'));
  }

  Future<void> updateContract(Contract c) async {
    await _updateSyncById('contracts', c.toMap(), c.id!);
  }

  Future<void> deleteContract(int id) async {
    await _deleteSyncById('contracts', id);
  }

  // ---------- attachments（附件 v25，同步表）----------
  // 按归属（项目/合同）查询附件，按创建时间倒序。
  Future<List<Map<String, Object?>>> getAttachments(
      String ownerType, int ownerId) async {
    return _all('attachments',
        where: 'owner_type=? AND owner_id=?',
        whereArgs: [ownerType, ownerId],
        orderBy: 'created_at DESC');
  }

  Future<int> insertAttachment(Map<String, Object?> data) async {
    return _insertSync('attachments', data..remove('id'));
  }

  Future<void> deleteAttachment(int id) async {
    await _deleteSyncById('attachments', id);
  }

  // ---------- feedbacks（意见反馈）----------
  // 插入一条本地反馈。[serverId] 服务器反馈 id（便于合并作者回复）；
  // [synced] 1=已提交服务器，0=仅本地草稿（网络失败自动标记）。
  Future<int> insertFeedback({
    required int type,
    required String content,
    String contact = '',
    int? serverId,
    int synced = 1,
  }) async {
    return _insert('feedbacks', {
      'type': type,
      'content': content,
      'contact': contact,
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'server_id': serverId,
      'synced': synced,
    });
  }

  Future<List<Map<String, Object?>>> getFeedbacks() async {
    return _all('feedbacks', orderBy: 'created_at DESC');
  }

  // 按服务器反馈 id 更新回复信息与同步状态（离线合并作者回复）。
  Future<void> updateFeedbackReply({
    required int serverId,
    String? reply,
    int? repliedAt,
    int? synced,
  }) async {
    final data = <String, Object?>{
      'reply': ?reply,
      'replied_at': ?repliedAt,
      'synced': ?synced,
    };
    await _updateByWhere('feedbacks', data,
        where: 'server_id=?', whereArgs: [serverId]);
  }

  // 将服务器 /api/feedback/mine 返回的一条反馈合并进本地反馈箱：
  // - 已存在（按 server_id 匹配）：仅刷新作者回复，以服务器回复为准，不回写本地编辑内容；
  // - 不存在：以服务器数据为准新增（记录 server_id 便于后续匹配）。
  Future<void> upsertFeedbackFromServer({
    int? serverId,
    required int type,
    required String content,
    String contact = '',
    required int createdAt,
    String? reply,
    int? repliedAt,
  }) async {
    if (serverId != null) {
      final exist =
          await _one('feedbacks', where: 'server_id=?', whereArgs: [serverId]);
      if (exist != null) {
        final data = <String, Object?>{
          'reply': ?reply,
          'replied_at': ?repliedAt,
          if (reply != null || repliedAt != null) 'synced': 1,
        };
        await _updateByWhere('feedbacks', data,
            where: 'server_id=?', whereArgs: [serverId]);
        return;
      }
    }
    // 新增服务器条目（本地可能无对应记录，例如跨设备登录后同步）
    await _insert('feedbacks', {
      'type': type,
      'content': content,
      'contact': contact,
      'created_at': createdAt,
      'server_id': serverId,
      'reply': reply,
      'replied_at': repliedAt,
      'synced': 1,
    });
  }

  // ---------- invitees（推广活动 - 被邀请人）----------
  Future<List<Invitee>> getInvitees(int inviterUserId) async {
    final rows = await _all('invitees',
        where: 'inviter_user_id=?',
        whereArgs: [inviterUserId],
        orderBy: 'invited_at DESC');
    return rows.map(Invitee.fromMap).toList();
  }

  Future<int> insertInvitee(Invitee inv) async {
    return _insert('invitees', inv.toMap()..remove('id'));
  }

  Future<void> updateInvitee(Invitee inv) async {
    await _updateById('invitees', inv.toMap(), inv.id!);
  }

  Future<void> deleteInvitee(int id) async {
    await _deleteById('invitees', id);
  }

  // ---------- 推广活动 - 邀请码（本地生成，存 settings）----------
  // 读取我的邀请码；不存在则生成并落库。规则：JD + 4 位（1000+userId），稳定可读。
  Future<String> getOrCreateInviteCode(int userId) async {
    final key = 'invite_code_$userId';
    final exist = await getSetting(key);
    if (exist != null && exist.isNotEmpty) return exist;
    final code = 'JD${1000 + userId}';
    await setSetting(key, code);
    return code;
  }

  // 我注册时填写的邀请码（来自哪位邀请人），存 settings
  Future<String?> getMyInviterCode() => getSetting('my_inviter_code');
  Future<void> setMyInviterCode(String code) =>
      setSetting('my_inviter_code', code);

  // ---------- 收款码（微信 / 支付宝二维码图片路径）----------
  Future<String?> getWxQrPath() => getSetting('wx_qr_path');
  Future<void> setWxQrPath(String path) => setSetting('wx_qr_path', path);
  Future<String?> getAliQrPath() => getSetting('ali_qr_path');
  Future<void> setAliQrPath(String path) => setSetting('ali_qr_path', path);

  // ---------- 第15批 订阅订单（subscription_orders，过渡期本地闭环）----------
  // 订阅渠道（channel）与状态（status）常量。
  static const String subChannelPayment = 'payment'; // 购买（手动收款上报）
  static const String subChannelRedeem = 'redeem'; // 兑换码激活
  static const String subChannelInvite = 'invite'; // 邀请送月
  static const String subStatusPending = 'pending'; // 待确认（已提交待人工核）
  static const String subStatusPaid = 'paid'; // 已开通（已确认到账）
  static const String subStatusGranted = 'granted'; // 已发放（兑换码/邀请送月已落地）

  // 插入一条订阅订单记录，返回自增 id。
  Future<int> insertSubscriptionOrder({
    required int userId,
    String phone = '',
    String planKey = '',
    String planName = '',
    int amount = 0,
    String channel = subChannelPayment,
    String status = subStatusPending,
    String refNo = '',
    int synced = 0,
  }) async {
    final t = DateTime.now().millisecondsSinceEpoch;
    return _insert('subscription_orders', {
      'user_id': userId,
      'phone': phone,
      'plan_key': planKey,
      'plan_name': planName,
      'amount': amount,
      'channel': channel,
      'status': status,
      'ref_no': refNo,
      'synced': synced,
      'created_at': t,
      'updated_at': t,
    });
  }

  // 我的订阅订单明细（按时间倒序）。
  Future<List<Map<String, Object?>>> subscriptionOrders(int userId) async {
    return _all('subscription_orders',
        where: 'user_id=?', whereArgs: [userId], orderBy: 'created_at DESC');
  }

  // 某用户指定渠道/状态的订阅订单数（兑换码去重、防止重复发放等）。
  Future<int> subscriptionOrderCount({
    required int userId,
    String? channel,
    String? status,
  }) async {
    final cond = StringBuffer('user_id=?');
    final args = <Object?>[userId];
    if (channel != null) {
      cond.write(' AND channel=?');
      args.add(channel);
    }
    if (status != null) {
      cond.write(' AND status=?');
      args.add(status);
    }
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT COUNT(*) AS c FROM subscription_orders WHERE $cond', args));
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  // ---------- 推广赠送 VIP 状态（避免重复赠送）----------
  Future<bool> inviteBonusGranted(int userId) async {
    final v = await getSetting('invite_bonus_granted_$userId');
    return v == '1';
  }

  Future<void> markInviteBonusGranted(int userId) =>
      setSetting('invite_bonus_granted_$userId', '1');

  // ---------- 钱包 / 提现（v5）----------

  // 全部已收总额（所有 payments 合计），单位分
  Future<int> allPaidTotal() async {
    final d = await db;
    final rows = await _guard(
        () => d.rawQuery('SELECT COALESCE(SUM(amount),0) AS t FROM payments'));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 已提交提现总额（含待处理/处理中/已提现，均占用可提现额度），单位分
  Future<int> totalWithdrawn() async {
    final d = await db;
    final rows = await _guard(
        () => d.rawQuery('SELECT COALESCE(SUM(amount),0) AS t FROM withdrawals'));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 已确认到账的充值总额（仅 status=done），单位分
  Future<int> totalRecharged() async {
    final d = await db;
    final rows = await _guard(() => d.rawQuery(
        'SELECT COALESCE(SUM(amount),0) AS t FROM recharges WHERE status=?',
        [RechargeStatus.done.index]));
    return (rows.first['t'] as num?)?.toInt() ?? 0;
  }

  // 可提现余额（分）= 累计收款 + 累计充值到账 - 已提交提现
  // ⚠️ 已废弃（v1.47.1 钱包资金漏洞修复）：钱包余额只累计推广返利佣金，
  // 项目收款/充值不再进入钱包；此方法保留仅为兼容旧数据查询，勿再用于余额/提现判断。
  Future<int> withdrawableBalance() async {
    final paid = await allPaidTotal();
    final recharged = await totalRecharged();
    final withdrawn = await totalWithdrawn();
    final v = paid + recharged - withdrawn;
    return v < 0 ? 0 : v;
  }

  Future<int> insertRecharge(Recharge r) async {
    return _insert('recharges', r.toMap()..remove('id'));
  }

  Future<List<Recharge>> getRecharges() async {
    final rows = await _all('recharges', orderBy: 'created_at DESC');
    return rows.map(Recharge.fromMap).toList();
  }

  Future<void> updateRecharge(Recharge r) async {
    await _updateById('recharges', r.toMap(), r.id!);
  }

  Future<int> insertWithdrawal(Withdrawal w) async {
    return _insert('withdrawals', w.toMap()..remove('id'));
  }

  Future<List<Withdrawal>> getWithdrawals() async {
    final rows = await _all('withdrawals', orderBy: 'created_at DESC');
    return rows.map(Withdrawal.fromMap).toList();
  }

  Future<void> updateWithdrawal(Withdrawal w) async {
    await _updateById('withdrawals', w.toMap(), w.id!);
  }

  // 读取已保存的提现账户
  Future<WithdrawAccount> getWithdrawAccount() async {
    final raw = await getSetting(AppConfig.withdrawAccountKey);
    return WithdrawAccount.fromJson(raw);
  }

  Future<void> setWithdrawAccount(WithdrawAccount acc) =>
      setSetting(AppConfig.withdrawAccountKey, acc.toJson());

  // ---------- 通用记录 records（v1.49.11 / db v26）----------
  // 模板定义由服务端 /api/schema/records 下发（App 不硬编码业务字段），本地只存条目。
  // 返回结构对业务层暴露 `values`（Map），value_json 的编解码封装在本层内部。

  static Map<String, dynamic> _recordDecode(Map<String, Object?> row) {
    final out = <String, dynamic>{...row};
    final raw = out.remove('values_json');
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final v = jsonDecode(raw);
        if (v is Map) out['values'] = v;
      } catch (_) {
        // 坏数据不抛错，按空值展示，避免记录列表整页打不开。
      }
    }
    out['values'] = out['values'] ?? <String, dynamic>{};
    return out;
  }

  // 某模板下的记录（created_at 倒序）。
  Future<List<Map<String, dynamic>>> recordList(String templateId) async {
    final rows = await _all('records',
        where: 'template_id=? AND _deleted=0',
        whereArgs: [templateId],
        orderBy: 'created_at DESC, id DESC');
    return rows.map(_recordDecode).toList();
  }

  Future<Map<String, dynamic>?> recordById(int id) async {
    final row = await _one('records', where: 'id=?', whereArgs: [id]);
    return row == null ? null : _recordDecode(row);
  }

  // 新建记录：补 created_at / updated_at，触发同步推送。
  Future<int> recordCreate(
      String templateId, String title, Map<String, dynamic> values) async {
    final ts = now();
    return _insertSync('records', {
      'template_id': templateId,
      'title': _recordTitle(title),
      'values_json': _recordValuesJson(values),
      'created_at': ts,
    });
  }

  // 更新记录：整体覆盖 title / values。
  Future<void> recordUpdate(
      int id, String title, Map<String, dynamic> values) async {
    await _updateSyncById('records', {
      'title': _recordTitle(title),
      'values_json': _recordValuesJson(values),
    }, id);
  }

  // v1.49.11：记录内容是用户自由输入的，写入前做一次长度兜底，
  // 避免单字段超 2000 / 整体超 4000 被服务端拒收——
  // 服务端 push 是整批校验，一条超限记录会让整个账号的同步全部失败。
  static const int _recFieldMax = 1900;
  static const int _recTotalMax = 3800;

  static String _recordTitle(String title) =>
      title.length > 200 ? title.substring(0, 200) : title;

  static String _recordValuesJson(Map<String, dynamic> values) {
    final out = <String, dynamic>{};
    values.forEach((k, v) {
      out[k] = (v is String && v.length > _recFieldMax)
          ? v.substring(0, _recFieldMax)
          : v;
    });
    var s = jsonEncode(out);
    if (s.length <= _recTotalMax) return s;
    // 整体仍超限：优先压缩最长的文本字段，尽量保住其它字段
    final keys = out.keys.toList();
    keys.sort((a, b) {
      final la = out[a] is String ? (out[a] as String).length : 0;
      final lb = out[b] is String ? (out[b] as String).length : 0;
      return lb.compareTo(la);
    });
    for (final k in keys) {
      final v = out[k];
      if (v is! String) continue;
      out[k] = v.length > 200 ? v.substring(0, 200) : v;
      s = jsonEncode(out);
      if (s.length <= _recTotalMax) return s;
    }
    return s;
  }

  // 删除记录：物理删除 + 写同步墓碑（其它端据此删除）。
  Future<void> recordDelete(int id) => _deleteSyncById('records', id);



  // 记录一条删除墓碑（不触发数据变更通知，避免同步应用路径回调循环）。
  Future<void> addTombstone(String table, int id) async {
    await _insert('sync_tombstones', {
      'table_name': table,
      'row_id': id,
      'deleted_at': now(),
    });
  }

  // 读取某同步表的全部原始行（供上传 / 合并）。
  Future<List<Map<String, Object?>>> syncRows(String table) async {
    final rows = await _all(table);
    if (table == 'records') {
      return rows.map(_recordRowToSync).toList();
    }
    return rows;
  }

  // 按 id 读取某同步表的一行（供冲突比较）；不存在返回 null。
  Future<Map<String, Object?>?> syncRowById(String table, int id) async {
    final row = await _one(table, where: 'id=?', whereArgs: [id]);
    if (row != null && table == 'records') return _recordRowToSync(row);
    return row;
  }

  // records 表跨端列名映射（v1.49.11）：本地 values_json（JSON 字符串，因 values 是
  // SQL 保留字不能作列名）↔ 云端同步行 values（对象）。仅在同步边界
  // （syncRows / syncRowById / upsertSyncRow）做转换，业务层始终面对本地列名。
  // 容错：云端 values 缺失 / 解析失败一律回落空对象或原样字符串，不让单行坏数据
  // 中断整表同步。
  static Map<String, Object?> _recordRowToSync(Map<String, Object?> row) {
    final out = Map<String, Object?>.from(row);
    final raw = out.remove('values_json');
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final v = jsonDecode(raw);
        out['values'] = v is Map ? v : <String, Object?>{};
      } catch (_) {
        out['values'] = <String, Object?>{};
      }
    } else {
      out['values'] = <String, Object?>{};
    }
    return out;
  }

  static void _recordRowFromSync(Map<String, Object?> row) {
    if (!row.containsKey('values')) return;
    final v = row.remove('values');
    if (v == null) return;
    if (v is String) {
      row['values_json'] = v;
    } else if (v is Map) {
      row['values_json'] = jsonEncode(v);
    } else {
      row['values_json'] = jsonEncode({'value': v});
    }
  }

  // 按主键 upsert 一行服务器下发的数据（剥离内部字段 _ts / _deleted）。
  // 不触发数据变更通知（同步回写不应再次触发推送）。
  // customer_tags / tag_items 额外按业务唯一键去重：云端可能同时存在两端各自生成的
  // 同键行（App 推 id=A、网页推 id=B），落地时删除本地同键旧行（静默，不写墓碑），
  // 保证本地最终只保留服务器最新一份，避免渲染 / 统计出现重复。
  Future<void> upsertSyncRow(String table, Map<String, Object?> row) async {
    final clean = Map<String, Object?>.from(row)
      ..remove('_ts')
      ..remove('_deleted');
    // records：云端 values（对象）→ 本地 values_json（JSON 字符串），见 _recordRowFromSync。
    if (table == 'records') _recordRowFromSync(clean);
    // v1.49.11：云端行可能带本地表没有的列（其它端新增字段 / 跨版本字段演进），
    // 直接 insert 会抛「no such column」并中断整表落地，这里按期望列裁一刀。
    final expCols = expectedColumns[table];
    if (expCols != null) {
      clean.removeWhere((k, _) => !expCols.contains(k));
    }
    final id = clean['id'];
    if (id == null) return;
    final d = await db;
    await _guard(() async {
      if (table == 'customer_tags') {
        final cid = clean['customer_id'];
        final tid = clean['tag_id'];
        if (cid != null && tid != null) {
          final dup = await _one(table,
              where: 'customer_id=? AND tag_id=?', whereArgs: [cid, tid]);
          if (dup != null && dup['id'] != id) {
            await d.delete(table, where: 'id=?', whereArgs: [dup['id']]);
          }
        }
      } else if (table == 'tag_items') {
        final kind = clean['kind'];
        final name = clean['name'];
        if (kind != null && name != null) {
          final dup = await _one(table,
              where: 'kind=? AND name=?', whereArgs: [kind, name]);
          if (dup != null && dup['id'] != id) {
            await d.delete(table, where: 'id=?', whereArgs: [dup['id']]);
          }
        }
      }
      await d.insert(
        table,
        clean,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  // 静默删除一行（同步应用服务器删除时使用，不再产生墓碑）。
  Future<void> deleteRowSilently(String table, int id) async {
    await _deleteById(table, id, strict: false);
  }

  // 全部待上传墓碑（table_name / row_id / deleted_at）。
  Future<List<Map<String, Object?>>> getTombstones() async {
    return _all('sync_tombstones', orderBy: 'deleted_at ASC');
  }

  // 推送成功后清空墓碑。
  Future<void> clearTombstones() async {
    final d = await db;
    await _guard(() => d.delete('sync_tombstones'));
  }

  // 各同步表行数（切换存储方式 / 首次上传时的数据量展示）。
  Future<Map<String, int>> syncTableCounts() async {
    final tables = [
      'customers',
      'projects',
      'payments',
      'quotes',
      'pending_collections',
      'milestones',
      'contracts',
      'tags',
      'customer_tags',
      'tag_items',
      'ledger_entries',
    ];
    final d = await db;
    final counts = <String, int>{};
    for (final t in tables) {
      final rows = await _guard(() => d.rawQuery('SELECT COUNT(*) AS c FROM $t'));
      counts[t] = (rows.first['c'] as num?)?.toInt() ?? 0;
    }
    return counts;
  }
}

// ============================================================
// 数据库自检 - 预期表结构（v1.23.0）
// 每张业务表的「完整合法列集合」，供 healthCheck() 与 PRAGMA table_info 实测结果比对。
// 注意：新增表 / 新增列时必须同步维护本集合与对应迁移函数，避免自检误报缺列。
// ============================================================
const Map<String, Set<String>> expectedColumns = {
  'customers': {
    'id', 'name', 'contact', 'note', 'industry', 'source', 'location',
    'last_contact_at', 'created_at', 'updated_at',
  },
  'projects': {
    'id', 'customer_id', 'title', 'status', 'note', 'amount_total', 'created_at',
    'updated_at', 'due_date', 'remind_at', 'progress', 'deliver_date',
  },
  'payments': {
    'id', 'project_id', 'amount', 'type', 'type_label', 'paid_at', 'note',
    'reconciled', 'quote_id',
  },
  'settings': {'key', 'value'},
  'users': {
    'id', 'phone', 'pass_hash', 'nickname', 'is_pro', 'pro_expire_at',
    'created_at',
  },
  'feedbacks': {
    'id', 'type', 'content', 'contact', 'created_at', 'server_id', 'reply',
    'replied_at', 'synced',
  },
  'invitees': {
    'id', 'inviter_user_id', 'name', 'phone', 'invited_at', 'paid',
    'pay_amount', 'rebate', 'paid_at',
  },
  'withdrawals': {
    'id', 'amount', 'method', 'account_name', 'account_no', 'status',
    'created_at', 'note',
  },
  'recharges': {'id', 'amount', 'method', 'status', 'created_at', 'note'},
  'quotes': {
    'id', 'project_id', 'customer_id', 'title', 'tax_rate', 'lines_json',
    'total', 'created_at', 'quote_type', 'note', 'tax_include', 'status',
    'is_template', 'updated_at', 'image_path',
  },
  'pending_collections': {
    'id', 'project_id', 'quote_id', 'customer_id', 'title', 'amount',
    'due_date', 'status', 'created_at', 'settled_at',
  },
  'milestones': {'id', 'project_id', 'name', 'amount', 'done', 'due_date', 'created_at'},
  // records 通用记录表（v1.49.11 / db v26）：本地 values_json ↔ 同步行 values
  'records': {
    'id', 'template_id', 'title', 'values_json', 'created_at', 'updated_at',
    '_ts', '_deleted',
  },
  'contracts': {
    'id', 'target', 'amount', 'project_id', 'status', 'signed_at',
    'contract_no', 'note',
  },
  'sync_tombstones': {'id', 'table_name', 'row_id', 'deleted_at'},
  'subscription_orders': {
    'id', 'user_id', 'phone', 'plan_key', 'plan_name', 'amount', 'channel',
    'status', 'ref_no', 'synced', 'created_at', 'updated_at',
  },
  'tags': {'id', 'name', 'color', 'created_at', 'updated_at'},
  'customer_tags': {'id', 'customer_id', 'tag_id', 'created_at', 'updated_at'},
  'tag_items': {'id', 'kind', 'name', 'created_at', 'updated_at'},
  'ledger_entries': {
    'id', 'amount', 'kind', 'category', 'note', 'project_id', 'entry_date',
    'created_at', 'updated_at', '_deleted',
  },
};

/// 单表结构完整性检查结果。
class TableIntegrity {
  const TableIntegrity({
    required this.table,
    required this.exists,
    this.missingColumns = const [],
    this.extraColumns = const [],
  });

  final String table;
  final bool exists;
  final List<String> missingColumns;
  final List<String> extraColumns;

  bool get ok => exists && missingColumns.isEmpty && extraColumns.isEmpty;

  String get describe {
    if (!exists) return L10n.instance.t('database_table_missing');
    if (missingColumns.isNotEmpty) return L10n.instance.t('database_missing_columns', args: {'v0': missingColumns.join(', ')});
    if (extraColumns.isNotEmpty) return L10n.instance.t('database_extra_columns', args: {'v0': extraColumns.join(', ')});
    return L10n.instance.t('database_table_ok');
  }
}

/// 数据库自检报告（表结构完整性 + 数据可恢复性提示）。
class DbHealthReport {
  const DbHealthReport({
    required this.checkedAt,
    required this.integrityCheck,
    required this.tables,
    required this.foreignKeyIssues,
    required this.rowCounts,
  });

  final DateTime checkedAt;

  /// PRAGMA integrity_check(1) 结果：'ok' 表示库文件完整，否则为具体损坏信息。
  final String integrityCheck;

  /// 存在异常的表的检查结果；结构完全正常的表不在此列表。
  final List<TableIntegrity> tables;

  /// foreign_key_check 查出的外键引用问题（空列表 = 无问题）。
  final List<String> foreignKeyIssues;

  /// 各表行数（仅统计存在且可读的表）。
  final Map<String, int> rowCounts;

  bool get healthy =>
      integrityCheck == 'ok' &&
      foreignKeyIssues.isEmpty &&
      tables.every((t) => t.ok);

  int get totalRows => rowCounts.values.fold(0, (sum, n) => sum + n);
}
