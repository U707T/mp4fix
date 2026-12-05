import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/engine/engine.dart';
import 'package:mp4fix/src/engine/sample_tables.dart';

/// 引擎加固回归（RC 复查遗留项）：
/// 损坏文件里的"巨大表计数"必须被判为损坏/抛可捕获的异常，
/// 而不是按计数分配超大数组（OutOfMemoryError 属于 Error，`catch (Exception)` 接不住，
/// 会直接把调用线程打崩）。
void main() {
  File fixture(String name) => File('test/fixtures/$name');

  /// 找到 moov > trak > mdia > minf > stbl > stsz 的绝对偏移。
  int findStszOffset(Uint8List bytes) {
    final input = BytesSeekableInput(bytes);
    try {
      final top = readBoxes(input, 0, bytes.length);
      final moov = top.firstWhere((b) => b.type == 'moov');
      final moovChildren = readBoxes(input, moov.payloadStart, moov.end);
      for (final trak in moovChildren.where((b) => b.type == 'trak')) {
        final trakChildren = readBoxes(input, trak.payloadStart, trak.end);
        final mdia = trakChildren.firstWhere((b) => b.type == 'mdia');
        final mdiaChildren = readBoxes(input, mdia.payloadStart, mdia.end);
        final minf = mdiaChildren.firstWhere((b) => b.type == 'minf');
        final minfChildren = readBoxes(input, minf.payloadStart, minf.end);
        final stbl = minfChildren.firstWhere((b) => b.type == 'stbl');
        for (final b in readBoxes(input, stbl.payloadStart, stbl.end)) {
          if (b.type == 'stsz') return b.start;
        }
      }
    } finally {
      input.close();
    }
    fail('夹具里未找到 stsz 盒');
  }

  /// 把 stsz 的 sample_count（盒内偏移 +16）改成 0x7FFFFFFF。
  Uint8List corruptStszCount(String name) {
    final bytes = fixture(name).readAsBytesSync();
    final stsz = findStszOffset(bytes);
    bytes[stsz + 16] = 0x7F;
    bytes[stsz + 17] = 0xFF;
    bytes[stsz + 18] = 0xFF;
    bytes[stsz + 19] = 0xFF;
    return bytes;
  }

  test('损坏的 stsz 计数：检测判为损坏（不崩溃 / 不 OOM）', () {
    final input = BytesSeekableInput(corruptStszCount('good.mp4'));
    try {
      final report = Mp4Inspect.inspect(input);
      expect(report.health, Mp4Health.corrupt, reason: report.detail);
      expect(report.detail, contains('长度异常'), reason: report.detail);
    } finally {
      input.close();
    }
  });

  test('损坏的 stsz 计数：修复抛 RepairException（不崩溃 / 不 OOM）', () {
    final input = BytesSeekableInput(corruptStszCount('bad_interleave.mp4'));
    final sink = BytesSyncSink();
    try {
      expect(
        () => Mp4Repair.repair(input, sink),
        throwsA(isA<RepairException>()),
      );
    } finally {
      input.close();
    }
  });

  test('表长度自洽：正常文件仍然通过', () {
    final input = BytesSeekableInput(fixture('good.mp4').readAsBytesSync());
    try {
      expect(Mp4Inspect.inspect(input).health, Mp4Health.ok);
    } finally {
      input.close();
    }
  });

  test('mdat 头部长度必须跟随布局：co64 布局固定 16 字节大头部', () {
    expect(Mp4Repair.mdatHeaderLength(useCo64: false), 8);
    expect(
      Mp4Repair.mdatHeaderLength(useCo64: true),
      16,
      reason:
          'co64 布局的偏移基准按 16 字节头部计算；'
          'payload 本身不足 4 GiB 时也不能退回 8 字节，否则所有样本偏移早 8 字节',
    );
  });

  test('固定大小样本表：精确边界通过，超出文件范围即拒绝', () {
    final raw = Uint8List(20);
    final fields = ByteData.sublistView(raw);
    fields.setUint32(12, 4);
    fields.setUint32(16, 3);
    expect(parseStsz(raw, fileSize: 12), [4, 4, 4]);
    expect(() => parseStsz(raw, fileSize: 11), throwsA(isA<RepairException>()));
  });

  // v2.9.9 的加固把 PCM 音轨误判成「损坏」：48 kHz × 4 字节的固定样本表，
  // 26 分钟就有 7600 万个样本，超过 2000 万的硬上限 → 直接报
  // 「stsz 样本数超过当前实现的内存预算」。真实片库里 27 个文件命中 13 个。
  test('固定大小样本表：PCM 音轨的超大样本数不再被误判为损坏', () {
    final raw = Uint8List(20);
    final fields = ByteData.sublistView(raw);
    // 4 字节/样本、7670 万个样本 ≈ 307 MB 载荷，放在 1 GB 文件里完全合法
    fields.setUint32(12, 4);
    fields.setUint32(16, 76705792);

    final sizes = parseStsz(raw, fileSize: 1086951131);
    expect(sizes.length, 76705792, reason: '样本数必须原样保留');
    expect(sizes[0], 4);
    expect(sizes[sizes.length - 1], 4, reason: '任意位置都取到同一个固定大小');

    // 关键：不能物化成 7600 万个 8 字节整数（那是 613 MB）
    expect(
      sizes,
      isA<UniformSizes>(),
      reason: '固定大小必须走惰性视图，否则 Android 上直接 OOM',
    );
  });

  test('固定大小样本表：载荷超过文件大小的仍判损坏', () {
    final raw = Uint8List(20);
    final fields = ByteData.sublistView(raw);
    fields.setUint32(12, 4);
    fields.setUint32(16, 1000000);
    // 400 万字节载荷塞不进 100 字节的文件
    expect(() => parseStsz(raw, fileSize: 100), throwsA(isA<RepairException>()));
  });

  test('惰性视图：越界读取抛 RangeError，不静默返回固定值', () {
    final raw = Uint8List(20);
    final fields = ByteData.sublistView(raw);
    fields.setUint32(12, 4);
    fields.setUint32(16, 3);
    final sizes = parseStsz(raw, fileSize: 12);
    expect(() => sizes[3], throwsRangeError);
    expect(() => sizes[-1], throwsRangeError);
  });

  test('正常分片夹具：预算按所有分片累计，精确边界通过', () {
    final input = BytesSeekableInput(
      fixture('fragmented.mp4').readAsBytesSync(),
    );
    try {
      final top = readBoxes(input, 0, input.size);
      final moofs = top.where((b) => b.type == 'moof').toList();
      final moov = top.singleWhere((b) => b.type == 'moov');
      final defaults = parseTrexDefaults(
        input,
        readBoxes(input, moov.payloadStart, moov.end),
      );
      int parse(int limit) {
        final tracks = {
          for (final id in defaults.keys) id: FragmentTrackSamples(id),
        };
        readFragmentSamples(
          input,
          moofs,
          tracks,
          defaults: defaults,
          maxSamples: limit,
        );
        return tracks.values.fold<int>(0, (n, t) => n + t.count);
      }

      final count = parse(1000);
      expect(count, greaterThan(1));
      expect(parse(count), count);
      expect(() => parse(count - 1), throwsA(isA<RepairException>()));
    } finally {
      input.close();
    }
  });
}
