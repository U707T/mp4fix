import 'package:flutter/material.dart';

import '../engine/engine.dart';
import '../platform/android_platform.dart';
import 'defaults.dart';

/// 任务来源（对应三个功能入口）。
enum JobSource { local, folder, webdav }

/// 任务状态。
enum JobStatus {
  pending,
  inspecting,
  needsFix,
  ok,
  optimizable,
  corrupt,
  unsupported,
  error,
  fixing,
  saved,
  uploaded,
  reused,
  failed,
  cancelled,
}

extension JobStatusX on JobStatus {
  String get label => switch (this) {
    JobStatus.pending => '待检测',
    JobStatus.inspecting => '检测中',
    JobStatus.needsFix => '需重排',
    JobStatus.ok => '正常',
    JobStatus.optimizable => '可优化',
    JobStatus.corrupt => '损坏',
    JobStatus.unsupported => '不支持',
    JobStatus.error => '读取失败',
    JobStatus.fixing => '修复中',
    JobStatus.saved => '已保存',
    JobStatus.uploaded => '已上传',
    JobStatus.reused => '已修复',
    JobStatus.failed => '失败',
    JobStatus.cancelled => '已取消',
  };

  bool get busy => this == JobStatus.inspecting || this == JobStatus.fixing;

  /// 可修复（需重排 / 可优化）。
  bool get fixable =>
      this == JobStatus.needsFix || this == JobStatus.optimizable;

  /// 有问题的终态。
  bool get problematic =>
      this == JobStatus.corrupt ||
      this == JobStatus.unsupported ||
      this == JobStatus.error ||
      this == JobStatus.failed;

  /// 正常的终态。
  bool get good =>
      this == JobStatus.ok ||
      this == JobStatus.saved ||
      this == JobStatus.uploaded ||
      this == JobStatus.reused;

  /// 由本工具完成（保存 / 上传 / 复用上次结果）。
  bool get finished =>
      this == JobStatus.saved ||
      this == JobStatus.uploaded ||
      this == JobStatus.reused;
}

/// 任务列表的筛选分组（列表上方的「额外按钮」）。
enum JobFilter { all, todo, optimize, ok, problem, finished }

extension JobFilterX on JobFilter {
  String get label => switch (this) {
    JobFilter.all => '全部',
    JobFilter.todo => '待处理',
    JobFilter.optimize => '待优化',
    JobFilter.ok => '正常',
    JobFilter.problem => '问题',
    JobFilter.finished => '已完成',
  };

  bool matches(JobStatus s) => switch (this) {
    JobFilter.all => true,
    JobFilter.todo =>
      s == JobStatus.pending ||
          s == JobStatus.inspecting ||
          s == JobStatus.fixing ||
          s == JobStatus.needsFix ||
          s == JobStatus.cancelled,
    JobFilter.optimize => s == JobStatus.optimizable,
    JobFilter.ok => s == JobStatus.ok,
    JobFilter.problem => s.problematic,
    JobFilter.finished => s.finished,
  };
}

/// 批量修复时某个状态是否应处理：
///  - 需重排：总是处理；
///  - 可优化（含分片 MP4）：仅当设置里勾选了「同时处理可优化」；
///  - 正常：仅当「全部处理」（processAll）。
bool shouldBatchFix(
  JobStatus status, {
  required bool includeOptimizable,
  bool processAll = false,
}) {
  if (status == JobStatus.needsFix) return true;
  if (status == JobStatus.optimizable) return includeOptimizable;
  if (processAll && status == JobStatus.ok) return true;
  return false;
}

/// 规范化"用户选中的路径"：去掉 `file://` 前缀、包裹引号与首尾空白。
String normalizePickedPath(String raw) {
  var p = raw.trim();
  if (p.length >= 2 && p.startsWith('"') && p.endsWith('"')) {
    p = p.substring(1, p.length - 1).trim();
  }
  if (p.startsWith('file:')) {
    try {
      return Uri.parse(p).toFilePath();
    } catch (_) {
      // 解析失败就按原样使用
    }
  }
  return p;
}

