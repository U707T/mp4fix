import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import '../webdav/prefetch.dart';

/// 在后台 Isolate 中检测本地文件（不阻塞 UI）。
Future<InspectReport> inspectFileInIsolate(
  String path, {
  required int thresholdBytes,
  double thresholdSeconds = Mp4Inspect.defaultInterleaveThresholdSeconds,
}) {
  return Isolate.run(() {
    final input = FileSeekableInput(File(path));
    try {
      return Mp4Inspect.inspect(
        input,
        interleaveThresholdBytes: thresholdBytes,
        interleaveThresholdSeconds: thresholdSeconds,
      );
    } finally {
      input.close();
    }
  });
}

/// 在后台 Isolate 中检测「预取数据」的只读来源（Android SAF：不整份复制）。
Future<InspectReport> inspectPrefetchedInIsolate(
  int size,
  List<({int start, Uint8List bytes})> ranges, {
  required int thresholdBytes,
  double thresholdSeconds = Mp4Inspect.defaultInterleaveThresholdSeconds,
}) {
  return Isolate.run(() {
    final input = PrefetchedSeekableInput(
      size: size,
      ranges: [for (final r in ranges) PrefetchRange(r.start, r.bytes)],
    );
    try {
      return Mp4Inspect.inspect(
        input,
        interleaveThresholdBytes: thresholdBytes,
        interleaveThresholdSeconds: thresholdSeconds,
      );
    } finally {
      input.close();
    }
  });
}

/// 桌面端目录列举结果（[skipped] 为因权限等原因被跳过的子目录数）。
typedef VideoFolderListing = ({
  List<({String path, String rel, int size, int modifiedMs})> files,
  int skipped,
});

/// 是否参与处理的视频扩展名。
bool isVideoFileName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return false;
  final ext = name.substring(dot + 1).toLowerCase();
  return ext == 'mp4' || ext == 'm4v' || ext == 'mov';
}

/// 桌面端：递归列举目录下的视频文件（**同步实现，须在后台 Isolate 中调用**）。
///
/// 与 `listSync(recursive: true)` 的差别：逐个目录列举并容忍失败 ——
/// Windows 上 `System Volume Information`、junction、网络盘等会抛 `errno = 5`，
/// 之前会让整个扫描直接失败；现在只跳过并计数。
VideoFolderListing listVideosSync(String rootPath) {
  final files = <({String path, String rel, int size, int modifiedMs})>[];
  var skipped = 0;
  final stack = <Directory>[Directory(rootPath)];
  final rootLen = rootPath.endsWith(Platform.pathSeparator)
      ? rootPath.length
      : rootPath.length + 1;

  while (stack.isNotEmpty) {
    final dir = stack.removeLast();
    final List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } catch (_) {
      skipped++;
      continue;
    }
    for (final e in entries) {
      if (e is Directory) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.startsWith('.')) continue; // 隐藏目录
        if (name.toLowerCase() == 'system volume information') continue;
        stack.add(e);
      } else if (e is File) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (!isVideoFileName(name)) continue;
        int size;
        int modifiedMs;
        try {
          size = e.lengthSync();
          modifiedMs = e.lastModifiedSync().millisecondsSinceEpoch;
        } catch (_) {
          size = -1;
          modifiedMs = 0;
        }
        files.add((
          path: e.path,
          rel: e.path.length > rootLen ? e.path.substring(rootLen) : name,
          size: size,
          modifiedMs: modifiedMs,
        ));
      }
    }
  }
  return (files: files, skipped: skipped);
}

