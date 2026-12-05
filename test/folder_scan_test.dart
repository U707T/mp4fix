import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/app_controller.dart';
import 'package:mp4fix/src/app/engine_tasks.dart';
import 'package:mp4fix/src/app/models.dart';

/// 桌面端目录列举与路径规范化的回归（Windows 上最常用到的两处）。
void main() {
  test('目录列举：只挑视频、跳过隐藏目录、相对路径正确', () {
    final root = Directory.systemTemp.createTempSync('mp4fix-scan');
    try {
      File('${root.path}/a.mp4').writeAsBytesSync([1, 2, 3]);
      File('${root.path}/b.txt').writeAsStringSync('x');
      Directory('${root.path}/sub').createSync();
      File('${root.path}/sub/c.M4V').writeAsBytesSync([1]);
      Directory('${root.path}/.hidden').createSync();
      File('${root.path}/.hidden/d.mp4').writeAsBytesSync([1]);

      final listing = listVideosSync(root.path);
      final names = listing.files
          .map((f) => f.rel.split(Platform.pathSeparator).last)
          .toList()
        ..sort();
      expect(names, ['a.mp4', 'c.M4V']);
      expect(listing.skipped, 0);
      expect(listing.files.firstWhere((f) => f.rel.endsWith('a.mp4')).size, 3);
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  test('目录不存在：不抛异常，返回空结果', () {
    final listing = listVideosSync('/definitely/not/here/${DateTime.now().microsecondsSinceEpoch}');
    expect(listing.files, isEmpty);
  });

  test('路径规范化：去引号 / 去空白 / 去 file:// 前缀', () {
    expect(normalizePickedPath('  /tmp/mp4fix  '), '/tmp/mp4fix');
    expect(normalizePickedPath('"/tmp/mp4fix"'), '/tmp/mp4fix');
    expect(normalizePickedPath('file:///tmp/mp4fix'), isNot(contains('file:')));
    expect(normalizePickedPath('/tmp/正常路径'), '/tmp/正常路径');
  });

  test('没选输入文件夹就扫描：报错但不丢已有列表', () async {
    final controller = AppController();
    controller.jobs.add(
      FixJob(
        id: 'keep-me',
        source: JobSource.folder,
        name: 'a.mp4',
        displayPath: 'a.mp4',
        size: 10,
      ),
    );

    await expectLater(controller.scanFolder(), throwsA(isA<StateError>()));
    expect(
      controller.jobs.length,
      1,
      reason: '校验失败必须发生在 clearJobs 之前',
    );
  });

  // v3.0.0 回归：桌面端点「检查」报
  //   Illegal argument in isolate message: object is unsendable -
  //     _AsyncCompleter <- WidgetsFlutterBinding
  // 根因是 AppController 的方法里直接写了 `Isolate.run(() => ...)`，而同一个
  // 方法里还有别的闭包引用了 `this`（notifyListeners / _tickBatch 之类）。
  // Dart 的闭包按「方法级 Context」捕获变量 —— 只要有一个兄弟闭包用了 this，
  // 编译器就会把 this 放进共享 Context，要送进 isolate 的闭包也一并带上整个
  // AppController（它通过 ChangeNotifier 的监听链连着 WidgetsFlutterBinding）。
  //
  // 这条测试守的是「入口必须是顶层函数」：顶层函数的闭包只捕获自己的参数，
  // 与调用方方法的 Context 无关。
  test('listVideosInIsolate：顶层入口可跨 isolate 发送（不捕获 this）', () async {
    final root = Directory.systemTemp.createTempSync('mp4fix-isolate-scan');
    try {
      File('${root.path}/a.mp4').writeAsBytesSync([1, 2, 3]);

      // 关键：在一个「有兄弟闭包引用 this」的上下文里调用，复刻真实崩溃场景。
      final listing = await _callFromMethodWithSiblingClosure(root.path);
      expect(listing.files.length, 1);
      expect(listing.files.first.size, 3);
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  test('deleteDirectoryContentsInIsolate：顶层入口可跨 isolate 发送', () async {
    final root = Directory.systemTemp.createTempSync('mp4fix-isolate-del');
    try {
      File('${root.path}/junk.bin').writeAsBytesSync([1]);
      await _deleteFromMethodWithSiblingClosure(root.path);
      expect(
        Directory(root.path).listSync().whereType<File>(),
        isEmpty,
        reason: '目录内容应被清空，目录本身保留',
      );
    } finally {
      root.deleteSync(recursive: true);
    }
  });
}

/// 在一个**带兄弟闭包**的方法里调用 [listVideosInIsolate]。
///
/// 这个「兄弟闭包」是复现的关键：它引用 `this`，会把 this 拽进方法级 Context。
/// 如果 [listVideosInIsolate] 是实例方法里的内联 `Isolate.run`，这里必然抛
/// 「object is unsendable」；改成顶层入口后就不会。
///
/// [ready] 必须是一个 **Completer**（不可跨 isolate 发送）—— 这是忠实复刻：
/// 真实的 AppController 通过 ChangeNotifier 的监听链连到
/// `WidgetsFlutterBinding`，后者持有 `_AsyncCompleter`。如果这里只放一个 int，
/// 旧写法也能通过，测试就抓不住这个 bug 了。
class _HasSiblingClosure {
  /// 模拟 WidgetsFlutterBinding 持有的 `_AsyncCompleter`。
  final Completer<void> ready = Completer<void>();
  int calls = 0;

  /// 兄弟闭包：引用 `this.ready` / `this.calls`，把 this 拽进方法级 Context。
  ///
  /// 写成方法而不是局部闭包也行 —— 关键是 `scan` / `clean` 里**存在**一个
  /// 引用 this 的闭包，编译器才会让共享 Context 带上 this。
  Future<void> _touch() async {
    calls++;
    if (ready.isCompleted) await ready.future;
  }

  Future<VideoFolderListing> scan(String path) async {
    // 局部闭包引用 this（等价于真实代码里的 _notifyThrottled 回调）
    Future<void> sibling() => _touch();
    await sibling();
    return listVideosInIsolate(path);
  }

  Future<void> clean(String path) async {
    Future<void> sibling() => _touch();
    await sibling();
    return deleteDirectoryContentsInIsolate(path);
  }
}

Future<VideoFolderListing> _callFromMethodWithSiblingClosure(String path) =>
    _HasSiblingClosure().scan(path);

Future<void> _deleteFromMethodWithSiblingClosure(String path) =>
    _HasSiblingClosure().clean(path);

