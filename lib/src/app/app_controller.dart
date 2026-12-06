import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:saf_util/saf_util.dart';
import 'package:saf_util/saf_util_platform_interface.dart';

import '../engine/engine.dart';
import '../platform/android_platform.dart';
import '../webdav/webdav.dart';
import 'engine_tasks.dart';
import 'defaults.dart';
import 'models.dart';
import 'output_target.dart';
import '../common/parallel.dart';
import 'repair_ledger.dart';
import 'settings_store.dart';

/// WebDAV 扫描（含可选修复）的结果计数。
///
/// 页面据此显示真实状态：以前只判断 `await scanWebDav()` 有没有抛异常，
/// 取消或整批失败时顶部仍显示绿色的「处理完成」。`notice` 承载撞上限、
/// 目录读取失败、整档下载降级等附加说明。
typedef WebDavScanResult = ({
  int scanned,
  int ok,
  int skipped,
  int failed,
  int cancelled,
  String? notice,
});

/// 应用状态：设置 + 任务队列 + 三个功能入口的流程编排。
class AppController extends ChangeNotifier {
  AppSettings settings = AppSettings();
  final List<FixJob> jobs = [];

  bool initializing = true;
  JobSource? _runningSource;
  bool _cancelRequested = false;
  final Map<String, ScanItem> _webDavItems = {};

  /// 本地文件的临时目录（缓存）。
  Directory? _cacheDir;

  /// 修复记录：记住"哪个文件修好后产物在哪"，下次扫描直接复用。
  RepairLedger ledger = RepairLedger.empty();

  /// 最近一次产物路径（桌面：供「打开所在文件夹」定位）。
  String? lastSavedPath;

  /// 最近一次操作的补充提示（如"跳过了 N 个无法读取的文件夹"）。
  ///
  /// 批量处理结束时会被**汇总结果**覆盖（成功 N / 跳过 N / 失败 N，并给出原因），
  /// 所以扫完一个大目录不会只留一句"已导入 300 个视频"，而是明确告诉用户
  /// 到底修好了多少、哪些没修、为什么没修。
  String? lastNotice;

  /// 最近一次完整操作的结果（B1）：三页共用的只读展示 + 导航栏状态点。
  ///
  /// 与 [lastNotice] 的区别：本对象带**时间**与**结果分类**，只在一轮扫描 /
  /// 检测 / 批量修复真正结束时更新；切换页面、页面重建后仍然可见。
  LastRunSummary? lastRun;

  /// 判定阈值改过之后、还没重新扫描时的轻提示（B3）。
  ///
  /// 只对「阈值」提示：`includeOptimizable` / 命名规则在下一轮修复开始时就会
  /// 按新值生效，不需要重新检测；阈值决定的是**已经躺在列表里的判定结果**，
  /// 不重扫就一直是旧阈值算出来的，用户容易以为已经生效。
  /// 只提示一次：用户关掉、或开始新一轮扫描 / 检测时清除。
  String? settingsRescanHint;

  /// WebDAV 扫描的实时进度（B5）：已列举目录 / 已发现视频 / 失败数。
  ///
  /// 之前 `webdav_scanner` 的 `onDirectory` 回调 UI 完全没用，几万个目录的
  /// 扫描只有一句「扫描中…」，用户不知道是卡住了还是在走。
  int scanDirs = 0;
  int scanFiles = 0;
  int scanFailed = 0;

  /// 是否正在「列举目录 + 检测文件」阶段（B5 进度条只在扫描阶段显示，
  /// 后面的修复阶段用批量进度条）。
  bool webDavScanRunning = false;

  /// 被按名字跳过的系统目录数（扫描结束后由 scanner 回报，附在结果提示里）。
  int scanSkippedDirs = 0;

  /// 用户关掉「判定规则已改」的轻提示。
  void dismissSettingsRescanHint() {
    if (settingsRescanHint == null) return;
    settingsRescanHint = null;
    notifyListeners();
  }

  /// 批量进度（界面顶部的总进度条用）。
  int batchDone = 0;
  int batchTotal = 0;

  /// 当前正在处理的文件名（底部状态条用它，用户能看出"卡在哪一个文件"）。
  String? currentJobName;

  /// 当前**同时**在处理的文件数（并行度 > 1 时底部状态条显示「N 个并行」）。
  int activeJobCount = 0;

  /// 清掉提示条（用户点「×」）。
  void clearNotice() {
    if (lastNotice == null) return;
    lastNotice = null;
    notifyListeners();
  }

  void _setBatch(int total) {
    batchTotal = total;
    batchDone = 0;
    _notifyTaskService(force: true);
    notifyListeners();
  }

  void _tickBatch(int done) {
    batchDone = done;
    _notifyTaskService();
    // 节流：一次只刷 10 次/秒。几千个文件的批量里，每个文件都全量重建一次界面
    // （筛选计数 + 汇总 + 列表）会让扫描过程明显卡顿；收尾时会再强制通知一次。
    _notifyThrottled();
  }

  /// 任务前台服务的标题（Android；供通知使用）。
  String _taskTitle = '';

  int _lastServiceNotifyAt = 0;

  /// 同步进度到前台服务通知（最多 2 次/秒；总量未知时只显示转圈）。
  void _notifyTaskService({bool force = false}) {
    if (!AndroidPlatform.isSupported || _runningSource == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastServiceNotifyAt < 500) return;
    _lastServiceNotifyAt = now;
    final done = batchDone;
    final total = batchTotal;
    unawaited(
      AndroidPlatform.updateTaskService(
        title: _taskTitle.isEmpty ? 'MP4 修复器' : _taskTitle,
        text: total > 0 ? '已完成 $done/$total' : '正在处理…',
        progress: total > 0 ? ((done / total) * 100).round() : -1,
      ),
    );
  }

  bool get running => _runningSource != null;

  /// 当前这批任务是否已被要求停止。
  ///
  /// 公开出来是为了让「扫描阶段取消后不应自动接着修复」这条规则可被测试
  /// （见 `test/cancel_test.dart`）。
  bool get cancelRequested => _cancelRequested;

  /// 仅供测试：直接驱动运行状态机（`_setRunning` 是私有的）。
  @visibleForTesting
  void debugSetRunning(JobSource? source) => _setRunning(source);

  JobSource? get runningSource => _runningSource;

  /// 扫描 / 检测阶段的并行数。
  ///
  /// 这一阶段以「读」为主（本地随机读、SAF 预取、WebDAV Range），并行几乎
  /// 没有副作用；Android 的 SAF provider 保守一些（云端网盘并发太高反而慢）。
  int get scanParallelism => settings.parallelism > 0
      ? settings.parallelism
      : _autoParallelism(scan: true);

  /// 修复阶段的并行数。
  ///
  /// 修复是「读 + 写 + 占缓存」：每个文件都要先生成一份完整产物，
  /// 并行度直接乘以峰值缓存占用。默认值比扫描保守；超大盘建议手动设 1。
  int get repairParallelism => settings.parallelism > 0
      ? settings.parallelism
      : _autoParallelism(scan: false);

  int _autoParallelism({required bool scan}) {
    // Android 16+ 的入门机仍有不少 3~4GB 内存型号：同时开 3 个修复 Isolate
    // 再各占一份完整缓存，很容易被系统直接杀掉。低内存设备收敛到「扫描 2 /
    // 修复 1」，宁可慢一点也要跑完。
    final cores = _deviceCores > 0 ? _deviceCores : Platform.numberOfProcessors;
    final lowRam = AndroidPlatform.isSupported && _lowRamDevice;
    final cap = scan
        ? (AndroidPlatform.isSupported ? (lowRam ? 2 : 3) : 4)
        : (AndroidPlatform.isSupported ? (lowRam ? 1 : 2) : 3);
    final picked = switch (cores) {
      <= 1 => 1,
      2 => 2,
      <= 4 => scan ? (lowRam ? 2 : 3) : (lowRam ? 1 : 2),
      _ => cap,
    };
    return picked < 1 ? 1 : (picked > cap ? cap : picked);
  }

  /// 修复任务占用的缓存权重（容量单位 = 1GB）。
  ///
  /// 修复期间一个文件最多占「输入副本 + 修复产物」两份；按体积向上取整。
  /// 未知大小（-1）按最小份处理。容量 = 并行度 × 2，于是：
  /// 小文件仍能跑满并行度，3~4GB 的大文件会自动独占，避免 N 份完整缓存
  /// 同时落到磁盘上。
  int _repairWeight(int size, int parallel) {
    const gb = 1 << 30;
    if (size <= 0) return 1;
    final units = ((size + gb - 1) ~/ gb) * 2;
    final cap = parallel * 2;
    if (units < 1) return 1;
    return units > cap ? cap : units;
  }

  /// 设备能力（Android 由平台通道读取；其余平台按 CPU 核数）。
  bool _lowRamDevice = false;
  int _deviceCores = 0;

  /// 正在后台跑的那批修复（并行时可能同时有好几个；取消要全部中断）。
  final Set<RepairTask> _activeRepairs = {};

  int _lastNotifyAt = 0;

