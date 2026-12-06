import 'dart:io';

import 'package:mp4fix/src/app/defaults.dart';
import 'package:mp4fix/src/app/repair_validation.dart';
import 'package:mp4fix/src/engine/engine.dart';
import 'package:mp4fix/src/webdav/webdav.dart';

/// 桌面命令行工具（修复 / 检测 / WebDAV 扫描与修复）。
///
/// 用法：
///   `dart run bin/mp4fix_cli.dart --inspect 文件.mp4`
///   `dart run bin/mp4fix_cli.dart 输入.mp4 输出.mp4`
///   `dart run bin/mp4fix_cli.dart --dav-scan URL [--user u --pass p --threshold 4 --insecure]`
///   `dart run bin/mp4fix_cli.dart --dav-fix URL [同一组选项]`（扫描后上传「原名_fixed.mp4」副本）
Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    _usage();
    exit(1);
  }

  final opts = _Options.parse(args);

  switch (args.first) {
    case '--inspect':
    case '-i':
      final path = opts.positional.isEmpty ? null : opts.positional.first;
      if (path == null) _usage();
      _inspect(
        File(path!),
        thresholdBytes: opts.thresholdBytes,
        thresholdSeconds: opts.thresholdSeconds,
      );
      return;
    case '--dav-scan':
      // 不带 URL 时用出厂默认服务器（AppDefaults）
      final code = await _davScan(
        opts.positional.isEmpty ? AppDefaults.webDavUrl : opts.positional.first,
        opts,
      );
      exit(code);
    case '--dav-fix':
      final code = await _davFix(
        opts.positional.isEmpty ? AppDefaults.webDavUrl : opts.positional.first,
        opts,
      );
      exit(code);
    case '--help':
    case '-h':
      _usage();
      return;
    default:
      if (opts.positional.length < 2) _usage();
      _repair(File(opts.positional[0]), File(opts.positional[1]));
  }
}

void _usage() {
  stdout
    ..writeln('MP4 无损修复器 CLI')
    ..writeln()
    ..writeln('用法:')
    ..writeln('  mp4fix_cli --inspect <文件.mp4>          本地健康检测')
    ..writeln('  mp4fix_cli <输入.mp4> <输出.mp4>          本地无损修复')
    ..writeln('  mp4fix_cli --dav-scan [URL]              扫描 WebDAV 目录（只读；省略 URL 用默认服务器）')
    ..writeln('  mp4fix_cli --dav-fix  [URL]              扫描并上传修复副本')
    ..writeln()
    ..writeln('选项:')
    ..writeln('  --user <用户名>  --pass <密码>  --threshold <MB，默认 4，可小数>')
    ..writeln('  --threshold-seconds <秒，默认 2>  时间错位阈值（与 --threshold 任一满足即判需重排）')
    ..writeln('  --insecure（允许自签名证书）  --include-optimizable（含"可优化"）');
}

class _Options {
  _Options(this.positional, this.user, this.pass, this.thresholdMb,
      this.thresholdSeconds, this.insecure, this.includeOptimizable);

  final List<String> positional;
  final String? user;
  final String? pass;
  final double thresholdMb;
  final double thresholdSeconds;
  final bool insecure;
  final bool includeOptimizable;

  static _Options parse(List<String> args) {
    final positional = <String>[];
    String? user;
    String? pass;
    var threshold = 4.0;
    var thresholdSeconds = Mp4Inspect.defaultInterleaveThresholdSeconds;
    var insecure = false;
    var includeOptimizable = false;
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      switch (a) {
        case '--user':
          if (i + 1 < args.length) user = args[++i];
        case '--pass':
          if (i + 1 < args.length) pass = args[++i];
        case '--threshold':
          if (i + 1 < args.length) {
            threshold = double.tryParse(args[++i]) ?? 4.0;
          }
        case '--threshold-seconds':
          if (i + 1 < args.length) {
            thresholdSeconds = double.tryParse(args[++i]) ??
                Mp4Inspect.defaultInterleaveThresholdSeconds;
          }
        case '--insecure':
          insecure = true;
        case '--include-optimizable':
          includeOptimizable = true;
        default:
          if (!a.startsWith('--')) positional.add(a);
      }
    }
    return _Options(positional, user, pass, threshold, thresholdSeconds,
        insecure, includeOptimizable);
  }

  WebDavClient client(String rootUrl) => WebDavClient(
        rootUrl,
        username: user ?? '',
        password: pass ?? '',
        allowInsecureTls: insecure,
      );

  int get thresholdBytes => (thresholdMb * 1024 * 1024).round();
}

