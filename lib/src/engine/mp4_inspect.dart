import 'dart:typed_data';

import 'binary.dart';
import 'boxes.dart';
import 'mp4_fragments.dart';
import 'sample_tables.dart';
import 'seekable_input.dart';

/// MP4 健康状态。
enum Mp4Health {
  /// 健康：交错正常且 moov 前置。
  ok,

  /// 交错被打乱：可用无损重排修复（不影响画质）。
  needsReinterleave,

  /// 可无损优化：缺 moov 前置（faststart），或分片（fragmented）MP4
  /// （可无损转换为标准 MP4）。修复后串流 / 兼容性更好。
  optimizable,

  /// 其他暂不支持的文件（保留给以后可能出现的类型；分片 MP4 现已支持）。
  unsupported,

  /// 结构损坏 / 截断：无法无损修复。
  corrupt,
}

/// 单个文件的检测报告。
class InspectReport {
  const InspectReport({
    required this.health,
    required this.detail,
    required this.fileSize,
    required this.trackCount,
    required this.videoSamples,
    required this.audioSamples,
    required this.interleaveMaxBytes,
    required this.interleaveMeanBytes,
    required this.faststart,
    this.interleaveMaxSeconds = 0,
    this.interleaveMeanSeconds = 0,
    this.videoSeconds = 0,
    this.audioSeconds = 0,
    this.avTailGapSeconds = 0,
  });

  final Mp4Health health;

  /// 人类可读说明（损坏原因 / 交错指标等）。
  final String detail;
  final int fileSize;
  final int trackCount;
  final int videoSamples;
  final int audioSamples;

  /// 同刻音视频样本距离的最大值（字节）。
  final int interleaveMaxBytes;

  /// 同刻音视频样本距离的平均值（字节）。
  final int interleaveMeanBytes;

  /// 同刻音视频在**时间轴**上的最大错位（秒）。
  ///
  /// 字节距离会随码率变化：低码率长视频即使音视频相隔几十秒，绝对字节数也可能
  /// 不到几 MB，只看字节就会漏判。时间错位与码率无关，用来兜住这类文件。
  ///
  /// **只统计两条轨道时间重叠的区间**（v2.9.3 起）：画面比音轨长出来的那段尾部
  /// 本来就没有音频样本可比，把它算进来只会得到「错位 2.5 秒」这种假阳。
  final double interleaveMaxSeconds;

  /// 同刻音视频在时间轴上的平均错位（秒），同样只统计重叠区间。
  final double interleaveMeanSeconds;

  /// 画面轨时长（秒）；没有视频轨时为 0。
  final double videoSeconds;

  /// 音轨时长（秒）；没有音频轨时为 0。
  final double audioSeconds;

  /// 尾部时长差：画面结束时间 − 音轨结束时间（秒）。
  ///
  /// 正数 = 画面比音轨长（尾部若干秒没有音频，播放时静音）；
  /// 负数 = 音轨比画面长（最后一帧定格）。这是**母带本身的时长差**，
  /// 不是交错问题，重排也改不了，只作为说明信息，不参与「需重排」判定。
  final double avTailGapSeconds;

  /// moov 是否已前置（faststart）。
  final bool faststart;

  @override
  String toString() => 'InspectReport(${health.name}: $detail)';
}

/// MP4 健康检测（供批量扫描 / WebDAV 扫描使用）。
///
/// 只读取文件头部、moov 盒与分片 MP4 的 moof 盒（经由 [SeekableInput] 随机读取），
/// 无需完整下载：
///  - 结构完整性：能否定位 moov、样本表是否自洽、样本是否越界（截断）、ctts 表是否可疑；
///  - 交错质量：同刻音视频数据在文件中的距离（距离过大 = 弱读取设备 / 流式播放易卡顿，
///    可用无损重排修复）；
///  - 其他：是否 moov 前置（faststart）、是否分片（fragmented）MP4
///    （分片文件解析 moof/trun 后按同一套规则判定）。
abstract final class Mp4Inspect {
  /// 交错距离默认阈值：≥ 4MB 视为需要重排。
  static const int defaultInterleaveThreshold = 4 * 1024 * 1024;

  /// 时间错位默认阈值：≥ 2 秒视为需要重排。
  ///
  /// 字节阈值对高码率文件很敏感、对低码率文件却几乎不触发 —— 一个 300kbps 的
  /// 长视频即使音视频相隔 60 秒，绝对字节距离也可能只有几 MB。时间错位与码率
  /// 无关，两个条件**任一**满足即判「需重排」，既不会漏掉低码率文件，
  /// 也不会误伤高码率但交错良好的文件。
  static const double defaultInterleaveThresholdSeconds = 2.0;

