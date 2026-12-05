import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'src/app/app.dart';
import 'src/app/app_controller.dart';
import 'src/app/models.dart';

Future<void> main(List<String> args) async {
  // 未处理异常：记录日志并尽量让界面继续可用（而不是直接崩掉）
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // 构建期异常会替换掉出错的那棵子树。release 下 Flutter 的默认
      // ErrorWidget 只是一块灰底（不显示任何文字），用户看到的是「界面凭空
      // 缺了一块」，完全无法反馈问题。这里换成一个能看懂、能复制的提示。
      //
      // 为什么必须自己接管：异常对象的 toString() 有可能极长（VM 的
      // retaining path、嵌套 isolate 错误等），直接铺到界面上就是一大片
      // 看不懂的英文，反而让人以为程序彻底坏了。
      ErrorWidget.builder = (details) => _FriendlyErrorBox(details: details);

      FlutterError.onError = (details) {
        FlutterError.presentError(details);
        debugPrint('[mp4fix] FlutterError: ${details.exceptionAsString()}');
      };
      PlatformDispatcher.instance.onError = (error, stack) {
        debugPrint('[mp4fix] Uncaught: $error\n$stack');
        return true;
      };

      final controller = AppController();
      // `init()` 内部已经逐步兜底；这里再加一层，保证任何意外都不会让
      // `runApp` 被跳过 —— 那样用户看到的是永久黑屏，连设置页都进不去。
      try {
        await controller.init();
      } catch (e) {
        debugPrint('[mp4fix] init failed: $e');
      }
      runApp(Mp4FixApp(controller: controller));

      // 「用 MP4Fix 打开」/ 把文件拖到 exe 图标上：命令行参数直接导入检测
      if (args.isNotEmpty) {
        unawaited(controller.importPaths(args, reason: '命令行导入'));
      }
    },
    (error, stack) => debugPrint('[mp4fix] Zone error: $error\n$stack'),
  );
}

/// 构建失败时的兜底界面：一句人话 + 可复制的简短原因。
///
/// 刻意做得极简（不依赖主题、不依赖任何可能也坏掉的组件），因为它出现的
/// 时刻框架本身正处于不稳定状态。长文本一律经 [clampUiText] 压到几行内。
class _FriendlyErrorBox extends StatelessWidget {
  const _FriendlyErrorBox({required this.details});

  final FlutterErrorDetails details;

  @override
  Widget build(BuildContext context) {
    final reason = clampUiText(details.exceptionAsString(), max: 160);
    return Container(
      color: const Color(0xFF1F1F23),
      padding: const EdgeInsets.all(24),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '界面这块没能画出来',
            style: TextStyle(
              color: Color(0xFFEDEDF0),
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            reason,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xFFA9A9B2), fontSize: 12),
          ),
          const SizedBox(height: 8),
          const Text(
            '其余功能不受影响；完整报错见「设置 → 复制诊断信息」。',
            style: TextStyle(color: Color(0xFF7A7A85), fontSize: 12),
          ),
        ],
      ),
    );
  }
}
