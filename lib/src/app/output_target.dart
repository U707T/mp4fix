import 'dart:io';
import 'dart:isolate';

import 'package:path_provider/path_provider.dart';

import '../engine/engine.dart';
import '../platform/android_platform.dart';
import 'models.dart';

/// 修复产物的输出目标。
abstract class OutputTarget {
  /// 界面展示的"保存到哪"说明。
  String get describe;

  /// 把 [source] 保存为 [name]（同名覆盖），返回展示位置。
  ///
  /// [subDir] 是相对目录（`''` = 根）。递归扫描文件夹时必须传它 —— 否则子目录
  /// 里的同名文件会在输出根目录上互相覆盖。
  Future<String> save(File source, String name, {String subDir = ''});

  /// 修复记录里的位置类型（dir / saf / downloads）。
  String get ledgerKind;

  /// 修复记录里的位置引用（目录路径 / SAF tree URI；其余为空）。
  String get ledgerRef;

  /// 桌面：产物所在目录的本地路径（供"打开所在文件夹"用）；不可用时为 null。
  String? get localDirectory => null;
}

/// 落位前的产物校验：**只要不通过就绝不覆盖原文件**。
///
/// 覆盖是不可逆操作 —— 一旦把坏文件写回去，用户的原片就没了。这里做两层检查：
///  1. 大小必须 > 0，且与"预期大小"（引擎报告的输出字节数）一致；
///  2. 结构必须可解析、且不是「损坏」判定（moov 在、样本表自洽）。
///
/// 校验失败抛 [OutputValidationException]，调用方据此保留原文件并报错。
class OutputValidationException implements Exception {
  const OutputValidationException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 校验修复产物是否可安全落位。返回 null 表示通过，否则返回失败原因。
///
/// [expectedBytes] 为引擎报告的预期输出大小（拿不到时传 0 跳过大小比对）。
String? validateRepairOutput(File output, {int expectedBytes = 0}) {
  if (!output.existsSync()) return '产物不存在（修复可能未完成）';
  final size = output.lengthSync();
  if (size <= 0) return '产物为空文件（0 字节）';
  if (expectedBytes > 0 && size != expectedBytes) {
    return '产物大小不符（$size ≠ 预期 $expectedBytes 字节）';
  }
  if (size < 16) return '产物过小，不是有效的 MP4';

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
      return '产物结构损坏：${report.detail}';
    }
    if (report.videoSamples == 0 && report.audioSamples == 0) {
      return '产物里没有可读的媒体样本';
    }
    return null;
  } catch (e) {
    return '产物无法解析：${errorMessage(e)}';
  } finally {
    input?.close();
  }
}

/// 在后台 Isolate 中校验产物（避免大 moov 解析卡住 UI）。
///
/// 单独抽成顶层函数：闭包只捕获路径与预期大小两个原始值。
/// 直接在业务方法里写 `Isolate.run(() => validate(...))` 时，Dart 可能把
/// 外层上下文（`RepairTask` 里的 Completer / ReceivePort）一起捕获，
/// 导致 “Illegal argument in isolate message: object is unsendable”。
Future<String?> validateRepairOutputInIsolate(
  File output, {
  int expectedBytes = 0,
}) {
  final path = output.path;
  return Isolate.run(() => _validateRepairOutputPath(path, expectedBytes));
}

String? _validateRepairOutputPath(String path, int expectedBytes) =>
    validateRepairOutput(File(path), expectedBytes: expectedBytes);

/// 普通目录（桌面 / 应用文档目录回退）。
class DirectoryOutputTarget implements OutputTarget {
  DirectoryOutputTarget(this.dir);

  final Directory dir;

  @override
  String get describe => dir.path;

  @override
  String get ledgerKind => 'dir';

  @override
  String get ledgerRef => dir.path;

  @override
  String? get localDirectory => dir.path;