  /// 交错采样的最大视频样本数（超大文件按步长抽样，控制耗时）。
  static const int _maxSampledVideoSamples = 400000;

  static InspectReport inspect(
    SeekableInput input, {
    int interleaveThresholdBytes = defaultInterleaveThreshold,
    double interleaveThresholdSeconds = defaultInterleaveThresholdSeconds,
  }) {
    final fileSize = input.size;
    if (fileSize < 16) {
      return _corrupt(fileSize, '文件太小，不是有效的 MP4');
    }

    // ------------------------------------------------------------ 顶层盒子
    final List<Box> top;
    final Box? moov;
    final Box? mdat;
    final Box? ftyp;
    try {
      top = readBoxes(input, 0, fileSize);
      moov = _firstOf(top, 'moov');
      mdat = _firstOf(top, 'mdat');
      ftyp = _firstOf(top, 'ftyp');
    } catch (e) {
      return _corrupt(fileSize, '读取文件头部失败：${errorMessage(e)}');
    }
    if (ftyp == null) {
      return _corrupt(fileSize, '未找到 ftyp 盒（非 MP4 文件？）');
    }
    if (moov == null) {
      return _corrupt(fileSize, '未找到 moov 盒（文件损坏或非 MP4）');
    }

    // ------------------------------------------------------------ 分片 MP4
    // 带 moof（媒体分片）或 moov 带 mvex 的文件走分片检测：解析 trun 得到
    // 样本信息，一样可以判定结构完整性 / 交错距离；修复时会无损转换为标准 MP4。
    if (top.any((b) => b.type == 'moof') || _hasMvex(input, moov)) {
      return _inspectFragmented(
        input,
        fileSize,
        top,
        moov,
        interleaveThresholdBytes,
        interleaveThresholdSeconds,
      );
    }

    // ------------------------------------------------------------ 轨道
    final tracks = <_TrackInfo>[];
    try {
      final moovChildren = readBoxes(input, moov.payloadStart, moov.end);
      var index = 0;
      for (final b in moovChildren) {
        if (b.type == 'trak') {
          tracks.add(_parseTrack(input, index++, b, fileSize));
        }
      }
    } catch (e) {
      return _corrupt(fileSize, '结构损坏：${errorMessage(e)}');
    }
    if (tracks.isEmpty) {
      return _corrupt(fileSize, '文件中没有媒体轨道');
    }
    // 加密（DRM）文件：本工具不做解密，硬修只会产出不可播放的产物
    // （moov 重建还会丢掉 pssh）。必须在"判定可修复"之前就拒绝。
    if (tracks.any((t) => t.encrypted)) {
      return InspectReport(
        health: Mp4Health.unsupported,
        detail: '该文件含加密（DRM）轨道（encv/enca），本工具不解密、也不会修改它。',
        fileSize: fileSize,
        trackCount: tracks.length,
        videoSamples: 0,
        audioSamples: 0,
        interleaveMaxBytes: 0,
        interleaveMeanBytes: 0,
        faststart: true,
      );
    }
    _TrackInfo? video;
    _TrackInfo? audio;
    for (final t in tracks) {
      if (video == null && t.isVideo && t.samples > 0) video = t;
      if (audio == null && t.isAudio && t.samples > 0) audio = t;
    }
    if (video == null && audio == null) {
      return _corrupt(fileSize, '没有可读取的媒体样本');
    }

    // ------------------------------------------------------------ 交错距离
    var maxDist = 0;
    var meanDist = 0;
    var maxSec = 0.0;
    var meanSec = 0.0;
    var videoSec = 0.0;
    var audioSec = 0.0;
    var tailGap = 0.0;
    if (video != null && audio != null) {
      final d = _interleaveDistance(video, audio);
      maxDist = d.max;
      meanDist = d.mean;
      maxSec = d.maxSec;
      meanSec = d.meanSec;
      videoSec = _durationSeconds(video);
      audioSec = _durationSeconds(audio);
      tailGap = _endSeconds(video) - _endSeconds(audio);
    }

    final faststart = mdat == null || moov.start < mdat.start;
    final note = StringBuffer();
    if (video != null && audio != null) {
      note.write('同刻音视频距离：最大 ${formatBytes(maxDist)}、平均 ${formatBytes(meanDist)}');
      // 时间错位只在它本身"值得说"时才展示，避免正常文件堆一堆 0ms 噪声
      if (maxSec >= _noteSecondsFloor) {
        note.write('（时间错位最大 ${_formatSeconds(maxSec)}）');
      }
      final gapNote = _tailGapNote(tailGap);
      if (gapNote != null) note.write(gapNote);
    } else {
      note.write('单轨文件');
    }
    if (!faststart) note.write('；moov 未前置（faststart）');

    final Mp4Health health;
    if (video != null &&
        audio != null &&
        (maxDist >= interleaveThresholdBytes ||
            maxSec >= interleaveThresholdSeconds)) {
      health = Mp4Health.needsReinterleave;
    } else if (!faststart) {
      health = Mp4Health.optimizable;
    } else {
      health = Mp4Health.ok;
    }

    final String detail;
    switch (health) {
      case Mp4Health.needsReinterleave:
        detail = '$note（判定阈值 ${formatBytes(interleaveThresholdBytes)} / '
            '${_formatSeconds(interleaveThresholdSeconds)}：'
            '最大距离或时间错位超过任一阈值即视为交错不良；'
            '弱读取设备 / 流式播放易卡顿，可无损重排修复）';
      case Mp4Health.optimizable:
        detail = '$note（可修复以优化串流体验）';
      default:
        detail = note.toString();
    }

    return InspectReport(
      health: health,
      detail: detail,
      fileSize: fileSize,
      trackCount: tracks.length,
      videoSamples: video?.samples ?? 0,
      audioSamples: audio?.samples ?? 0,
      interleaveMaxBytes: maxDist,
      interleaveMeanBytes: meanDist,
      interleaveMaxSeconds: maxSec,
      interleaveMeanSeconds: meanSec,
      videoSeconds: videoSec,
      audioSeconds: audioSec,
      avTailGapSeconds: tailGap,
      faststart: faststart,
    );
  }