/// 在后台 Isolate 中列举目录里的视频（[listVideosSync] 的异步入口）。
///
/// **必须走这个顶层函数，不要在 AppController 的方法里直接写
/// `Isolate.run(() => listVideosSync(path))`**（v3.0.0 的教训）：
///
/// Dart 的闭包是按「方法级 Context」捕获变量的。同一个方法里只要还有别的闭包
/// 引用了 `this`（比如 `_notifyThrottled`、`_tickBatch` 这类回调），编译器就会把
/// `this` 放进共享 Context —— 于是要送进 isolate 的那个闭包也顺手带上了整个
/// AppController，而它通过 ChangeNotifier 的监听链连着 `WidgetsFlutterBinding`。
/// 结果是运行时抛：
///
/// ```
/// Illegal argument in isolate message: object is unsendable -
///   Library:'dart:async' Class: _AsyncCompleter
///   <- Instance of 'WidgetsFlutterBinding'
/// ```
///
/// 症状很隐蔽：**编译完全通过**，只在真正点「检查」时才炸。判定方法很简单 ——
/// 把内联写法改回来，只要同一个方法里有兄弟闭包引用 `this` 就必然复现；
/// 换成这里的顶层入口立刻恢复。两条回归用例守着这件事（都做过变异验证）：
/// `test/scan_isolate_regression_test.dart`（真实调用链）与
/// `test/folder_scan_test.dart`（入口本身）。
///
/// 顶层函数的闭包只捕获自己的参数，与调用方方法的 Context 无关，从根上避免。
Future<VideoFolderListing> listVideosInIsolate(String rootPath) =>
    Isolate.run(() => listVideosSync(rootPath));

/// 在后台 Isolate 中删除目录内容（[deleteDirectoryContents] 的异步入口）。
///
/// 同 [listVideosInIsolate]：不要在方法里直接 `Isolate.run`。
Future<void> deleteDirectoryContentsInIsolate(String path) =>
    Isolate.run(() => deleteDirectoryContents(path));

/// 删除目录里的全部内容（保留目录本身；同步实现，须在后台 Isolate 中调用）。
///
/// 放在本文件而不是 AppController 里：它要作为 isolate 入口被调用，留在控制器
/// 文件里会形成「控制器 → engine_tasks → 控制器」的循环导入。
void deleteDirectoryContents(String path) {
  final dir = Directory(path);
  if (!dir.existsSync()) return;
  for (final f in dir.listSync()) {
    try {
      f.deleteSync(recursive: true);
    } catch (_) {
      // 忽略单个失败（可能被占用）
    }
  }
}

/// 后台修复任务的句柄：可监听进度、等待结果、取消。
class RepairTask {
  RepairTask._(this._isolate, this._port, this._completer, this._exitPort);

  final Isolate _isolate;
  final ReceivePort _port;

  /// 监听 Isolate 的**意外退出**（引擎在后台抛错 / OOM 被系统杀掉）。
  ///
  /// 没有它的时候，worker 一旦非正常结束就再也不会发消息，而 `done` 是一个
  /// 永远不完成的 Future —— 界面表现为「修复中 63%」永久卡住，`running`
  /// 一直是 true，所有按钮（添加 / 扫描 / 修复 / 设置）全部变灰，只能杀进程。
  final ReceivePort _exitPort;

  final Completer<RepairStats> _completer;
  bool _cancelled = false;
  bool get cancelled => _cancelled;

  /// 修复结果（失败时抛出 [RepairException] / [RepairCancelledException]）。
  Future<RepairStats> get done => _completer.future;

  /// 已完成的修复统计（未完成时为 null）。落位前校验产物大小要用它。
  RepairStats? get stats => _stats;
  RepairStats? _stats;

  /// 引擎报告的预期输出字节数（拿不到时返回 0，表示跳过大小比对）。
  int get outputBytes => _stats?.outputBytes ?? 0;

  /// 立即取消（杀死 Isolate；半成品文件由调用方清理）。
  void cancel() {
    _cancelled = true;
    if (!_completer.isCompleted) {
      _completer.completeError(RepairCancelledException());
    }
    try {
      _isolate.kill(priority: Isolate.immediate);
    } catch (_) {
      // 已结束的 Isolate 再 kill 会抛（很少见），忽略即可
    }
    _port.close();
    _exitPort.close();
  }

