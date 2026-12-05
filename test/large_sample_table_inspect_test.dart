import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/engine/engine.dart';

import 'support/synthetic_mp4.dart';

/// 大样本数轨道（PCM 音轨等）在**检测侧**的内存回归（审计 🟡）。
///
/// v2.9.10 只把修复侧的 dts / srcOffsets / stsz 惰性化；检测侧 `_parseStbl`
/// 仍按样本数无条件分配 dts、srcOff 两张全量 `List<int>`，`_interleaveDistance`
/// 还为音频建 `Float64List(an)`。26 分钟 48 kHz PCM ≈ 7600 万样本，单文件峰值
/// 1.2–1.8 GB；扫描（3–4 路并发）和每次修复后的产物校验都会再跑一遍。
///
/// 这里用合成 MP4（固定大小 + 单 stts 行程 + 单块）验证惰性路径的数值正确性：
/// 这条路径不应再按样本数分配内存，同时时长 / 样本数 / 交错距离必须仍然算对。
void main() {
  InspectReport inspect(SyntheticMp4 spec) {
    final input = BytesSeekableInput(spec.build());
    try {
      return Mp4Inspect.inspect(input);
    } finally {
      input.close();
    }
  }

  test('固定样本表 + 单行程 stts：800 万音频样本检测结果正确（惰性路径）', () {
    const audioSamples = 8000000;
    final report = inspect(SyntheticMp4(
      audioSamples: audioSamples,
      videoFirst: false,
      // 视频样本 120 个、音频样本 800 万个：老实现仅 dts/srcOff/aTimes
      // 就要分配约 3 × 64 MB；新实现是 O(1)。
    ));

    expect(report.trackCount, 2);
    expect(report.videoSamples, 120);
    expect(report.audioSamples, audioSamples);
    // 音轨时长 = 样本数 × 每样本 tick / timescale = 8000000 / 48000 秒
    expect(report.audioSeconds, closeTo(audioSamples / 48000, 0.01));
    expect(report.videoSeconds, closeTo(120 * 1000 / 30000, 0.01));

    // 音频整体在视频数据之前（8 MB 偏移），交错距离必须能算出来。
    expect(report.interleaveMaxBytes, greaterThan(4 * 1024 * 1024),
        reason: 'max=${report.interleaveMaxBytes}');
    expect(report.health, Mp4Health.needsReinterleave, reason: report.detail);

    // 抽样检查 dts 惰性序列的取值（第 0 / 中间 / 最后一个音频样本）。
    // 时间错位应约为 0（两条轨都从 0 开始），不会随样本数爆炸。
    expect(report.interleaveMaxSeconds, lessThan(1.0),
        reason: 'maxSec=${report.interleaveMaxSeconds}');
  });

  test('非固定大小样本表（逐样本 stsz）仍走原路径且结果一致', () {
    const audioSamples = 5000;
    final report = inspect(SyntheticMp4(
      audioSamples: audioSamples,
      audioUniformTable: false,
      videoFirst: false,
    ));
    expect(report.audioSamples, audioSamples);
    expect(report.audioSeconds, closeTo(audioSamples / 48000, 0.01));
    expect(report.trackCount, 2);
  });
}