/// SAF tree URI → 给人看的文件夹名。
///
/// `content://…/tree/primary%3ADCIM%2F%E7%9B%B8%E6%9C%BA` → `相机`
///
/// **只能解码一次**：`Uri.pathSegments` 取到的已经是解码后的字符串，再调一次
/// [Uri.decodeComponent] 会抛 `Illegal percent encoding in URI`（文件夹名含
/// 中文 / 空格 / `%` 时必现）。这个函数的调用点在 `build()` 里 —— 一抛就是整页
/// 白屏，而且坏值已经写进设置文件，重启后照样白屏，用户连改设置都进不去。
String treeUriDisplayName(String treeUri) {
  final uri = Uri.tryParse(treeUri);
  if (uri == null) return treeUri;
  // 取原始（仍带百分号编码）路径；SAF 的形态是 `…/tree/<documentId>`
  final rawSegments =
      uri.path.split('/').where((s) => s.isNotEmpty).toList(growable: false);
  if (rawSegments.isEmpty) return treeUri;
  // `tree` 只是路径标记，不是目录名；它后面没有内容时说明 URI 不完整
  final treeIndex = rawSegments.lastIndexOf('tree');
  final tail = treeIndex >= 0
      ? rawSegments.sublist(treeIndex + 1)
      : <String>[rawSegments.last];
  if (tail.isEmpty) return treeUri;

  // 只在这里解码一次（`pathSegments` 已经解过一次，再解会抛异常）
  final decoded = _tryDecodeComponent(tail.join('/'));
  // `primary:Download` / `home:` 里的卷前缀对用户没意义，只留最后一级目录名
  final colon = decoded.indexOf(':');
  final withoutVolume = colon >= 0 ? decoded.substring(colon + 1) : decoded;
  final parts =
      withoutVolume.split('/').where((p) => p.isNotEmpty).toList(growable: false);
  if (parts.isEmpty) {
    // 卷根目录（如 `primary:`）→ 退回卷名
    return colon > 0 ? decoded.substring(0, colon) : treeUri;
  }
  return parts.last;
}

/// 宽容版 [Uri.decodeComponent]：非法百分号（文件夹名里真有 `%`）时按原文返回，
/// 绝不让"展示一个名字"把界面炸掉。
String _tryDecodeComponent(String raw) {
  try {
    return Uri.decodeComponent(raw);
  } catch (_) {
    return raw;
  }
}

bool _hasErrno(String text, int errno) =>
    RegExp('\\berrno = $errno\\b').hasMatch(text);

/// 统一的错误文案：常见 IO 错误给出可操作的中文提示，其余去掉异常类型前缀。
///
/// 最后一道闸是 [clampUiText]：任何异常对象的 `toString()` 都可能极长
/// （VM 的 retaining path、嵌套 isolate 错误、超大堆栈）。把这种字符串原样
/// 塞进提示条，界面会被撑成一大片看不懂的文本 —— 用户以为程序坏了。
/// 这里统一截断，完整内容仍然可以从「设置 → 复制诊断信息」拿到。
String describeError(Object e) {
  if (e is SafWriteCancelledException) return '已取消（原文件未改动）';
  final raw = e.toString();
  // Windows: 2/3 = 找不到文件/路径；5 = 拒绝访问；32 = 被占用；112 = 磁盘已满
  // 注意用 \b 限定：'errno = 2' 是 'errno = 28' 的子串，直接 contains 会误判
  if (raw.contains('PathNotFoundException') ||
      _hasErrno(raw, 2) ||
      _hasErrno(raw, 3) ||
      raw.contains('cannot find the path')) {
    return '目标目录不存在或不可写（请在设置里重新选择输出文件夹）';
  }
  if (_hasErrno(raw, 5) || raw.contains('Access is denied')) {
    return '没有权限访问该文件夹（换一个目录，或改用有权限的位置）';
  }
  if (_hasErrno(raw, 32) || raw.contains('another process')) {
    return '文件被其他程序占用（关掉播放器 / 资源管理器预览后重试）';
  }
  if (_hasErrno(raw, 13) || raw.contains('Permission denied')) {
    return '没有写入权限（请换一个输出文件夹）';
  }
  if (_hasErrno(raw, 28) ||
      _hasErrno(raw, 112) ||
      raw.contains('ENOSPC') ||
      raw.contains('No space left') ||
      raw.contains('disk is full')) {
    return '存储空间不足';
  }
  if (raw.contains('Out of memory') || raw.contains('OutOfMemory')) {
    return '内存不足（文件样本表过大，或同时处理的任务太多）';
  }
  return clampUiText(
    raw.replaceFirst(
      RegExp(r'^(Bad state|Exception|StateError|FormatException|'
          r'FileSystemException|PathNotFoundException|MissingPluginException|'
          r'RepairException|WebDavException):\s*'),
      '',
    ),
  );
}

