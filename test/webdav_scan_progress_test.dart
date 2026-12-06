import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/app_controller.dart';
import 'package:mp4fix/src/webdav/webdav.dart';

import 'support/test_dav_server.dart';

/// B5：WebDAV 扫描过程可见性。
///
/// 以前 `webdav_scanner` 的 `onDirectory` 回调 UI 完全没用：几万个目录的扫描
/// 只有一个「扫描中…」，用户不知道是在走还是卡住了。这里钉住三件事：
///  1. 扫描器按目录回报（界面进度条的数据来源）；
///  2. 按名字跳过的系统目录要计数（结束时附一句「跳过 N 个系统目录」）；
///  3. 控制器把「已列举目录 / 已发现视频 / 失败数」记到可观察字段上。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory root;
  late Directory cache;
  late TestDavServer server;

  setUp(() async {
    // flutter_test 默认把所有 HTTP 请求拦成 400；这里要连本地迷你 DAV 服务器。
    HttpOverrides.global = null;
    root = Directory.systemTemp.createTempSync('mp4fix-dav-progress');
    cache = Directory.systemTemp.createTempSync('mp4fix-dav-progress-cache');
    File('test/fixtures/good.mp4').copySync('${root.path}/a.mp4');
    Directory('${root.path}/sub').createSync(recursive: true);
    File('test/fixtures/good.mp4').copySync('${root.path}/sub/c.mp4');
    // 系统目录：应被按名字跳过并计数，里面的视频不能被扫描到。
    Directory('${root.path}/@eaDir').createSync();
    File('test/fixtures/good.mp4').copySync('${root.path}/@eaDir/skip.mp4');
    server = await TestDavServer.start(root);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => cache.path);
  });

  tearDown(() async {
    await server.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (root.existsSync()) root.deleteSync(recursive: true);
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  });

  test('扫描器按目录回报，并统计被跳过的系统目录', () async {
    final client = WebDavClient(server.baseUrl);
    try {
      final scanner = WebDavScanner(client);
      final dirs = <String>[];
      await scanner.scan(
        '${server.baseUrl}/',
        tempDir: cache,
        onDirectory: (path, filesHere) => dirs.add(path),
      );

      expect(dirs, containsAll(['/', 'sub']));
      expect(scanner.scannedDirs, greaterThanOrEqualTo(2));
      expect(scanner.skippedDirs, 1, reason: '@eaDir 应按名字跳过');
    } finally {
      client.close();
    }
  });

  test('控制器记录扫描进度计数，结果提示附「跳过系统目录」', () async {
    final c = AppController();
    c.settings.webdav.host = server.baseUrl;
    c.settings.webdav.port = '';
    c.settings.webdav.path = '';

    final r = await c.scanWebDav(fixAfterScan: false);

    expect(c.scanDirs, greaterThanOrEqualTo(2), reason: '根目录 + sub');
    expect(c.scanFiles, 2, reason: '只数 a.mp4 与 sub/c.mp4，@eaDir 被跳过');
    expect(c.scanFailed, 0);
    expect(c.scanSkippedDirs, 1);
    expect(c.webDavScanRunning, isFalse, reason: '扫描结束必须复位进度标志');
    expect(r.notice, contains('跳过 1 个系统目录'));
    expect(c.lastNotice, contains('跳过 1 个系统目录'));

    // 第二轮计数不累加（每次扫描从 0 开始）。
    await c.scanWebDav(fixAfterScan: false);
    expect(c.scanFiles, 2);
    expect(c.scanDirs, greaterThanOrEqualTo(2));
    expect(c.scanSkippedDirs, 1);
  });
}
