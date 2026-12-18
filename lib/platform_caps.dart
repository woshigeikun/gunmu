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
  static String get bgExportLabel => labelOf(bgExport);

  /// 指定模式的文案(用户可手动选择时需要按选定值显示)
  static String labelOf(BgExportMode m) {
    switch (m) {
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

  // ── 各项能力的可用性(供"系统与功能"页展示)──

  /// iOS 26+ 才有 BGContinuedProcessingTask(灵动岛/实时活动)
  static bool get supportsLiveActivity => isIOS && iosMajor >= 26;

  /// iOS 15+ 才能用 AVSampleBufferDisplayLayer 作为 PiP 内容源
  static bool get supportsPip => isIOS && iosMajor >= 15;

  /// Android 的前台服务 + 通知进度条
  static bool get supportsFgs => isAndroid;

  /// 用户选择:自动 / 强制灵动岛 / 强制画中画
  /// iOS 26+ 上两种都可用,由用户决定;默认自动(= 灵动岛)。
  static BgExportMode resolveBg(BgExportPref pref) {
    if (isIOS) {
      if (pref == BgExportPref.pip) {
        return supportsPip ? BgExportMode.iosPip : BgExportMode.foregroundOnly;
      }
      if (pref == BgExportPref.liveActivity) {
        if (supportsLiveActivity) return BgExportMode.iosLiveActivity;
        return supportsPip ? BgExportMode.iosPip : BgExportMode.foregroundOnly;
      }
      // 自动
      if (supportsLiveActivity) return BgExportMode.iosLiveActivity;
      if (supportsPip) return BgExportMode.iosPip;
      return BgExportMode.foregroundOnly;
    }
    if (isAndroid) return BgExportMode.androidFgs;
    return BgExportMode.foregroundOnly;
  }

  /// 功能清单:(名称, 当前是否可用, 说明)
  static List<(String, bool, String)> features({String? nativeModel}) {
    final dev = isIOS
        ? '${nativeModel ?? 'iPhone'} · $iosSemantic'
        : isAndroid
        ? 'Android 设备 · $androidSemantic'
        : '未知平台';
    return [
      ('陀螺仪稳定', true, '所有设备 · 离线逐帧补偿'),
      ('心率 BLE 采集', true, '所有设备 · 标准 0x180D'),
      ('硬件编码', isMobile, isIOS ? 'h264_videotoolbox' : 'h264_mediacodec'),
      ('圆形取景 / 桶形畸变', true, 'FFmpeg 滤镜'),
      ('两框等距校正', isIOS, '需要 YOLO 同时检出 bound + screen'),
      ('YOLO 实时检测', isIOS, isIOS ? 'Core ML · 模型需自行导入' : '安卓尚未接入'),
      ('视觉跟踪(Vision)', false, '已停用 · 发热高、收益低'),
      ('背景光流', false, '已停用 · 发热高、未接入稳定'),
      ('文本追踪 / 检查点', false, '已停用 · 识别率不行且导出慢'),
      ('抓屏(ReplayKit)', isIOS, isIOS ? '已启用' : '安卓需 MediaProjection'),
      ('原生相机管线', isIOS, '已编译,未接 UI(1080p + 纹理预览)'),
      ('输出素材模式(Gyroflow)', true, '原始视频 + .gcsv + 心率透明视频'),
      (
        '后台导出 · 灵动岛',
        supportsLiveActivity,
        supportsLiveActivity ? '可用' : '需 iOS 26+',
      ),
      ('后台导出 · 画中画', supportsPip, supportsPip ? '可用' : '需 iOS 15+'),
      ('后台导出 · 前台服务', supportsFgs, supportsFgs ? '可用' : '仅 Android'),
      ('设备:$dev', true, osVersion),
    ];
  }
}

/// 后台导出方式的用户选择(iOS 26+ 两种都可用)
enum BgExportPref {
  auto,

  /// 灵动岛 / 实时活动(BGContinuedProcessingTask)
  liveActivity,

  /// 画中画小窗(PiP)
  pip,
}