String _healthText(Mp4Health h) => switch (h) {
      Mp4Health.ok => '正常',
      Mp4Health.needsReinterleave => '需重排',
      Mp4Health.optimizable => '可优化',
      Mp4Health.unsupported => '不支持',
      Mp4Health.corrupt => '损坏',
    };

// ---------------------------------------------------------------- 本地

void _inspect(
  File file, {
  int? thresholdBytes,
  double? thresholdSeconds,
}) {
  if (!file.existsSync()) {
    stderr.writeln('文件不存在: ${file.path}');
    exit(2);
  }
  final input = FileSeekableInput(file);
  try {
    final r = Mp4Inspect.inspect(
      input,
      // 以前只传了秒阈值：`--threshold` 在 inspect 下被静默忽略，
      // 用 CLI 检测和 GUI 判定会得出不同结论。
      interleaveThresholdBytes:
          thresholdBytes ?? Mp4Inspect.defaultInterleaveThreshold,
      interleaveThresholdSeconds: thresholdSeconds ??
          Mp4Inspect.defaultInterleaveThresholdSeconds,
    );
    stdout
      ..writeln('文件: ${file.path}')
      ..writeln('大小: ${formatBytes(r.fileSize)}')
      ..writeln('状态: ${_healthText(r.health)}')
      ..writeln('详情: ${r.detail}')
      ..writeln('轨道: ${r.trackCount}（视频样本 ${r.videoSamples} / 音频样本 ${r.audioSamples}）');
  } finally {
    input.close();
  }
}

void _repair(File inFile, File outFile) {
  if (!inFile.existsSync()) {
    stderr.writeln('输入文件不存在: ${inFile.path}');
    exit(3);
  }
  // 输入输出是同一个文件时直接拒绝：直接写会先把文件截断，
  // 引擎再去读就已经是 0 字节了 —— 用户的原片当场没了。
  if (inFile.absolute.path == outFile.absolute.path) {
    stderr.writeln('输入与输出不能是同一个文件（原文件会被截断）');
    exit(7);
  }

  // GUI 侧的「先写同目录临时件 → 校验 → 原子落位」在这里同样适用：
  // 直接 FileMode.write 打开目标会在开工瞬间截断已有产物；失败/取消/磁盘满
  // 还会在目标路径留下半截 mp4，脚本按「文件存在」判断成功时就会误判。
  final part = File('${outFile.path}.mp4fix-part');
  File? backup;
  final input = FileSeekableInput(inFile);
  FileSyncSink? sink;
  final t0 = DateTime.now();
  var lastPct = -1;
  try {
    outFile.parent.createSync(recursive: true);
    sink = FileSyncSink(part.openSync(mode: FileMode.write));
    final stats = Mp4Repair.repair(input, sink, onProgress: (p, total) {
      final pct = total > 0 ? (p * 100 ~/ total) : 0;
      if (pct != lastPct) {
        lastPct = pct;
        stdout.write('\r进度 $pct%');
      }
    });
    sink.close();
    sink = null;
    stdout.writeln();

    // 落位前校验：完整可解析、大小与引擎报告一致、轨道数不少（与 GUI 同一条底线）。
    final invalid = validateRepairOutput(
      part,
      expectedBytes: stats.outputBytes,
      expectedTrackCount: stats.trackCount,
    );
    if (invalid != null) {
      throw RepairException('产物校验失败：$invalid');
    }

    // 目标已存在：先让位成 .mp4fix-bak（已有旧备份再 .bak.old-<ts>），
    // part 转正成功后才删除备份；任何一步失败都把原文件还原回去。
    if (outFile.existsSync()) {
      backup = File('${outFile.path}.mp4fix-bak');
      if (backup.existsSync()) {
        final old = File(
          '${backup.path}.old-${DateTime.now().millisecondsSinceEpoch}',
        );
        backup.renameSync(old.path);
      }
      outFile.renameSync(backup.path);
    }
    try {
      part.renameSync(outFile.path);
    } catch (e) {
      if (backup != null && backup.existsSync()) {
        try {
          backup.renameSync(outFile.path);
        } catch (_) {
          // 尽力而为：至少 .bak 还在，数据没丢
        }
      }
      rethrow;
    }
    if (backup != null && backup.existsSync()) {
      try {
        backup.deleteSync();
      } catch (_) {
        // 删不掉不影响结果：残留可由 GUI 的「恢复残留」识别
      }
    }

    final ms = DateTime.now().difference(t0).inMilliseconds;
    stdout.writeln(
      '完成: 轨道=${stats.trackCount} 输出块=${stats.outputChunks} '
      'moov=${stats.moovBytes}B co64=${stats.usedCo64} '
      '输出=${formatBytes(stats.outputBytes)} 用时=${(ms / 1000).toStringAsFixed(1)}s',
    );
  } catch (e) {
    stdout.writeln();
    stderr.writeln('失败: $e');
    exitCode = 4;
    // 先关掉 sink：Windows 上文件被占用时删不掉，半截 part 会留在目录里。
    try {
      sink?.close();
    } catch (_) {}
    sink = null;
    // 半截 part 必须删掉：否则脚本会把它当成品，同一路径重跑也可能被误用。
    try {
      if (part.existsSync()) part.deleteSync();
    } catch (_) {
      // 忽略：删不掉时至少目标路径没有被污染
    }
    // 已经把原文件让位成 .bak 但 part 没能转正 → 还原，避免用户以为文件丢了。
    final bak = backup;
    if (bak != null && bak.existsSync() && !outFile.existsSync()) {
      try {
        bak.renameSync(outFile.path);
        backup = null;
      } catch (_) {
        stderr.writeln('原文件已保留为: ${bak.path}');
      }
    }
  } finally {
    try {
      sink?.close();
    } catch (_) {}
    input.close();
  }
}

