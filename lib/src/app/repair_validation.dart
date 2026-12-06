import 'dart:io';
import 'dart:isolate';

import '../engine/engine.dart';

/// 落位前的产物校验：**只要不通过就绝不覆盖原文件**。
///
/// 覆盖是不可逆操作 —— 一旦把坏文件写回去，用户的原片就没了。这里做三层检查：
///  1. 大小必须 > 0，且与"预期大小"（引擎报告的输出字节数）一致；
///  2. 结构必须可解析、且不是「损坏」判定（moov 在、样本表自洽）；
///  3. 产物里的轨道数不得少于引擎解析到的轨道数 —— 样本被丢弃（例如分片轨道
///     无法归属）时必须拦下来，不能把「少了一条音轨」的产物当成成功。
///
/// 校验失败返回可展示的失败原因；通过返回 null。调用方据此保留原文件并报错。
///
/// 本文件刻意不依赖 Flutter（只依赖 dart:io + 引擎），这样命令行工具
/// （`bin/mp4fix_cli.dart`）也能复用同一套校验，而不用把 path_provider 等
/// Flutter 插件拖进纯 Dart 的 CLI。
class OutputValidationException implements Exception {
  const OutputValidationException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 产物校验结果：`error == null` 表示通过，[report] 是产物那次解析的报告。
///
/// 校验本来就要完整解析一遍产物的 moov；把这份报告一起带出来，修复后的
/// 「前后对比卡」（A1）就能直接复用，**不用再解析一次大文件**（报告里提示的
/// 大 PCM 文件额外解析开销正是指这个）。
class RepairOutputCheck {
  const RepairOutputCheck({this.error, this.report});

  /// 失败原因（通过时为 null）。
  final String? error;

  /// 产物解析报告。校验失败时可能为 null；通过时一定有值。
  final InspectReport? report;

  bool get ok => error == null;
}

/// 校验修复产物是否可安全落位。返回 null 表示通过，否则返回失败原因。
///
/// [expectedBytes] 为引擎报告的预期输出大小（拿不到时传 0 跳过大小比对）。
/// [expectedTrackCount] 为引擎解析到的轨道数（拿不到时传 0 跳过轨道数比对）。
String? validateRepairOutput(
  File output, {
  int expectedBytes = 0,
  int expectedTrackCount = 0,
}) =>
    checkRepairOutput(
      output,
      expectedBytes: expectedBytes,
      expectedTrackCount: expectedTrackCount,
    ).error;

/// 同 [validateRepairOutput]，但把产物解析报告一起返回（供「修复前后对比卡」用）。
RepairOutputCheck checkRepairOutput(
  File output, {
  int expectedBytes = 0,
  int expectedTrackCount = 0,
}) {
  if (!output.existsSync()) {
    return const RepairOutputCheck(error: '产物不存在（修复可能未完成）');
  }
  final size = output.lengthSync();
  if (size <= 0) return const RepairOutputCheck(error: '产物为空文件（0 字节）');
  if (expectedBytes > 0 && size != expectedBytes) {
    return RepairOutputCheck(
      error: '产物大小不符（$size ≠ 预期 $expectedBytes 字节）',
    );
  }
  if (size < 16) return const RepairOutputCheck(error: '产物过小，不是有效的 MP4');

  // 结构校验：能被检测器读出 moov 且不判「损坏」才算合格。
  // 注意这里用很宽的阈值 —— 只关心"文件是否完整"，不关心交错质量。
  SeekableInput? input;
  try {
    input = FileSeekableInput(output);
    final report = Mp4Inspect.inspect(
      input,
      interleaveThresholdBytes: 1 << 62,
      interleaveThresholdSeconds: 1e9,
    );
    if (report.health == Mp4Health.corrupt) {
      return RepairOutputCheck(error: '产物结构损坏：${report.detail}');
    }
    if (report.videoSamples == 0 && report.audioSamples == 0) {
      return const RepairOutputCheck(error: '产物里没有可读的媒体样本');
    }
    if (expectedTrackCount > 0 && report.trackCount < expectedTrackCount) {
      return RepairOutputCheck(
        error: '产物轨道数不符（${report.trackCount} < 引擎解析到的 '
            '$expectedTrackCount）—— 可能有轨道/样本在修复中被丢弃',
      );
    }
    return RepairOutputCheck(report: report);
  } catch (e) {
    return RepairOutputCheck(error: '产物无法解析：${errorMessage(e)}');
  } finally {
    input?.close();
  }
}

/// 在后台 Isolate 中校验产物（避免大 moov 解析卡住 UI）。
///
/// 单独抽成顶层函数：闭包只捕获路径与两个原始值。
/// 直接在业务方法里写 `Isolate.run(() => validate(...))` 时，Dart 可能把
/// 外层上下文（`RepairTask` 里的 Completer / ReceivePort）一起捕获，
/// 导致 “Illegal argument in isolate message: object is unsendable”。
Future<RepairOutputCheck> validateRepairOutputInIsolate(
  File output, {
  int expectedBytes = 0,
  int expectedTrackCount = 0,
}) {
  final path = output.path;
  return Isolate.run(
    () => _checkRepairOutputPath(path, expectedBytes, expectedTrackCount),
  );
}

RepairOutputCheck _checkRepairOutputPath(
  String path,
  int expectedBytes,
  int expectedTrackCount,
) => checkRepairOutput(
  File(path),
  expectedBytes: expectedBytes,
  expectedTrackCount: expectedTrackCount,
);