  /// 时间错位在说明文字里的显示下限（低于它就不提，避免正常文件刷屏）。
  static const double _noteSecondsFloor = 0.5;

  /// 尾部时长差的说明下限（秒）。低于它多半是最后一帧 / AAC 尾包的零头，不提。
  static const double _tailGapNoteFloor = 0.5;

  /// 尾部时长差的说明文字（不参与判定，只解释「为什么音视频结尾对不齐」）。
  ///
  /// 画面比音轨长 N 秒 / 音轨比画面长 N 秒，都是母带本身的时长差：
  /// 前者播放时末尾静音，后者最后一帧定格。重排只改数据摆放顺序，改不了时长，
  /// 所以这类文件不该被判成「交错过错」——之前正是它把这两个文件卡在「需重排」。
  static String? _tailGapNote(double tailGap) {
    final gap = tailGap.abs();
    if (gap < _tailGapNoteFloor) return null;
    final videoLonger = tailGap > 0;
    final longer = videoLonger ? '画面' : '音轨';
    final shorter = videoLonger ? '音轨' : '画面';
    final missing = videoLonger ? '音频' : '画面';
    return '；$longer比$shorter长 ${_formatSeconds(gap)}'
        ' —— 尾部无$missing，属母带时长差，不是交错问题，重排无法改变';
  }

  /// 秒 → 人类可读（`1.5 秒` / `320 毫秒`）。
  static String _formatSeconds(double s) {
    if (s >= 1) {
      final v = s.toStringAsFixed(s >= 10 ? 0 : 1);
      return '$v 秒';
    }
    return '${(s * 1000).round()} 毫秒';
  }

  /// moov 里是否有 `mvex`（分片标记）；读取失败时返回 false（交由常规路径报错）。
  static bool _hasMvex(SeekableInput input, Box moov) {
    try {
      return readBoxes(input, moov.payloadStart, moov.end)
          .any((b) => b.type == 'mvex');
    } catch (_) {
      return false;
    }
  }