/// 界面文本的长度上限（字符）。
///
/// 提示条 / 任务行都是单行或两行省略，超过这个长度的内容显示不出来，
/// 留着只会让布局参与计算 —— 提前截断。
const int kMaxUiTextLength = 300;

/// 把可能极长的诊断文本压到界面能承受的长度。
///
/// 只做「截断 + 换行折叠」，不改写内容 —— 错误原文对排查仍然有用，
/// 完整版在「设置 → 复制诊断信息」里。
String clampUiText(String text, {int max = kMaxUiTextLength}) {
  // 折叠空白：异常 toString() 里常有成串换行/缩进，单行提示条用不上
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= max) return flat;
  return '${flat.substring(0, max)}…（完整信息见「设置 → 复制诊断信息」）';
}

/// 从展示路径里取出相对目录（统一用 `/` 分隔；根目录返回空串）。
///
/// `sub/dir/a.mp4` → `sub/dir`；`sub\dir\a.mp4`（Windows）→ `sub/dir`；
/// `a.mp4` → `''`。
String relativeDirOf(String displayPath) {
  final parts = displayPath
      .split(RegExp(r'[\\/]'))
      // 过滤 `.` / `..`：本地文件系统不会有这种目录名，但 WebDAV 服务器
      // 返回的 entry.name 是外部输入 —— 不能让 `../` 把产物写出输出目录。
      .where((p) => p.isNotEmpty && p != '.' && p != '..')
      .toList(growable: false);
  if (parts.length <= 1) return '';
  return parts.sublist(0, parts.length - 1).join('/');
}

/// 列表里的一条任务（对应一个视频文件）。
class FixJob {
  FixJob({
    required this.id,
    required this.source,
    required this.name,
    required this.displayPath,
    required this.size,
    this.localPath,
    this.webDavUrl,
    this.sourceUri,
    this.modifiedMs = 0,
    this.relDir = '',
  });

  final String id;
  final JobSource source;
  final String name;

  /// 展示用路径（相对路径 / 文件名）。
  final String displayPath;
  final int size;

  /// 本地文件路径（本地 / 文件夹任务）。
  String? localPath;

  /// 远端 URL（WebDAV 任务）。
  String? webDavUrl;

  /// Android SAF 文档 URI（文件夹任务；「重做」时用它重新复制到缓存）。
  String? sourceUri;

  /// 文件的最后修改时间（毫秒；0 = 未知）。
  /// 与 [size] 一起构成修复记录的指纹 —— 文件一变，记录自动失效。
  int modifiedMs;

  /// 相对目录（`''` = 输出根目录）。
  ///
  /// 递归扫描一个文件夹时，`sub/a.mp4` 与 `sub2/a.mp4` 是**两个不同的文件**。
  /// 以前输出只按文件名落位，两个都会被写到输出根目录的同名路径上 —— 后一个
  /// 直接把前一个覆盖掉（就地覆盖模式下还会在根目录多出一份）。现在带上相对
  /// 目录，产物落到对应的子目录里（目录不存在会自动创建）。
  final String relDir;

  JobStatus status = JobStatus.pending;
  String message = '';
  double progress = 0;
  InspectReport? report;

  /// 产物位置（本地路径 / 远端文件名）。
  String? outputPath;

  /// 修复前后的结构化对比（A1）：检测阶段的 [report] 与产物校验阶段重新解析
  /// 得到的报告在这里比一次。修复失败 / 取消 / 复用时为 null。
  FixComparison? comparison;

  bool get busy => status.busy;
}

/// 「修复前后」对比卡的数据（A1）。
///
/// 数据来源全部是**已有的**两份 `InspectReport`：输入是检测阶段的结果
/// （[FixJob.report]），输出是落位前 `validateRepairOutput` 本来就要做的那次
/// 解析 —— 不额外多读一遍大文件（大 PCM 文件多一次解析的代价正是报告里提的
/// 风险），因此这里只做纯数据搬运。
class FixComparison {
  const FixComparison({
    required this.interleaveBytesBefore,
    required this.interleaveBytesAfter,
    required this.secondsBefore,
    required this.secondsAfter,
    required this.faststartBefore,
    required this.faststartAfter,
    required this.tracksBefore,
    required this.tracksAfter,
    required this.videoSamplesBefore,
    required this.videoSamplesAfter,
    required this.audioSamplesBefore,
    required this.audioSamplesAfter,
  });