// ---------------------------------------------------------------- WebDAV

Future<int> _davScan(String url, _Options opts) async {
  final client = opts.client(url);
  final cacheDir = Directory.systemTemp.createTempSync('mp4fix-dav');
  try {
    final scanner = WebDavScanner(
          client,
          threshold: opts.thresholdBytes,
          thresholdSeconds: opts.thresholdSeconds,
        );
    stdout.writeln('扫描中: $url（阈值 ${opts.thresholdMb} MB）…');
    final items = await scanner.scan(
      url,
      tempDir: cacheDir,
      onFile: (item) {
        if (item.isDirectoryError) {
          stdout.writeln('  [目录错误] ${item.path} — ${item.error}');
          return;
        }
        final status = item.report != null
            ? _healthText(item.report!.health)
            : '读取失败';
        stdout.writeln('  [$status] ${item.path}'
            '${item.error != null ? ' — ${item.error}' : ''}');
      },
    );
    final videos = items.where((i) => !i.isDirectoryError).toList();
    final need = videos.where((i) => i.needsFix).length;
    stdout.writeln('完成: 共 ${videos.length} 个视频，需重排 $need 个');
    return 0;
  } catch (e) {
    stderr.writeln('失败: $e');
    return 5;
  } finally {
    client.close();
    cacheDir.deleteSync(recursive: true);
  }
}

Future<int> _davFix(String url, _Options opts) async {
  final client = opts.client(url);
  final cacheDir = Directory.systemTemp.createTempSync('mp4fix-dav');
  try {
    final scanner = WebDavScanner(
          client,
          threshold: opts.thresholdBytes,
          thresholdSeconds: opts.thresholdSeconds,
        );
    stdout.writeln('扫描中: $url …');
    final items = await scanner.scan(url, tempDir: cacheDir);
    final videos = items.where((i) => !i.isDirectoryError).toList();
    final todo = videos
        .where((i) =>
            i.needsFix ||
            (opts.includeOptimizable &&
                i.report?.health == Mp4Health.optimizable))
        .toList();
    stdout.writeln('共 ${videos.length} 个视频，待处理 ${todo.length} 个');

    final fixer = WebDavFixer(client, cacheDir: cacheDir);
    var ok = 0;
    var failed = 0;
    for (var i = 0; i < todo.length; i++) {
      final item = todo[i];
      stdout.writeln('修复 ${i + 1}/${todo.length}: ${item.path}');
      final result = await fixer.fix(
        item,
        onPhase: (phase, progress) {
          stdout.write('\r  $phase ${(progress * 100).toInt()}%   ');
        },
      );
      stdout.writeln();
      if (result.ok) {
        ok++;
        stdout.writeln('  ✓ 已修复 → ${result.remoteName}');
      } else {
        failed++;
        stdout.writeln('  ✗ ${result.message}');
      }
    }
    stdout.writeln('完成: 成功 $ok，失败 $failed');
    return failed > 0 ? 6 : 0;
  } catch (e) {
    stderr.writeln('失败: $e');
    return 5;
  } finally {
    client.close();
    cacheDir.deleteSync(recursive: true);
  }
}