  /// 分片（fragmented）MP4 的检测：解析 moof/traf/trun 得到样本信息后，
  /// 与普通 MP4 一样判定结构完整性 / 交错距离 / faststart。
  ///
  /// 分片 MP4 一律至少判为「可优化」——它可以无损转换为标准 MP4（兼容性更好）；
  /// 交错距离超过阈值时判为「需重排」（转换时会重新排布）。
  static InspectReport _inspectFragmented(
    SeekableInput input,
    int fileSize,
    List<Box> top,
    Box moov,
    int interleaveThresholdBytes,
    double interleaveThresholdSeconds,
  ) {
    final List<Box> moovChildren;
    final Map<int, FragmentTrackDefaults> trexDefaults;
    final tracks = <_TrackInfo>[];
    try {
      moovChildren = readBoxes(input, moov.payloadStart, moov.end);
      trexDefaults = parseTrexDefaults(input, moovChildren);
      var index = 0;
      for (final b in moovChildren) {
        if (b.type == 'trak') {
          tracks.add(_parseTrack(
            input,
            index++,
            b,
            fileSize,
            allowEmptyTables: true,
          ));
        }
      }
    } catch (e) {
      return _corrupt(fileSize, '结构损坏：${errorMessage(e)}');
    }
    if (tracks.isEmpty) {
      return _corrupt(fileSize, '文件中没有媒体轨道');
    }

    final moofs = <Box>[
      for (final b in top)
        if (b.type == 'moof') b,
    ];
    if (moofs.isEmpty) {
      return _corrupt(fileSize, '带分片标记（mvex），但没有找到媒体分片（moof）');
    }

    // 按 track_ID 收集分片样本
    final fragTracks = <int, FragmentTrackSamples>{};
    for (final t in tracks) {
      final id = t.trackId;
      if (id != null && !fragTracks.containsKey(id)) {
        fragTracks[id] = FragmentTrackSamples(id);
      }
    }
    try {
      final read = readFragmentSamples(
        input,
        moofs,
        fragTracks,
        defaults: trexDefaults,
      );
      // 有样本的 trun 找不到归属轨道（tfhd 缺失 / track_ID 与 moov 对不上）：
      // 这些样本无法进入任何输出轨道，修复只能产出缺轨道的文件 → 判损坏。
      if (read.hasDropped) {
        return _corrupt(fileSize, read.description);
      }
    } catch (e) {
      return _corrupt(fileSize, '分片解析失败：${errorMessage(e)}');
    }

    // 取每条轨道的样本信息（首条视频 / 首条音频参与交错距离）
    // 混合文件（moov 采样表非空 + 分片）时，两部分样本合并参与判定。
    _TrackInfo? video;
    _TrackInfo? audio;
    for (final t in tracks) {
      final frag = t.trackId == null ? null : fragTracks[t.trackId];
      if (frag == null || frag.count == 0) continue;
      final classicDts = t.dts ?? const <int>[];
      final classicOff = t.offsets ?? const <int>[];
      if (classicDts.isEmpty) {
        t.samples = frag.count;
        t.dts = frag.dts;
        t.offsets = frag.offsets;
      } else {
        t.samples = classicDts.length + frag.count;
        t.dts = [...classicDts, ...frag.dts];
        t.offsets = [...classicOff, ...frag.offsets];
      }
      if (video == null && t.isVideo) video = t;
      if (audio == null && t.isAudio) audio = t;
    }
    if (video == null && audio == null) {
      return _corrupt(fileSize, '分片 MP4 中没有可读取的媒体样本');
    }

    var maxDist = 0;
    var meanDist = 0;
    var maxSec = 0.0;
    var meanSec = 0.0;
    var videoSec = 0.0;
    var audioSec = 0.0;
    var tailGap = 0.0;
    if (video != null && audio != null) {
      final d = _interleaveDistance(video, audio);
      maxDist = d.max;
      meanDist = d.mean;
      maxSec = d.maxSec;
      meanSec = d.meanSec;
      videoSec = _durationSeconds(video);
      audioSec = _durationSeconds(audio);
      tailGap = _endSeconds(video) - _endSeconds(audio);
    }

    final faststart = moov.start < moofs.first.start;
    final note = StringBuffer('分片（fragmented）MP4（${moofs.length} 个分片）');
    if (video != null && audio != null) {
      note.write(
        ' · 同刻音视频距离：最大 ${formatBytes(maxDist)}、'
        '平均 ${formatBytes(meanDist)}',
      );
      if (maxSec >= _noteSecondsFloor) {
        note.write('（时间错位最大 ${_formatSeconds(maxSec)}）');
      }
      final gapNote = _tailGapNote(tailGap);
      if (gapNote != null) note.write(gapNote);
    } else {
      note.write(' · 单轨文件');
    }
    if (!faststart) note.write('；moov 未前置（faststart）');

    final Mp4Health health;
    if (video != null &&
        audio != null &&
        (maxDist >= interleaveThresholdBytes ||
            maxSec >= interleaveThresholdSeconds)) {
      health = Mp4Health.needsReinterleave;
    } else {
      health = Mp4Health.optimizable;
    }

    final String detail;
    switch (health) {
      case Mp4Health.needsReinterleave:
        detail = '$note（判定阈值 ${formatBytes(interleaveThresholdBytes)} / '
            '${_formatSeconds(interleaveThresholdSeconds)}：'
            '最大距离或时间错位超过任一阈值即视为交错不良；'
            '将无损转换为标准 MP4 并重排音视频）';
      default:
        detail = '$note（可无损转换为标准 MP4，兼容性更好）';
    }

    return InspectReport(
      health: health,
      detail: detail,
      fileSize: fileSize,
      trackCount: tracks.length,
      videoSamples: video?.samples ?? 0,
      audioSamples: audio?.samples ?? 0,
      interleaveMaxBytes: maxDist,
      interleaveMeanBytes: meanDist,
      interleaveMaxSeconds: maxSec,
      interleaveMeanSeconds: meanSec,
      videoSeconds: videoSec,
      audioSeconds: audioSec,
      avTailGapSeconds: tailGap,
      faststart: faststart,
    );
  }

