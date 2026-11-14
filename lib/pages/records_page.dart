import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api_client.dart';
import '../database.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets/app_ui.dart';

/// 记录中心（v1.49.11 / db v26）：通用记录页。
///
/// 设计要点：
/// - 模板定义由服务端 `GET /api/schema/records` 下发（App 不硬编码业务字段），
///   拉取失败时回落本地缓存，缓存也没有才用内置兜底模板，保证离线可用；
/// - 条目落本地 SQLite `records` 表，走同步通道（records 在 SyncService.tables 内）；
/// - 字段类型仅 text / textarea / number / date / select / checkbox / image，
///   不含金额类型（护栏：防止用户把记录当账本用造成口径混乱）。
class RecordsPage extends StatefulWidget {
  const RecordsPage({super.key});

  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

/// 模板字段定义。
class RecordField {
  RecordField({
    required this.key,
    required this.label,
    required this.type,
    required this.required,
    this.options = const <String>[],
  });

  final String key;
  final String label;
  final String type;
  final bool required;
  final List<String> options;

  static RecordField fromJson(Map<String, dynamic> m) => RecordField(
        key: '${m['key'] ?? ''}',
        label: '${m['label'] ?? m['key'] ?? ''}',
        type: '${m['type'] ?? 'text'}',
        required: m['required'] == true,
        options: (m['options'] is List)
            ? (m['options'] as List).map((e) => '$e').toList()
            : const <String>[],
      );
}

/// 记录模板定义。
class RecordTemplate {
  RecordTemplate({
    required this.id,
    required this.name,
    required this.desc,
    required this.fields,
  });

  final String id;
  final String name;
  final String desc;
  final List<RecordField> fields;

  static RecordTemplate fromJson(Map<String, dynamic> m) => RecordTemplate(
        id: '${m['id'] ?? ''}',
        name: '${m['name'] ?? m['id'] ?? ''}',
        desc: '${m['desc'] ?? ''}',
        fields: (m['fields'] is List)
            ? (m['fields'] as List)
                .whereType<Map>()
                .map((e) => RecordField.fromJson(Map<String, dynamic>.from(e)))
                .toList()
            : <RecordField>[],
      );
}

class _RecordsPageState extends State<RecordsPage> {
  static const String _schemaCacheKey = 'record_schema_cache_v1';

  List<RecordTemplate> _templates = const <RecordTemplate>[];
  String _activeId = '';
  List<Map<String, dynamic>> _rows = const <Map<String, dynamic>>[];
  bool _loading = true;
  String? _error;

  RecordTemplate? get _active {
    for (final t in _templates) {
      if (t.id == _activeId) return t;
    }
    return _templates.isEmpty ? null : _templates.first;
  }

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _loadSchema();
    await _reload();
  }

  // ---------------- 模板 ----------------

  Future<void> _loadSchema() async {
    List<RecordTemplate>? fromNet;
    try {
      final res = await ApiClient.instance.fetchRecordSchema();
      final list = res['templates'];
      if (list is List && list.isNotEmpty) {
        fromNet = list
            .whereType<Map>()
            .map((e) => RecordTemplate.fromJson(Map<String, dynamic>.from(e)))
            .where((t) => t.id.isNotEmpty && t.fields.isNotEmpty)
            .toList();
        if (fromNet.isNotEmpty) {
          // 缓存到本地，下次离线/服务端不可达时仍可正常记录。
          await AppDb.instance
              .setSetting(_schemaCacheKey, jsonEncode(list.whereType<Map>().toList()));
        }
      }
    } catch (_) {
      // 忽略：走缓存或内置兜底，不阻断页面。
    }
    var list = fromNet;
    if (list == null || list.isEmpty) {
      list = await _cachedTemplates();
    }
    if (list.isEmpty) list = _fallbackTemplates();
    if (!mounted) return;
    setState(() {
      _templates = list!;
      if (_activeId.isEmpty || !_templates.any((t) => t.id == _activeId)) {
        _activeId = _templates.first.id;
      }
    });
  }

