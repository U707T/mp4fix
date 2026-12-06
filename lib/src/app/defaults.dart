/// 出厂默认值（**单点维护**）。
///
/// WebDAV 表单默认就填好这台服务器 —— 不改动表单即可直接「测试连接 / 扫描」，
/// 而不是留空只显示灰色示例。用户在应用里编辑后，表单值会覆盖默认值并持久化。
///
/// 想换成自己的服务器：改这里的常量即可（或在应用里直接改表单）。
///
/// 注意：本文件**不依赖 Flutter**，命令行工具同样复用这些默认值。
abstract final class AppDefaults {
  /// 默认 WebDAV 服务器（alist）。
  static const String webDavHost = '192.168.28.156';
  static const String webDavPort = '5244';
  static const String webDavPath = '/dav';
  static const String webDavUser = 'admin';
  static const bool webDavHttps = false;
  static const bool webDavInsecure = false;

  /// 默认判定阈值（MB，最大交错距离）。
  static const int thresholdMb = 4;

  /// 默认判定阈值（秒，最大时间错位）。
  ///
  /// 与 [thresholdMb] 任一满足即判「需重排」：高码率文件由字节阈值兜住，
  /// 低码率长视频由时间阈值兜住。
  static const double thresholdSeconds = 2.0;

  /// 由默认值拼出的完整 WebDAV 地址（命令行工具用）。
  static String get webDavUrl {
    final scheme = webDavHttps ? 'https' : 'http';
    final path = webDavPath.replaceAll(RegExp(r'^/+|/+$'), '');
    return '$scheme://$webDavHost:$webDavPort${path.isEmpty ? '' : '/$path'}';
  }
}

/// 应用版本号（与 pubspec.yaml 的 version 保持一致，由 `version_consistency_test` 卡住）。
///
/// 放在这里而不是 `SettingsPage` 里：诊断信息（`collectDiagnostics`）也要用它，
/// 而 AppController 不该反向依赖页面层。这是**唯一**的版本号来源，页面与诊断
/// 信息都从这里取 —— 以前只写在页面里，发版时忘记同步就会对不上。
const String kAppVersion = '3.1.0';