  static InspectReport _corrupt(int size, String message) => InspectReport(
        health: Mp4Health.corrupt,
        detail: message,
        fileSize: size,
        trackCount: 0,
        videoSamples: 0,
        audioSamples: 0,
        interleaveMaxBytes: 0,
        interleaveMeanBytes: 0,
        interleaveMaxSeconds: 0,
        interleaveMeanSeconds: 0,
        faststart: false,
      );

  // ---------------------------------------------------------------- 交错距离

  /// 同时测「字节距离」与「时间错位」。
  ///
  /// 字节距离反映播放器要跳读多远（受码率影响）；时间错位反映音视频在时间轴上
  /// 差了多少（与码率无关）。两者一起用，才能同时兜住高码率与低码率文件。
  ///
  /// **只统计两条轨道时间重叠的区间**。画面比音轨长出来的尾部（或反过来）本来就
  /// 没有对端样本可比 —— 硬拿「最近的音频样本」去配，差值会一路涨到两条轨道的
  /// 时长差。那个差值不代表文件摆放有问题，重排也消不掉（v2.9.3 修复）。
  static ({int max, int mean, double maxSec, double meanSec})
      _interleaveDistance(
    _TrackInfo video,
    _TrackInfo audio,
  ) {
    final vDts = video.dts!;
    final vOff = video.offsets!;
    final aDts = audio.dts!;
    final aOff = audio.offsets!;
    final vn = vDts.length;
    final an = aDts.length;
    final step = vn > _maxSampledVideoSamples ? vn ~/ _maxSampledVideoSamples : 1;

    // 重叠窗口：两边都"有内容"的时间范围。
    final winStart = _startSeconds(video) > _startSeconds(audio)
        ? _startSeconds(video)
        : _startSeconds(audio);
    var winEnd = _endSeconds(video) < _endSeconds(audio)
        ? _endSeconds(video)
        : _endSeconds(audio);
    if (winEnd < winStart) winEnd = winStart;

    // 音频时间轴按 stts 时间序排列，直接按索引取时间做二分查找。
    // 以前先把它物化成 Float64List(an)：PCM 音轨 7600 万样本 ≈ 613 MB，
    // 扫描 / 产物校验各跑一遍 —— 这里改成惰性取值（dts 本身已是惰性序列）。
    final aTs = audio.timescale;
    double aTime(int i) => aDts[i] / aTs;

    var count = 0;
    var max = 0;
    var sum = 0.0;
    var maxSec = 0.0;
    var sumSec = 0.0;
    var vi = 0;
    while (vi < vn) {
      final t = vDts[vi] / video.timescale;
      final off = vOff[vi];
      vi += step;
      // 重叠窗口之外：这一端没有对端样本，不参与距离统计
      if (t < winStart || t > winEnd) continue;
      final j = _lowerBoundTime(an, aTime, t);
      var best = -1;
      var bestSec = -1.0;
      var k = j - 1;
      if (k >= 0 && k < an) {
        best = (off - aOff[k]).abs();
        bestSec = (t - aTime(k)).abs();
      }
      k = j;
      if (k >= 0 && k < an) {
        final d = (off - aOff[k]).abs();
        if (best < 0 || d < best) {
          best = d;
          bestSec = (t - aTime(k)).abs();
        }
      }
      if (best >= 0) {
        if (best > max) max = best;
        sum += best;
        if (bestSec > maxSec) maxSec = bestSec;
        sumSec += bestSec;
        count++;
      }
    }
    final mean = count == 0 ? 0 : (sum / count).toInt();
    return (
      max: max,
      mean: mean,
      maxSec: maxSec,
      meanSec: count == 0 ? 0.0 : sumSec / count,
    );
  }