  /// 在后台 Isolate 中把 [inputPath] 修复到 [outputPath]。
  ///
  /// [crashForTest] 仅供测试：让 worker 不做任何事直接杀掉自己，
  /// 用来回归「Isolate 意外退出后任务必须失败而不是永远卡住」。
  static Future<RepairTask> start({
    required String inputPath,
    required String outputPath,
    void Function(int done, int total)? onProgress,
    @visibleForTesting bool crashForTest = false,
  }) async {
    final port = ReceivePort();
    final exitPort = ReceivePort();
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _repairWorker,
        _RepairArgs(inputPath, outputPath, port.sendPort, crashForTest),
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );
    } catch (_) {
      port.close();
      exitPort.close();
      rethrow;
    }
    final completer = Completer<RepairStats>();
    final task = RepairTask._(isolate, port, completer, exitPort);

    void finish() {
      port.close();
      exitPort.close();
    }

    port.listen((message) {
      if (message is! Map) return;
      switch (message['type']) {
        case 'progress':
          onProgress?.call(message['done'] as int, message['total'] as int);
        case 'done':
          final stats = message['stats'] as RepairStats;
          task._stats = stats;
          if (!completer.isCompleted) {
            completer.complete(stats);
          }
          finish();
          isolate.kill(priority: Isolate.beforeNextEvent);
        case 'error':
          if (!completer.isCompleted) {
            completer.completeError(
              (message['cancelled'] as bool? ?? false)
                  ? RepairCancelledException()
                  : RepairException(message['message'] as String? ?? '修复失败'),
            );
          }
          finish();
          isolate.kill(priority: Isolate.beforeNextEvent);
      }
    });

    // Isolate 非正常退出（worker 内部未捕获错误 / 被系统回收）→ 一定要给调用方
    // 一个结果，否则任务会永远停在「修复中」，整个界面从此不可用。
    exitPort.listen((_) {
      if (completer.isCompleted) return;
      completer.completeError(
        task._cancelled
            ? RepairCancelledException()
            : RepairException('修复进程意外结束（可能是内存不足或文件被占用），请重试'),
      );
      finish();
    });
    return task;
  }
}

class _RepairArgs {
  const _RepairArgs(
    this.inputPath,
    this.outputPath,
    this.sendPort, [
    this.crashForTest = false,
  ]);

  final String inputPath;
  final String outputPath;
  final SendPort sendPort;

  /// 仅测试用：worker 立刻自杀，模拟「Isolate 意外退出」。
  final bool crashForTest;
}

/// Isolate 入口：同步执行引擎，进度经 SendPort 回传（约 8 次/秒，避免端口刷屏）。
void _repairWorker(_RepairArgs args) {
  final send = args.sendPort;
  SeekableInput? input;
  FileSyncSink? sink;
  var lastSentMs = 0;
  if (args.crashForTest) {
    // 模拟进程被系统杀掉 / 引擎在 try 之外崩溃：**不发任何消息**。
    Isolate.current.kill(priority: Isolate.immediate);
    return;
  }
  try {
    input = FileSeekableInput(File(args.inputPath));
    final outFile = File(args.outputPath);
    // 输出目录可能还不存在（默认输出目录 / 用户刚选的目录）→ 先建出来
    outFile.parent.createSync(recursive: true);
    sink = FileSyncSink(outFile.openSync(mode: FileMode.write));
    final stats = Mp4Repair.repair(
      input,
      sink,
      onProgress: (done, total) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (done >= total || now - lastSentMs >= 120) {
          lastSentMs = now;
          send.send({'type': 'progress', 'done': done, 'total': total});
        }
      },
    );
    sink.close();
    sink = null;
    input.close();
    input = null;
    send.send({'type': 'done', 'stats': stats});
  } catch (e) {
    try {
      sink?.close();
    } catch (_) {}
    try {
      input?.close();
    } catch (_) {}
    send.send({
      'type': 'error',
      'message': errorMessage(e),
      'cancelled': e is RepairCancelledException,
    });
  }
}