  factory FixComparison.of(InspectReport before, InspectReport after) =>
      FixComparison(
        interleaveBytesBefore: before.interleaveMaxBytes,
        interleaveBytesAfter: after.interleaveMaxBytes,
        secondsBefore: before.interleaveMaxSeconds,
        secondsAfter: after.interleaveMaxSeconds,
        faststartBefore: before.faststart,
        faststartAfter: after.faststart,
        tracksBefore: before.trackCount,
        tracksAfter: after.trackCount,
        videoSamplesBefore: before.videoSamples,
        videoSamplesAfter: after.videoSamples,
        audioSamplesBefore: before.audioSamples,
        audioSamplesAfter: after.audioSamples,
      );

  /// 最大交错距离（字节）：修复前 → 修复后。
  final int interleaveBytesBefore;
  final int interleaveBytesAfter;

  /// 最大时间错位（秒）：修复前 → 修复后。
  final double secondsBefore;
  final double secondsAfter;

  final bool faststartBefore;
  final bool faststartAfter;

  final int tracksBefore;
  final int tracksAfter;
  final int videoSamplesBefore;
  final int videoSamplesAfter;
  final int audioSamplesBefore;
  final int audioSamplesAfter;

  /// 交错距离是否变好（相等不算「变好」）。
  bool get bytesImproved => interleaveBytesAfter < interleaveBytesBefore;

  /// 时间错位是否变好。
  bool get secondsImproved => secondsAfter < secondsBefore;

  /// 是否把 moov 前置了。
  bool get faststartFixed => !faststartBefore && faststartAfter;

  /// 轨道数没有减少（= 没有整条轨道被丢掉）。
  bool get tracksKept => tracksAfter >= tracksBefore;

  /// 样本数没有减少（修复只做重排 / 丢弃尾部垃圾，正常应当持平）。
  int get samplesBefore => videoSamplesBefore + audioSamplesBefore;
  int get samplesAfter => videoSamplesAfter + audioSamplesAfter;
  bool get samplesKept => samplesAfter >= samplesBefore;

  /// 这次修复是否确实有可感知的改善。
  bool get improved => bytesImproved || secondsImproved || faststartFixed;
}

/// 最近一次操作的结果（B1：三页共用的只读展示 + 导航栏状态点）。
///
/// 与 `lastNotice` 分工：`lastNotice` 是「当前页顶部那条可关闭的提示」（还承载
/// 拖入跳过、目录不可访问这类一次性消息）；本对象只记录**一次完整操作**
/// （扫描 / 检测 / 批量修复）的真实结果与时间，切页后仍能看到上一轮发生了什么。
enum LastRunOutcome {
  /// 全部成功（或全部正常，没有失败 / 取消）。
  success,

  /// 有成功也有失败 / 读取失败。
  partial,

  /// 全部失败。
  failed,

  /// 用户中途停止。
  cancelled,

  /// 没有可处理的项（例如扫描完一个空目录）。
  info,
}

extension LastRunOutcomeX on LastRunOutcome {
  String get label => switch (this) {
    LastRunOutcome.success => '成功',
    LastRunOutcome.partial => '部分失败',
    LastRunOutcome.failed => '失败',
    LastRunOutcome.cancelled => '已停止',
    LastRunOutcome.info => '无待处理项',
  };
}

class LastRunSummary {
  const LastRunSummary({
    required this.source,
    required this.outcome,
    required this.text,
    this.failureReason,
    required this.at,
  });

  final JobSource source;
  final LastRunOutcome outcome;

  /// 一句话结果（通常就是当轮 `lastNotice` 的汇总）。
  final String text;

  /// 第一条失败原因（`文件名 — 原因`），没有失败时为 null。
  final String? failureReason;

  final DateTime at;

  String get sourceLabel => switch (source) {
    JobSource.local => '本地文件',
    JobSource.folder => '文件夹',
    JobSource.webdav => 'WebDAV',
  };

  /// 相对时间文案（纯函数，便于测试）。
  ///
  /// 不做本地化 / 依赖 intl：只区分「刚刚 / N 分钟前 / N 小时前 / 具体时间」。
  String whenText(DateTime now) {
    final diff = now.difference(at);
    if (diff.isNegative || diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24 && now.day == at.day) return '${diff.inHours} 小时前';
    String two(int n) => n < 10 ? '0$n' : '$n';
    final clock = '${two(at.hour)}:${two(at.minute)}';
    if (now.year == at.year && now.month == at.month && now.day == at.day) {
      return clock;
    }
    return '${at.month}月${at.day}日 $clock';
  }
}

