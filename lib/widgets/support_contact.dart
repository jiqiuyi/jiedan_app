import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../constants.dart';
import '../l10n/l10n.dart';
import '../pages/feedback_page.dart';
import '../theme.dart';

/// 客服与联系方式的统一出口。
///
/// 【合规 v1.49.15】应用内含付费项目，依审核要求必须在应用内提供
/// 明确的客服联系方式。此组件被两处复用：
/// - 我的 → 设置 → 客服与联系我们
/// - 开通会员页 / 支付弹窗底部的「联系客服」文字按钮
class SupportContactSheet {
  const SupportContactSheet._();

  /// 统一的客服邮箱，与隐私政策、官网保持一致。
  static const String supportEmail = '1393180767@qq.com';

  static Future<void> show(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => const _SupportSheet(),
    );
  }

  /// 复制客服邮箱到剪贴板（只写入用户主动复制的内容，不读取剪贴板）。
  static Future<void> copyEmail(BuildContext context) async {
    await Clipboard.setData(const ClipboardData(text: supportEmail));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.instance.t('support_copied'))),
    );
  }

  /// 唤起系统邮件客户端。
  static Future<void> mailTo(BuildContext context) async {
    final uri = Uri.parse('mailto:$supportEmail');
    var ok = false;
    try {
      ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && context.mounted) {
      // 没有邮件客户端时退回复制邮箱，保证用户总能联系上
      await copyEmail(context);
    }
  }
}

class _SupportSheet extends StatelessWidget {
  const _SupportSheet();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Container(
        margin: const EdgeInsets.all(12),
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
        decoration: BoxDecoration(
          color: AppTheme.bgCard,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.support_agent, color: AppTheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    L10n.instance.t('support_sheet_title'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.textMain,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  color: AppTheme.textSub,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              L10n.instance.t('support_sheet_intro'),
              style: const TextStyle(
                  fontSize: 13, height: 1.6, color: AppTheme.textSub),
            ),
            const SizedBox(height: 14),

            // 一、客服邮箱
            _SupportRow(
              icon: Icons.alternate_email,
              label: L10n.instance.t('support_mail_label'),
              value: SupportContactSheet.supportEmail,
              actions: [
                _MiniBtn(
                  icon: Icons.copy_all_outlined,
                  text: L10n.instance.t('support_copy'),
                  onTap: () => SupportContactSheet.copyEmail(context),
                ),
                _MiniBtn(
                  icon: Icons.mail_outline,
                  text: L10n.instance.t('support_mail'),
                  onTap: () => SupportContactSheet.mailTo(context),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // 二、在线反馈
            _SupportRow(
              icon: Icons.feedback_outlined,
              label: L10n.instance.t('support_feedback_label'),
              value: L10n.instance.t('support_feedback_desc'),
              actions: [
                _MiniBtn(
                  icon: Icons.edit_note,
                  text: L10n.instance.t('support_go_feedback'),
                  onTap: () {
                    Navigator.of(context).pop();
                    Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const FeedbackPage()),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 12),

            // 三、服务时间
            _SupportRow(
              icon: Icons.schedule,
              label: L10n.instance.t('support_hours_label'),
              value: L10n.instance.t('support_hours'),
            ),

            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppTheme.primary.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.info_outline,
                      size: 16, color: AppTheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      L10n.instance.t('support_pay_tip'),
                      style: const TextStyle(
                          fontSize: 12,
                          height: 1.6,
                          color: AppTheme.textSub),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // 开发者信息（个人开发者主体明示）
            Text(
              L10n.instance.t('support_dev_line', args: {
                'v0': AppConfig.icpCode,
              }),
              style: const TextStyle(fontSize: 11, color: AppTheme.textSub),
            ),
          ],
        ),
      ),
    );
  }
}

class _SupportRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final List<Widget> actions;

  const _SupportRow({
    required this.icon,
    required this.label,
    required this.value,
    this.actions = const [],
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: AppTheme.textSub),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textMain,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                value,
                style: const TextStyle(
                    fontSize: 12, height: 1.5, color: AppTheme.textSub),
              ),
              if (actions.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(spacing: 8, runSpacing: 6, children: actions),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _MiniBtn extends StatelessWidget {
  final IconData icon;
  final String text;
  final VoidCallback onTap;

  const _MiniBtn({
    required this.icon,
    required this.text,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: AppTheme.primary.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: AppTheme.primary),
            const SizedBox(width: 4),
            Text(
              text,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppTheme.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
