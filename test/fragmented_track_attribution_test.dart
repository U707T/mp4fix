import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/output_target.dart';
import 'package:mp4fix/src/engine/engine.dart';

/// 分片 MP4「traf 样本无法归属轨道」的回归（审计 🔴）。
///
/// 事故：`_readTraf` 只把 `trun` 样本写进「已登记 track_ID」的容器，`tfhd`
/// 缺失或 track_ID 与 moov 的 trak 对不上时直接跳过。修复侧因此丢掉整条轨道，
/// 却仍然报「修复成功」并就地覆盖原片 —— 典型产物是「只有画面、没有声音」，
/// 原音轨随后不可恢复。这里钉死四条不变式：
///  1. 检测：只要存在无法归属的样本就判 `corrupt`，不再只看"还剩一条有样轨"；
///  2. 修复：在写任何字节之前抛 `RepairException`（输出 sink 必须为空）；
///  3. 产物校验：输出轨道数少于引擎解析到的轨道数时拒绝落位；
///  4. 正常分片文件不受影响（对照组）。
void main() {
  File fixture(String name) => File('test/fixtures/$name');

  /// 找到全部 `moof > traf > tfhd` 的绝对偏移与 track_ID。
  List<({int offset, int trackId})> tfhdsOf(Uint8List bytes) {
    final input = BytesSeekableInput(bytes);
    try {
      final top = readBoxes(input, 0, bytes.length);
      final out = <({int offset, int trackId})>[];
      for (final moof in top.where((b) => b.type == 'moof')) {
        for (final traf
            in readBoxes(input, moof.payloadStart, moof.end)
                .where((b) => b.type == 'traf')) {
          for (final tfhd
              in readBoxes(input, traf.payloadStart, traf.end)
                  .where((b) => b.type == 'tfhd')) {
            // tfhd: size(4) type(4) version+flags(4) track_ID(4)
            out.add((offset: tfhd.start, trackId: u32(bytes, tfhd.start + 12)));
          }
        }
      }
      return out;
    } finally {
      input.close();
    }
  }

  /// 基于 `fragmented.mp4` 构造「音频 traf 的 track_ID 对不上 moov」的夹具。
  ///
  /// [dropTfhd] 为 true 时把 tfhd 的类型改掉，模拟「tfhd 缺失 / 解析不出」。
  Uint8List brokenAttribution({bool dropTfhd = false}) {
    final bytes = Uint8List.fromList(fixture('fragmented.mp4').readAsBytesSync());
    final audio = tfhdsOf(bytes).where((t) => t.trackId == 2).toList();
    expect(audio, isNotEmpty, reason: '夹具里应当有音频 traf');
    for (final t in audio) {
      if (dropTfhd) {
        // 改 fourcc：引擎不再识别为 tfhd → trackId 保持 null
        const unknown = 'tfxX';
        for (var i = 0; i < 4; i++) {
          bytes[t.offset + 4 + i] = unknown.codeUnitAt(i);
        }
      } else {
        // 改 track_ID 2 → 99（moov 里没有 99 号轨道）
        final o = t.offset + 12;
        bytes[o] = 0;
        bytes[o + 1] = 0;
        bytes[o + 2] = 0;
        bytes[o + 3] = 99;
      }
    }
    return bytes;
  }

  InspectReport inspectBytes(Uint8List bytes) {
    final input = BytesSeekableInput(bytes);
    try {
      return Mp4Inspect.inspect(input);
    } finally {
      input.close();
    }
  }

  RepairStats repairBytes(Uint8List bytes, SyncSink sink) {
    final input = BytesSeekableInput(bytes);
    try {
      return Mp4Repair.repair(input, sink);
    } finally {
      input.close();
    }
  }

  for (final dropTfhd in [false, true]) {
    final label = dropTfhd ? 'tfhd 缺失' : 'tfhd track_ID 与 moov 对不上';
    test('检测：$label → 判损坏且给出轨道/样本数', () {
      final report = inspectBytes(brokenAttribution(dropTfhd: dropTfhd));
      expect(report.health, Mp4Health.corrupt, reason: report.detail);
      expect(report.detail, contains('无法归属'), reason: report.detail);
      expect(report.detail, contains('样本'), reason: report.detail);
    });

    test('修复：$label → 写任何字节之前失败（不产出半成品）', () {
      final sink = BytesSyncSink();
      expect(
        () => repairBytes(brokenAttribution(dropTfhd: dropTfhd), sink),
        throwsA(isA<RepairException>()),
      );
      expect(
        sink.length,
        0,
        reason: '轨道无法归属时必须在解析阶段抛错，一个字节都不能写出去',
      );
    });
  }

  test('产物校验：输出轨道数少于引擎解析到的轨道数 → 拒绝落位', () {
    final invalid = validateRepairOutput(
      fixture('good.mp4'),
      expectedTrackCount: 3,
    );
    expect(invalid, isNotNull);
    expect(invalid, contains('轨道数'), reason: invalid);
  });

  test('产物校验：轨道数一致 → 通过（对照组，不误伤正常产物）', () {
    expect(
      validateRepairOutput(fixture('good.mp4'), expectedTrackCount: 2),
      isNull,
    );
  });

  test('正常分片夹具：检测/修复不受影响（对照组）', () {
    final bytes = fixture('fragmented.mp4').readAsBytesSync();
    final report = inspectBytes(bytes);
    expect(report.health, isNot(Mp4Health.corrupt), reason: report.detail);
    expect(report.trackCount, 2);

    final sink = BytesSyncSink();
    final stats = repairBytes(bytes, sink);
    expect(stats.trackCount, 2, reason: '两条轨道的样本都要写进产物');
    expect(sink.length, stats.outputBytes);
  });
}