/// 批处理预演（A2）：把「准备修哪些 / 落到哪 / 预计占多少」先摆出来，不写文件。
///
/// 预演与实际执行的偏差来源：重名自动加序号、权限、预估体积按输入大小算
/// （输出通常略大于输入）。所以界面上必须标注「预演非保证」。
class FixPlanItem {
  const FixPlanItem({
    required this.sourceName,
    required this.targetName,
    required this.estimatedBytes,
  });

  /// 源文件的展示路径（相对扫描根目录）。
  final String sourceName;

  /// 产物相对路径（`sub/name.mp4`；上传副本模式下是远端副本名）。
  final String targetName;

  /// 预估产物体积（按输入大小估算，偏保守）。
  final int estimatedBytes;
}

class FixPlan {
  const FixPlan({
    required this.source,
    required this.outputDescription,
    required this.items,
    required this.totalEstimatedBytes,
    required this.uploadCopies,
  });

  final JobSource source;

  /// 产物会放到哪（输出目录 / SAF 文件夹 / 远端副本）。
  final String outputDescription;

  final List<FixPlanItem> items;
  final int totalEstimatedBytes;

  /// WebDAV 上传副本模式（不写本地）。
  final bool uploadCopies;

  int get count => items.length;
}

/// 尝试把「整串地址」（`http://host:port/path`）拆成表单字段。
///
/// 主机栏允许直接粘贴整串地址（与旧版一致）：能拆出 host/port/path 时返回
/// 拆分结果，否则返回 null（调用方按普通主机名处理）。[extraPath] 为表单
/// 「路径」字段：粘贴串里没带路径时沿用它。
({String scheme, String host, String port, String path})? splitServerUrl(
  String raw, {
  String extraPath = '',
}) {
  final trimmed = raw.trim();
  if (!trimmed.contains('://')) return null;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || parsed.host.isEmpty) return null;
  final scheme = parsed.scheme.toLowerCase() == 'https' ? 'https' : 'http';
  final port =
      parsed.hasPort ? '${parsed.port}' : (scheme == 'https' ? '443' : '80');
  // Uri.path 是百分号编码的形态（中文会变 %XX）；拆出来要还原成明文，
  // 由客户端层统一再编码。
  var path = Uri.decodeComponent(parsed.path);
  if (path.isEmpty) path = extraPath.trim();
  return (scheme: scheme, host: parsed.host, port: port, path: path);
}

/// WebDAV 连接配置（密码不落盘）。
///
/// 默认值来自 [AppDefaults]（出厂即指向默认 alist 服务器，表单可直接用）。
class WebDavConfig {
  WebDavConfig({
    this.host = AppDefaults.webDavHost,
    this.port = AppDefaults.webDavPort,
    this.path = AppDefaults.webDavPath,
    this.user = AppDefaults.webDavUser,
    this.https = AppDefaults.webDavHttps,
    this.insecure = AppDefaults.webDavInsecure,
  });

  String host;
  String port;
  String path;
  String user;
  bool https;
  bool insecure;

  /// 拼出完整 URL（不含尾部斜杠）。
  ///
  /// 主机栏被粘贴成整串（`http://host:port/path`）时自动拆开，不该拆不动。
  String get url {
    final split = splitServerUrl(host, extraPath: path);
    final scheme = split?.scheme ?? (https ? 'https' : 'http');
    final hostPart = (split?.host ?? host.trim());
    final rawPort = split?.port ?? port.trim();
    final portPart = rawPort.isEmpty ? (scheme == 'https' ? '443' : '80') : rawPort;
    final rawPath = split?.path ?? path;
    // 折叠重复斜杠并去掉首尾斜杠（用户手输 'dav//x/' 也能拼出正确 URL）
    final cleanPath = rawPath.trim().replaceAll(RegExp(r'/+'), '/').replaceAll(RegExp(r'^/|/$'), '');
    return '$scheme://$hostPart:$portPart'
        '${cleanPath.isEmpty ? '' : '/$cleanPath'}';
  }

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    'path': path,
    'user': user,
    'https': https,
    'insecure': insecure,
  };

  static WebDavConfig fromJson(Map<String, Object?> json) {
    // 空字段回落到出厂默认值：老版本存档里是空串，升级后同样能"不改就直连"
    String pick(String key, String fallback) {
      final value = json[key] as String?;
      return (value == null || value.isEmpty) ? fallback : value;
    }

    return WebDavConfig(
      host: pick('host', AppDefaults.webDavHost),
      port: pick('port', AppDefaults.webDavPort),
      path: pick('path', AppDefaults.webDavPath),
      user: pick('user', AppDefaults.webDavUser),
      https: json['https'] as bool? ?? AppDefaults.webDavHttps,
      insecure: json['insecure'] as bool? ?? AppDefaults.webDavInsecure,
    );
  }
}

