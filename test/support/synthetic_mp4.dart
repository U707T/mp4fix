import 'dart:typed_data';

/// 合成「经典（非分片）MP4」字节，用于构造大样本数 / 固定样本表的夹具。
///
/// 刻意不依赖被测引擎：只按 ISO/IEC 14496-12 手写盒子。当前支持：
///  - 1 条视频轨（固定样本大小、单 stts 行程、单块）+ 1 条音频轨；
///  - 音频轨可用「固定样本大小 + 单块」形式声明任意多（百万级）样本 ——
///    检测/修复侧必须用惰性视图处理，不能为每个样本分配内存。
///
/// 供 `flutter test` 与本地纯 Dart 验证脚本共用（本文件不 import Flutter）。
class SyntheticMp4 {
  SyntheticMp4({
    required this.audioSamples,
    this.audioSampleSize = 1,
    this.audioTimescale = 48000,
    this.audioDelta = 1,
    this.videoSamples = 120,
    this.videoSampleSize = 1,
    this.videoTimescale = 30000,
    this.videoDelta = 1000,
    this.videoFirst = true,
    this.audioUniformTable = true,
  });

  final int audioSamples;
  final int audioSampleSize;
  final int audioTimescale;
  final int audioDelta;
  final int videoSamples;
  final int videoSampleSize;
  final int videoTimescale;
  final int videoDelta;

  /// 视频样本是否摆放在音频样本之前（影响交错距离的符号，不影响断言）。
  final bool videoFirst;

  /// 音频 stsz 是否用固定大小形式（uniform）；false 时逐样本写出。
  final bool audioUniformTable;

  Uint8List build() {
    final ftyp = _box('ftyp', [
      ..._ascii('isom'),
      ..._u32(512),
      ..._ascii('isom'),
      ..._ascii('iso2'),
      ..._ascii('avc1'),
      ..._ascii('mp41'),
    ]);

    // 先用占位偏移算 moov 长度（长度与偏移值无关 —— 都是 4 字节 stco）。
    final moovLen = _moov(0, 0).length;
    final mdatPayloadStart = ftyp.length + moovLen + 8;
    final audioBytes = audioSamples * audioSampleSize;
    final videoBytes = videoSamples * videoSampleSize;
    final videoStart = videoFirst ? mdatPayloadStart : mdatPayloadStart + audioBytes;
    final audioStart = videoFirst ? mdatPayloadStart + videoBytes : mdatPayloadStart;

    final moov = _moov(audioStart, videoStart);
    assert(
      moov.length == moovLen,
      'moov 长度必须与占位版本一致（$moovLen → ${moov.length}）',
    );

    final mdatPayloadLength = audioBytes + videoBytes;
    final mdat = Uint8List(8 + mdatPayloadLength);
    final view = ByteData.sublistView(mdat);
    view.setUint32(0, mdat.length);
    for (var i = 0; i < 4; i++) {
      mdat[4 + i] = 'mdat'.codeUnitAt(i);
    }
    // 样本字节本身内容不重要（时间戳/偏移才是检测关心的），保持全 0。

    final out = BytesBuilder(copy: false)
      ..add(ftyp)
      ..add(moov)
      ..add(mdat);
    return out.takeBytes();
  }

  // -------------------------------------------------------------- moov

  Uint8List _moov(int audioStart, int videoStart) {
    final mvhd = _fullBox('mvhd', 0, 0, [
      ..._u32(0), // creation_time
      ..._u32(0), // modification_time
      ..._u32(1000), // timescale
      ..._u32(0), // duration（检测不依赖 mvhd duration）
      ..._u32(0x00010000), // rate
      ..._u16(0x0100), // volume
      ..._u16(0), // reserved
      ..._u32(0),
      ..._u32(0),
      ..._matrix(),
      ...List<int>.filled(24, 0), // pre_defined
      ..._u32(3), // next_track_ID
    ]);
    final video = _trak(
      trackId: 1,
      timescale: videoTimescale,
      duration: videoSamples * videoDelta,
      isVideo: true,
      samples: videoSamples,
      sampleSize: videoSampleSize,
      delta: videoDelta,
      chunkOffset: videoStart,
    );
    final audio = _trak(
      trackId: 2,
      timescale: audioTimescale,
      duration: audioSamples * audioDelta,
      isVideo: false,
      samples: audioSamples,
      sampleSize: audioSampleSize,
      delta: audioDelta,
      chunkOffset: audioStart,
      uniformTable: audioUniformTable,
    );
    return _box('moov', [...mvhd, ...video, ...audio]);
  }

