/// 采样表（stbl 子盒）的共用解析器。
///
/// 检测（[Mp4Inspect]）与修复（[Mp4Repair]）必须对同一份文件得出**完全相同**的
/// 样本表；以前两边各写一套，边界检查与错误文案稍有出入，就成了两套独立解释。
/// 这里只保留一份：越界、巨大计数、表结构异常都在这里判掉。
library;

import 'dart:collection';
import 'dart:typed_data';

import 'binary.dart';
import 'boxes.dart';

/// 解析 stsc（sample-to-chunk）：`[firstChunk, samplesPerChunk, descIndex]`。
List<List<int>> parseStsc(Uint8List raw) {
  if (raw.length < 16) throw RepairException('stsc 盒过小（疑似损坏）');
  final cnt = u32AsInt(raw, 12);
  if (cnt <= 0) throw RepairException('stsc 表为空');
  checkTableFits(raw, cnt, 12, 16, 'stsc');
  final out = List<List<int>>.generate(cnt, (_) => List<int>.filled(3, 0));
  var p = 16;
  for (var i = 0; i < cnt; i++) {
    out[i][0] = u32(raw, p);
    out[i][1] = u32(raw, p + 4);
    out[i][2] = u32(raw, p + 8);
    p += 12;
  }
  for (var i = 1; i < cnt; i++) {
    if (out[i][0] <= out[i - 1][0]) throw RepairException('stsc 表异常');
  }
  return out;
}

/// 解析 stco / co64（chunk 偏移）。
List<int> parseStco(Uint8List raw, {required bool is64}) {
  if (raw.length < 16) throw RepairException('stco 盒过小（疑似损坏）');
  final cnt = u32AsInt(raw, 12);
  checkTableFits(raw, cnt, is64 ? 8 : 4, 16, is64 ? 'co64' : 'stco');
  final out = List<int>.filled(cnt, 0);
  var p = 16;
  for (var i = 0; i < cnt; i++) {
    out[i] = is64 ? u64(raw, p) : u32(raw, p);
    p += is64 ? 8 : 4;
  }
  return out;
}

/// 解析 stsz（样本大小）。
///
/// **uniform 形式返回惰性视图，不再展开成逐样本数组**（v2.9.10）。
///
/// 20 字节的 stsz 盒可以声明上亿个样本，PCM 音轨尤其常见：48 kHz × 4 字节
/// ≈ 每秒 4.8 万样本，26 分钟的片子就有 7600 万。按 8 字节/项展开要 613 MB ——
/// Android 上直接 OOM，桌面上反复 GC 卡死。惰性视图的 `length` 是真实样本数，
/// 但内存只有 O(1)：每次取值都返回同一个固定大小。
///
/// 调用方照旧当 `List<int>` 用（`length` / `[]` / `isEmpty` 全部有效），
/// 只有真正需要物化时才 `List<int>.of(...)`。
///
/// 注意：**不要加「样本数上限」来防大表**（v2.9.9 就是这么做的，结果把
/// 正常 PCM 音轨判成了损坏）。真伪判断靠下面两条字节校验即可。
///
/// [fileSize] 给出时，uniform 形式还要校验「样本数 × 固定大小 ≤ 文件字节数」：
/// 这条分支一个逐样本条目都不占，`checkTableFits` 的字节校验对它无效。
List<int> parseStsz(Uint8List raw, {int? fileSize}) {
  if (raw.length < 20) throw RepairException('stsz 盒过小（疑似损坏）');
  final uniform = u32(raw, 12);
  final cnt = u32AsInt(raw, 16);
  if (cnt < 0) throw RepairException('stsz 样本数为负（疑似损坏）');

  if (uniform != 0) {
    // 固定大小：样本总数 × 大小必须装得进文件，否则是坏值。
    // 这条比"样本数上限"更有意义 —— 它同时挡住「4 字节样本 × 20 亿」
    // 和「巨大样本 × 少量」两种垃圾值。
    if (fileSize != null && cnt > 0 && cnt > fileSize ~/ uniform) {
      throw RepairException('stsz 表长度异常（疑似损坏）');
    }
    return UniformSizes(uniform, cnt);
  }

  checkTableFits(raw, cnt, 4, 20, 'stsz');
  final out = List<int>.filled(cnt, 0);
  var p = 20;
  for (var i = 0; i < cnt; i++) {
    out[i] = u32(raw, p);
    p += 4;
  }
  return out;
}

/// stsz 固定大小形式的惰性视图：`length` 是真实样本数，内存 O(1)。
///
/// 只读 —— 引擎里没有任何地方写回 stsz（重建 moov 时由 `_buildStsz` 重新生成）。
class UniformSizes extends ListBase<int> {
  UniformSizes(this._value, this._length);

  final int _value;
  final int _length;

  /// 唯一样本大小。
  int get value => _value;

  @override
  int get length => _length;

  @override
  set length(int newLength) => throw UnsupportedError('stsz 惰性视图是只读的');

  @override
  int operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _value;
  }

  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('stsz 惰性视图是只读的');
}

/// 只读的惰性整数序列：由 [valueAt] 按索引算值，不占逐样本内存。
///
/// 修复 PCM 音轨时，`dts` / `srcOffsets` / `descIdx` 若都物化成 `List<int>`，
/// 7670 万个样本 × 3 × 8 字节 ≈ 1.8 GB —— Android 直接 OOM。这些序列在 PCM
/// 轨上其实都是「等差」或「常量」，用算的即可（O(1) 内存）。
class LazyIntList extends ListBase<int> {
  LazyIntList(this.length, this._valueAt);

  @override
  final int length;

  final int Function(int index) _valueAt;

  @override
  int operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _valueAt(index);
  }

  @override
  set length(int newLength) => throw UnsupportedError('惰性序列是只读的');

  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('惰性序列是只读的');
}

/// 解析 stts（解码时长）：行程编码展开成 `counts × deltas`。
({List<int> counts, List<int> deltas}) parseStts(Uint8List raw) {
  if (raw.length < 16) throw RepairException('stts 盒过小（疑似损坏）');
  final cnt = u32AsInt(raw, 12);
  checkTableFits(raw, cnt, 8, 16, 'stts');
  final counts = List<int>.filled(cnt, 0);
  final deltas = List<int>.filled(cnt, 0);
  var p = 16;
  for (var i = 0; i < cnt; i++) {
    counts[i] = u32(raw, p);
    deltas[i] = u32(raw, p + 4);
    p += 8;
  }
  return (counts: counts, deltas: deltas);
}
