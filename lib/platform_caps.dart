import 'dart:io';

/// 后台导出方式:同一套 UI 跑在 iOS / Android 上,但"导出期间离开 App"
/// 的实现两边完全不同,必须先探测系统与版本再分支,不能共用一套逻辑。
enum BgExportMode {
  /// 只能前台导出(系统太旧,没有任何可用的后台执行途径)
  foregroundOnly,

  /// iOS 26+:BGContinuedProcessingTask —— 系统自动在灵动岛/实时活动里
  /// 显示标题、副标题和进度,且**不占用音频会话**(不打断别的 App 播放视频)。
  iosLiveActivity,

  /// iOS 15~25:画中画小窗 + 后台执行。
  /// 注意:PiP 强制要求激活 playback 音频会话,所以必须带 .mixWithOthers,
  /// 否则会抢占音频、打断别的视频 App。
  iosPip,

  /// Android:前台服务(Foreground Service)+ 常驻通知进度条。
  /// 画中画在安卓上是"把一个 Activity 塞进小窗",不适合显示导出进度。
  androidFgs,
}

/// 设备/系统能力探测。
class PlatformCaps {
  PlatformCaps._();

  static final bool isIOS = Platform.isIOS;
  static final bool isAndroid = Platform.isAndroid;
  static final bool isMobile = isIOS || isAndroid;

  /// 原始版本串,例如 "Version 18.2 (Build 22C114)" / "Android 13 (API 33)"
  static final String osVersion = Platform.operatingSystemVersion;

  static int _parse(String re, {int fallback = 0}) {
    final m = RegExp(re).firstMatch(osVersion);
    if (m == null) return fallback;
    return int.tryParse(m.group(1) ?? '') ?? fallback;
  }

  /// iOS 大版本号(如 18);解析不到返回 0 = 按最保守处理
  static final int iosMajor = isIOS ? _parse(r'(\d+)\.') : 0;

  /// Android API level(如 35);解析不到返回 0
  static final int androidApi = isAndroid ? _parse(r'API\s+(\d+)') : 0;

  static final String iosSemantic = iosMajor > 0
      ? 'iOS $iosMajor'
      : 'iOS (版本未知)';
  static final String androidSemantic = androidApi > 0
      ? 'Android API $androidApi'
      : 'Android (API 未知)';

  /// 当前设备应使用的后台导出方式
  static final BgExportMode bgExport = _resolveBgExport();

  static BgExportMode _resolveBgExport() {
    if (isIOS) {
      if (iosMajor >= 26) return BgExportMode.iosLiveActivity;
      if (iosMajor >= 15) return BgExportMode.iosPip;
      return BgExportMode.foregroundOnly;
    }
    if (isAndroid) return BgExportMode.androidFgs;
    return BgExportMode.foregroundOnly;
  }

  /// 给设置页/诊断显示的一句话
  static String get bgExportLabel {
    switch (bgExport) {
      case BgExportMode.iosLiveActivity:
        return '灵动岛实时活动($iosSemantic)';
      case BgExportMode.iosPip:
        return '画中画小窗($iosSemantic)';
      case BgExportMode.androidFgs:
        return '前台服务 + 通知进度($androidSemantic)';
      case BgExportMode.foregroundOnly:
        return '仅前台导出';
    }
  }
}
