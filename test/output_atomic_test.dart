import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mp4fix/src/app/models.dart';
import 'package:mp4fix/src/app/output_target.dart';

/// 桌面落位原子性 + Windows 文件名清洗。
///
/// 落位是**不可逆**操作：旧实现「原文件改名成 .mp4fix-bak → 把 tmp 移入」，
/// 跨卷时中间窗口长达几十秒到几分钟，期间进程被杀就只剩 `.bak` + 半截目标，
/// 而启动清理还会把 tmp 里完整的新产物删掉。这里钉死新语义：
///  1. 产物先在目标同目录写成 `.mp4fix-part`，最后两次同目录 rename；
///  2. 任何时刻至少有一份完整文件（正式名或 .bak 之一）；
///  3. 已有 .bak 时让位成 .bak.old-*，绝不无条件删旧备份。
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mp4fix-atomic'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('落位原子性', () {
    test('同名覆盖后：新内容就位、无 part、无 bak', () async {
      File('${dir.path}/a.mp4').writeAsStringSync('old');
      final src = File('${dir.path}/tmp-src')..writeAsStringSync('new');

      await DirectoryOutputTarget(dir).save(src, 'a.mp4');

      expect(File('${dir.path}/a.mp4').readAsStringSync(), 'new');
      expect(File('${dir.path}/a.mp4.mp4fix-part').existsSync(), isFalse);
      expect(File('${dir.path}/a.mp4.mp4fix-bak').existsSync(), isFalse);
    });

    test('已有旧 .bak 时让位成 .bak.old-*，不被无条件删除', () async {
      File('${dir.path}/a.mp4').writeAsStringSync('current');
      final oldBak = File('${dir.path}/a.mp4.mp4fix-bak')
        ..writeAsStringSync('previous-original');
      final src = File('${dir.path}/tmp-src')..writeAsStringSync('new');

      await DirectoryOutputTarget(dir).save(src, 'a.mp4');

      expect(File('${dir.path}/a.mp4').readAsStringSync(), 'new');
      expect(oldBak.existsSync(), isFalse, reason: '旧 .bak 应被让位而不是继续占这个名字');
      final rotated = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.mp4fix-bak.old-'))
          .toList();
      expect(rotated.length, 1, reason: '旧备份要留一份，不能直接丢');
      expect(rotated.first.readAsStringSync(), 'previous-original');
    });

    test('源文件不存在时落位失败，原文件保持不动、不留 part', () async {
      File('${dir.path}/a.mp4').writeAsStringSync('current');
      final missing = File('${dir.path}/nope');

      await expectLater(
        DirectoryOutputTarget(dir).save(missing, 'a.mp4'),
        throwsA(isA<FileSystemException>()),
      );
      expect(File('${dir.path}/a.mp4').readAsStringSync(), 'current');
      expect(File('${dir.path}/a.mp4.mp4fix-part').existsSync(), isFalse);
    });
  });

  group('Windows 文件名清洗', () {
    test('非法字符被替换，扩展名保留', () {
      expect(sanitizeOutputFileName('a:b.mp4'), 'a_b.mp4');
      expect(sanitizeOutputFileName('a*b?.mp4'), 'a_b_.mp4');
      expect(sanitizeOutputFileName('a<b>c|d.mp4'), 'a_b_c_d.mp4');
      expect(sanitizeOutputFileName('a"b.mp4'), 'a_b.mp4');
    });

    test('尾部点与空格被去掉', () {
      expect(sanitizeOutputFileName('a.mp4 '), 'a.mp4');
      expect(sanitizeOutputFileName('a.mp4.'), 'a.mp4');
      expect(sanitizeOutputFileName('a. . '), 'a');
    });

    test('Windows 保留设备名加前缀', () {
      expect(sanitizeOutputFileName('CON'), '_CON');
      expect(sanitizeOutputFileName('con.mp4'), '_con.mp4');
      expect(sanitizeOutputFileName('LPT9.txt'), '_LPT9.txt');
      expect(sanitizeOutputFileName('CONSOLE.mp4'), 'CONSOLE.mp4');
    });

    test('路径分隔符只取最后一段；空名回落到 output.mp4', () {
      expect(sanitizeOutputFileName('a/b/c.mp4'), 'c.mp4');
      expect(sanitizeOutputFileName('a\\b\\c.mp4'), 'c.mp4');
      expect(sanitizeOutputFileName(''), 'output.mp4');
      expect(sanitizeOutputFileName('..'), 'output.mp4');
      expect(sanitizeOutputFileName('   '), 'output.mp4');
    });
  });
}
