// v3.0.0 回归：桌面端选好文件夹点「检查」必报
//   Illegal argument in isolate message: object is unsendable -
//   Library:'dart:async' Class: _AsyncCompleter <- WidgetsFlutterBinding
//
// 这条用例走**真实调用链**（AppController.scanFolder → _scanFolderInner →
// listVideosInIsolate），不是只测那个顶层函数。原因：这个 bug 只在
// 「方法里有兄弟闭包引用 this」时才出现，单独测顶层函数是测不出来的。
//
// 关键前提是**先给 controller 挂上监听器**：真实运行时 `AppScope`
// （InheritedNotifier）就是它的监听者，一路连到 WidgetsFlutterBinding。
// 没有监听器时 controller 是个干净对象，isolate 能发送它 —— 那就复现不出来。
//
// 已做变异验证：把 `listVideosInIsolate(dirPath)` 改回内联
// `Isolate.run(() => listVideosSync(dirPath))`，这条用例会以**与线上一致的
// 报错**失败（栈指向 _scanFolderInner）。改回来立刻恢复。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/app_controller.dart';
import 'package:mp4fix/src/app/models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('端到端：scanFolder 能真的扫出文件（不抛 isolate 错误）', () async {
    final root = Directory.systemTemp.createTempSync('mp4fix-e2e');
    try {
      File('test/fixtures/bad_interleave.mp4').copySync('${root.path}/a.mp4');
      File('test/fixtures/good.mp4').copySync('${root.path}/b.mp4');
      Directory('${root.path}/sub').createSync();
      File('test/fixtures/moov_last.mp4').copySync('${root.path}/sub/c.mp4');

      final c = AppController();

      // ↓ 复刻真实运行时的监听链（AppScope → widget tree → binding）
      final bindingLike = _BindingLike();
      c.addListener(bindingLike.onChanged);

      c.settings.scanInputDirPath = root.path;
      c.settings.thresholdMb = 0;
      c.settings.thresholdSeconds = 0;

      await c.scanFolder(fixAfterScan: false);

      final jobs = c.jobsOf(JobSource.folder);
      expect(
        jobs,
        hasLength(3),
        reason: '三个视频都要被扫到：${jobs.map((j) => j.name)}',
      );
      expect(
        jobs.map((j) => j.relDir).toSet(),
        {'', 'sub'},
        reason: '子目录必须记下来，否则产物会平铺到根目录',
      );
      expect(
        jobs.every((j) => j.status != JobStatus.pending),
        isTrue,
        reason: '检测必须真的跑完：${jobs.map((j) => '${j.name}=${j.status}')}',
      );
    } finally {
      root.deleteSync(recursive: true);
    }
  });
}

/// 模拟 `WidgetsFlutterBinding`：持有一个不可跨 isolate 发送的 Completer。
///
/// 真实的 InheritedNotifier 监听者活在 widget tree 里，可达 binding；
/// 这里用同样的「监听者 → Completer」结构，让 `this`（AppController）
/// 一旦被闭包捕获，就会连带这个 Completer 一起被送进 isolate。
class _BindingLike {
  final Completer<void> firstFrame = Completer<void>();

  void onChanged() {
    // 真实实现里这里会触发重建 / 调度帧；只要引用了 firstFrame 就够了
    if (firstFrame.isCompleted) return;
  }
}

