import 'package:flutter/material.dart';

import '../engine/engine.dart';
import 'app_controller.dart';
import 'models.dart';

/// 统一包裹可能抛错的异步操作：失败时用 SnackBar 提示（不打断界面）。
///
/// 界面里所有"点一下就干活"的入口都应经过它，避免异常冒泡成未处理错误。
Future<void> guardUi(
  BuildContext context,
  Future<void> Function() action, {
  void Function(Object error)? onError,
}) async {
  try {
    await action();
  } catch (e) {
    onError?.call(e);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(describeError(e))),
    );
  }
}

/// 「全部处理」：连判定为「正常」的视频也一起无损重排 —— 先说清楚再动手。
Future<void> runProcessAll(
  BuildContext context,
  AppController controller,
  JobSource source,
) async {
  final total = controller.processAllCount(source);
  if (total == 0) return;
  final normal = controller.normalCount(source);
  final fixable = controller.fixableCount(source);

  if (normal > 0) {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('全部处理 $total 个视频？'),
        content: Text(
          '其中 $fixable 个是问题文件；$normal 个判定为「正常」的也会一起重排。\n\n'
          '正常的视频本来就能正常播放，重排只是把它们按时间重新排整齐'
          '（不重新编码、画质无损），代价是多花一些时间。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('全部处理'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (!context.mounted) return;
  }

  await guardUi(
  context,
  () => source == JobSource.webdav
      ? controller.fixWebDavJobs(processAll: true)
      : controller.fixJobs(source, processAll: true),
  );
}

/// A2：批处理「预演 / 只报告」——把「修哪些、落到哪、预计占多少」先摆出来。
///
/// **不写任何文件、不进 `fixJobs`、不改任务状态**。预演复用执行时同一套输出名
/// 分配器，所以重名自动加序号的效果也能看到；但权限、磁盘空间、修复记录变化
/// 仍可能让实际结果偏离，对话框里明确标注「预演非保证」。
Future<void> showFixPlanDialog(
  BuildContext context,
  AppController controller,
  JobSource source, {
  bool processAll = false,
}) async {
  final FixPlan plan;
  try {
    plan = await controller.previewFixPlan(source, processAll: processAll);
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(describeError(e))),
    );
    return;
  }
  if (!context.mounted) return;
  if (plan.count == 0) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('没有可预演的待处理项')),
    );
    return;
  }
  // 只摆前 50 条：几百上千个文件的对话框没必要全渲染，完整数量在标题里。
  const shownLimit = 50;
  final shown = plan.items.take(shownLimit).toList(growable: false);
  final scheme = Theme.of(context).colorScheme;
  final text = Theme.of(context).textTheme;

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('预演：将处理 ${plan.count} 个视频'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('输出位置：${plan.outputDescription}'),
              const SizedBox(height: 4),
              Text(
                '预计产物合计：${formatBytes(plan.totalEstimatedBytes)}'
                '（按输入大小估算；并行修复还会在缓存里另占临时空间）',
              ),
              const SizedBox(height: 8),
              Text(
                '预演非保证：重名自动加序号、权限、磁盘空间都可能让实际结果与计划不同。',
                style: text.bodySmall?.copyWith(color: scheme.tertiary),
              ),
              const Divider(height: 20),
              for (final item in shown)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '· ${item.sourceName} → ${item.targetName}'
                    '（${formatBytes(item.estimatedBytes)}）',
                    style: text.bodySmall,
                  ),
                ),
              if (plan.count > shown.length)
                Text(
                  '…等 ${plan.count} 项',
                  style: text.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}