  Uint8List _trak({
    required int trackId,
    required int timescale,
    required int duration,
    required bool isVideo,
    required int samples,
    required int sampleSize,
    required int delta,
    required int chunkOffset,
    bool uniformTable = true,
  }) {
    final tkhd = _fullBox('tkhd', 0, 0x000003, [
      ..._u32(0),
      ..._u32(0),
      ..._u32(trackId),
      ..._u32(0), // reserved
      ..._u32(duration),
      ..._u32(0),
      ..._u32(0), // reserved
      ..._u16(0), // layer
      ..._u16(0), // alternate_group
      ..._u16(isVideo ? 0 : 0x0100), // volume
      ..._u16(0), // reserved
      ..._matrix(),
      ..._u32(isVideo ? 640 << 16 : 0), // width
      ..._u32(isVideo ? 360 << 16 : 0), // height
    ]);
    final mdhd = _fullBox('mdhd', 0, 0, [
      ..._u32(0),
      ..._u32(0),
      ..._u32(timescale),
      ..._u32(duration),
      ..._u16(0x55c4), // language = und
      ..._u16(0),
    ]);
    final hdlr = _fullBox('hdlr', 0, 0, [
      ..._u32(0), // pre_defined
      ..._ascii(isVideo ? 'vide' : 'soun'),
      ...List<int>.filled(12, 0), // reserved
      0, // name（空字符串，含结尾 NUL）
    ]);
    final stts = _fullBox('stts', 0, 0, [
      ..._u32(1), // entry_count
      ..._u32(samples),
      ..._u32(delta),
    ]);
    final stsc = _fullBox('stsc', 0, 0, [
      ..._u32(1), // entry_count
      ..._u32(1), // first_chunk
      ..._u32(samples), // samples_per_chunk
      ..._u32(1), // sample_description_index
    ]);
    final stsz = uniformTable
        ? _fullBox('stsz', 0, 0, [
            ..._u32(sampleSize), // sample_size（非 0 = 固定）
            ..._u32(samples),
          ])
        : _fullBox('stsz', 0, 0, [
            ..._u32(0),
            ..._u32(samples),
            for (var i = 0; i < samples; i++) ..._u32(sampleSize),
          ]);
    final stco = _fullBox('stco', 0, 0, [
      ..._u32(1), // entry_count
      ..._u32(chunkOffset),
    ]);
    final stbl = _box('stbl', [...stts, ...stsc, ...stsz, ...stco]);
    final minf = _box('minf', stbl);
    final mdia = _box('mdia', [...mdhd, ...hdlr, ...minf]);
    return _box('trak', [...tkhd, ...mdia]);
  }

  // -------------------------------------------------------------- helpers

  static List<int> _matrix() => [
    ..._u32(0x00010000), ..._u32(0), ..._u32(0),
    ..._u32(0), ..._u32(0x00010000), ..._u32(0),
    ..._u32(0), ..._u32(0), ..._u32(0x40000000),
  ];

  static List<int> _ascii(String s) => [for (final c in s.codeUnits) c];

  static List<int> _u16(int v) => [(v >> 8) & 0xFF, v & 0xFF];

  static List<int> _u32(int v) => [
    (v >> 24) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 8) & 0xFF,
    v & 0xFF,
  ];

  static Uint8List _box(String type, List<int> payload) {
    final size = 8 + payload.length;
    return Uint8List.fromList([..._u32(size), ..._ascii(type), ...payload]);
  }

  static Uint8List _fullBox(
    String type,
    int version,
    int flags,
    List<int> payload,
  ) => _box(type, [
    version & 0xFF,
    (flags >> 16) & 0xFF,
    (flags >> 8) & 0xFF,
    flags & 0xFF,
    ...payload,
  ]);
}