  /// 轨道起始时间（秒）。常规 MP4 的 dts 从 0 起；分片文件可能带偏移。
  static double _startSeconds(_TrackInfo t) {
    final d = t.dts;
    if (d == null || d.isEmpty) return 0;
    return d.first / t.timescale;
  }

  /// 轨道结束时间（秒）= 起始 + mdhd 时长（缺失时用最后一个样本间隔推算）。
  static double _endSeconds(_TrackInfo t) {
    final d = t.dts;
    if (d == null || d.isEmpty) return 0;
    final start = _startSeconds(t);
    if (t.durationSeconds > 0) return start + t.durationSeconds;
    final last = d.last / t.timescale;
    final prev = d.length > 1 ? d[d.length - 2] / t.timescale : last;
    return last + (last - prev);
  }

  /// 轨道时长（秒）。
  static double _durationSeconds(_TrackInfo t) {
    final end = _endSeconds(t);
    final start = _startSeconds(t);
    return end > start ? end - start : 0.0;
  }

  /// 在有序时间轴（惰性取值）里找第一个 `>= v` 的下标。
  static int _lowerBoundTime(
    int length,
    double Function(int index) timeAt,
    double v,
  ) {
    var lo = 0;
    var hi = length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (timeAt(mid) < v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  // ---------------------------------------------------------------- 解析

  static Box? _firstOf(List<Box> boxes, String type) {
    for (final b in boxes) {
      if (b.type == type) return b;
    }
    return null;
  }

  static _TrackInfo _parseTrack(
    SeekableInput input,
    int index,
    Box trak,
    int fileSize, {
    bool allowEmptyTables = false,
  }) {
    final t = _TrackInfo(index);
    final trakChildren = readBoxes(input, trak.payloadStart, trak.end);

    // tkhd：track_ID（分片按 track_ID 索引）
    final tkhd = _firstOf(trakChildren, 'tkhd');
    if (tkhd != null) {
      final tr = readBytes(input, tkhd.start, tkhd.size < 32 ? tkhd.size : 32);
      if (tr.length >= 24) {
        // v0: track_ID@20(32)；v1: creation/modification 各 64 位，track_ID@28
        t.trackId = tr[8] == 1
            ? (tr.length >= 32 ? u32(tr, 28) : null)
            : u32(tr, 20);
      }
    }

    final mdia = _firstOf(trakChildren, 'mdia');
    if (mdia == null) throw RepairException('trak 缺少 mdia 盒');
    final mdiaChildren = readBoxes(input, mdia.payloadStart, mdia.end);
    final minf = _firstOf(mdiaChildren, 'minf');
    if (minf == null) throw RepairException('mdia 缺少 minf 盒');

    final mdhd = _firstOf(mdiaChildren, 'mdhd');
    if (mdhd == null) throw RepairException('mdia 缺少 mdhd 盒');
    final mdhdRaw = readBytes(input, mdhd.start, mdhd.size);
    if (mdhdRaw.length < 32) throw RepairException('mdhd 盒过小（疑似损坏）');
    final mdhdVer = mdhdRaw[8];
    // v0: timescale@20(32)；v1: creation/modification 各 64 位，timescale@28 仍是 32 位
    t.timescale = mdhdVer == 1 ? u32(mdhdRaw, 28) : u32(mdhdRaw, 20);
    if (t.timescale <= 0) throw RepairException('mdhd timescale 异常');

    final hdlr = _firstOf(mdiaChildren, 'hdlr');
    if (hdlr != null) {
      final hr = readBytes(input, hdlr.start, hdlr.size < 24 ? hdlr.size : 24);
      if (hr.length < 20) throw RepairException('hdlr 盒过小（疑似损坏）');
      final handler = fourcc(hr, 16);
      t.isVideo = handler == 'vide';
      t.isAudio = handler == 'soun';
    }

    final minfChildren = readBoxes(input, minf.payloadStart, minf.end);
    final stbl = _firstOf(minfChildren, 'stbl');
    if (stbl == null) throw RepairException('minf 缺少 stbl 盒');

    _parseStbl(input, t, stbl, fileSize, allowEmptyTables: allowEmptyTables);
    return t;
  }

  /// stsd 里是否出现加密样本描述（`encv` / `enca`）或 `sinf` / `schm` 标记。
  ///
  /// 只读前若干字节做特征匹配：stsd 的完整结构（版本/条目数/每条目的子盒）
  /// 解析成本高，而这里只需要判断"是不是加密轨"，四个字节的 fourcc 足够。
  static bool _isEncryptedSampleDescription(Uint8List stsd) {
    if (stsd.length < 16) return false;
    // stsd: size(4) type(4) version+flags(4) entryCount(4) 之后是各条目
    final count = u32(stsd, 12);
    var pos = 16;
    for (var i = 0; i < count && pos + 8 <= stsd.length; i++) {
      final entrySize = u32(stsd, pos);
      if (entrySize < 8 || pos + entrySize > stsd.length) break;
      final format = String.fromCharCodes(stsd, pos + 4, pos + 8);
      if (format == 'encv' || format == 'enca') return true;
      // 兼容：某些封装把 sinf/schm 直接放在条目里而不改 fourcc
      final entry = String.fromCharCodes(
        stsd.sublist(pos, pos + entrySize).where(
          (c) => c >= 0x20 && c < 0x7f,
        ),
      );
      if (entry.contains('sinf') || entry.contains('schm')) return true;
      pos += entrySize;
    }
    return false;
  }

  static void _parseStbl(
    SeekableInput input,
    _TrackInfo t,
    Box stbl,
    int fileSize, {
    bool allowEmptyTables = false,
  }) {
    final children = readBoxes(input, stbl.payloadStart, stbl.end);

    // 分片 MP4 的 moov 采样表通常为空（empty_moov）：stsz 缺省或 0 个样本 →
    // 视为没有「普通样本」，样本以 moof 为准（由分片路径填充）。
    if (allowEmptyTables) {
      final stszBox = _firstOf(children, 'stsz');
      var empty = stszBox == null;
      if (!empty) {
        final szRaw = readBytes(input, stszBox.start, stszBox.size);
        empty = szRaw.length < 20 || u32(szRaw, 16) == 0;
      }
      if (empty) {
        t.samples = 0;
        t.dts = const [];
        t.offsets = const [];
        return;
      }
    }

    List<int>? sizes;
    List<List<int>>? stsc;
    List<int>? offsets;
    List<int>? sttsCounts;
    List<int>? sttsDeltas;

    for (final b in children) {
      final raw = readBytes(input, b.start, b.size);
      switch (b.type) {
        case 'stsd':
          // 加密轨的样本描述是 encv / enca（内部带 sinf/schm）。这里只做标记，
          // 由调用方决定拒绝修复（绝不产出不可解密的"修好了"）。
          t.encrypted = _isEncryptedSampleDescription(raw);
        case 'stsc':
          stsc = parseStsc(raw);
        case 'stco':
          offsets = parseStco(raw, is64: false);
        case 'co64':
          offsets = parseStco(raw, is64: true);
        case 'stsz':
          sizes = parseStsz(raw, fileSize: fileSize);
        case 'stts':
          final e = parseStts(raw);
          sttsCounts = e.counts;
          sttsDeltas = e.deltas;
        case 'ctts':
          _validateCtts(raw);
      }
    }

    final sz = sizes;
    if (sz == null) throw RepairException('stbl 缺少 stsz 盒');
    final stscE = stsc;
    if (stscE == null) throw RepairException('stbl 缺少 stsc 盒');
    final offs = offsets;
    if (offs == null) throw RepairException('stbl 缺少 stco/co64 盒');
    final counts = sttsCounts;
    if (counts == null) throw RepairException('stbl 缺少 stts 盒');
    final deltas = sttsDeltas!;

    final n = sz.length;
    var total = 0;
    for (final c in counts) {
      total += c;
    }
    if (total != n) throw RepairException('stts 与 stsz 样本数不一致');

    // PCM 音轨（48 kHz、每样本固定时长与大小）动辄几千万个样本。检测侧以前无条件
    // 物化 dts / srcOff 两张全量 List<int>（7600 万样本 ≈ 2 x 613 MB），扫描和
    // 每次修复后的产物校验都会再跑一遍 —— Android 上直接 OOM。与修复侧同一策略：
    // 行程只有一段时 dts 是等差数列、固定大小 + 单块时偏移也是等差数列，用惰性
    // 序列代替（内存 O(1)）。
    final uniformRun = counts.length == 1;
    final List<int> dts;
    final int totalTicks;
    if (uniformRun) {
      final d = deltas[0];
      dts = LazyIntList(n, (i) => i * d);
      totalTicks = n * d;
    } else {
      dts = List<int>.filled(n, 0);
      var idx = 0;
      var acc = 0;
      for (var k = 0; k < counts.length; k++) {
        var c = counts[k];
        final d = deltas[k];
        while (c-- > 0) {
          dts[idx] = acc;
          acc += d;
          idx++;
        }
      }
      totalTicks = acc;
    }

    final List<int> srcOff;
    final uniformSizes = sz is UniformSizes ? sz : null;
    if (uniformSizes != null && offs.length == 1 && stscE.length == 1) {
      // 单块 + 固定样本大小：偏移就是 `块起点 + i × 样本大小`，无需逐样本展开。
      final base = offs[0];
      final step = uniformSizes.value;
      final spc = stscE[0][1];
      if (spc < n) throw RepairException('stsc/stco 与实际样本数不一致');
      if (n > 0) {
        // 偏移单调递增，只需检查最后一个样本的末端是否越界。
        final end = base + n * step;
        if (base < 0 || end > fileSize) {
          throw RepairException('样本数据越界（文件可能被截断）');
        }
      }
      srcOff = LazyIntList(n, (i) => base + i * step);
    } else {
      srcOff = List<int>.filled(n, 0);
      var s = 0;
      var e = 0;
      for (var ci = 0; ci < offs.length; ci++) {
        final chunkNo = ci + 1;
        while (e + 1 < stscE.length && chunkNo >= stscE[e + 1][0]) {
          e++;
        }
        final spc = stscE[e][1];
        var o = offs[ci];
        for (var k = 0; k < spc; k++) {
          if (s >= n) {
            // 末块声明多于实际样本：流式录制 / 被截断的文件很常见，
            // 多出来的样本号没有数据可指 —— 截断即可，不必判整份文件损坏。
            if (ci == offs.length - 1) break;
            throw RepairException('stsc/stco 与实际样本数不一致');
          }
          srcOff[s] = o;
          o += sz[s];
          s++;
        }
      }
      if (s != n) throw RepairException('stsc/stco 与实际样本数不一致');

      for (var i = 0; i < n; i++) {
        if (sz[i] < 0) throw RepairException('样本大小异常');
        final end = srcOff[i] + sz[i];
        if (srcOff[i] < 0 || end > fileSize) {
          throw RepairException('样本数据越界（文件可能被截断）');
        }
      }
    }

    t.samples = n;
    t.dts = dts;
    t.offsets = srcOff;
    t.durationSeconds = totalTicks / t.timescale;
  }

  /// ctts 结构硬检查：盒长与条目数自洽性（检测"corrupted CTTS"一类问题的前半段）。
  /// 结构上不可能成立的 ctts 直接判为损坏；通过的 ctts 不做值层面校验。
  static void _validateCtts(Uint8List raw) {
    if (raw.length < 16) throw RepairException('ctts 盒过小（疑似损坏）');
    final cnt = u32(raw, 12);
    if (cnt == 0) throw RepairException('ctts 表为空（疑似损坏）');
    final need = 16 + cnt * 8;
    if (need > raw.length) throw RepairException('ctts 表长度异常（疑似损坏）');
  }

  // ---------------------------------------------------------------- 表解析
}

class _TrackInfo {
  _TrackInfo(this.index);

  final int index;

  /// tkhd 里的 track_ID（分片路径用来关联 moof/traf）。
  int? trackId;
  int timescale = 0;
  bool isVideo = false;
  bool isAudio = false;
  int samples = 0;
  List<int>? dts;
  List<int>? offsets;

  /// 轨道媒体时长（秒，由 stts 累计 / timescale 得到）。
  ///
  /// 交错距离要判断「两条轨道在时间轴上重叠到哪」，没有它就分不清
  /// 「尾部没有音频」和「音频被摆到很远的地方」。
  double durationSeconds = 0;

  /// 该轨道是否加密（stsd 里是 `encv` / `enca`，或带 `sinf`/`schm`）。
  ///
  /// 加密轨的样本是密文：本工具不做解密，硬"修复"只会产出**不可播放**的产物，
  /// 而且 moov 重建会丢掉 `pssh`，用户拿到的文件连原 DRM 信息都没了。
  bool encrypted = false;
}
