import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/engine/engine.dart';

/// 加密（DRM）MP4 必须被**拒绝**，不能产出「修复成功」的不可播放产物。
///
/// 事故：`stsd` 是 `encv`/`enca` 的加密文件，旧实现照样判 ok、照样"修复"，
/// 而重建 moov 会丢掉 `pssh` —— 用户拿到一个打不开的文件，还以为修好了。
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mp4fix-drm'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  /// 把 good.mp4 里 stsd 的第一个样本描述 fourcc 改成 [format]。
  File patched(String name, String format) {
    final bytes = File('test/fixtures/good.mp4').readAsBytesSync();
    final data = Uint8List.fromList(bytes);
    // 找 stsd 盒：size(4) 'stsd' version+flags(4) entryCount(4) entrySize(4) fourcc(4)
    final marker = 'stsd'.codeUnits;
    var found = -1;
    for (var i = 0; i + 4 <= data.length; i++) {
      if (data[i] == marker[0] &&
          data[i + 1] == marker[1] &&
          data[i + 2] == marker[2] &&
          data[i + 3] == marker[3]) {
        found = i;
        break;
      }
    }
    expect(found, greaterThan(0), reason: '夹具里必须有 stsd');
    final entryFourcc = found + 12; // 'stsd' 后 version+flags(4) + entryCount(4)
    // 布局：stsd(4) ver+flags(4) count(4) entrySize(4) fourcc(4)
    final fourccAt = entryFourcc + 4;
    expect(
      String.fromCharCodes(data.sublist(fourccAt, fourccAt + 4)),
      anyOf('avc1', 'mp4a'),
      reason: '偏移算错了',
    );
    final repl = format.codeUnits;
    for (var i = 0; i < 4; i++) {
      data[fourccAt + i] = repl[i];
    }
    final f = File('${dir.path}/$name')..writeAsBytesSync(data);
    return f;
  }

  test('encv 视频轨 → inspect 判 unsupported', () {
    final f = patched('encv.mp4', 'encv');
    final input = FileSeekableInput(f);
    try {
      final report = Mp4Inspect.inspect(input);
      expect(
        report.health,
        Mp4Health.unsupported,
        reason: '加密文件不能被判成"可修复"',
      );
      expect(report.detail, contains('加密'));
    } finally {
      input.close();
    }
  });

  test('enca 音频轨 → repair 抛错，不产出产物', () {
    final f = patched('enca.mp4', 'enca');
    final out = File('${dir.path}/out.mp4');
    final input = FileSeekableInput(f);
    final sink = FileSyncSink(out.openSync(mode: FileMode.write));
    try {
      expect(
        () => Mp4Repair.repair(input, sink),
        throwsA(
          predicate(
            (e) => e.toString().contains('加密'),
            '应当明确说明不支持加密文件',
          ),
        ),
      );
    } finally {
      sink.close();
      input.close();
    }
  });
}
