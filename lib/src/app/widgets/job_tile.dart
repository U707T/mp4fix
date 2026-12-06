import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../engine/engine.dart';
import '../app_controller.dart';
import '../app_scope.dart';
import '../models.dart';
import '../ui.dart';
import 'ui_kit.dart';

/// 任务列表项：文件名 / 状态 / 说明 / 进度 / 修复前后对比 / 产物操作。
class JobTile extends StatelessWidget {
  const JobTile({super.key, required this.job});

  final FixJob job;

  /// 「复制路径」：桌面复制绝对路径，Android 复制产物展示名（SAF / 下载目录
  /// 拿不到裸路径，报告里也提示过 11+ 分区存储的限制）。
  Future<void> _copyOutputPath(BuildContext context, AppController controller) async {
    final ref = controller.jobOutputReference(job);
    if (ref == null || ref.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有可复制的产物路径')),
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: ref));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制产物路径：$ref')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final status = job.status;
    final canRetry = (status.fixable ||
            status == JobStatus.failed ||
            status == JobStatus.cancelled) &&
        !controller.running;
    // 已修复（复用上次结果）→ 可以「重做」（清掉记录重新检测 + 修复）
    final canRedo = status == JobStatus.reused && !controller.running;
    // 已落位的任务：行尾给「打开产物 / 复制路径」（B2）。
    final hasOutput =
        status.finished && controller.jobOutputReference(job) != null;

    return Card(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      margin: const EdgeInsets.symmetric(
        horizontal: Insets.page,
        vertical: 4,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Insets.radius),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Insets.page,
          Insets.card,
          Insets.gap / 2,
          Insets.card,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    job.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleSmall,
                  ),
                ),
                const SizedBox(width: Insets.gap),
                StatusChip(status: status),
                IconButton(
                  tooltip: '从列表移除',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: job.busy ? null : () => controller.removeJob(job),
                ),
              ],
            ),
            Text(
              [
                if (job.displayPath.isNotEmpty) job.displayPath,
                // SAF / content:// 来源拿不到大小时是 -1，别显示成「-1 B」
                job.size > 0 ? formatBytes(job.size) : '大小未知',
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (job.message.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                job.message,
                // 失败原因可能很长（异常原文 / 路径）：限行 + 省略，避免一条任务
                // 把整屏撑满，把下面的条目全挤到屏幕外
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(
                  color: status.problematic ? scheme.error : null,
                ),
              ),
            ],
            if (status.busy) ...[
              const SizedBox(height: Insets.gap),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: job.progress > 0 ? job.progress : null,
                  minHeight: 5,
                ),
              ),
            ],
            // A1：修复前后对比卡（数据复用检测 / 产物校验两份报告）。
            // 只在真正落位成功后展示：落位失败时产物已被清掉，没有对比可看。
            if (job.comparison != null && status.finished) ...[
              const SizedBox(height: Insets.gap),
              _ComparisonCard(comparison: job.comparison!),
            ],
            if (hasOutput || canRetry || canRedo)
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  spacing: Insets.gap / 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (hasOutput && controller.canOpenOutputLocation)
                      IconButton(
                        tooltip: '在文件管理器中显示产物',
                        visualDensity: VisualDensity.compact,
                        iconSize: Insets.iconSmall,
                        icon: const Icon(Icons.folder_open_rounded),
                        onPressed: () => guardUi(
                          context,
                          () async {
                            await controller.revealJobOutput(job);
                          },
                        ),
                      ),
                    if (hasOutput)
                      IconButton(
                        tooltip: '复制产物路径',
                        visualDensity: VisualDensity.compact,
                        iconSize: Insets.iconSmall,
                        icon: const Icon(Icons.copy_rounded),
                        onPressed: () => _copyOutputPath(context, controller),
                      ),
                    if (canRetry || canRedo)
                      TextButton.icon(
                        onPressed: () => canRedo
                            ? controller.redoJob(job)
                            : (job.source == JobSource.webdav
                                ? controller.fixWebDavJobs(
                                    only: [job], force: true)
                                : controller.fixJobs(job.source,
                                    only: [job], force: true)),
                        icon: Icon(
                          canRedo ? Icons.refresh_rounded : Icons.build_rounded,
                          size: 18,
                        ),
                        label: Text(
                          canRedo
                              ? '重做'
                              : (status.fixable ? '修复这条' : '重试'),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 「修复前后」对比卡（A1）：一行标题 + 4 行指标，全部来自已有报告。
class _ComparisonCard extends StatelessWidget {
  const _ComparisonCard({required this.comparison});

  final FixComparison comparison;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final c = comparison;
    final size = text.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final head = c.improved ? '修复前后 · 有改善' : '修复前后 · 已达标';
    String secs(double v) => '${v.toStringAsFixed(2)} 秒';
    String fast(bool v) => v ? '已前置' : '未前置';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(Insets.gap),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(Insets.gap),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.compare_arrows_rounded,
                size: Insets.iconSmall,
                color: c.improved ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                head,
                style: text.labelMedium?.copyWith(
                  color: c.improved ? scheme.primary : scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '最大交错 ${formatBytes(c.interleaveBytesBefore)} → '
            '${formatBytes(c.interleaveBytesAfter)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: size,
          ),
          Text(
            '时间错位 ${secs(c.secondsBefore)} → ${secs(c.secondsAfter)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: size,
          ),
          Text(
            'faststart ${fast(c.faststartBefore)} → ${fast(c.faststartAfter)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: size,
          ),
          Text(
            '轨道 ${c.tracksBefore} → ${c.tracksAfter}'
            '${c.tracksKept ? '（一致）' : '（有轨道丢失！）'} · '
            '样本 ${c.samplesBefore} → ${c.samplesAfter}'
            '${c.samplesKept ? '' : '（有丢失！）'}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: c.tracksKept && c.samplesKept
                ? size
                : size?.copyWith(color: scheme.error),
          ),
        ],
      ),
    );
  }
}

/// 状态色芯片（配色统一在这里维护）。
class StatusChip extends StatelessWidget {
  const StatusChip({super.key, required this.status});

  final JobStatus status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (bg, fg) = switch (status) {
      JobStatus.ok || JobStatus.saved || JobStatus.uploaded || JobStatus.reused =>
        (scheme.primaryContainer, scheme.onPrimaryContainer),
      JobStatus.needsFix ||
      JobStatus.optimizable ||
      JobStatus.fixing ||
      JobStatus.inspecting =>
        (scheme.tertiaryContainer, scheme.onTertiaryContainer),
      JobStatus.corrupt ||
      JobStatus.unsupported ||
      JobStatus.error ||
      JobStatus.failed =>
        (scheme.errorContainer, scheme.onErrorContainer),
      _ => (scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        status.label,
        style: TextStyle(
          fontSize: 12,
          height: 1.2,
          color: fg,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
