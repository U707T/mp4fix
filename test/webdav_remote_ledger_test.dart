import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/app_controller.dart';
import 'package:mp4fix/src/app/models.dart';

import 'support/test_dav_server.dart';

/// WebDAV 修复记录复用 + 扫描结果状态的回归（审计 🟡）。
///
/// 两个事故：
///  1. 远端副本记录（kind='remote'）一律视为「产物存在」：服务器上的
///     `xxx_fixed.mp4` 被删除 / 改名 / 清理后，再次扫描仍显示「已修复（复用上次
///     结果）」并跳过；而且记录不区分输出模式，从「上传副本」切到「保存到本地」
///     后旧记录仍然命中。
///  2. WebDAV 页面只看 `scanWebDav()` 有没有抛异常，就无条件显示绿色「处理完成」，
///     取消 / 整批失败也是绿勾。现在 scanWebDav 返回真实计数，页面据此渲染。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory root;
  late Directory cache;
  late Directory output;
  late TestDavServer server;

  setUp(() async {
    // flutter_test 默认把所有 HTTP 请求拦成 400；这里要连本地迷你 DAV 服务器。
    HttpOverrides.global = null;
    root = Directory.systemTemp.createTempSync('mp4fix-dav-ledger');
    cache = Directory.systemTemp.createTempSync('mp4fix-dav-ledger-cache');
    output = Directory.systemTemp.createTempSync('mp4fix-dav-ledger-out');
    File('test/fixtures/bad_interleave.mp4').copySync('${root.path}/a.mp4');
    server = await TestDavServer.start(root);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => cache.path);
  });

  tearDown(() async {
    await server.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    for (final d in [root, cache, output]) {
      if (d.existsSync()) d.deleteSync(recursive: true);
    }
  });

  AppController newController() {
    final c = AppController();
    c.settings.webdav.host = server.baseUrl;
    c.settings.webdav.port = '';
    c.settings.webdav.path = '';
    c.settings.includeOptimizable = true;
    // 夹具的错位只有几十 KB；默认 4MB / 2s 阈值会把它判成「正常」，
    // 于是批量修复根本不会选中它（状态停在 ok，不是 uploaded）。
    c.settings.thresholdMb = 0;
    c.settings.thresholdSeconds = 0;
    c.settings.outputDirPath = output.path;
    return c;
  }

  /// 扫描会在服务器上看到多个文件（含上一轮刚上传的副本），按名字取目标任务。
  FixJob jobOf(AppController c, String name) {
    final matches =
        c.jobsOf(JobSource.webdav).where((j) => j.name == name).toList();
    expect(matches, hasLength(1), reason: '应恰有一个名为 $name 的任务');
    return matches.single;
  }

  test('远端副本记录：产物被删除后不再复用；输出模式切换不互相命中', () async {
    final c = newController();

    // 1) 扫描 → 上传副本修复
    await c.scanWebDav();
    final job = jobOf(c, 'a.mp4');
    expect(job.status, isNot(JobStatus.reused));
    await c.fixWebDavJobs(only: [job], force: true);
    expect(job.status, JobStatus.uploaded, reason: job.message);
    final remoteCopy = File('${root.path}/a_fixed.mp4');
    expect(remoteCopy.existsSync(), isTrue, reason: '上传副本应落在服务器目录');

    // 2) 再扫描：副本还在 → 应命中复用
    await c.scanWebDav();
    expect(jobOf(c, 'a.mp4').status, JobStatus.reused,
        reason: '产物仍在时复用是有效优化');

    // 3) 服务器上的副本被删除 → 再扫描不能再说「已修复」
    remoteCopy.deleteSync();
    await c.scanWebDav();
    final afterDelete = jobOf(c, 'a.mp4');
    expect(afterDelete.status, isNot(JobStatus.reused),
        reason: '远端副本已不存在，必须重新修复而不是标成已修复');
    expect(c.ledgerLength, 0, reason: '失效记录应被清理');

    // 4) 重新上传副本，然后在「保存到本地」模式下扫描：
    //    远端记录不能顶替当前模式缺的本地产物。
    await c.fixWebDavJobs(only: [afterDelete], force: true);
    expect(afterDelete.status, JobStatus.uploaded, reason: afterDelete.message);
    c.setWebDavUploadCopies(false);
    await c.scanWebDav();
    expect(jobOf(c, 'a.mp4').status, isNot(JobStatus.reused),
        reason: '上传副本模式切到保存到本地后，必须补做本地产物（不能复用远端记录）');

    // 5) 保存到本地产物成功后，再以本地模式扫描才复用。
    final localJob = jobOf(c, 'a.mp4');
    await c.fixWebDavJobs(only: [localJob], force: true);
    expect(localJob.status, JobStatus.saved, reason: localJob.message);
    expect(output.listSync().whereType<File>().length, 1,
        reason: '产物应保存到本地输出目录');
    await c.scanWebDav();
    expect(jobOf(c, 'a.mp4').status, JobStatus.reused,
        reason: '本地产物存在时应复用');
  });

  test('scanWebDav 返回真实计数：损坏文件计为失败，不会被报成处理完成', () async {
    // setUp 已放入 a.mp4（可修），这里再加一个截断文件（修不了）。
    File('test/fixtures/truncated.mp4').copySync('${root.path}/bad.mp4');
    final c = newController();
    final r = await c.scanWebDav(fixAfterScan: true);
    expect(r.scanned, 2);
    expect(r.failed, 1, reason: '损坏文件必须计入失败');
    expect(r.ok, 1, reason: '可修的那个应该成功');
    expect(jobOf(c, 'bad.mp4').status, JobStatus.corrupt);
    // 页面据此显示「完成：1 个失败」而不是绿色对勾。
    expect(c.lastNotice, isNotEmpty);
  });
}