  Future<List<RecordTemplate>> _cachedTemplates() async {
    try {
      final raw = await AppDb.instance.getSetting(_schemaCacheKey);
      if (raw == null || raw.trim().isEmpty) return const <RecordTemplate>[];
      final v = jsonDecode(raw);
      if (v is! List) return const <RecordTemplate>[];
      return v
          .whereType<Map>()
          .map((e) => RecordTemplate.fromJson(Map<String, dynamic>.from(e)))
          .where((t) => t.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const <RecordTemplate>[];
    }
  }

  /// 内置兜底模板（与后端预置一致的精简副本）：仅用于首次安装且服务端不可达的极端场景。
  List<RecordTemplate> _fallbackTemplates() => <RecordTemplate>[
        RecordTemplate(id: 'memo', name: L10n.instance.t('common_note'), desc: '', fields: [
          RecordField(
              key: 'content',
              label: L10n.instance.t('common_note'),
              type: 'textarea',
              required: true),
        ]),
      ];

  // ---------------- 列表 ----------------

  Future<void> _reload() async {
    final tpl = _active;
    if (tpl == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final rows = await AppDb.instance.recordList(tpl.id);
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _loading = false;
        _error = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = L10n.instance.t('record_load_failed');
      });
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  // ---------------- 表单 ----------------

  Future<void> _openForm({Map<String, dynamic>? row}) async {
    final tpl = _active;
    if (tpl == null) return;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.sheet)),
      ),
      builder: (ctx) => _RecordFormSheet(tpl: tpl, row: row),
    );
    if (saved == true) {
      await _reload();
      _toast(L10n.instance.t('record_saved'));
    }
  }

  String _summary(Map<String, dynamic> row) {
    final values = row['values'];
    if (values is Map) {
      // 优先展示第一个多行文本字段（通常是「内容」），其次任意非空文本值。
      for (final f in _active?.fields ?? const <RecordField>[]) {
        if (f.type == 'textarea') {
          final v = '${values[f.key] ?? ''}'.trim();
          if (v.isNotEmpty) return v;
        }
      }
      for (final e in values.entries) {
        final v = '${e.value ?? ''}'.trim();
        if (v.isNotEmpty && v != 'true' && v != 'false') return v;
      }
    }
    return '';
  }

  String _fmtTime(Object? ms) {
    final v = ms is num ? ms.toInt() : int.tryParse('$ms') ?? 0;
    if (v <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(v);
    String two(int n) => n < 10 ? '0$n' : '$n';
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final tpl = _active;
    return Scaffold(
      backgroundColor: AppTheme.bg,
      appBar: AppBar(
        title: Text(L10n.instance.t('record_title')),
        backgroundColor: AppTheme.bg,
        elevation: 0,
        centerTitle: true,
      ),
      floatingActionButton: tpl == null
          ? null
          : FloatingActionButton.extended(
              onPressed: () => _openForm(),
              backgroundColor: AppTheme.primary,
              foregroundColor: Colors.white,
              icon: const Icon(Icons.add, size: 20),
              label: Text(L10n.instance.t('record_add')),
            ),
      body: _loading
          ? const AppLoading()
          : Column(
              children: [
                if (_templates.length > 1) _templateBar(),
                if (tpl != null && tpl.desc.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        tpl.desc,
                        style: const TextStyle(
                            fontSize: 12, color: AppTheme.textSub),
                      ),
                    ),
                  ),
                Expanded(child: _body(tpl)),
              ],
            ),
    );
  }

  Widget _templateBar() {
    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        itemCount: _templates.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (ctx, i) {
          final t = _templates[i];
          final on = t.id == _activeId;
          return GestureDetector(
            onTap: () {
              if (t.id == _activeId) return;
              setState(() {
                _activeId = t.id;
                _loading = true;
              });
              _reload();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                color: on
                    ? AppTheme.primary.withValues(alpha: 0.10)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(AppRadius.sheet),
                border: Border.all(
                  color: on
                      ? AppTheme.primary.withValues(alpha: 0.45)
                      : AppTheme.textSub.withValues(alpha: 0.20),
                ),
              ),
              child: Text(
                t.name,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: on ? AppTheme.primary : AppTheme.textMain,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _body(RecordTemplate? tpl) {
    if (tpl == null) {
      return Center(
        child: Text(
          L10n.instance.t('record_load_failed'),
          style: const TextStyle(fontSize: 13, color: AppTheme.textSub),
        ),
      );
    }
    if (_error != null && _rows.isEmpty) {
      return Center(
        child: Text(
          _error!,
          style: const TextStyle(fontSize: 13, color: AppTheme.textSub),
        ),
      );
    }
    if (_rows.isEmpty) {
      return Center(
        child: Text(
          L10n.instance.t('record_empty'),
          style: const TextStyle(fontSize: 13, color: AppTheme.textSub),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 96),
        itemCount: _rows.length,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (ctx, i) {
          final row = _rows[i];
          final title = '${row['title'] ?? ''}'.trim();
          final sum = _summary(row);
          return GestureDetector(
            onTap: () => _openForm(row: row),
            child: Card(
              elevation: 0,
              color: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title.isEmpty
                                ? L10n.instance.t('record_untitled')
                                : title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.textMain,
                            ),
                          ),
                        ),
                        Text(
                          _fmtTime(row['created_at']),
                          style: const TextStyle(
                              fontSize: 11.5, color: AppTheme.textSub),
                        ),
                      ],
                    ),
                    if (sum.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        sum,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 12.5, color: AppTheme.textSub),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 记录编辑弹层：新建 / 编辑共用，底部含删除。
class _RecordFormSheet extends StatefulWidget {
  const _RecordFormSheet({required this.tpl, this.row});

  final RecordTemplate tpl;
  final Map<String, dynamic>? row;

  @override
  State<_RecordFormSheet> createState() => _RecordFormSheetState();
}

class _RecordFormSheetState extends State<_RecordFormSheet> {
  final Map<String, TextEditingController> _ctrls = {};
  final Map<String, dynamic> _values = {};
  bool _saving = false;

  bool get _isEdit => widget.row != null;

  @override
  void initState() {
    super.initState();
    final values = widget.row?['values'];
    if (values is Map) _values.addAll(Map<String, dynamic>.from(values));
    for (final f in widget.tpl.fields) {
      switch (f.type) {
        case 'select':
        case 'checkbox':
        case 'image':
          break;
        default:
          _ctrls[f.key] = TextEditingController(
              text: '${_values[f.key] ?? ''}'.isEmpty
                  ? (f.type == 'date' ? _toDay(DateTime.now()) : '')
                  : '${_values[f.key]}');
          if (f.type == 'date' && _ctrls[f.key]!.text.isEmpty) {
            _ctrls[f.key]!.text = _toDay(DateTime.now());
          }
      }
    }
  }

  @override
  void dispose() {
    for (final c in _ctrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  static String _toDay(DateTime d) {
    String two(int n) => n < 10 ? '0$n' : '$n';
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  String _autoTitle() {
    for (final f in widget.tpl.fields) {
      final v = _current(f).toString().trim();
      if (v.isNotEmpty && v != 'true' && v != 'false') {
        return v.length > 24 ? v.substring(0, 24) : v;
      }
    }
    return L10n.instance.t('record_untitled');
  }

  Object? _current(RecordField f) {
    if (_ctrls.containsKey(f.key)) return _ctrls[f.key]!.text;
    return _values[f.key];
  }

  Future<void> _save() async {
    if (_saving) return;
    final out = <String, dynamic>{};
    for (final f in widget.tpl.fields) {
      final v = _current(f);
      final s = v is bool ? '$v' : '${v ?? ''}'.trim();
      if (f.required && (s.isEmpty || s == 'false')) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content:
                  Text(L10n.instance.t('record_required', args: {'v0': f.label}))),
        );
        return;
      }
      out[f.key] = v is bool ? v : s;
    }
    setState(() => _saving = true);
    try {
      final title = _autoTitle();
      if (_isEdit) {
        await AppDb.instance
            .recordUpdate((widget.row!['id'] as num).toInt(), title, out);
      } else {
        await AppDb.instance.recordCreate(widget.tpl.id, title, out);
      }
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.instance.t('record_load_failed'))),
      );
    }
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L10n.instance.t('record_delete')),
        content: Text(L10n.instance.t('record_delete_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(L10n.instance.t('common_cancel')),
          ),
          AppButton(
            label: L10n.instance.t('common_delete'),
            kind: AppButtonKind.danger,
            size: AppButtonSize.medium,
            expand: false,
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await AppDb.instance.recordDelete((widget.row!['id'] as num).toInt());
    if (!mounted) return;
    Navigator.pop(context, true);
  }

  Widget _field(RecordField f) {
    switch (f.type) {
      case 'textarea':
        return TextField(
          controller: _ctrls[f.key],
          maxLines: 4,
          // 与后端单字段 2000 字符上限对齐，避免超长文本让整批同步被拒
          inputFormatters: [LengthLimitingTextInputFormatter(1900)],
          decoration: _deco(f.label),
        );
      case 'number':
        return TextField(
          controller: _ctrls[f.key],
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
          ],
          decoration: _deco(f.label),
        );
      case 'date':
        return GestureDetector(
          onTap: () async {
            final now = DateTime.now();
            final picked = await showDatePicker(
              context: context,
              initialDate: now,
              firstDate: DateTime(now.year - 5),
              lastDate: DateTime(now.year + 5),
            );
            if (picked != null && mounted) {
              setState(() => _ctrls[f.key]!.text = _toDay(picked));
            }
          },
          child: AbsorbPointer(
            child: TextField(
              controller: _ctrls[f.key],
              decoration: _deco(f.label).copyWith(
                suffixIcon: const Icon(Icons.calendar_today_outlined, size: 16),
              ),
            ),
          ),
        );
      case 'select':
        final cur = '${_values[f.key] ?? ''}';
        final opts = f.options.isEmpty ? const <String>['—'] : f.options;
        return DropdownButtonFormField<String>(
          initialValue: opts.contains(cur) ? cur : null,
          isExpanded: true,
          decoration: _deco(f.label),
          items: opts
              .map((o) => DropdownMenuItem<String>(value: o, child: Text(o)))
              .toList(),
          onChanged: (v) => setState(() => _values[f.key] = v ?? ''),
        );
      case 'checkbox':
        final on = _values[f.key] == true || '${_values[f.key]}' == 'true';
        return SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: Text(f.label, style: const TextStyle(fontSize: 13.5)),
          value: on,
          onChanged: (v) => setState(() => _values[f.key] = v),
        );
      case 'image':
        // 图片附件走服务器模式上传通道（v1.48.0 附件表），记录中心暂只存文字，
        // 这里给出明确提示而不是静默丢数据。
        return InputDecorator(
          decoration: _deco(f.label),
          child: Text(
            L10n.instance.t('record_pick_image_hint'),
            style: const TextStyle(fontSize: 12.5, color: AppTheme.textSub),
          ),
        );
      default:
        return TextField(
          controller: _ctrls[f.key],
          inputFormatters: [LengthLimitingTextInputFormatter(500)],
          decoration: _deco(f.label),
        );
    }
  }

  InputDecoration _deco(String label) => InputDecoration(
        labelText: label,
        isDense: true,
        filled: true,
        fillColor: AppTheme.textSub.withValues(alpha: 0.05),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          borderSide: BorderSide.none,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 14, 16, 16 + bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    _isEdit
                        ? L10n.instance.t('record_edit')
                        : '${L10n.instance.t('record_add')} · ${widget.tpl.name}',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.textMain,
                    ),
                  ),
                ),
                if (_isEdit)
                  IconButton(
                    onPressed: _delete,
                    icon: const Icon(Icons.delete_outline,
                        color: AppTheme.danger),
                    tooltip: L10n.instance.t('record_delete'),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            for (final f in widget.tpl.fields) ...[
              _field(f),
              const SizedBox(height: 12),
            ],
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: AppButton(
                    label: L10n.instance.t('common_cancel'),
                    kind: AppButtonKind.ghost,
                    size: AppButtonSize.large,
                    onPressed: () => Navigator.pop(context, false),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: AppButton(
                    label: _saving
                        ? L10n.instance.t('common_saving')
                        : L10n.instance.t('common_save'),
                    kind: AppButtonKind.primary,
                    size: AppButtonSize.large,
                    onPressed: _saving ? null : _save,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