  /// 进度类更新最多 10 次/秒（避免 UI 重建风暴；状态变更仍即时通知）。
  void _notifyThrottled() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastNotifyAt < 100) return;
    _lastNotifyAt = now;
    notifyListeners();
  }

  /// 这个任务在当前设置下是否算「待修复」：
  /// 需重排总是算；可优化只在设置里勾了「同时处理可优化」时算
  /// （单条手动「修复这条」不受此限制）。
  bool isFixableNow(FixJob job) => shouldBatchFix(
        job.status,
        includeOptimizable: settings.includeOptimizable,
      );

  /// 是否有可修复的任务（受「同时处理可优化」设置影响）。
  bool hasFixable(JobSource source) =>
      jobs.any((j) => j.source == source && isFixableNow(j));

  /// 可修复（问题项）数量。
  int fixableCount(JobSource source) =>
      jobs.where((j) => j.source == source && isFixableNow(j)).length;

  /// "全部处理"会覆盖的数量：问题项 + 正常项（正常项也会被重新重排）。
  int processAllCount(JobSource source) => jobs
      .where(
        (j) =>
            j.source == source &&
            shouldBatchFix(
              j.status,
              includeOptimizable: settings.includeOptimizable,
              processAll: true,
            ),
      )
      .length;

  /// 其中判定为"正常"、但会被一并重排的数量。
  int normalCount(JobSource source) =>
      jobs.where((j) => j.source == source && j.status == JobStatus.ok).length;

  List<FixJob> jobsOf(JobSource source) =>
      jobs.where((j) => j.source == source).toList(growable: false);

  // ---------------------------------------------------------------- 初始化

  Future<void> init() async {
    // 启动是**唯一没有界面可以自救**的阶段：`main()` 里 `runApp` 排在 init 之后，
    // 任何一步抛出去（设置目录不可用 / path_provider 通道缺失 / 平台查询异常），
    // 应用就永远不会起来 —— 用户看到的是永久黑屏。所以这里每一步都兜住，
    // 最坏情况也带着默认设置进入界面，并把原因写进提示条。
    try {
      try {
        settings = await SettingsStore.load() ?? AppSettings();
      } catch (e) {
        lastNotice = '读取设置失败，已使用默认设置：${describeError(e)}';
      }
      // 恢复「记住密码」时保存的密码
      if (settings.rememberWebDavPassword && settings.webDavPassword.isNotEmpty) {
        webDavPassword = settings.webDavPassword;
      }
      await _initLedger();
      // 上次运行若有未捕获异常（系统级崩溃没法从 Dart 侧看到），提示一下：
      // 详情在「设置 → 复制诊断信息」里（24 小时内的才算"最近"）。
      if (AndroidPlatform.isSupported) {
        final profile = await AndroidPlatform.deviceProfile();
        _lowRamDevice = profile.lowRam ||
            (profile.memoryClassMb > 0 && profile.memoryClassMb < 192);
        _deviceCores = profile.cores;
        final crash = await AndroidPlatform.readLastCrash();
        if (crash != null &&
            DateTime.now().millisecondsSinceEpoch - crash.time <
                const Duration(hours: 24).inMilliseconds) {
          lastNotice = '检测到上次运行异常退出（「设置 → 复制诊断信息」可查看详情）';
        }
      }
      // 上次会话留下的导入副本没用了（任务列表不跨会话），开一次就清掉，
      // 别让缓存越滚越大。必须 **await**：清理删的正是 `work/`，如果它在
      // 首次修复写中间产物之后才跑完，产物会被当场删掉（报"产物不存在"）。
      try {
        await _cleanStaleCaches();
      } catch (_) {
        // 清理失败不影响启动
      }
      // 桌面：提前建好默认输出目录，避免首次修复因"目录不存在"失败
      if (!AndroidPlatform.isSupported) {
        try {
          await defaultOutputTarget();
        } catch (_) {
          // 忽略：真正写入时会给出明确错误
        }
      }
    } catch (e) {
      // 兜底：绝不让初始化异常阻止 runApp
      lastNotice = '启动初始化未完成：${describeError(e)}（部分功能可能不可用）';
    } finally {
      initializing = false;
      notifyListeners();
    }
  }

  /// 载入修复记录（应用支持目录；失败时退化为纯内存记录）。
  Future<void> _initLedger() async {
    File? file;
    for (final resolver in <Future<Directory> Function()>[
      getApplicationSupportDirectory,
      getApplicationDocumentsDirectory,
    ]) {
      try {
        final dir = await resolver();
        file = File('${dir.path}${Platform.pathSeparator}repair_ledger.json');
        break;
      } catch (_) {
        // 换下一个目录
      }
    }
    ledger = await RepairLedger.load(file);
  }

  Timer? _ledgerTimer;
  bool _ledgerDirty = false;

  /// 修复记录落盘（合并 2 秒内的多次写入）。
  void _scheduleLedgerSave() {
    _ledgerDirty = true;
    _ledgerTimer ??= Timer(const Duration(seconds: 2), () {
      _ledgerTimer = null;
      final dirty = _ledgerDirty;
      _ledgerDirty = false;
      if (dirty) unawaited(ledger.save());
    });
  }

  /// 立即把修复记录写盘（批处理结束时调用）。
  Future<void> flushLedger() async {
    if (!_ledgerDirty) return;
    _ledgerDirty = false;
    await ledger.save();
  }

  /// 清空修复记录（设置页「维护」用）。
  void clearLedger() {
    ledger.clear();
    notifyListeners();
    unawaited(ledger.save());
  }

  int get ledgerLength => ledger.length;

  // ---------------------------------------------------------------- 残留恢复

  /// 扫描输入文件夹，找出「只剩 `.mp4fix-bak`」的残留（v2.7.0 及以前的事故现场）。
  ///
  /// Android 走 SAF；桌面直接用本地目录扫描 —— 旧实现非 Android 直接返回空数组，
  /// 于是桌面端明明有 `.mp4fix-bak` 残留，界面却提示「没有发现需要恢复的残留文件」。
  Future<List<BackupLeftover>> findBackupLeftovers() async {
    if (AndroidPlatform.isSupported) {
      final tree = settings.scanInputTreeUri;
      if (tree == null || tree.isEmpty) {
        throw StateError('请先在「文件夹」页选择要检查的文件夹');
      }
      return AndroidPlatform.listBackupLeftovers(tree);
    }
    return _scanLocalBackupLeftovers();
  }

  /// 桌面端：扫描「最近保存过的目录」+ 上次修复涉及的目录，找出只剩备份的现场。
  ///
  /// 只看这些目录而不是全盘扫描：全盘遍历在机械盘/网络盘上可能跑很久，
  /// 而事故现场只会出现在产物落位过的目录。
  List<BackupLeftover> _scanLocalBackupLeftovers() {
    final dirs = <String>{
      if (lastSavedPath != null && lastSavedPath!.isNotEmpty)
        File(lastSavedPath!).parent.path,
      for (final item in ledger.records)
        if (item.ref.isNotEmpty && Directory(item.ref).existsSync()) item.ref,
    };
    final out = <BackupLeftover>[];
    for (final dirPath in dirs) {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) continue;
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }
      for (final e in entries) {
        if (e is! File) continue;
        final name = e.path.split(Platform.pathSeparator).last;
        const suffix = '.mp4fix-bak';
        if (!name.endsWith(suffix)) continue;
        final originalName = name.substring(0, name.length - suffix.length);
        // 正式名还在 = 这不是残留（可能是上次成功后被别的流程留下的旧备份）
        final original = File(
          '${dir.path}${Platform.pathSeparator}$originalName',
        );
        if (original.existsSync()) continue;
        out.add(
          BackupLeftover(
            originalName: originalName,
            backupName: name,
            parentPath: '',
            parentUri: dir.path,
            size: e.lengthSync(),
          ),
        );
      }
    }
    return out;
  }

  /// 把残留的 `.mp4fix-bak` 改回正式名，返回成功数量。
  ///
  /// Android 走 SAF；桌面直接 rename —— 旧实现非 Android 直接返回 0，
  /// 桌面端点了「恢复」什么也不会发生。
  Future<int> restoreBackupLeftovers(List<BackupLeftover> items) async {
    if (items.isEmpty) return 0;
    var ok = 0;
    for (final it in items) {
      bool done;
      if (AndroidPlatform.isSupported) {
        final tree = settings.scanInputTreeUri;
        if (tree == null || tree.isEmpty) return ok;
        done = await AndroidPlatform.restoreBackup(
          treeUri: tree,
          backupName: it.backupName,
          parentUri: it.parentUri,
        );
      } else {
        done = _restoreLocalBackup(it);
      }
      if (done) {
        ok++;
        // 恢复出来的文件不再是「已修复」—— 它是**没修过的原片**。
        // 按名字整条清掉（路径 / 大小 / 修改时间都可能和当初的记录对不上）。
        ledger.purgeName(it.originalName);
      }
    }
    if (ok > 0) {
      _scheduleLedgerSave();
      notifyListeners();
    }
    return ok;
  }

  /// 桌面端恢复：把 `x.mp4fix-bak` 改回 `x.mp4`。
  ///
  /// 正式名若已存在（说明后来又成功保存过），就不动 —— 那份备份是旧的。
  bool _restoreLocalBackup(BackupLeftover it) {
    try {
      final backup = File(
        '${it.parentUri}${Platform.pathSeparator}${it.backupName}',
      );
      if (!backup.existsSync()) return false;
      final target = File(
        '${it.parentUri}${Platform.pathSeparator}${it.originalName}',
      );
      if (target.existsSync()) return false;
      backup.renameSync(target.path);
      return true;
    } catch (e) {
      debugPrint('[MP4Fix] 恢复残留失败: ${it.backupName}: $e');
      return false;
    }
  }

  /// 收集诊断信息（版本 / 路径 / 是否存在 / 平台），便于远程排查。
  Future<String> collectDiagnostics() async {
    final lines = <String>[
      'MP4Fix 诊断信息',
      // 版本号放最前面：用户报问题时最常漏的就是它，缺了它后面全是白排查。
      // 从 defaults.dart 取，不反向依赖页面层（AppController 不该 import pages/）。
      '版本: $kAppVersion',
      '平台: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      '设置: 阈值 ${settings.thresholdMb}MB · 含可优化=${settings.includeOptimizable}',
      '命名规则: ${settings.nameRuleId}',
      '复用修复记录: ${settings.reuseRepairs}（${ledger.length} 条）',
      '输出目标: $outputDescription',
    ];
    if (AndroidPlatform.isSupported) {
      lines.add('输出(SAF): ${settings.outputTreeUri ?? "（未选择 → 默认 下载/MP4Fix）"}');
    } else {
      final dir = settings.outputDirPath;
      lines.add('输出目录: ${dir ?? "（未选择 → 默认 下载/MP4Fix）"}');
      if (dir != null) lines.add('输出目录存在: ${Directory(dir).existsSync()}');
      final scan = settings.scanInputDirPath;
      lines.add('输入目录: ${scan ?? "-"}');
      if (scan != null) lines.add('输入目录存在: ${Directory(scan).existsSync()}');
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      lines.add('应用文档目录: ${docs.path}（存在: ${docs.existsSync()}）');
      final tmp = await getTemporaryDirectory();
      lines.add('临时目录: ${tmp.path}（存在: ${tmp.existsSync()}）');
    } catch (e) {
      lines.add('目录查询失败: ${describeError(e)}');
    }
    // 缓存目录是**懒创建**的（第一次修复 / 清理时才建）。没建过就报
    // 「未初始化」会让人以为坏了 —— 那其实是正常状态。这里只算路径、不建目录，
    // 顺带把「目录在不在」也写清楚，省得来回问。
    try {
      final cache = await _cacheDirPath();
      lines.add('临时缓存: ${cache.path}（存在: ${cache.existsSync()}）');
    } catch (e) {
      lines.add('临时缓存: 不可用（${describeError(e)}）');
    }
    if (AndroidPlatform.isSupported) {
      final crash = await AndroidPlatform.readLastCrash();
      if (crash != null) {
        final when = DateTime.fromMillisecondsSinceEpoch(crash.time);
        final body = crash.text.length > 4000
            ? crash.text.substring(0, 4000)
            : crash.text;
        lines.add('最近一次未捕获异常（$when）：\n$body');
      } else {
        lines.add('最近一次未捕获异常：无');
      }
    }
    return lines.join('\n');
  }

  void updateSettings(void Function(AppSettings s) mutate) {
    final oldThresholdMb = settings.thresholdMb;
    final oldThresholdSeconds = settings.thresholdSeconds;
    mutate(settings);
    // B3：阈值决定的是列表里**已经算好**的判定结果。改了阈值不重新扫描，
    // 列表还是旧阈值算的，必须明确告诉用户「需要重新扫描」，否则用户会以为
    // 改动已经对现有任务生效（报告里点名的误解）。
    if ((settings.thresholdMb != oldThresholdMb ||
            settings.thresholdSeconds != oldThresholdSeconds) &&
        jobs.isNotEmpty) {
      settingsRescanHint = '判定阈值已改为 ${settings.thresholdMb} MB / '
          '${settings.thresholdSeconds.toStringAsFixed(1)} 秒：'
          '当前列表仍是旧阈值的结果，重新扫描后生效。';
    }
    notifyListeners();
    _scheduleSettingsSave();
  }

  /// 新一轮扫描 / 检测开始时清掉「需要重新扫描」提示（它只针对旧一轮结果）。
  void _clearSettingsRescanHint() {
    settingsRescanHint = null;
  }

  Timer? _settingsTimer;
  bool _settingsDirty = false;

  /// 设置落盘去抖：输入框逐字符触发，没必要每敲一个键就写一次文件。
  void _scheduleSettingsSave() {
    _settingsDirty = true;
    _settingsTimer ??= Timer(const Duration(milliseconds: 250), () {
      _settingsTimer = null;
      if (!_settingsDirty) return;
      _settingsDirty = false;
      unawaited(SettingsStore.save(settings));
    });
  }

  /// 立即落盘（切到后台 / 退出前调用，别把用户刚改的设置丢掉）。
  Future<void> flushSettings() async {
    _settingsTimer?.cancel();
    _settingsTimer = null;
    if (!_settingsDirty) return;
    _settingsDirty = false;
    await SettingsStore.save(settings);
  }

  Future<Directory> _cache() async {
    final cached = _cacheDir;
    if (cached != null) return cached;
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/work');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return _cacheDir = dir;
  }

  /// 只读地算出缓存目录**应该**在哪，不创建、不写盘。
  ///
  /// 诊断信息只是「报告现状」，不该因为复制一份诊断就把目录建出来 ——
  /// 那会让「存在: true」变成自己制造的假象。
  Future<Directory> _cacheDirPath() async {
    final cached = _cacheDir;
    if (cached != null) return cached;
    final tmp = await getTemporaryDirectory();
    return Directory('${tmp.path}/work');
  }

  // ---------------------------------------------------------------- 任务工具

  int _seq = 0;

  FixJob _newJob({
    required JobSource source,
    required String name,
    required String displayPath,
    required int size,
    String? localPath,
    String? webDavUrl,
    String? sourceUri,
    int modifiedMs = 0,
    String relDir = '',
    bool notify = true,
  }) {
    final job = FixJob(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
      source: source,
      name: name,
      displayPath: displayPath,
      size: size,
      localPath: localPath,
      webDavUrl: webDavUrl,
      sourceUri: sourceUri,
      modifiedMs: modifiedMs,
      relDir: relDir,
    );
    jobs.add(job);
    // 扫描大目录时每个文件都会 new 一条：以前每次都全量 notify（几十万次），
    // 列表重建风暴会让扫描本身变慢。这里统一走 10 次/秒的节流。
    if (notify) _notifyThrottled();
    return job;
  }

  /// 清空某来源的任务；被移除的内容会暂存，供 [undoClear] 撤销（界面用 SnackBar 撤销，
  /// 不再弹确认框——少一步且不丢结果）。
  ({List<FixJob> jobs, Map<String, ScanItem> items})? _cleared;

  void clearJobs(JobSource source) {
    if (_runningSource == source) return;
    final removedJobs = jobs.where((j) => j.source == source).toList();
    if (removedJobs.isEmpty) return;
    final removedItems = <String, ScanItem>{
      for (final j in removedJobs)
        if (_webDavItems.containsKey(j.id)) j.id: _webDavItems[j.id]!,
    };
    _cleared = (jobs: removedJobs, items: removedItems);
    jobs.removeWhere((j) => j.source == source);
    // 用集合判定：以前是「每个 WebDAV 条目再扫一遍 jobs」（O(n²)），
    // 几千个文件的列表清空会卡住界面。
    final keepIds = jobs.map((j) => j.id).toSet();
    _webDavItems.removeWhere((id, _) => !keepIds.contains(id));
    notifyListeners();
  }

  /// 撤销上一次「清空」。
  bool undoClear() {
    final snapshot = _cleared;
    if (snapshot == null) return false;
    _cleared = null;
    jobs.insertAll(0, snapshot.jobs);
    _webDavItems.addAll(snapshot.items);
    notifyListeners();
    return true;
  }

  void removeJob(FixJob job) {
    if (job.busy || _runningSource == job.source) return;
    jobs.remove(job);
    _webDavItems.remove(job.id);
    notifyListeners();
  }

  /// 请求停止当前批处理（同时立即中断后台修复）。
  void requestCancel() {
    if (!running) return;
    _cancelRequested = true;
    // 正在跑引擎的 Isolate：立即全部杀掉，不必等当前文件修完
    for (final task in _activeRepairs.toList(growable: false)) {
      task.cancel();
    }
    _activeRepairs.clear();
    // 正在落位 / 复制到缓存的平台侧 IO：同样要中断（大文件复制动辄几分钟）
    unawaited(AndroidPlatform.cancelPlatformWrite());
    notifyListeners();
  }

  void _setRunning(JobSource? source) {
    _runningSource = source;
    // 只在「开始一个新任务」时清掉取消标记。
    //
    // 以前这里无条件 `_cancelRequested = false`，而 `_setRunning(null)`（任务
    // 结束）也会走到 —— 于是 `scanFolder()` / `scanWebDav()` 在 finally 里复位
    // 运行状态后，紧接着的 `if (fixAfterScan && !_cancelRequested)` 永远为真：
    // 用户在扫描阶段点了「停止」，扫描确实停了，**但立刻又照着已经扫到的列表
    // 开始批量修复**，取消形同虚设。
    if (source != null) _cancelRequested = false;
    if (AndroidPlatform.isSupported) {
      if (source == null) {
        AndroidPlatform.endWriteBatch();
        unawaited(AndroidPlatform.stopTaskService());
      } else {
        // 平台写入固定在本批次的取消代数上：停止之后才开始的 SAF 拷贝
        // 也会立刻中止（并行时任务切换很频繁，这个窗口不能留）。
        unawaited(AndroidPlatform.beginWriteBatch());
        _taskTitle = 'MP4 修复器 · ${_sourceLabel(source)}';
        unawaited(
          AndroidPlatform.startTaskService(
            title: _taskTitle,
            text: '正在处理…',
          ),
        );
      }
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- 结果汇总

  /// 这批任务里各状态的计数（供结束时的汇总提示使用）。
  ({int ok, int skipped, int failed, int cancelled}) _tally(
    Iterable<FixJob> jobs,
  ) {
    var ok = 0, skipped = 0, failed = 0, cancelled = 0;
    for (final j in jobs) {
      final s = j.status;
      if (s == JobStatus.saved || s == JobStatus.uploaded) {
        ok++;
      } else if (s == JobStatus.reused) {
        skipped++;
      } else if (s == JobStatus.failed ||
          s == JobStatus.corrupt ||
          s == JobStatus.unsupported ||
          s == JobStatus.error) {
        failed++;
      } else if (s == JobStatus.cancelled) {
        cancelled++;
      }
    }
    return (ok: ok, skipped: skipped, failed: failed, cancelled: cancelled);
  }

  /// 生成「这批到底发生了什么」的一句话汇总。
  ///
  /// 失败时**带上第一条原因** —— 只显示「失败 12 个」用户还得逐条点开看；
  /// 带上原因（例如"文件被其他程序占用"）往往当场就能自己解决。
  String _summaryLine(Iterable<FixJob> jobs) {
    final t = _tally(jobs);
    // 「没轮到」的任务：取消时 forEachBounded 不再启动新任务，这些任务会保持
    // 待处理 / 需重排状态，既不算成功也不算失败。不单独计数的话，1000 个文件
    // 修了 3 个就停止，提示只会写「修复完成 3 个」，用户不知道剩下 997 个哪去了。
    final left = jobs
        .where(
          (j) =>
              j.status == JobStatus.pending ||
              j.status == JobStatus.inspecting ||
              j.status == JobStatus.fixing ||
              j.status == JobStatus.needsFix ||
              j.status == JobStatus.optimizable,
        )
        .length;
    if (t.ok == 0 &&
        t.skipped == 0 &&
        t.failed == 0 &&
        t.cancelled == 0 &&
        left == 0) {
      return '';
    }
    final parts = <String>[
      if (t.ok > 0) '修复完成 ${t.ok} 个',
      if (t.skipped > 0) '已修复过、跳过 ${t.skipped} 个',
      if (t.failed > 0) '失败 ${t.failed} 个',
      if (t.cancelled > 0) '已取消 ${t.cancelled} 个',
      if (left > 0) '未处理 $left 个${_cancelRequested ? '（已停止）' : ''}',
    ];
    var line = parts.join(' · ');
    if (t.failed > 0) {
      final first = jobs.firstWhere(
        (j) =>
            j.status == JobStatus.failed ||
            j.status == JobStatus.corrupt ||
            j.status == JobStatus.unsupported ||
            j.status == JobStatus.error,
      );
      final reason = first.message.trim();
      if (reason.isNotEmpty) {
        line = '$line（首个原因：${first.name} — $reason）';
      }
    }
    return line;
  }

  static String _sourceLabel(JobSource source) => switch (source) {
        JobSource.local => '本地文件',
        JobSource.folder => '文件夹批量',
        JobSource.webdav => 'WebDAV',
      };

  /// 记录一轮操作的最终结果（B1）：切页 / 重建后仍能看到上一轮做了什么。
  ///
  /// [text] 显式传入时用于展示（扫描汇总 / 修复汇总的措辞不同）；不传则用
  /// [_summaryLine] 兜底。结果分类按任务真实终态算，不按"函数有没有抛异常"算。
  void _recordRunResult(
    JobSource source,
    Iterable<FixJob> jobs, {
    String? text,
  }) {
    final list = jobs.toList(growable: false);
    final t = _tally(list);
    final problem = list.where((j) => j.status.problematic).length;
    final done = t.ok + t.skipped;
    final LastRunOutcome outcome;
    if (t.cancelled > 0) {
      outcome = LastRunOutcome.cancelled;
    } else if (problem > 0) {
      outcome = done > 0 ? LastRunOutcome.partial : LastRunOutcome.failed;
    } else if (list.isEmpty) {
      outcome = LastRunOutcome.info;
    } else {
      outcome = LastRunOutcome.success;
    }
    String? reason;
    if (problem > 0) {
      final first = list.firstWhere((j) => j.status.problematic);
      final msg = first.message.trim();
      reason = clampUiText(msg.isEmpty ? first.name : '${first.name} — $msg');
    }
    final line = text?.trim();
    lastRun = LastRunSummary(
      source: source,
      outcome: outcome,
      text: (line == null || line.isEmpty) ? _summaryLine(list) : line,
      failureReason: reason,
      at: DateTime.now(),
    );
  }

  // ---------------------------------------------------------------- 任务产物定位

  /// 任务产物的「完整位置」：桌面是绝对路径，SAF / 下载目录是相对名，
  /// 上传副本是完整远端 URL。
  ///
  /// 直接读 ledger（不受「跳过已修复」开关影响）：产物是这一轮真的落位了，
  /// 用户想打开 / 复制时不该因为复用了旧记录就找不到位置。
  String? jobOutputReference(FixJob job) {
    final out = job.outputPath;
    final record = ledger.lookup(_jobLedgerKey(job));
    if (record != null) {
      if (record.kind == 'remote') {
        // 只有上传副本模式下的产物才是远端副本；本地任务即便撞上同指纹的老记录
        // 也不该被当成远端产物。
        if (job.source == JobSource.webdav && record.ref.contains('://')) {
          return record.ref;
        }
      } else if (record.kind == 'dir' && record.ref.isNotEmpty) {
        return '${record.ref}${Platform.pathSeparator}${record.out}';
      } else if (record.out.isNotEmpty) {
        return record.out;
      }
    }
    return out;
  }

  /// 桌面：在文件管理器里定位某条任务的产物。
  ///
  /// 产物已被移走 / 删除时退回「打开输出文件夹」。Android 没有统一的「定位
  /// 文件」入口，由任务行的「复制路径」按钮代替，这里返回 false。
  Future<bool> revealJobOutput(FixJob job) async {
    if (AndroidPlatform.isSupported) return false;
    final ref = jobOutputReference(job);
    if (ref != null && !ref.contains('://') && File(ref).existsSync()) {
      try {
        final path = ref.replaceAll('/', r'\');
        if (Platform.isWindows) {
          await Process.start(
            'explorer.exe',
            ['/select,$path'],
            mode: ProcessStartMode.detached,
          );
        } else if (Platform.isMacOS) {
          await Process.start('open', ['-R', ref],
              mode: ProcessStartMode.detached);
        } else {
          await Process.start(
            'xdg-open',
            [File(ref).parent.path],
            mode: ProcessStartMode.detached,
          );
        }
        return true;
      } catch (e) {
        lastNotice = describeError(e);
        notifyListeners();
        return false;
      }
    }
    await openOutputLocation();
    return false;
  }

  // ---------------------------------------------------------------- 批处理预演（A2）

  /// 预演一批修复的计划：修哪些、落到哪、预计占多少磁盘。**不写任何文件、
  /// 不进 `fixJobs`、不改任务状态**。
  ///
  /// 命名复用执行时同一套 `OutputNameAllocator`（含修复记录里已有的归属），
  /// 所以「重名会自动加序号」这一点在预演里就能看到。结果仍以执行时为准：
  /// 权限、磁盘满、修复记录变化都可能让实际落点 / 体积偏离计划（界面会标注
  /// 「预演非保证」）。
  Future<FixPlan> previewFixPlan(
    JobSource source, {
    bool processAll = false,
  }) async {
    final targets = jobsOf(source)
        .where(
          (j) => shouldBatchFix(
            j.status,
            includeOptimizable: settings.includeOptimizable,
            processAll: processAll,
          ),
        )
        .toList(growable: false);
    final items = <FixPlanItem>[];
    var total = 0;
    int estimate(FixJob j) =>
        j.report?.fileSize ?? (j.size > 0 ? j.size : 0);

    if (source == JobSource.webdav && webDavUploadCopies) {
      for (final j in targets) {
        final bytes = estimate(j);
        total += bytes;
        items.add(
          FixPlanItem(
            sourceName: j.displayPath,
            targetName: _webDavCopyName(j),
            estimatedBytes: bytes,
          ),
        );
      }
      return FixPlan(
        source: source,
        outputDescription: '服务器副本（原文件不动）',
        items: items,
        totalEstimatedBytes: total,
        uploadCopies: true,
      );
    }

    final output = source == JobSource.folder
        ? await folderOutputTarget()
        : await outputTarget();
    final names = OutputNameAllocator(reserved: _reservedOutputNames(output));
    for (final j in targets) {
      final name = names.allocate(
        j.relDir,
        _outputName(j),
        sourceKey: _jobLedgerKey(j),
      );
      final bytes = estimate(j);
      total += bytes;
      items.add(
        FixPlanItem(
          sourceName: j.displayPath,
          targetName: _relativeOut(j.relDir, name),
          estimatedBytes: bytes,
        ),
      );
    }
    return FixPlan(
      source: source,
      outputDescription: output.describe,
      items: items,
      totalEstimatedBytes: total,
      uploadCopies: false,
    );
  }

  /// 删除临时文件（尽力而为）。
  ///
  /// Windows 上文件可能被其它进程 / 刚被取消的修复 Isolate 占用，删除失败
  /// 不能把整批任务带崩；留下的文件会在「清理临时文件」里被清掉。
  void _quietDeleteFile(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {
      // 忽略
    }
  }

  /// 供修复流水线使用的修复执行器：在后台 Isolate 中跑引擎，避免卡住界面。
  ///
  /// **所有修复都必须走这里**（本地 / 文件夹 / WebDAV）。以前本地与文件夹任务
  /// 直接 `RepairTask.start(...)` 拿了个局部变量，没有登记到 [_activeRepair] ——
  /// 于是「停止」只是把 `_cancelRequested` 置真，**正在修的那个文件会一路修完**
  /// （几 GB 的文件要等好几分钟），用户以为按钮没反应。
  /// 现在统一登记，`requestCancel()` 能立刻杀掉 Isolate。
  Future<RepairTask> _isolateRepair({
    required File input,
    required File output,
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final task = await RepairTask.start(
      inputPath: input.path,
      outputPath: output.path,
      onProgress: onProgress,
    );
    _activeRepairs.add(task);
    // 取消可能刚好发生在「检查 _cancelRequested 通过」和「Isolate 起来」之间：
    // 此时 requestCancel 已经清空集合、走完了，这个任务会漏网。
    // 登记后再补一次检查，保证「停止」之后不会再有几个文件偷偷修完。
    if (_cancelRequested) task.cancel();
    try {
      await task.done;
    } catch (_) {
      _quietDeleteFile(output);
      rethrow;
    } finally {
      _activeRepairs.remove(task);
    }
    return task;
  }

  // ---------------------------------------------------------------- 修复记录

  /// 任务的记录指纹。
  ///
  /// [FixJob.sourceUri] 优先：SAF / content:// 任务在修复前只有 URI，修复后会
  /// 多出一个缓存副本路径 —— 用「先 localPath 再 displayPath」这种写法会让同一次
  /// 修复前后算出两个不同的键，记录永远对不上。
  String _jobLedgerKey(FixJob job) => job.source == JobSource.webdav
      ? ledgerKeyRemote(url: job.webDavUrl ?? job.name, size: job.size)
      : ledgerKeyFile(
          name: job.name,
          size: job.size,
          modifiedMs: job.modifiedMs,
          path: job.sourceUri ?? job.localPath ?? job.displayPath,
        );

  /// 取出与当前设置匹配的记录（复用开关 / 命名规则 / 输出模式 / 指纹都要对得上）。
  ///
  /// [webDavUpload] 是 WebDAV 任务当前选择的输出模式：true = 上传副本，
  /// false = 保存到本地。远端副本记录（`kind == 'remote'`）只能在「上传副本」
  /// 模式下复用，反之亦然 —— 否则从「上传副本」切到「保存到本地」后，旧记录
  /// 仍会被命中，当前模式下缺的那份产物就不会补做。本地 / 文件夹任务
  /// （[webDavUpload] 为 null）永远不复用远端副本记录。
  RepairRecord? _recordFor(FixJob job, {bool? webDavUpload}) {
    if (!settings.reuseRepairs) return null;
    final record = ledger.lookup(_jobLedgerKey(job));
    if (record == null) return null;
    if (record.rule != settings.nameRuleId) return null;
    final isRemote = record.kind == 'remote';
    if (webDavUpload != null) {
      if (webDavUpload != isRemote) return null;
    } else if (isRemote) {
      return null;
    }
    return record;
  }

  bool _markReused(FixJob job, RepairRecord record) {
    job.status = JobStatus.reused;
    job.outputPath = record.out;
    job.message = '复用上次修复结果：${record.out}（${record.mode}）';
    notifyListeners();
    return true;
  }

  /// 同步版复用检查（扫描回调里用）：只处理能同步确认的记录
  /// （桌面目录）；远端副本 / Android SAF / 下载目录需要异步查询，交给
  /// [_tryReuse]（WebDAV 远端副本见扫描结束后的 [_verifyRemoteReuse]）。
  bool _tryReuseSync(FixJob job, {bool? webDavUpload}) {
    final record = _recordFor(job, webDavUpload: webDavUpload);
    if (record == null) return false;
    final exists = switch (record.kind) {
      'dir' => File(
        '${record.ref}${Platform.pathSeparator}${record.out}',
      ).existsSync(),
      _ => false,
    };
    if (!exists) return false;
    return _markReused(job, record);
  }

  /// 异步版复用检查（Android 上还会问一句"产物还在吗"；远端副本发一次 stat）。
  Future<bool> _tryReuse(
    FixJob job, {
    bool? webDavUpload,
    WebDavClient? client,
  }) async {
    final record = _recordFor(job, webDavUpload: webDavUpload);
    if (record == null) return false;
    final exists = await _verifyRecord(record, client: client);
    if (!exists) {
      // 产物已经不在了 → 记录失效，重新处理
      ledger.remove(record.key);
      _scheduleLedgerSave();
      return false;
    }
    return _markReused(job, record);
  }

  /// 校验记录指向的产物是否仍然存在；不存在（或无法确认）就返回 false。
  Future<bool> _verifyRecord(RepairRecord record, {WebDavClient? client}) async {
    switch (record.kind) {
      case 'remote':
        // 远端副本必须真的还在服务器上：删掉 / 改名 / 被清理后如果还能命中，
        // 扫描会显示「已修复」并跳过，用户以为服务器上有一份。
        final url = _remoteOutputUrl(record, client);
        if (url == null) return false; // 老记录缺 URL：无法确认，宁可重做
        final c = client ?? _webDavClient();
        try {
          return await c.stat(url) != null;
        } catch (_) {
          // 网络 / 认证失败也不能当成「产物在」；下次扫描会再试。
          return false;
        } finally {
          if (client == null) c.close();
        }
      case 'dir':
        return File(
          '${record.ref}${Platform.pathSeparator}${record.out}',
        ).existsSync();
      case 'saf':
        return AndroidPlatform.existsInTree(record.ref, record.out);
      case 'downloads':
        return AndroidPlatform.existsInDownloads(record.out);
      default:
        return true;
    }
  }

  /// 远端副本的完整 URL。
  ///
  /// 新记录直接存完整 URL（`ref`）；老记录只存了文件名，用指纹键里的源 URL
  /// 拼出同级目标 URL（`r|<源 URL>|<大小>`），保证升级后仍能校验。
  String? _remoteOutputUrl(RepairRecord record, WebDavClient? client) {
    if (record.ref.contains('://')) return record.ref;
    final key = record.key;
    if (!key.startsWith('r|')) return null;
    final body = key.substring(2);
    final sep = body.lastIndexOf('|');
    if (sep <= 0) return null;
    final sourceUrl = body.substring(0, sep);
    if (!sourceUrl.contains('://')) return null;
    final c = client ?? _webDavClient();
    try {
      return c.sibling(sourceUrl, record.out);
    } finally {
      if (client == null) c.close();
    }
  }

  void _recordRepair({
    required FixJob job,
    required String outName,
    required String kind,
    required String ref,
    required String mode,
  }) {
    ledger.put(
      RepairRecord(
        key: _jobLedgerKey(job),
        name: job.name,
        size: job.size,
        modifiedMs: job.modifiedMs,
        out: outName,
        kind: kind,
        ref: ref,
        mode: mode,
        rule: settings.nameRuleId,
        at: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    _scheduleLedgerSave();
  }

  /// [WebDavFixer] 用的执行器适配：它不关心返回值。
  Future<void> _webDavRepair({
    required File input,
    required File output,
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    await _isolateRepair(
      input: input,
      output: output,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  /// 修复记录里的产物相对路径（`sub/a.mp4`）。
  ///
  /// 记录里的 `out` 必须带相对目录，否则「产物还在吗」会去根目录找 ——
  /// 子目录里的产物永远找不到，复用每次都失效。
  static String _relativeOut(String subDir, String name) =>
      subDir.isEmpty ? name : '$subDir/$name';

  /// 按命名规则生成输出文件名。
  ///
  /// **保留原扩展名**：以前这里硬编码成 `.mp4`，于是 `.mov` / `.m4v` 修复后
  /// 会变成 `同名.mp4` —— 在「就地覆盖输入文件夹」模式下，产物名和原文件对不上，
  /// 结果是**原 `.mov` 没被替换，反而多出一个 `.mp4`**，用户看到的就是
  /// 「修完了但文件夹里多了一堆文件、原文件还是卡的」。
  /// 输出路径归一化（大小写不敏感 + 统一分隔符），用于重名判定。
  static String _outputKey(String relativePath) =>
      relativePath.replaceAll('\\', '/').toLowerCase();

  /// 修复记录里「已经属于别的源文件」的输出名 → 源指纹。
  ///
  /// 只取同一输出位置、同一命名规则的记录；重做单个文件时，分配器靠它
  /// 避开同批其他文件的产物。
  Map<String, String> _reservedOutputNames(OutputTarget output) {
    final reserved = <String, String>{};
    for (final record in ledger.records) {
      if (record.rule != settings.nameRuleId) continue;
      if (record.kind != output.ledgerKind || record.ref != output.ledgerRef) {
        continue;
      }
      reserved[_outputKey(record.out)] = record.key;
    }
    return reserved;
  }

  String _outputName(FixJob job) {
    final dot = job.name.lastIndexOf('.');
    if (dot <= 0 || dot == job.name.length - 1) {
      // 没有扩展名 → 保持无扩展名，交给命名规则
      return sanitizeOutputFileName(settings.applyOutputName(job.name));
    }
    final base = job.name.substring(0, dot);
    final ext = job.name.substring(dot); // 含点，保留原大小写
    return sanitizeOutputFileName(settings.applyOutputName('$base$ext'));
  }

  String _webDavCopyName(FixJob job) {
    final renamed = settings.applyOutputName(job.name);
    if (renamed != job.name) return sanitizeOutputFileName(renamed);
    final dot = job.name.lastIndexOf('.');
    final base = dot > 0 ? job.name.substring(0, dot) : job.name;
    final ext = dot > 0 ? job.name.substring(dot + 1) : 'mp4';
    return sanitizeOutputFileName('${base}_fixed.$ext');
  }

  // ---------------------------------------------------------------- 输出目标

  Future<OutputTarget> outputTarget() async {
    final tree = settings.outputTreeUri;
    if (tree != null && tree.isNotEmpty && AndroidPlatform.isSupported) {
      return SafOutputTarget(tree, displayName: treeUriDisplayName(tree));
    }
    final dirPath = settings.outputDirPath;
    if (dirPath != null && dirPath.isNotEmpty) {
      return DirectoryOutputTarget(Directory(dirPath));
    }
    // Android 默认落到公共「下载/MP4Fix」，避免产物藏在应用私有目录里找不到
    if (AndroidPlatform.isSupported) return const DownloadsOutputTarget();
    return defaultOutputTarget();
  }

  /// 文件夹任务的输出目标：**没选输出文件夹时就地覆盖输入文件夹**（少选一次目录）。
  Future<OutputTarget> folderOutputTarget() async {
    if (hasCustomOutput) return outputTarget();
    if (AndroidPlatform.isSupported) {
      final tree = settings.scanInputTreeUri;
      if (tree != null && tree.isNotEmpty) {
        return SafOutputTarget(tree, displayName: '${treeUriDisplayName(tree)}（就地覆盖）');
      }
    } else {
      final dir = settings.scanInputDirPath;
      if (dir != null && dir.isNotEmpty && Directory(dir).existsSync()) {
        return DirectoryOutputTarget(Directory(dir));
      }
    }
    return outputTarget();
  }

  /// 文件夹页输出位置的展示文案。
  String get folderOutputDescription =>
      hasCustomOutput ? outputDescription : '未选择 → 就地覆盖输入文件夹（原文件会被替换）';

  /// 用户是否指定了输出文件夹（否则用默认位置）。
  bool get hasCustomOutput {
    final tree = settings.outputTreeUri;
    if (tree != null && tree.isNotEmpty && AndroidPlatform.isSupported) return true;
    final dir = settings.outputDirPath;
    return dir != null && dir.isNotEmpty;
  }

  /// 当前输出目标的展示文案（同步，供界面即时显示）。
  String get outputDescription {
    final tree = settings.outputTreeUri;
    if (tree != null && tree.isNotEmpty && AndroidPlatform.isSupported) {
      return '输出：${treeUriDisplayName(tree)}';
    }
    final dir = settings.outputDirPath;
    if (dir != null && dir.isNotEmpty) return '输出：$dir';
    return '输出：下载/MP4Fix（默认）';
  }

  /// 当前阈值 / 可优化设置的展示文案。
  String get thresholdDescription =>
      '阈值 ${settings.thresholdMb} MB'
      ' / ${settings.thresholdSeconds.toStringAsFixed(1)} 秒'
      '${settings.includeOptimizable ? ' · 含可优化' : ''}';

  /// 文件夹扫描输入目录的展示文案。
  String get scanInputDescription {
    if (AndroidPlatform.isSupported) {
      final tree = settings.scanInputTreeUri;
      if (tree == null || tree.isEmpty) return '未选择输入文件夹';
      return treeUriDisplayName(tree);
    }
    final dir = settings.scanInputDirPath;
    if (dir == null || dir.isEmpty) return '未选择输入文件夹';
    return dir;
  }

  /// 选择输出文件夹（Android 走 SAF，桌面走目录选择）。
  Future<void> pickOutputFolder() async {
    lastNotice = null;
    if (AndroidPlatform.isSupported) {
      final dir = await SafUtil().pickDirectory(
        writePermission: true,
        persistablePermission: true,
      );
      if (dir != null) {
        updateSettings((s) => s.outputTreeUri = dir.uri);
      }
      return;
    }
    final path = await FilePicker.getDirectoryPath();
    if (path == null) return;
    final normalized = normalizePickedPath(path);
    updateSettings((s) => s.outputDirPath = normalized);
    if (!Directory(normalized).existsSync()) {
      lastNotice = '所选文件夹当前不可访问：$normalized';
      notifyListeners();
    }
  }

  /// 选择"文件夹批量检测"的输入目录。
  Future<void> pickScanInputFolder() async {
    lastNotice = null;
    if (AndroidPlatform.isSupported) {
      // 两个 flag 都不能省：
      //  - `persistablePermission`：不加就只在本次进程内有效，URI 虽然写进了
      //    settings.json，重启后权限已失效 → 扫描直接 SecurityException；
      //  - `writePermission`：默认行为是「没选输出文件夹就地覆盖输入文件夹」
      //    （见 folderOutputTarget），只拿读权限时 createDocument 会抛
      //    SecurityException —— 表现为「每个文件都修复失败」。
      final dir = await SafUtil().pickDirectory(
        writePermission: true,
        persistablePermission: true,
      );
      if (dir != null) {
        updateSettings((s) => s.scanInputTreeUri = dir.uri);
      }
      return;
    }
    final path = await FilePicker.getDirectoryPath();
    if (path == null) return;
    final normalized = normalizePickedPath(path);
    updateSettings((s) => s.scanInputDirPath = normalized);
    if (!Directory(normalized).existsSync()) {
      lastNotice = '所选文件夹当前不可访问：$normalized';
      notifyListeners();
    }
  }

  /// 桌面：在文件管理器里打开产物位置（最近一次产物 / 输出文件夹）。
  bool get canOpenOutputLocation => !AndroidPlatform.isSupported;

  Future<void> openOutputLocation() async {
    if (AndroidPlatform.isSupported) return;
    try {
      final target = await outputTarget();
      final dir = target.localDirectory;
      final last = lastSavedPath;
      final hasLast = last != null && File(last).existsSync();
      if (dir != null && !Directory(dir).existsSync()) {
        Directory(dir).createSync(recursive: true);
      }
      if (Platform.isWindows) {
        if (hasLast) {
          await Process.start(
            'explorer.exe',
            ['/select,${last.replaceAll('/', r'\')}'],
            mode: ProcessStartMode.detached,
          );
        } else if (dir != null) {
          await Process.start(
            'explorer.exe',
            [dir],
            mode: ProcessStartMode.detached,
          );
        }
      } else if (Platform.isMacOS) {
        if (hasLast) {
          await Process.start('open', ['-R', last],
              mode: ProcessStartMode.detached);
        } else if (dir != null) {
          await Process.start('open', [dir], mode: ProcessStartMode.detached);
        }
      } else if (dir != null) {
        await Process.start('xdg-open', [dir], mode: ProcessStartMode.detached);
      }
    } catch (e) {
      lastNotice = describeError(e);
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------- 拖入 / 命令行导入

  /// 把路径导入「本地文件」列表：文件直接加，文件夹递归展开（mp4 / m4v / mov）。
  ///
  /// 供 Windows 端「拖入窗口」与「用 MP4Fix 打开文件」（命令行参数）使用。
  Future<int> importPaths(List<String> paths, {String reason = '拖入'}) async {
    if (running) {
      lastNotice = '有任务正在运行，稍后再拖入';
      notifyListeners();
      return 0;
    }
    lastNotice = null;
    final created = <FixJob>[];
    var skipped = 0;

    /// 同一个文件重复拖入（或拖入的文件已经在列表里）→ 不重复加。
    /// 以前只在「添加视频」里判重，拖入没有 —— 同一部片子拖两次就会变成两条
    /// 任务，修复两遍、互相覆盖输出。
    ///
    /// 用 Set 而不是 `jobs.any(...)`：拖入一个几万文件的素材盘时，
    /// 每个文件全表扫一遍是 O(n²)，界面会僵住几十秒。
    final existing = <String>{
      for (final j in jobs)
        if (j.source == JobSource.local && j.localPath != null)
          '${j.localPath}\u0000${j.name}',
    };
    bool alreadyAdded(String path, String name) =>
        existing.contains('$path\u0000$name');

    for (final raw in paths) {
      final path = normalizePickedPath(raw);
      if (path.isEmpty) continue;
      final dir = Directory(path);
      final file = File(path);
      if (dir.existsSync()) {
        try {
          // 走顶层入口：方法里直接 Isolate.run 会连 this 一起送进 isolate
          // （见 engine_tasks.dart 里 listVideosInIsolate 的注释）
          final listing = await listVideosInIsolate(path);
          for (final f in listing.files) {
            final name = f.path.split(Platform.pathSeparator).last;
            if (alreadyAdded(f.path, name)) {
              skipped++;
              continue;
            }
            // 批量导入先不逐条通知（拖入几百个文件时避免刷新风暴），最后统一通知
            final job = _newJob(
              source: JobSource.local,
              name: name,
              displayPath: f.rel,
              size: f.size,
              localPath: f.path,
              modifiedMs: f.modifiedMs,
              relDir: relativeDirOf(f.rel),
              notify: false,
            );
            existing.add('${job.localPath}\u0000${job.name}');
            created.add(job);
          }
        } catch (_) {
          // 单个文件夹失败不影响其它
        }
      } else if (file.existsSync()) {
        final name = path.split(Platform.pathSeparator).last;
        if (!isVideoFileName(name)) continue;
        if (alreadyAdded(path, name)) {
          skipped++;
          continue;
        }
        final job = _newJob(
          source: JobSource.local,
          name: name,
          displayPath: name,
          size: file.lengthSync(),
          localPath: path,
          modifiedMs: _modifiedMs(file),
          notify: false,
        );
        existing.add('${job.localPath}\u0000${job.name}');
        created.add(job);
      }
    }
    if (created.isEmpty) {
      lastNotice = skipped > 0
          ? '这 $skipped 个视频已经在列表里了'
          : '没有找到可处理的视频（支持 mp4 / m4v / mov）';
      notifyListeners();
      return 0;
    }
    lastNotice = skipped > 0
        ? '$reason：已导入 ${created.length} 个视频（跳过 $skipped 个已在列表里的）'
        : '$reason：已导入 ${created.length} 个视频';
    notifyListeners();
    await _inspectLocalJobs(created);
    return created.length;
  }

  static int _modifiedMs(File file) {
    try {
      return file.lastModifiedSync().millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }

  // ---------------------------------------------------------------- 本地文件

  /// 选择本地视频（多选）。
  ///
  /// [fixAfterPick] 为真时：检测完自动进入修复（「添加并修复」按钮，一次点击走完）。
  Future<void> pickLocalFiles({bool fixAfterPick = false}) async {
    if (running) return;
    lastNotice = null;
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['mp4', 'm4v', 'mov'],
    );
    if (files.isEmpty) return;

    final created = <FixJob>[];
    var skipped = 0;
    for (final f in files) {
      var path = f.path;
      String? sourceUri;
      // Android：content:// 输入（非本地路径）不立刻整份复制 —— 先留着 URI，
      // 检测走「只读预取」（同 WebDAV：只取盒头 / moov / moof）；确认要修复时
      // 再复制到缓存。来源不支持随机读时自动退回"先复制再检测"。
      if (path == null &&
          f.uri.scheme == 'content' &&
          AndroidPlatform.isSupported) {
        sourceUri = f.uri.toString();
      }
      if (path == null && sourceUri == null) continue;
      if (path != null) path = normalizePickedPath(path);

      // 同一个文件已经在列表里（重复点「添加视频」）→ 跳过，不要生成重复任务。
      // 否则同一文件会被检测两次、修两次，还可能互相覆盖输出。
      final already = jobs.any(
        (j) =>
            j.source == JobSource.local &&
            j.name == f.name &&
            ((path != null && j.localPath == path) ||
                (sourceUri != null && j.sourceUri == sourceUri)),
      );
      if (already) {
        skipped++;
        continue;
      }

      created.add(_newJob(
        source: JobSource.local,
        name: f.name,
        // 桌面显示完整路径（同名文件在不同文件夹时一眼可分），Android 只显示文件名
        displayPath:
            AndroidPlatform.isSupported ? f.name : (path ?? f.name),
        size: f.lengthSync() ?? -1,
        localPath: path,
        sourceUri: sourceUri,
        modifiedMs: path == null ? 0 : _modifiedMs(File(path)),
      ));
    }
    if (skipped > 0) {
      lastNotice = '已跳过 $skipped 个已在列表里的文件';
      notifyListeners();
    }
    if (created.isEmpty) return;
    await _inspectLocalJobs(created);
    if (fixAfterPick && !_cancelRequested) {
      final fixable = created
          .where(
            (j) => shouldBatchFix(
              j.status,
              includeOptimizable: settings.includeOptimizable,
            ),
          )
          .toList();
      if (fixable.isEmpty) {
        lastNotice = '检测完成：没有需要重排的视频';
        notifyListeners();
      } else {
        await fixJobs(JobSource.local, only: fixable);
      }
    }
  }

  Future<void> _inspectLocalJobs(List<FixJob> targets) async {
    if (targets.isEmpty) return;
    _clearSettingsRescanHint();
    _setRunning(targets.first.source);
    _setBatch(targets.length);
    var completed = 0;
    try {
      // 检测一个文件 99% 的时间在等 IO（打开文件 / 读 moov / SAF 预取），
      // 串行做等于让磁盘和 CPU 互相等；这里最多同时检测 scanParallelism 个。
      await forEachBounded(
        targets,
        scanParallelism,
        (job, _) async {
          currentJobName = job.name;
          activeJobCount++;
          try {
            await _inspectLocalJob(job);
          } catch (e) {
            job.status = JobStatus.error;
            job.message = describeError(e);
          } finally {
            activeJobCount--;
            _tickBatch(++completed);
          }
        },
        isCancelled: () => _cancelRequested,
      );
    } finally {
      _setRunning(null);
      batchDone = 0;
      batchTotal = 0;
      currentJobName = null;
      activeJobCount = 0;
      // B1：检测也是一轮完整操作，切页 / 重建后仍应能看到结果。
      _recordRunResult(
        targets.first.source,
        targets,
        text: _scanSummary(targets),
      );
      notifyListeners();
    }
  }

  /// 检测单个本地任务（含「已修复」复用判定）。
  Future<void> _inspectLocalJob(FixJob job) async {
    // ★ 先查修复记录：产物还在就直接标「已修复」，跳过检测。
    //   桌面目录能同步确认产物存在，所以这里可以前置判定。
    if (await _tryReuse(job)) {
      _notifyThrottled();
      return;
    }
    final path = job.localPath;
    if (path == null) {
      // Android content:// 来源：优先只读预取；不可用时退回复制到缓存
      if (job.sourceUri != null && AndroidPlatform.isSupported) {
        job.status = JobStatus.inspecting;
        job.message = '读取文件头与 moov…';
        job.progress = 0;
        _notifyThrottled();
        try {
          await _inspectSafJob(job);
        } catch (e) {
          job.status = JobStatus.error;
          job.message = describeError(e);
        }
        notifyListeners();
        return;
      }
      job.status = JobStatus.error;
      job.message = '缺少本地文件';
      notifyListeners();
      return;
    }
    job.status = JobStatus.inspecting;
    job.message = '读取文件头与 moov…';
    job.progress = 0;
    _notifyThrottled();
    try {
      final report = await inspectFileInIsolate(
        path,
        thresholdBytes: settings.thresholdBytes,
        thresholdSeconds: settings.thresholdSeconds,
      );
      _applyReport(job, report);
    } catch (e) {
      job.status = JobStatus.error;
      job.message = describeError(e);
    }
    notifyListeners();
  }

  /// 检测一个只有 SAF `content://` URI 的任务。
  ///
  /// 优先「只读预取」（平台侧用文件描述符随机读 盒头/moov/moof，不整份复制，
  /// 与 WebDAV 扫描同一思路）；来源不支持随机读（管道类 provider）时，
  /// 自动退回"复制到缓存再检测"。
  Future<void> _inspectSafJob(FixJob job) async {
    final uri = job.sourceUri!;
    try {
      final pre = await AndroidPlatform.prefetchForInspect(uri);
      final report = await inspectPrefetchedInIsolate(
        pre.size,
        pre.ranges,
        thresholdBytes: settings.thresholdBytes,
        thresholdSeconds: settings.thresholdSeconds,
      );
      _applyReport(job, report);
    } on SafNotSeekableException {
      job.message = '复制到缓存…';
      notifyListeners();
      final local = await AndroidPlatform.copyToCache(uri: uri, name: job.name);
      job.localPath = local;
      final report = await inspectFileInIsolate(
        local,
        thresholdBytes: settings.thresholdBytes,
        thresholdSeconds: settings.thresholdSeconds,
      );
      _applyReport(job, report);
    }
  }

  /// 重新处理一条任务（清掉它的修复记录，重新检测 + 修复）。
  Future<void> redoJob(FixJob job) async {
    if (running || job.busy) return;
    if (ledger.remove(_jobLedgerKey(job))) _scheduleLedgerSave();
    job.status = JobStatus.pending;
    job.message = '重新检测…';
    job.outputPath = null;
    job.progress = 0;
    notifyListeners();

    // 「重做」也是一次正规批次：大文件检测同样要几十秒到几分钟。
    // 以前这里不设运行态 —— 界面看着像空闲，用户可以再点一次扫描 / 修复，
    // 两条流程同时改同一条任务的状态；顶部没有进度条，「停止」也点不了。
    _setRunning(job.source);
    try {
      if (job.source == JobSource.webdav) {
        await _reInspectWebDav(job);
      } else {
        // Android SAF：复用跳过了"复制到缓存"，重做时补上
        if (job.localPath == null &&
            job.sourceUri != null &&
            AndroidPlatform.isSupported) {
          job.message = '复制到缓存…';
          notifyListeners();
          job.localPath = await AndroidPlatform.copyToCache(
            uri: job.sourceUri!,
            name: job.name,
          );
        }
        await _inspectLocalJob(job);
      }
    } catch (e) {
      // 复制 / 检测抛错：给这条任务一个明确结果，别让它停在「检测中」
      job.status = JobStatus.error;
      job.message = describeError(e);
    } finally {
      _setRunning(null);
      notifyListeners();
    }

    // 检测期间用户点了「停止」→ 不要接着修复
    if (job.status.fixable && !_cancelRequested) {
      if (job.source == JobSource.webdav) {
        await fixWebDavJobs(only: [job], force: true);
      } else {
        await fixJobs(job.source, only: [job], force: true);
      }
    }
  }

  /// 重新检测一条 WebDAV 任务（「重做」用）。
  Future<void> _reInspectWebDav(FixJob job) async {
    final item = _webDavItems[job.id];
    if (item == null) {
      job.status = JobStatus.error;
      job.message = '扫描信息已清空，请重新扫描';
      notifyListeners();
      return;
    }
    final client = _webDavClient();
    job.status = JobStatus.inspecting;
    job.message = '重新读取 moov…';
    notifyListeners();
    try {
      await _ensureLocalNetworkPermission();
      final cache = await _cache();
      final scanner = WebDavScanner(
        client,
        threshold: settings.thresholdBytes,
        thresholdSeconds: settings.thresholdSeconds,
      );
      final fresh = await scanner.inspectSingle(
        item,
        tempDir: cache,
        isCancelled: () => _cancelRequested,
      );
      _webDavItems[job.id] = fresh;
      if (fresh.report != null) {
        _applyReport(job, fresh.report!);
      } else {
        job.status = JobStatus.error;
        job.message = fresh.error ?? '检测失败';
      }
    } catch (e) {
      job.status = JobStatus.error;
      job.message = describeError(e);
    } finally {
      client.close();
      notifyListeners();
    }
  }

  void _applyReport(FixJob job, InspectReport report) {
    job.report = report;
    // detail 来自引擎，正常情况是短句；仍然过一遍 clamp，防止异常输入
    // 把整段诊断文本灌进任务行（列表只有一两行，长文本只会被截断成乱码）。
    job.message = clampUiText(report.detail);
    job.status = switch (report.health) {
      Mp4Health.ok => JobStatus.ok,
      Mp4Health.needsReinterleave => JobStatus.needsFix,
      Mp4Health.optimizable => JobStatus.optimizable,
      Mp4Health.corrupt => JobStatus.corrupt,
      Mp4Health.unsupported => JobStatus.unsupported,
    };
  }

  // ---------------------------------------------------------------- 文件夹

  /// 扫描输入目录（可选修复）。Android 走 SAF 递归 + 缓存复制；桌面直接读目录。
  Future<void> scanFolder({bool fixAfterScan = false}) async {
    if (running) return;
    lastNotice = null;
    _clearSettingsRescanHint();
    // 先校验输入，再清空：没选文件夹就点「扫描」时，不能把上一轮的结果清掉
    // （以前是先 clearJobs 再抛「请先选择输入文件夹」，用户只是点错一下，
    // 几百条检测结果就没了）。
    final hasInput = AndroidPlatform.isSupported
        ? (settings.scanInputTreeUri?.isNotEmpty ?? false)
        : (settings.scanInputDirPath?.isNotEmpty ?? false);
    if (!hasInput) {
      throw StateError('请先选择输入文件夹');
    }
    // ★ 重新扫描前先清掉上一轮的文件夹任务。
    //   以前不清：同一个文件夹点两次「仅扫描」，列表会变成两倍（重复条目），
    //   「扫描并修复」再点一次更糟 —— 同一文件被排进两批、修两遍。
    //   _cleared 会保留快照，用户仍可用「撤销」找回（与「清空」一致）。
    if (jobsOf(JobSource.folder).isNotEmpty) clearJobs(JobSource.folder);
    final targets = <FixJob>[];
    try {
      await _scanFolderInner(targets);
    } finally {
      // 无论成功 / 抛错 / 取消，都必须复位运行状态
      if (_runningSource == JobSource.folder) _setRunning(null);
    }
    if (fixAfterScan && !_cancelRequested) {
      final fixable = targets
          .where(
            (j) => shouldBatchFix(
              j.status,
              includeOptimizable: settings.includeOptimizable,
            ),
          )
          .length;
      if (fixable == 0) {
        final optimizable =
            targets.where((j) => j.status == JobStatus.optimizable).length;
        lastNotice = optimizable > 0
            ? '扫描完成：没有需重排的视频（有 $optimizable 个「可优化」，'
                '可在设置里勾选「同时处理可优化」一并处理）'
            : '扫描完成：没有需要处理的视频';
        notifyListeners();
      } else {
        await fixJobs(JobSource.folder, only: targets);
      }
    } else {
      // 仅扫描 / 扫描中途停止：同样给一句结果汇总，别让用户自己数列表
      final summary = _scanSummary(targets);
      if (summary.isNotEmpty) lastNotice = summary;
      notifyListeners();
    }
    // B1：本轮扫描 / 扫描并修复的最终结果（含失败原因与时间）跨页保留。
    _recordRunResult(JobSource.folder, targets, text: lastNotice);
    notifyListeners();
  }

  /// 「这次扫描到底扫出了什么」的一句话汇总。
  String _scanSummary(List<FixJob> targets) {
    if (targets.isEmpty) return '';
    var needsFix = 0, optimizable = 0, ok = 0, bad = 0, reused = 0;
    for (final j in targets) {
      switch (j.status) {
        case JobStatus.needsFix:
          needsFix++;
        case JobStatus.optimizable:
          optimizable++;
        case JobStatus.ok:
          ok++;
        case JobStatus.reused:
          reused++;
        case JobStatus.corrupt:
        case JobStatus.unsupported:
        case JobStatus.error:
        case JobStatus.failed:
          bad++;
        default:
          break;
      }
    }
    final parts = <String>[
      if (needsFix > 0) '需重排 $needsFix 个',
      if (optimizable > 0) '可优化 $optimizable 个',
      if (bad > 0) '读取失败 $bad 个',
      if (ok > 0) '正常 $ok 个',
      if (reused > 0) '已修复过 $reused 个',
    ];
    final head = _cancelRequested ? '已停止：' : '扫描完成：';
    final tail = parts.isEmpty ? '没有可处理的视频' : parts.join(' · ');
    return '$head${targets.length} 个视频，$tail';
  }

  /// scanFolder 的实际工作（外层负责运行状态复位）。
  Future<void> _scanFolderInner(List<FixJob> targets) async {
    if (AndroidPlatform.isSupported) {
      final tree = settings.scanInputTreeUri;
      if (tree == null || tree.isEmpty) {
        throw StateError('请先选择输入文件夹');
      }
      _setRunning(JobSource.folder);
      final listing = await _listTreeVideos(tree);
      final entries = listing.files;
      _setBatch(entries.length);
      if (listing.truncated && entries.length >= _maxScanFiles) {
        lastNotice = '文件夹太大了：只处理了前 ${entries.length} 个视频'
            '（上限 $_maxScanFiles 个视频 / $_maxScanDirs 个目录）。'
            '剩下的请分几个子文件夹再扫一次。';
      }
      var completed = 0;
      // 每个文件的检测都要经过平台通道（开 FD + 跳读盒头/moov）+ 后台 Isolate 解析，
      // 串行时这两段互相等；并行后实际耗时通常能压到 1/2~1/3。
      await forEachBounded(
        entries,
        scanParallelism,
        (e, _) async {
          final job = _newJob(
            source: JobSource.folder,
            name: e.name,
            displayPath: e.path,
            size: e.size,
            sourceUri: e.uri,
            modifiedMs: e.modifiedMs,
            relDir: relativeDirOf(e.path),
          );
          targets.add(job);
          currentJobName = e.name;
          activeJobCount++;
          try {
            // 已修复过（产物还在）→ 跳过检测 + 复制
            if (await _tryReuse(job)) return;
            job.status = JobStatus.inspecting;
            job.message = '读取文件头与 moov…';
            _notifyThrottled();
            try {
              // 只读预取（不整份复制）；不可用时 _inspectSafJob 内部退回复制
              await _inspectSafJob(job);
            } catch (err) {
              job.status = JobStatus.error;
              job.message = describeError(err);
            }
            _notifyThrottled();
          } catch (err) {
            // 复用查询 / 状态更新等意外错误：给这一条一个明确结果，
            // 不能让它永远停在「待检测」。
            job.status = JobStatus.error;
            job.message = describeError(err);
          } finally {
            activeJobCount--;
            _tickBatch(++completed);
          }
        },
        isCancelled: () => _cancelRequested,
      );
    } else {
      final dirPath = settings.scanInputDirPath;
      if (dirPath == null || dirPath.isEmpty) {
        throw StateError('请先选择输入文件夹');
      }
      _setRunning(JobSource.folder);
      // 目录列举放到后台 Isolate：网络盘 / 大目录下 listSync 会把界面卡死；
      // 且逐个目录容忍失败（Windows 的 System Volume Information / junction 会拒绝访问）。
      // 走顶层入口，理由同 listVideosInIsolate 的注释。
      final listing = await listVideosInIsolate(dirPath);
      _setBatch(listing.files.length);
      if (listing.skipped > 0) {
        lastNotice = '已跳过 ${listing.skipped} 个无法读取的文件夹（权限 / 系统目录）';
        notifyListeners();
      }
      var completed = 0;
      await forEachBounded(
        listing.files,
        scanParallelism,
        (f, _) async {
          final job = _newJob(
            source: JobSource.folder,
            name: f.path.split(Platform.pathSeparator).last,
            displayPath: f.rel,
            size: f.size,
            localPath: f.path,
            modifiedMs: f.modifiedMs,
            relDir: relativeDirOf(f.rel),
          );
          targets.add(job);
          currentJobName = f.path.split(Platform.pathSeparator).last;
          activeJobCount++;
          try {
            // ★ 先查修复记录：命中且产物还在 → 直接标「已修复」，**跳过检测**。
            //   之前这段放在检测之后，等于「复用」只省了修复、没省检测 ——
            //   已修复过的大目录重新扫描，仍然要把每个文件的 moov 全部解析一遍。
            //   桌面目录可以用 existsSync 同步确认，所以能在检测前判定。
            if (await _tryReuse(job)) return;
            job.status = JobStatus.inspecting;
            _notifyThrottled();
            try {
              final report = await inspectFileInIsolate(
                f.path,
                thresholdBytes: settings.thresholdBytes,
                thresholdSeconds: settings.thresholdSeconds,
              );
              _applyReport(job, report);
            } catch (err) {
              job.status = JobStatus.error;
              job.message = describeError(err);
            }
          } catch (err) {
            job.status = JobStatus.error;
            job.message = describeError(err);
          } finally {
            activeJobCount--;
            _tickBatch(++completed);
          }
        },
        isCancelled: () => _cancelRequested,
      );
    }
  }

  /// 单次 SAF 扫描的上限：目录数 / 视频数。
  ///
  /// 撞到上限时结果不完整，界面会明确提示（别让用户以为「整个文件夹就这么多」）。
  static const int _maxScanDirs = 20000;
  static const int _maxScanFiles = 200000;

  /// SAF 树递归列举视频（返回 uri / 展示路径 / 名称 / 大小 / 修改时间）。
  ///
  /// [truncated] 为真表示撞到了目录数 / 文件数上限，结果**不是完整的** ——
  /// 以前这里直接 break 而不吭声，用户看到的只是「扫描完成：没有需要处理的视频」，
  /// 完全不知道为什么少了一半文件。
  Future<
      ({
        List<
            ({
              String uri,
              String path,
              String name,
              int size,
              int modifiedMs,
            })> files,
        bool truncated,
      })> _listTreeVideos(String treeUri) async {
    final saf = SafUtil();
    var truncated = false;
    final out =
        <({String uri, String path, String name, int size, int modifiedMs})>[];
    final stack = <({String uri, String rel})>[(uri: treeUri, rel: '')];
    final visited = <String>{};
    const skip = {
      '@eadir',
      '#recycle',
      '.trash',
      'system volume information',
      r'$recycle.bin',
      'android',
    };

    while (stack.isNotEmpty && !_cancelRequested) {
      final current = stack.removeLast();
      if (!visited.add(current.uri)) continue;
      if (visited.length > _maxScanDirs || out.length > _maxScanFiles) {
        truncated = true;
        break;
      }
      List<SafDocumentFile> children;
      try {
        children = await saf.list(current.uri);
      } catch (_) {
        continue;
      }
      for (final child in children) {
        if (_cancelRequested) break;
        final name = child.name;
        if (name.isEmpty) continue;
        final rel = current.rel.isEmpty ? name : '${current.rel}/$name';
        if (child.isDir) {
          if (skip.contains(name.toLowerCase())) continue;
          stack.add((uri: child.uri, rel: rel));
        } else if (isVideoFileName(name)) {
          out.add((
            uri: child.uri,
            path: rel,
            name: name,
            size: child.length,
            modifiedMs: child.lastModified,
          ));
        }
      }
    }
    return (files: out, truncated: truncated || _cancelRequested);
  }

  // ---------------------------------------------------------------- WebDAV

  WebDavClient _webDavClient() {
    final cfg = settings.webdav;
    if (cfg.host.trim().isEmpty) throw StateError('请先填写主机地址');
    return WebDavClient(
      cfg.url,
      username: cfg.user.trim(),
      password: webDavPassword,
      allowInsecureTls: cfg.insecure,
    );
  }

  /// 当前 WebDAV 密码：仅在勾选「记住密码」时写进本机设置文件。
  String webDavPassword = '';

  /// 更新密码输入（勾了「记住密码」就同步落盘，避免连一次都要重输）。
  void updateWebDavPassword(String value) {
    webDavPassword = value;
    if (settings.rememberWebDavPassword) {
      settings.webDavPassword = value;
      _scheduleSettingsSave();
    }
  }

  /// 切换「记住密码」。
  void setRememberWebDavPassword(bool value) {
    settings.rememberWebDavPassword = value;
    settings.webDavPassword = value ? webDavPassword : '';
    unawaited(SettingsStore.save(settings));
    notifyListeners();
  }

  /// 测试连接（返回根目录条目统计）。
  Future<String> testWebDavConnection() async {
    final client = _webDavClient();
    try {
      await _ensureLocalNetworkPermission();
      final entries = await client.list(client.root);
      final dirs = entries.where((e) => e.isDirectory).length;
      final files = entries.length - dirs;
      return '连接成功：${client.root}（根目录 $dirs 个目录 · $files 个文件）';
    } finally {
      client.close();
    }
  }

  /// 确保 Android 17 的「本地网络」权限（访问局域网必需）。
  Future<void> _ensureLocalNetworkPermission() async {
    if (!AndroidPlatform.isSupported) return;
    try {
      final status = await Permission.accessLocalNetwork.status;
      if (!status.isGranted) {
        await Permission.accessLocalNetwork.request();
      }
    } catch (_) {
      // 老系统没有该权限（permission_handler 会返回 granted/不支持的组合）
    }
  }

  /// WebDAV 整批修复使用的模式（上传副本 / 保存到本地），供「重试」沿用。
  ///
  /// 这是**唯一状态源**：页面上的分段按钮通过 [setWebDavUploadCopies] 改它，
  /// 所有「修复全部 / 全部处理 / 扫描并修复」都读它。以前页面自己存了一份
  /// `_uploadCopies`，而底部按钮调的是 `fixWebDavJobs()`（不带参数）——
  /// 选了「保存到本地」仍然按上一次扫描的默认值上传副本。
  bool webDavUploadCopies = true;

  /// 切换 WebDAV 输出模式（页面按钮用；会通知界面刷新）。
  void setWebDavUploadCopies(bool value) {
    if (webDavUploadCopies == value) return;
    webDavUploadCopies = value;
    notifyListeners();
  }

  /// 扫描 WebDAV 目录（可选修复）。
  ///
  /// [uploadCopies] 为空时沿用当前模式 ——「仅扫描」不能把用户刚选的
  /// 「保存到本地」重置回「上传副本」。
  ///
  /// 返回本批任务的真实计数（成功 / 跳过 / 失败 / 取消），页面据此显示状态：
  /// 以前只要 `await` 没抛异常就显示「处理完成」，用户中途「停止」或整批失败
  /// 也会看到绿色对勾。
  Future<WebDavScanResult> scanWebDav({
    bool fixAfterScan = false,
    bool? uploadCopies,
  }) async {
    if (running) {
      return (
        scanned: 0,
        ok: 0,
        skipped: 0,
        failed: 0,
        cancelled: 0,
        notice: '有任务正在运行，稍后再扫描',
      );
    }
    if (uploadCopies != null) webDavUploadCopies = uploadCopies;
    _clearSettingsRescanHint();
    // ★ 重新扫描前清掉上一轮的 WebDAV 任务。
    //   v2.7.0 修过「文件夹重复扫描把列表翻倍」，但**同样的问题在 WebDAV 这侧
    //   一直没修**：同一个目录点两次「仅扫描」，条目变两倍，「扫描并修复」会把
    //   同一批文件各修两遍。`_cleared` 会保留快照，仍可用「撤销」找回。
    // 先建客户端：主机为空会在这里抛错，此时**还没清空**上一轮结果，
    // 用户点错一次不会丢掉列表。
    final client = _webDavClient();
    if (jobsOf(JobSource.webdav).isNotEmpty) clearJobs(JobSource.webdav);
    _setRunning(JobSource.webdav);
    // B5：扫描过程的实时计数（目录 / 文件 / 失败），完成后再补「跳过系统目录」。
    scanDirs = 0;
    scanFiles = 0;
    scanFailed = 0;
    scanSkippedDirs = 0;
    String? truncation;
    var dirErrors = 0;
    String? firstDirError;
    try {
      final cache = await _cache();
      await _ensureLocalNetworkPermission();
      final scanner = WebDavScanner(
        client,
        threshold: settings.thresholdBytes,
        thresholdSeconds: settings.thresholdSeconds,
        fileConcurrency: scanParallelism,
        // 目录列举比文件检测更轻：上限 3 路（低内存设备跟着降到 2）
        dirConcurrency: scanParallelism < 3 ? scanParallelism : 3,
      );
      webDavScanRunning = true;
      await scanner.scan(
        client.root,
        tempDir: cache,
        // B5：以前这个回调 UI 完全没用 —— 几万个目录的扫描只有一句「扫描中…」。
        // 这里只累加计数，真正的界面刷新走 10 次/秒的节流。
        onDirectory: (path, filesHere) {
          scanDirs++;
          _notifyThrottled();
        },
        onFile: (item) {
          // 目录列举失败不是视频：只进提示条，不要伪装成一条「读取失败」的任务
          if (item.isDirectoryError) {
            dirErrors++;
            scanFailed++;
            firstDirError ??= item.error;
            _notifyThrottled();
            return;
          }
          final job = _newJob(
            source: JobSource.webdav,
            name: item.name,
            displayPath: item.path,
            size: item.size,
            webDavUrl: item.url,
            // 「保存到本地」要保留远端子目录：否则不同目录下的同名文件
            // 会全部落到输出根目录，后一个覆盖前一个（并行时更隐蔽）。
            relDir: relativeDirOf(item.path),
          );
          if (item.report != null) {
            _applyReport(job, item.report!);
            // 上次已修过（记录在案）→ 标记复用，不再重复下载重排。
            // 远端副本记录还需要一次网络校验，放到扫描结束后异步补（回调是同步的）。
            _tryReuseSync(job, webDavUpload: webDavUploadCopies);
          } else {
            job.status = JobStatus.error;
            job.message = item.error ?? '检测失败';
            scanFailed++;
          }
          scanFiles++;
          _webDavItems[job.id] = item;
          currentJobName = item.name;
          // 扫描时文件是一个一个回报的：并行后完成顺序不定，重建节流到 10 次/秒
          _notifyThrottled();
        },
        isCancelled: () => _cancelRequested,
      );
      truncation = scanner.truncationNotice;
      scanSkippedDirs = scanner.skippedDirs;
    } finally {
      webDavScanRunning = false;
      client.close();
      _setRunning(null);
    }

    // 远端副本记录的异步存在性校验（scan 回调里发不了请求）。
    if (!_cancelRequested) await _verifyRemoteReuse();

    final noticeParts = <String>[
      ?truncation,
      if (dirErrors > 0)
        '$dirErrors 个目录读取失败${firstDirError == null ? '' : '（首个：$firstDirError）'}',
      if (scanSkippedDirs > 0) '跳过 $scanSkippedDirs 个系统目录',
    ];

    if (fixAfterScan && !_cancelRequested) {
      await fixWebDavJobs();
    } else {
      final summary = _scanSummary(jobsOf(JobSource.webdav));
      final parts = <String>[
        ...noticeParts,
        if (summary.isNotEmpty) summary,
      ];
      if (parts.isNotEmpty) lastNotice = parts.join('；');
      notifyListeners();
    }

    final jobs = jobsOf(JobSource.webdav);
    final t = _tally(jobs);
    // B1：WebDAV 页自己的 `_status` 只在当前页有效；这份结果切页后仍在。
    _recordRunResult(
      JobSource.webdav,
      jobs,
      text: lastNotice ?? _scanSummary(jobs),
    );
    return (
      scanned: jobs.length,
      ok: t.ok,
      skipped: t.skipped,
      failed: t.failed,
      cancelled: t.cancelled,
      notice: noticeParts.isEmpty ? null : noticeParts.join('；'),
    );
  }

  /// 扫描结束后补做「远端副本记录」的存在性校验。
  ///
  /// 扫描回调（[WebDavScanner.scan] 的 `onFile`）是同步的，发不了 PROPFIND；
  /// 这里只对「当前是上传副本模式、且命中远端副本记录」的文件各做一次 stat
  /// （并发受 [scanParallelism] 限制）。产物被删除 / 改名 / 清理后记录自动失效，
  /// 文件回到「待修复」，而不是被标成「已修复」跳过。
  Future<void> _verifyRemoteReuse() async {
    if (!settings.reuseRepairs || !webDavUploadCopies) return;
    final pending = jobsOf(JobSource.webdav)
        .where(
          (j) =>
              j.status != JobStatus.reused &&
              _recordFor(j, webDavUpload: true) != null,
        )
        .toList(growable: false);
    if (pending.isEmpty) return;
    final client = _webDavClient();
    try {
      await forEachBounded(
        pending,
        scanParallelism,
        (job, _) async {
          if (_cancelRequested) return;
          await _tryReuse(job, webDavUpload: true, client: client);
        },
        isCancelled: () => _cancelRequested,
      );
    } finally {
      client.close();
      await flushLedger();
      notifyListeners();
    }
  }

  Future<void> fixWebDavJobs({
    bool? uploadCopies,
    List<FixJob>? only,
    bool processAll = false,
    bool force = false,
  }) async {
    if (running) return;
    uploadCopies ??= webDavUploadCopies;
    webDavUploadCopies = uploadCopies;
    final client = _webDavClient();
    _setRunning(JobSource.webdav);
    // 声明在 try 之外：finally 里的结果汇总要用到这批任务
    List<FixJob> targets = const [];
    try {
      final cache = await _cache();
      final fixer = WebDavFixer(client, cacheDir: cache, repair: _webDavRepair);
      await _ensureLocalNetworkPermission();
      final base = only ??
          jobs.where((j) => j.source == JobSource.webdav).toList();
      targets = force
          ? base
          : base
              .where(
                (j) => shouldBatchFix(
                  j.status,
                  includeOptimizable: settings.includeOptimizable,
                  processAll: processAll,
                ),
              )
              .toList();
      _setBatch(targets.length);
      final output = uploadCopies ? null : await outputTarget();
      final parallel = repairParallelism;
      // 与本地修复共用同一套「缓存预算」：WebDAV 下载 + 修复产物也是两份。
      final gate = WeightedSemaphore(parallel * 2);
      // 「保存到本地」同样要防止同批产物重名（命名规则清洗后可能撞名）。
      final names = output == null
          ? OutputNameAllocator()
          : OutputNameAllocator(reserved: _reservedOutputNames(output));
      var completed = 0;
      // 一个文件分「下载 → 修复 → 上传」三段，每段都在等网络 / 磁盘。
      // 同时跑几个文件，天然形成流水线：A 在上传时，B 已经在下一条下载。
      await forEachBounded(
        targets,
        parallel,
        (job, _) async {
          if (_cancelRequested) return;
          final localOutName = uploadCopies!
              ? null
              : names.allocate(
                  job.relDir,
                  sanitizeOutputFileName(settings.applyOutputName(job.name)),
                  sourceKey: _jobLedgerKey(job),
                );
          try {
            await gate.run(_repairWeight(job.size, parallel), () async {
              if (_cancelRequested) return;
              currentJobName = job.name;
              activeJobCount++;
              try {
                await _fixWebDavJob(
                  job,
                  uploadCopies: uploadCopies!,
                  fixer: fixer,
                  cache: cache,
                  output: output,
                  localOutName: localOutName,
                );
              } finally {
                activeJobCount--;
              }
            });
          } catch (e) {
            job.status = JobStatus.failed;
            job.progress = 0;
            job.message = describeError(e);
          } finally {
            _tickBatch(++completed);
          }
        },
        isCancelled: () => _cancelRequested,
      );
    } finally {
      client.close();
      _setRunning(null);
      batchDone = 0;
      batchTotal = 0;
      currentJobName = null;
      activeJobCount = 0;
      final summary = _summaryLine(targets);
      if (summary.isNotEmpty) lastNotice = summary;
      // B1：「修复全部 / 全部处理」不经过 scanWebDav，也要留下最近结果。
      _recordRunResult(JobSource.webdav, targets, text: summary);
      notifyListeners();
      await flushLedger();
    }
  }

  /// 修复单个 WebDAV 任务（上传副本 / 保存到本地）。
  Future<void> _fixWebDavJob(
    FixJob job, {
    required bool uploadCopies,
    required WebDavFixer fixer,
    required Directory cache,
    required OutputTarget? output,
    String? localOutName,
  }) async {
    final item = _webDavItems[job.id];
    if (item == null) {
      job.status = JobStatus.failed;
      job.message = '扫描信息已清空，请重新扫描';
      notifyListeners();
      return;
    }
    job.status = JobStatus.fixing;
    job.progress = 0;
    job.message = uploadCopies ? '准备上传副本…' : '准备保存到本地…';
    notifyListeners();

    if (uploadCopies) {
      final copyName = _webDavCopyName(job);
      final result = await fixer.fix(
        item,
        copyName: copyName,
        onPhase: (phase, progress) {
          job.message = '$phase ${(progress * 100).round()}%';
          job.progress = progress;
          _notifyThrottled();
        },
        isCancelled: () => _cancelRequested,
      );
      _applyFixResult(job, result, uploaded: true);
      if (result.ok && result.remoteName != null) {
        _recordRepair(
          job: job,
          outName: result.remoteName!,
          kind: 'remote',
          // 完整远端 URL：下次扫描复用前要 stat 它确认副本还在。
          ref: result.remoteUrl ?? '',
          mode: 'WebDAV 上传副本',
        );
      }
    } else {
      final tmp = File('${cache.path}/${job.id}-fixed.mp4');
      try {
        final result = await fixer.fixToFile(
          item,
          tmp,
          onPhase: (phase, progress) {
            job.message = '$phase ${(progress * 100).round()}%';
            job.progress = progress;
            _notifyThrottled();
          },
          isCancelled: () => _cancelRequested,
        );
        if (result.cancelled) {
          job.status = JobStatus.cancelled;
          job.message = '已取消';
        } else if (!result.ok) {
          job.status = JobStatus.failed;
          job.message = '失败：${result.message}';
        } else if (output == null) {
          job.status = JobStatus.failed;
          job.message = '保存失败：没有可用的输出位置';
        } else {
          final outName = localOutName ??
              sanitizeOutputFileName(settings.applyOutputName(job.name));
          // 与本地修复同一条底线：产物必须完整可解析才能落位。
          // 「保存到本地」同样会覆盖同名的旧产物，写坏了就无法恢复。
          // 轨道数对比用扫描阶段解析到的输入轨道数（输出少了轨道 = 丢样本）。
          final check = await validateRepairOutputInIsolate(
            tmp,
            expectedBytes: result.bytesWritten,
            expectedTrackCount: _webDavItems[job.id]?.report?.trackCount ?? 0,
          );
          if (!check.ok) {
            job.status = JobStatus.failed;
            job.message = '已中止保存：${check.error}（服务器原文件未改动）';
            job.progress = 0;
            return;
          }
          // A1：复用这次校验解析出的产物报告，与扫描阶段的输入报告对比。
          _attachComparison(job, check.report);
          try {
            final saved = await output.save(
              tmp,
              outName,
              subDir: job.relDir,
            );
            job.outputPath = saved;
            job.status = JobStatus.saved;
            job.message = '已保存：$saved';
            if (output.ledgerKind == 'dir') lastSavedPath = saved;
            _recordRepair(
              job: job,
              outName: _relativeOut(job.relDir, outName),
              kind: output.ledgerKind,
              ref: output.ledgerRef,
              mode: 'WebDAV 保存到本地',
            );
          } catch (e) {
            final cancelled = e is SafWriteCancelledException;
            job.status = cancelled ? JobStatus.cancelled : JobStatus.failed;
            job.message = cancelled
                ? '已取消（原文件未改动）'
                : '保存失败：${describeError(e)}';
          }
        }
      } finally {
        if (tmp.existsSync()) _quietDeleteFile(tmp);
      }
    }
    job.progress = 0;
  }

  void _applyFixResult(FixJob job, FixResult result, {required bool uploaded}) {
    if (result.cancelled) {
      job.status = JobStatus.cancelled;
      job.message = '已取消';
    } else if (result.ok) {
      job.status = uploaded ? JobStatus.uploaded : JobStatus.saved;
      job.outputPath = result.remoteName ?? job.outputPath;
      // A1：直接复用上传前那次产物校验的报告，不再额外解析一遍。
      _attachComparison(job, result.outputReport);
      job.message = uploaded
          ? '已上传副本：${result.remoteName}（原文件未改动）'
          : job.message;
    } else {
      job.status = JobStatus.failed;
      job.message = '失败：${result.message}';
    }
  }

  /// 把「产物解析报告」与检测阶段的报告合成对比卡（A1）。
  ///
  /// 输入报告来自扫描 / 检测阶段（`job.report`）；拿不到输入报告（例如
  /// 强制修复一条没有检测结果的任务）时不做对比，绝不为此多解析一次原文件。
  void _attachComparison(FixJob job, InspectReport? outputReport) {
    final before = job.report;
    if (before == null || outputReport == null) return;
    job.comparison = FixComparison.of(before, outputReport);
  }

  // ---------------------------------------------------------------- 批量修复

  /// 修复某来源下的任务。
  ///
  /// - 默认只处理"该处理"的（需重排；勾了「同时处理可优化」时再加可优化）；
  /// - [processAll] 为真时连判定为"正常"的也一起重排（"全部处理"）；
  /// - [only] 给定时也走同一套筛选（除非 [force]，用于单条手动操作 / 重做）；
  /// - 已标记「已修复（复用）」的任务会跳过（单条「重做」才会重新处理）。
  Future<void> fixJobs(
    JobSource source, {
    List<FixJob>? only,
    bool processAll = false,
    bool force = false,
  }) async {
    if (running) return;
    final base = only ?? jobs.where((j) => j.source == source).toList();
    final targets = force
        ? base
        : base
            .where(
              (j) => shouldBatchFix(
                j.status,
                includeOptimizable: settings.includeOptimizable,
                processAll: processAll,
              ),
            )
            .toList();
    if (targets.isEmpty) return;
    _setRunning(source);
    _setBatch(targets.length);
    // 注意：`outputTarget()` / `_cache()` 都可能抛（没有下载目录、path_provider
    // 失败…）。它们必须待在 try 里 —— 否则 `_setRunning(null)` 不会执行，
    // `running` 永久为真，界面上所有按钮（添加 / 扫描 / 修复 / 设置）从此全是
    // disabled，只能杀进程。
    try {
      // 文件夹任务未指定输出时就地覆盖输入（其余来源用常规输出目标）
      final output = source == JobSource.folder
          ? await folderOutputTarget()
          : await outputTarget();
      final cache = await _cache();
      final parallel = repairParallelism;
      // 缓存预算：每个文件最多同时占「输入副本 + 修复产物」两份，
      // 按 1GB 折算；大文件自动少开，避免 3 个 4GB 文件同时产生 24GB 临时数据。
      final gate = WeightedSemaphore(parallel * 2);
      // 同一批里不同源文件可能被命名规则清洗成同一个目标名；
      // 在开始等缓存闸门前先按顺序分配唯一名字，避免落位时互相覆盖。
      // 修复记录里已有的归属也要避开（单独重做时不能覆盖同批其他文件）。
      final names = OutputNameAllocator(
        reserved: _reservedOutputNames(output),
      );
      var completed = 0;
      // 修复是「读原片 + 写产物 + 落位」的长任务，串行时磁盘几乎一直半空转。
      // 并行度默认比扫描保守（见 repairParallelism）：每个文件都占一份缓存。
      await forEachBounded(
        targets,
        parallel,
        (job, _) async {
          if (_cancelRequested) return;
          final outName = names.allocate(
            job.relDir,
            _outputName(job),
            sourceKey: _jobLedgerKey(job),
          );
          try {
            await gate.run(_repairWeight(job.size, parallel), () async {
              if (_cancelRequested) return;
              currentJobName = job.name;
              activeJobCount++;
              try {
                await _fixLocalJob(
                  job,
                  outName: outName,
                  source: source,
                  output: output,
                  cache: cache,
                );
              } finally {
                activeJobCount--;
              }
            });
          } catch (e) {
            // _fixLocalJob 内部已兜底；这里再拦一层，避免未知异常把任务
            // 永久留在「修复中」状态（列表看着像卡住）。
            job.status = JobStatus.failed;
            job.progress = 0;
            job.message = describeError(e);
          } finally {
            _tickBatch(++completed);
          }
        },
        isCancelled: () => _cancelRequested,
      );
    } finally {
      _setRunning(null);
      batchDone = 0;
      batchTotal = 0;
      currentJobName = null;
      activeJobCount = 0;
      // 修完的导入副本（整份视频）可以删了（重做会按 sourceUri 重新复制）
      await _cleanupImportedCopies(targets);
      // 结束时给一句汇总（成功 / 跳过 / 失败 + 首个失败原因）
      final summary = _summaryLine(targets);
      if (summary.isNotEmpty) lastNotice = summary;
      // B1：本轮修复的最终结果跨页保留（带时间与失败原因）。
      _recordRunResult(source, targets, text: summary);
      notifyListeners();
      await flushLedger();
    }
  }

  /// 修复单个本地 / 文件夹任务（输出落位、修复记录、取消语义都在这里）。
  Future<void> _fixLocalJob(
    FixJob job, {
    required String outName,
    required JobSource source,
    required OutputTarget output,
    required Directory cache,
  }) async {
    var inputPath = job.localPath;
    // 检测阶段做过"只读预取"（跳过了整份复制）→ 真正要修复了才复制到缓存
    if (inputPath == null &&
        job.sourceUri != null &&
        AndroidPlatform.isSupported) {
      job.status = JobStatus.fixing;
      job.progress = 0;
      job.message = '复制到缓存…';
      notifyListeners();
      try {
        inputPath = await AndroidPlatform.copyToCache(
          uri: job.sourceUri!,
          name: job.name,
        );
        job.localPath = inputPath;
      } catch (e) {
        final cancelled = _cancelRequested || e is SafWriteCancelledException;
        job.status = cancelled ? JobStatus.cancelled : JobStatus.failed;
        job.message = cancelled ? '已取消' : '复制失败：${describeError(e)}';
        notifyListeners();
        return;
      }
    }
    if (inputPath == null) {
      job.status = JobStatus.failed;
      job.message = '缺少本地文件';
      notifyListeners();
      return;
    }
    job.status = JobStatus.fixing;
    job.progress = 0;
    job.message = '修复中…';
    notifyListeners();

    // 注意：**一律**先修复到缓存里的独立临时文件，再交给 OutputTarget 落位。
    // 不能直接写输出目录：若用户把"输出=输入"（就地覆盖，或同名文件），
    // 直写会一边读原文件一边截断它 —— 直接毁掉源文件。
    final tmp = File('${cache.path}/${job.id}-$outName');
    // 递归扫描时产物落回原文件所在子目录 —— 否则子目录里的同名文件
    // 会在输出根目录上互相覆盖（就地覆盖模式下还会在根目录多出一份）
    final subDir = job.relDir;

    RepairTask? task;
    try {
      // 走统一执行器：登记到 _activeRepairs，「停止」才能真正中断它。
      task = await _isolateRepair(
        input: File(inputPath),
        output: tmp,
        onProgress: (done, total) {
          if (total > 0) {
            job.progress = done / total;
            job.message = '修复中 ${(job.progress * 100).round()}%';
            _notifyThrottled();
          }
        },
        isCancelled: () => _cancelRequested,
      );
      if (_cancelRequested) {
        job.status = JobStatus.cancelled;
        job.message = '已取消';
      } else {
        // ★ 覆盖前的最后一道闸：产物必须完整可解析，否则绝不落位。
        //   覆盖是**不可逆**的 —— 就地覆盖模式下写坏了，用户的原片就没了。
        //   校验要读并解析 moov：放到后台 Isolate，避免并行修复时
        //   每个产物都在 UI 线程上卡一下（大 moov 可达上百毫秒）。
        final check = await validateRepairOutputInIsolate(
          tmp,
          expectedBytes: task.outputBytes,
          // 引擎解析到的轨道数：输出少一条轨道 = 有样本被丢弃，绝不能落位。
          expectedTrackCount: task.stats?.trackCount ?? 0,
        );
        if (!check.ok) {
          job.status = JobStatus.failed;
          job.message = '已中止覆盖：${check.error}（原文件未改动）';
        } else {
          // A1：校验时已经解析过产物了，直接把报告存进任务做「修复前后对比」。
          _attachComparison(job, check.report);
          final saved = await output.save(tmp, outName, subDir: subDir);
          job.outputPath = saved;
          job.status = JobStatus.saved;
          job.message = '已保存：$saved';
          if (output.ledgerKind == 'dir') lastSavedPath = saved;
          _recordRepair(
            job: job,
            outName: _relativeOut(subDir, outName),
            kind: output.ledgerKind,
            ref: output.ledgerRef,
            mode: source == JobSource.folder ? '文件夹批量' : '本地文件',
          );
        }
      }
    } catch (e) {
      final cancelled = e is RepairCancelledException ||
          e is SafWriteCancelledException ||
          task?.cancelled == true;
      job.status = cancelled ? JobStatus.cancelled : JobStatus.failed;
      job.message = cancelled
          ? (e is SafWriteCancelledException
              ? '已取消（原文件未改动）'
              : '已取消')
          : describeError(e);
    } finally {
      if (tmp.existsSync()) _quietDeleteFile(tmp);
    }
    job.progress = 0;
  }

  /// 清理「上次会话留下的导入副本」。
  ///
  /// 任务列表不跨会话，所以启动时这两处缓存都是纯垃圾：
  ///  - 平台通道复制进来的 `imports/`（文件夹扫描用的整份视频副本）；
  ///  - 修复中间产物 `work/`。
  ///
  /// 删除放到后台 Isolate：几百上千个文件、几 GB 的缓存，同步删会把启动卡住
  /// 好几秒（Android 上直接是 ANR 风险）。文件选择器自己的缓存不阻塞启动，
  /// 后台清即可。
  Future<void> _cleanStaleCaches() async {
    Directory tmp;
    try {
      tmp = await getTemporaryDirectory();
    } catch (_) {
      return;
    }
    for (final path in <String>['${tmp.path}/imports', '${tmp.path}/work']) {
      try {
        await deleteDirectoryContentsInIsolate(path);
      } catch (_) {
        // 单个目录失败不影响启动
      }
    }
    unawaited(() async {
      try {
        await FilePicker.clearTemporaryFiles();
      } catch (_) {
        // 桌面 / 不支持的平台会直接返回
      }
    }());
  }

  /// Android：文件夹任务的导入副本（整份视频）在修复成功后就没用了 ——
  /// 「重做」会按 [FixJob.sourceUri] 重新复制，继续留着只会把缓存撑大。
  Future<void> _cleanupImportedCopies(Iterable<FixJob> targets) async {
    if (!AndroidPlatform.isSupported) return;
    try {
      final tmp = await getTemporaryDirectory();
      final prefix =
          '${tmp.path}${Platform.pathSeparator}imports${Platform.pathSeparator}';
      for (final job in targets) {
        if (!job.status.finished) continue;
        final path = job.localPath;
        if (path == null || !path.startsWith(prefix)) continue;
        _quietDeleteFile(File(path));
        job.localPath = null;
      }
    } catch (_) {
      // 忽略
    }
  }

  /// 清理临时文件：工作目录（修复中间产物）+ 导入缓存（content:// 复制件）
  /// + 文件选择器缓存。任务运行中不动（否则会删掉正在读的中间文件）。
  Future<void> cleanCache() async {
    if (running) return;
    final cache = await _cache();
    Directory? tmp;
    try {
      tmp = await getTemporaryDirectory();
    } catch (_) {
      // 拿不到临时目录就只清工作目录
    }
    final paths = <String>[
      cache.path,
      if (tmp != null) '${tmp.path}/imports',
    ];
    // 大目录删除放后台：这里动辄几 GB / 上千个文件，同步删会卡住界面
    for (final path in paths) {
      try {
        await deleteDirectoryContentsInIsolate(path);
      } catch (_) {
        // 忽略单个失败（可能被占用）
      }
    }
    try {
      await FilePicker.clearTemporaryFiles();
    } catch (_) {
      // 忽略
    }
    notifyListeners();
  }
}