/// 输出文件命名规则（在「设置 → 文件命名」里配置，对所有输出生效）。
enum OutputNameMode {
  /// 原样：修好后仍然叫 `原名.mp4`（同名覆盖）。
  original,

  /// 加前缀：`前缀原名.mp4`。
  prefix,

  /// 加后缀：`原名后缀.mp4`（如 `_fixed`）。
  suffix,

  /// 前缀 + 后缀。
  both;

  String get label => switch (this) {
    OutputNameMode.original => '原名',
    OutputNameMode.prefix => '加前缀',
    OutputNameMode.suffix => '加后缀',
    OutputNameMode.both => '前缀+后缀',
  };
}

/// 清洗用户填写的文件名前后缀：去掉非法字符与首尾空白 / 点号。
///
/// Windows 上 `\ / : * ? " < > |` 与首尾空格 / 点号都不允许出现在文件名里；
/// Android 的 SAF 提供方对其中一部分同样敏感 —— 统一在这里清掉。
String sanitizeNamePart(String raw) {
  var s = raw.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '');
  s = s.replaceAll(RegExp(r'^[\s.]+|[\s.]+$'), '');
  return s;
}

/// 按命名规则生成输出文件名（[fileName] 为原文件名，如 `a.m4v`）。
///
/// 规则里的前缀 / 后缀为空时视为不生效（避免生成同名文件）。
/// 结果为空或与原文件同名时，回落到原文件名。
String applyNameRule(
  String fileName, {
  required OutputNameMode mode,
  String prefix = '',
  String suffix = '',
}) {
  if (mode == OutputNameMode.original) return fileName;
  final cleanPrefix = sanitizeNamePart(prefix);
  final cleanSuffix = sanitizeNamePart(suffix);
  final usePrefix =
      (mode == OutputNameMode.prefix || mode == OutputNameMode.both) &&
      cleanPrefix.isNotEmpty;
  final useSuffix =
      (mode == OutputNameMode.suffix || mode == OutputNameMode.both) &&
      cleanSuffix.isNotEmpty;
  if (!usePrefix && !useSuffix) return fileName;

  final dot = fileName.lastIndexOf('.');
  final hasExt = dot > 0 && dot < fileName.length - 1;
  var base = hasExt ? fileName.substring(0, dot) : fileName;
  final ext = hasExt ? fileName.substring(dot) : '';

  if (usePrefix) base = '$cleanPrefix$base';
  if (useSuffix) base = '$base$cleanSuffix';
  base = sanitizeNamePart(base);
  if (base.isEmpty) return fileName;
  return '$base$ext';
}

/// 规范化输出文件名：**只取最后一段**，去掉控制字符与首尾空白。
///
/// WebDAV 的 `entry.name`、`displayPath` 都是外部输入，可能包含 `/`、`\` 或
/// `..`。这些字符串最终会拼到本地路径 / SAF 文档名里 —— 绝不能让它改变目录。
///
/// 同时清洗 Windows 非法字符（`\ / : * ? " < > |`）：远端名含 `?` / `:` 时
/// 直接 `rename` 会抛 `FileSystemException`，而 `a:b.txt` 在 NTFS 上会被当成
/// 「文件 a 的备用数据流」，用户看到的是"提示已保存、实际文件名不对"。
String sanitizeOutputFileName(String raw) {
  final leaf = raw.split(RegExp(r'[/\\]')).last;
  var cleaned = leaf
      .replaceAll(RegExp(r'[\x00-\x1f]'), '')
      .replaceAll(RegExp(r'[:*?"<>|]'), '_')
      .trim();
  // Windows 不允许文件名以点或空格结尾
  cleaned = cleaned.replaceAll(RegExp(r'[. ]+$'), '');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'output.mp4';
  }
  // Windows 保留设备名（CON / PRN / AUX / NUL / COM1-9 / LPT1-9，含带扩展名形式）
  final dot = cleaned.indexOf('.');
  final stem = (dot > 0 ? cleaned.substring(0, dot) : cleaned).toUpperCase();
  const reserved = {
    'CON', 'PRN', 'AUX', 'NUL',
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  };
  if (reserved.contains(stem)) {
    cleaned = '_$cleaned';
  }
  return cleaned;
}