  @override
  Future<String> save(File source, String name, {String subDir = ''}) async {
    // 子目录按需创建（`a/b/c` 也会一次建出来）；同时过滤 `.` / `..`，
    // 防止外部来源（WebDAV 目录名）把产物写到输出目录之外。
    final segments = subDir
        .split(RegExp(r'[\\/]'))
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList(growable: false);
    final dir = segments.isEmpty
        ? this.dir
        : Directory('${this.dir.path}${Platform.pathSeparator}'
            '${segments.join(Platform.pathSeparator)}');
    dir.createSync(recursive: true);
    final target = File('${dir.path}${Platform.pathSeparator}'
        '${sanitizeOutputFileName(name)}');

    // 安全落位（同名覆盖）。关键约束：**任何时刻至少有一份完整可播的文件**。
    //
    // 旧实现是「原文件改名成 .mp4fix-bak → 把 tmp rename/copy 进来」，跨卷时
    // rename 会退化成整份拷贝（几 GB 几十秒到几分钟）；这段窗口里杀进程/关窗口，
    // 磁盘上就只剩 `x.mp4.mp4fix-bak`（原片）+ 半截 `x.mp4`，而启动清理还会把
    // tmp 里完整的新产物删掉。
    //
    // 现在：产物先在同目录写成 `x.mp4.mp4fix-part`（同卷 rename 即原子），
    // 再「原文件让位成 .bak（已存在则 .bak.old）→ part 转正」，两次同目录 rename
    // 之间的窗口是毫秒级，且任何一步失败都能把原文件还原。
    final part = File('${target.path}.mp4fix-part');
    try {
      // 1) 把源写到目标同目录的 .part：同卷 rename 走元数据操作，跨卷才拷贝。
      try {
        await source.rename(part.path);
      } on FileSystemException {
        await source.copy(part.path);
        try {
          await source.delete();
        } catch (_) {
          // 忽略：临时文件稍后由「清理临时文件」/ 启动清理处理
        }
      }

      // 2) 原文件让位：已有 .bak 时改成 .bak.old（带时间戳），绝不无条件删旧备份。
      File? backup;
      if (target.existsSync()) {
        backup = File('${target.path}.mp4fix-bak');
        if (backup.existsSync()) {
          final old = File(
            '${backup.path}.old-${DateTime.now().millisecondsSinceEpoch}',
          );
          backup.renameSync(old.path);
        }
        target.renameSync(backup.path);
      }

      // 3) part 转正（同目录 rename，原子替换）。
      try {
        part.renameSync(target.path);
      } catch (e) {
        // 转正失败：把原文件还原回去，part 留着供下次恢复/清理。
        if (backup != null && backup.existsSync()) {
          try {
            backup.renameSync(target.path);
          } catch (_) {
            // 尽力而为：至少 .bak 还在，数据没丢
          }
        }
        rethrow;
      }

      // 4) 成功后清掉备份（原文件已被新产物替换）。
      if (backup != null && backup.existsSync()) {
        try {
          backup.deleteSync();
        } catch (_) {
          // 删不掉不影响结果：残留会被「恢复残留」功能识别
        }
      }
      return target.path;
    } catch (e) {
      // 任何一步失败：清掉半截 part，保证目录里不留下"看起来像成品"的残片。
      try {
        if (part.existsSync()) part.deleteSync();
      } catch (_) {
        // 忽略
      }
      rethrow;
    }
  }
}

/// Android SAF 文件夹（tree URI）。
class SafOutputTarget implements OutputTarget {
  SafOutputTarget(this.treeUri, {required this.displayName});

  final String treeUri;
  final String displayName;

  @override
  String get describe => '已选文件夹（$displayName）';

  @override
  String get ledgerKind => 'saf';

  @override
  String get ledgerRef => treeUri;

  @override
  String? get localDirectory => null;

  @override
  Future<String> save(File source, String name, {String subDir = ''}) async {
    final safeName = sanitizeOutputFileName(name);
    await AndroidPlatform.writeToTree(
      treeUri: treeUri,
      name: safeName,
      sourcePath: source.path,
      relativeDir: subDir,
    );
    return subDir.isEmpty ? safeName : '$subDir/$safeName';
  }
}

/// Android 默认：公共「下载/MP4Fix」（MediaStore，无需权限、文件管理器中可见）。
class DownloadsOutputTarget implements OutputTarget {
  const DownloadsOutputTarget();

  @override
  String get describe => '下载/MP4Fix（默认，可在设置里改）';

  @override
  String get ledgerKind => 'downloads';

  @override
  String get ledgerRef => '';

  @override
  String? get localDirectory => null;

  @override
  Future<String> save(File source, String name, {String subDir = ''}) =>
      AndroidPlatform.saveToDownloads(
        name: sanitizeOutputFileName(name),
        sourcePath: source.path,
        relativeDir: subDir,
      );
}

/// 兜底 / 桌面默认：`下载/MP4Fix`（找不到下载目录时退回应用文档目录）。
Future<OutputTarget> defaultOutputTarget() async {
  Directory? base;
  try {
    base = await getDownloadsDirectory();
  } catch (_) {
    // 某些平台没有下载目录 → 走应用文档目录
  }
  base ??= await getApplicationDocumentsDirectory();
  final out = Directory('${base.path}${Platform.pathSeparator}MP4Fix');
  if (!out.existsSync()) out.createSync(recursive: true);
  return DirectoryOutputTarget(out);
}
