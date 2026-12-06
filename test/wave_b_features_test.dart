import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/app_controller.dart';
import 'package:mp4fix/src/app/models.dart';
import 'package:mp4fix/src/engine/engine.dart';

/// Wave B（3.1.0）新增功能的核心行为回归：
///  - A1 修复前后对比卡（复用检测 / 产物校验两份报告）
///  - A2 批处理预演（不写文件、不改状态）
///  - B1 最近一次结果跨页保留
///  - B2 任务产物定位 / 复制用的完整路径
///  - B3 判定阈值改动后的「需要重新扫描」提示
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // fixJobs 会向 path_provider 要临时目录；flutter_test 里没有真实插件，
  // 用 mock 指到一个临时目录（与 webdav_rescan_test 同一套做法）。
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory dir;
  late Directory out;
  late Directory cacheDir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('mp4fix-waveb');
    cacheDir = Directory.systemTemp.createTempSync('mp4fix-waveb-cache');
    out = Directory('${dir.path}/out')..createSync();
    File('test/fixtures/bad_interleave.mp4').copySync('${dir.path}/bad.mp4');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => cacheDir.path);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
  });

  AppController controllerWithFixture() {
    final c = AppController();
    c.settings.scanInputDirPath = dir.path;
    c.settings.outputDirPath = out.path;
    // 小夹具的交错只有几十 KB：默认 4MB 阈值会判「正常」，压到 0 才会进修复流程。
    c.settings.thresholdMb = 0;
    c.settings.thresholdSeconds = 0;
    return c;
  }

  // ---------------------------------------------------------------- A1

  group('A1 修复前后对比卡', () {
    InspectReport makeReport({
      required int maxBytes,
      required double maxSeconds,
      required bool faststart,
      int tracks = 2,
      int videoSamples = 10,
      int audioSamples = 20,
    }) => InspectReport(
      health: Mp4Health.ok,
      detail: '',
      fileSize: 1000,
      trackCount: tracks,
      videoSamples: videoSamples,
      audioSamples: audioSamples,
      interleaveMaxBytes: maxBytes,
      interleaveMeanBytes: maxBytes ~/ 2,
      faststart: faststart,
      interleaveMaxSeconds: maxSeconds,
      interleaveMeanSeconds: maxSeconds / 2,
    );

    test('对比数据来自两份报告，改善 / faststart / 轨道样本一致性都能判断', () {
      final before = makeReport(
        maxBytes: 900000,
        maxSeconds: 6.0,
        faststart: false,
        tracks: 2,
        videoSamples: 100,
        audioSamples: 200,
      );
      final after = makeReport(
        maxBytes: 1000,
        maxSeconds: 0.1,
        faststart: true,
        tracks: 2,
        videoSamples: 100,
        audioSamples: 200,
      );
      final c = FixComparison.of(before, after);

      expect(c.interleaveBytesBefore, 900000);
      expect(c.interleaveBytesAfter, 1000);
      expect(c.secondsBefore, 6.0);
      expect(c.secondsAfter, 0.1);
      expect(c.bytesImproved, isTrue);
      expect(c.secondsImproved, isTrue);
      expect(c.faststartFixed, isTrue);
      expect(c.improved, isTrue);
      expect(c.tracksKept, isTrue);
      expect(c.samplesBefore, 300);
      expect(c.samplesAfter, 300);
      expect(c.samplesKept, isTrue);
    });

    test('轨道 / 样本丢失会被识别（不掩盖「修完少一条轨」）', () {
      final before = makeReport(maxBytes: 100, maxSeconds: 1, faststart: false);
      final after = makeReport(
        maxBytes: 10,
        maxSeconds: 0.1,
        faststart: true,
        tracks: 1,
        audioSamples: 0,
      );
      final c = FixComparison.of(before, after);
      expect(c.tracksKept, isFalse);
      expect(c.samplesKept, isFalse);
    });

    test('真实修复后任务带对比卡：交错变小、轨道样本未丢', () async {
      final c = controllerWithFixture();
      await c.scanFolder(fixAfterScan: false);
      final job = c.jobsOf(JobSource.folder).single;
      expect(job.status, JobStatus.needsFix, reason: job.message);

      await c.fixJobs(JobSource.folder);

      expect(job.status, JobStatus.saved, reason: job.message);
      final cmp = job.comparison;
      expect(cmp, isNotNull, reason: '修完必须带修复前后对比（A1）');
      expect(cmp!.bytesImproved, isTrue, reason: '交错距离应变小');
      expect(cmp.tracksKept, isTrue, reason: '轨道不能丢');
      expect(cmp.samplesKept, isTrue, reason: '样本不能丢');
      expect(cmp.faststartAfter, isTrue, reason: '修复后 moov 应前置');
    });
  });

  // ---------------------------------------------------------------- A2

  group('A2 批处理预演', () {
    test('预演给出输出名与预计体积，且不写文件、不改任务状态', () async {
      final c = controllerWithFixture();
      c.settings.nameMode = OutputNameMode.suffix;
      c.settings.nameSuffix = '_fixed';
      await c.scanFolder(fixAfterScan: false);
      final job = c.jobsOf(JobSource.folder).single;
      final statusBefore = job.status;
      final ledgerBefore = c.ledgerLength;

      final plan = await c.previewFixPlan(JobSource.folder);

      expect(plan.count, 1);
      expect(plan.uploadCopies, isFalse);
      expect(plan.outputDescription, out.path);
      expect(plan.items.single.sourceName, 'bad.mp4');
      expect(plan.items.single.targetName, 'bad_fixed.mp4');
      expect(plan.items.single.estimatedBytes, greaterThan(0));
      expect(plan.totalEstimatedBytes, plan.items.single.estimatedBytes);

      expect(
        out.listSync(),
        isEmpty,
        reason: '预演不能写任何文件（就地覆盖模式下这一步尤其危险）',
      );
      expect(job.status, statusBefore, reason: '预演不能改任务状态');
      expect(c.ledgerLength, ledgerBefore, reason: '预演不能写修复记录');
    });

    test('上传副本模式：预演给出远端副本名', () async {
      final c = AppController();
      c.webDavUploadCopies = true;
      final job = FixJob(
        id: 'w1',
        source: JobSource.webdav,
        name: 'movie.mp4',
        displayPath: 'library/movie.mp4',
        size: 123,
        webDavUrl: 'http://server/library/movie.mp4',
      );
      job.status = JobStatus.needsFix;
      c.jobs.add(job);

      final plan = await c.previewFixPlan(JobSource.webdav);

      expect(plan.uploadCopies, isTrue);
      expect(plan.items.single.targetName, 'movie_fixed.mp4');
      expect(plan.outputDescription, contains('服务器'));
    });
  });

  // ---------------------------------------------------------------- B1

  group('B1 最近一次结果跨页保留', () {
    test('扫描结束留下成功结果与时间，失败原因另行记录', () async {
      final c = controllerWithFixture();
      await c.scanFolder(fixAfterScan: false);

      final run = c.lastRun;
      expect(run, isNotNull);
      expect(run!.source, JobSource.folder);
      expect(run.outcome, LastRunOutcome.success);
      expect(run.text, contains('扫描完成'));
      expect(run.failureReason, isNull);
      expect(run.at.difference(DateTime.now()).inSeconds.abs(), lessThan(5));
    });

    test('修复失败会带一条失败原因', () async {
      final c = controllerWithFixture();
      await c.scanFolder(fixAfterScan: false);
      final job = c.jobsOf(JobSource.folder).single;
      // 让修复在写任何东西之前失败：删掉源文件。
      File(job.localPath!).deleteSync();

      await c.fixJobs(JobSource.folder);

      final run = c.lastRun;
      expect(run, isNotNull);
      expect(run!.outcome, LastRunOutcome.failed);
      expect(run.failureReason, isNotNull);
      expect(run.failureReason, contains('bad.mp4'));
    });

    test('相对时间文案：刚刚 / 分钟 / 小时 / 具体日期', () {
      final now = DateTime(2026, 12, 6, 15, 30);
      LastRunSummary at(DateTime t) => LastRunSummary(
        source: JobSource.local,
        outcome: LastRunOutcome.success,
        text: 'x',
        at: t,
      );
      expect(at(now.subtract(const Duration(seconds: 20))).whenText(now), '刚刚');
      expect(
        at(now.subtract(const Duration(minutes: 5))).whenText(now),
        '5 分钟前',
      );
      expect(
        at(now.subtract(const Duration(hours: 3))).whenText(now),
        '3 小时前',
      );
      expect(
        at(DateTime(2026, 12, 5, 9, 7)).whenText(now),
        '12月5日 09:07',
      );
    });
  });

  // ---------------------------------------------------------------- B2

  group('B2 任务产物定位 / 复制路径', () {
    test('落位后能拿到产物的完整路径（桌面目录输出）', () async {
      final c = controllerWithFixture();
      await c.scanFolder(fixAfterScan: false);
      await c.fixJobs(JobSource.folder);
      final job = c.jobsOf(JobSource.folder).single;

      final ref = c.jobOutputReference(job);
      expect(ref, isNotNull);
      expect(File(ref!).existsSync(), isTrue, reason: ref);
      expect(ref, job.outputPath);
      expect(ref, endsWith('bad.mp4'));
    });
  });

  // ---------------------------------------------------------------- B3

  group('B3 判定阈值改动提示', () {
    test('改阈值会给一次提示，关掉或重新扫描后消失', () async {
      final c = controllerWithFixture();
      await c.scanFolder(fixAfterScan: false);
      expect(c.settingsRescanHint, isNull);

      c.updateSettings((s) => s.thresholdMb = 8);
      expect(c.settingsRescanHint, isNotNull);
      expect(c.settingsRescanHint, contains('重新扫描'));

      c.dismissSettingsRescanHint();
      expect(c.settingsRescanHint, isNull);

      // 再次改动 → 重新出现；开始新一轮扫描后自动清掉。
      c.updateSettings((s) => s.thresholdSeconds = 5);
      expect(c.settingsRescanHint, isNotNull);
      await c.scanFolder(fixAfterScan: false);
      expect(c.settingsRescanHint, isNull, reason: '重新扫描后提示应消失');
    });

    test('非判定类设置变更不提示；列表为空时也不提示', () {
      final c = AppController();
      c.updateSettings((s) => s.themeMode = s.themeMode);
      expect(c.settingsRescanHint, isNull);

      // 有任务时改命名规则不需要重新扫描（下一轮修复按新规则命名）。
      c.jobs.add(
        FixJob(
          id: 'x',
          source: JobSource.local,
          name: 'a.mp4',
          displayPath: 'a.mp4',
          size: 1,
        ),
      );
      c.updateSettings((s) => s.nameMode = OutputNameMode.suffix);
      expect(c.settingsRescanHint, isNull);

      // 列表为空时改阈值也不提示（没有旧结果会误导用户）。
      c.jobs.clear();
      c.updateSettings((s) => s.thresholdMb = 1);
      expect(c.settingsRescanHint, isNull);
    });
  });
}