/// 一批修复内的输出文件名分配器。
///
/// 命名规则会把不同源文件名清洗成同一个目标名（例如 `a?.mp4` / `a*.mp4`
/// 去掉 Windows 非法字符后都是 `a.mp4`），并行落位时会互相覆盖。这里按
/// 「子目录 + 文件名（大小写不敏感）」去重，冲突时加 `_2`、`_3`。
///
/// [reserved] 是「修复记录里已经属于别的源文件」的输出名（key 为输出路径，
/// value 为源文件指纹）。重做单个文件时也要遵守这些归属，否则只重做 B 会
/// 把 A 的产物覆盖掉。
class OutputNameAllocator {
  OutputNameAllocator({Map<String, String> reserved = const {}})
      : _owners = {...reserved};

  final Map<String, String> _owners;

  String allocate(String subDir, String name, {String sourceKey = ''}) {
    final dir = subDir.replaceAll('\\', '/').toLowerCase();
    var candidate = name;
    var n = 2;
    while (true) {
      // 与 repair_ledger 里的 `out`（`sub/name` 或 `name`）保持同一套键，
      // 根目录不能多出前导斜杠，否则「记录里已有归属」永远匹配不上。
      final key = dir.isEmpty
          ? candidate.toLowerCase()
          : '$dir/${candidate.toLowerCase()}';
      final owner = _owners[key];
      if (owner == null ||
          (sourceKey.isNotEmpty && owner == sourceKey)) {
        _owners[key] = sourceKey.isEmpty ? 'new:$key' : sourceKey;
        return candidate;
      }
      final dot = name.lastIndexOf('.');
      candidate = dot > 0
          ? '${name.substring(0, dot)}_$n${name.substring(dot)}'
          : '${name}_$n';
      n++;
    }
  }
}

/// 应用设置（可持久化）。
class AppSettings {
  AppSettings({
    this.thresholdMb = AppDefaults.thresholdMb,
    this.thresholdSeconds = AppDefaults.thresholdSeconds,
    this.includeOptimizable = false,
    this.themeMode = ThemeMode.system,
    this.outputTreeUri,
    this.outputDirPath,
    this.scanInputTreeUri,
    this.scanInputDirPath,
    this.rememberWebDavPassword = false,
    this.webDavPassword = '',
    this.reuseRepairs = true,
    this.parallelism = 0,
    this.nameMode = OutputNameMode.original,
    this.namePrefix = '',
    this.nameSuffix = '_fixed',
    WebDavConfig? webdav,
  }) : webdav = webdav ?? WebDavConfig();

  /// 判定阈值（MB，最大交错距离）。
  int thresholdMb;

  /// 判定阈值（秒，最大时间错位）。
  ///
  /// 字节阈值对低码率长视频几乎不触发（音视频相隔几十秒也只有几 MB），
  /// 时间阈值与码率无关，用来兜住这类文件。两者任一满足即判「需重排」。
  double thresholdSeconds;
  bool includeOptimizable;
  ThemeMode themeMode;

  /// Android：SAF 输出文件夹（tree URI）。
  String? outputTreeUri;

  /// 桌面 / 回退：普通目录。
  String? outputDirPath;

  /// Android：文件夹批量检测的输入目录（tree URI）。
  String? scanInputTreeUri;

  /// 桌面：文件夹批量检测的输入目录（普通路径）。
  String? scanInputDirPath;

  /// 是否记住修复记录：重新扫描时认出已修复过的文件，跳过（复用上次结果）。
  bool reuseRepairs;

  /// 并行处理的文件数；0 = 自动（按 CPU 核数 / 平台选择，见 AppController）。
  ///
  /// 扫描以「读」为主，可以开得高一些；修复同时读 + 写 + 占缓存空间，
  /// 自动值更保守。手动设为 1 即完全回到旧的串行行为。
  int parallelism;

  /// 输出文件命名规则。
  OutputNameMode nameMode;
  String namePrefix;
  String nameSuffix;

  /// 按当前命名规则生成输出文件名。
  String applyOutputName(String fileName) => applyNameRule(
    fileName,
    mode: nameMode,
    prefix: namePrefix,
    suffix: nameSuffix,
  );

  /// 命名规则的指纹：规则一变，旧的修复记录自动失效（重新处理）。
  String get nameRuleId =>
      '${nameMode.name}|${sanitizeNamePart(namePrefix)}|'
      '${sanitizeNamePart(nameSuffix)}';

  /// 命名规则的展示文案（规则不生效时为空）——例如 `命名 原名_fixed`。
  String get nameRuleHint {
    if (applyOutputName('x.mp4') == 'x.mp4') return '';
    return switch (nameMode) {
      OutputNameMode.prefix => '命名 ${sanitizeNamePart(namePrefix)}原名',
      OutputNameMode.suffix => '命名 原名${sanitizeNamePart(nameSuffix)}',
      OutputNameMode.both =>
        '命名 ${sanitizeNamePart(namePrefix)}原名${sanitizeNamePart(nameSuffix)}',
      OutputNameMode.original => '',
    };
  }

  WebDavConfig webdav;

  /// 是否把 WebDAV 密码保存在本机设置文件里（默认关闭）。
  bool rememberWebDavPassword;

  /// 本机保存的 WebDAV 密码（仅当 [rememberWebDavPassword] 为真时使用；
  /// 注意：明文存在应用私有目录，不加密）。
  String webDavPassword;

  int get thresholdBytes => thresholdMb * 1024 * 1024;

  Map<String, Object?> toJson() => {
    'thresholdMb': thresholdMb,
    'thresholdSeconds': thresholdSeconds,
    'includeOptimizable': includeOptimizable,
    'themeMode': themeMode.name,
    'outputTreeUri': outputTreeUri,
    'outputDirPath': outputDirPath,
    'scanInputTreeUri': scanInputTreeUri,
    'scanInputDirPath': scanInputDirPath,
    'rememberWebDavPassword': rememberWebDavPassword,
    'webDavPassword': webDavPassword,
    'reuseRepairs': reuseRepairs,
    'parallelism': parallelism,
    'nameMode': nameMode.name,
    'namePrefix': namePrefix,
    'nameSuffix': nameSuffix,
    'webdav': webdav.toJson(),
  };

  static AppSettings fromJson(Map<String, Object?> json) => AppSettings(
    // 读文件时做一次范围收敛：手改 / 旧版本写坏的 JSON 不应该让应用
    // 一次起 100 个 Isolate（UI 里最多只能选 4）。
    thresholdMb: ((json['thresholdMb'] as num?)?.toInt() ??
            AppDefaults.thresholdMb)
        .clamp(0, 64)
        .toInt(),
    thresholdSeconds: ((json['thresholdSeconds'] as num?)?.toDouble() ??
            AppDefaults.thresholdSeconds)
        .clamp(0.0, 60.0)
        .toDouble(),
    includeOptimizable: json['includeOptimizable'] as bool? ?? false,
    themeMode: ThemeMode.values.firstWhere(
      (m) => m.name == json['themeMode'],
      orElse: () => ThemeMode.system,
    ),
    outputTreeUri: json['outputTreeUri'] as String?,
    outputDirPath: json['outputDirPath'] as String?,
    scanInputTreeUri: json['scanInputTreeUri'] as String?,
    scanInputDirPath: json['scanInputDirPath'] as String?,
    rememberWebDavPassword: json['rememberWebDavPassword'] as bool? ?? false,
    webDavPassword: json['webDavPassword'] as String? ?? '',
    reuseRepairs: json['reuseRepairs'] as bool? ?? true,
    parallelism: ((json['parallelism'] as num?)?.toInt() ?? 0)
        .clamp(0, 4)
        .toInt(),
    nameMode: OutputNameMode.values.firstWhere(
      (m) => m.name == json['nameMode'],
      orElse: () => OutputNameMode.original,
    ),
    namePrefix: json['namePrefix'] as String? ?? '',
    nameSuffix: json['nameSuffix'] as String? ?? '_fixed',
    webdav: WebDavConfig.fromJson(
      (json['webdav'] as Map?)?.cast<String, Object?>() ?? const {},
    ),
  );
}
