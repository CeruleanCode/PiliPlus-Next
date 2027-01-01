import 'dart:async';
import 'dart:collection' show LinkedHashMap;
import 'dart:convert' show jsonDecode;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/fav.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/rcmd_source.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models/model_rec_video_item.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/video/video_pbp/data.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/pages/rcmd/controller.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:dio/dio.dart' show Options;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

/// 精选:抖音式竖滑推荐流。
///
/// **推荐源跟随设置**,与首页推荐 tab 保持一致 —— 也就是
/// 「设置 → 推荐流设置 → 使用 App 推荐」(`Pref.appRcmd`):
/// 关掉它就是 **PC 网页端**推荐(`/x/web-interface/index/top/feed/rcmd`)。
/// 精选页以前写死了 App 端接口,所以那个开关对它不起作用。
///
/// 另外网页端接口会返回 `pubdate`,据此把**发布时间过旧**的老视频挡掉
/// (见 [_maxAgeDays]);App 端接口不返回 `pubdate`,这条对它无效。
class FeatureFeedController extends GetxController {
  /// 两种推荐源的公共基类:App 端 `RcmdVideoItemAppModel` 与
  /// 网页端 `RcmdVideoItemModel` 都继承它
  final RxList<BaseRcmdVideoItemModel> feedList =
      <BaseRcmdVideoItemModel>[].obs;
  final RxBool isLoading = false.obs;
  int _page = 0;
  bool _hasMore = true;

  /// 发布时间超过这个天数的视频不进精选流。
  ///
  /// 用户反馈"时间跨度大的视频也推我" —— 精选是竖滑的新鲜内容流,混进
  /// 几个月前的旧视频体验很差。实测网页端返回的流年龄跨度是 13~161 天,
  /// 取 **90 天**能真正裁掉那条长尾,又不至于把流抽干(拉不满时会自动
  /// 多拉几页,见 [loadMore] 里 guard 的 3 次上限)。要调就改这一个常量。
  ///
  /// 只在能拿到 `pubdate` 时有意义(网页端);拿不到(如 App 端接口)则跳过判定。
  static const int _maxAgeDays = 90;

  /// 这条推荐是否允许进流(纯判定,不含与已加载列表的去重)
  static bool _acceptRcmd(
    BaseRcmdVideoItemModel item,
    Set<String> excluded,
    int oldestPubdate,
  ) {
    // 只要普通投稿视频(live / 番剧 / 广告等一律不要)
    if (item.goto != 'av') return false;
    final bvid = item.bvid;
    if (bvid == null || item.cid == null) return false;
    // 主页推荐 tab 已经展示过的,不重复推
    if (excluded.contains(bvid)) return false;
    final pubdate = item.pubdate;
    if (pubdate != null && pubdate > 0 && pubdate < oldestPubdate) {
      return false;
    }
    return true;
  }

  /// 主页推荐 tab 已展示的 bvid(排除用)
  Set<String> _homeShownBvids() {
    try {
      if (Get.isRegistered<RcmdController>()) {
        final ctr = Get.find<RcmdController>();
        if (ctr.loadingState.value case Success(:final response)) {
          if (response != null) {
            return {
              for (final item in response)
                if (item.bvid != null) item.bvid!,
            };
          }
        }
      }
    } catch (_) {}
    return {};
  }

  Future<void> loadMore({bool refresh = false}) async {
    if (isLoading.value) return;
    if (refresh) {
      _page = 0;
      _hasMore = true;
    }
    if (!_hasMore) return;
    isLoading.value = true;
    final excluded = _homeShownBvids();
    // 推荐源跟随设置,与首页推荐 tab 一致(app / web / 桌面端)
    final rcmdSource = Pref.rcmdSource;
    // "过旧"的判定基准:早于这个时间戳的不要
    final oldestPubdate =
        DateTime.now()
            .subtract(const Duration(days: _maxAgeDays))
            .millisecondsSinceEpoch ~/
        1000;
    try {
      int guard = 0;
      List<BaseRcmdVideoItemModel>? picked;
      // 一页推荐里可能大半都在主页出现过,多拉几页直到凑出内容
      while (picked == null || picked.isEmpty) {
        if (guard++ >= 3 || !_hasMore) break;
        // App 端与网页端返回的是不同的模型,统一收进基类列表
        List<BaseRcmdVideoItemModel>? got;
        switch (rcmdSource) {
          case RcmdSource.app:
            final res = await VideoHttp.rcmdVideoListApp(freshIdx: _page);
            if (res case Success(:final response)) {
              got = response;
            }
          case RcmdSource.desktop:
            // 与首页一致:桌面端每次 30 条
            final res = await VideoHttp.rcmdVideoList(
              freshIdx: _page,
              ps: 30,
              desktop: true,
            );
            if (res case Success(:final response)) {
              got = response;
            }
          case RcmdSource.web:
            final res = await VideoHttp.rcmdVideoList(freshIdx: _page, ps: 20);
            if (res case Success(:final response)) {
              got = response;
            }
        }
        _page++;
        if (got == null) {
          // 取流失败(非空但为空列表也算无更多)
          _hasMore = false;
          break;
        }
        if (got.isEmpty) {
          _hasMore = false;
          break;
        }
        picked = [
          for (final item in got)
            if (_acceptRcmd(item, excluded, oldestPubdate) &&
                !feedList.any((e) => e.bvid == item.bvid))
              item,
        ];
      }
      if (picked != null && picked.isNotEmpty) {
        if (refresh) {
          feedList
            ..clear()
            ..addAll(picked);
        } else {
          feedList.addAll(picked);
        }
      }
    } finally {
      isLoading.value = false;
    }
  }

  /// 已播放视频的详情(真实点赞/评论/转发数与简介)
  final RxMap<int, VideoDetailData> details = <int, VideoDetailData>{}.obs;

  Future<void> _fetchDetail(int index) async {
    final item = feedList[index];
    final bvid = item.bvid;
    if (bvid == null || details.containsKey(index)) return;
    final res = await VideoHttp.videoIntro(bvid: bvid);
    if (res case Success(:final response)) {
      details[index] = response;
    }
  }

  /// 播放器实例。
  ///
  /// **必须缓存**,不能写成 `=> PlPlayerController.getInstance()`:
  /// 那个 getInstance 内部有 `.._playerCount += 1`(给多实例播放计数用的),
  /// 每取一次属性就涨一次。而视图会在 Obx 里、每帧的 _buildVideoLayer /
  /// _syncHasFrame 里读它 —— 计数会飙到几百,dispose() 时命中
  /// `_playerCount > 1` 分支只减 1 就返回,播放器**永远不会真正释放与重建**,
  /// 于是表现为:首次/切视频都不自动播放、进度与时长拿不到(拖进度条无效)。
  late final PlPlayerController playerController =
      PlPlayerController.getInstance();

  /// 最近一次播放失败的原因;为空表示没失败。
  /// 取流失败必须能被看见——旧实现直接 return,界面只会一直转圈。
  final RxString playerError = ''.obs;

  Timer? _frameFix;

  // ---- 精选页播放器增强:帧预览 / 高能进度条 / 自动续播 / 自动连播 ----

  static T _readBool<T extends Object>(String key, T defaultValue) {
    final v = GStorage.setting.get(key, defaultValue: defaultValue);
    return v is T ? v : defaultValue;
  }

  final RxBool feedSeekPreview = _readBool(
    SettingBoxKey.featureFeedSeekPreview,
    Pref.showSeekPreview,
  ).obs;
  final RxBool feedDmChart = _readBool(
    SettingBoxKey.featureFeedDmChart,
    Pref.showDmChart,
  ).obs;
  final RxBool feedDmChartAlways = _readBool(
    SettingBoxKey.featureFeedDmChartAlways,
    false,
  ).obs;
  final RxBool feedAutoResume = _readBool(
    SettingBoxKey.featureFeedAutoResume,
    true,
  ).obs;
  final RxBool feedAutoNext = _readBool(
    SettingBoxKey.featureFeedAutoNext,
    false,
  ).obs;

  /// 精选页是否在前台 tab 展示;切到主页/我的 tab 后不允许后台自动连播
  bool isFeedVisible = true;

  /// 连播回调由视图层注入(需要带动 PageView 一起翻页);返回后状态由播放器接管
  FutureOr<void> Function()? onAutoNext;

  final _watchProgress = GStorage.watchProgress;
  String? _activeBvid;
  int? _activeAid;
  int? _activeCid;
  int _activeTotalMs = 0;
  DateTime _lastProgressWrite = DateTime.fromMillisecondsSinceEpoch(0);

  /// 换源 token + 串行切源队列:PlPlayerController.setDataSource 内部无并发保护,
  /// 快速连滑时旧任务若已进队列会在入口被 token 拦截,已在执行的 setDataSource
  /// 完成后下一个只执行最后一次 session,互不覆盖 cid/position/dataSource。
  int _playSession = 0;
  Future<void> _switchChain = Future<void>.value();

  Timer? _autoNextDelayTimer;
  int _autoNextEpoch = 0;
  DateTime _lastAutoNextAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 自动续播恢复提示(毫秒),非空时视图短暂显示播放条与提示胶囊,3.5s 后自动消失
  final RxnInt resumeNoticeMs = RxnInt();
  Timer? _resumeNoticeTimer;

  final Rx<LoadingState<VideoShotData>?> videoShot =
      Rx<LoadingState<VideoShotData>?>(null);
  final RxInt previewFrameIndex = 0.obs;
  Map<String, ui.Image?> previewCache = <String, ui.Image?>{};
  int _lastPreviewSec = 0;
  int? _videoShotLoadingCid;

  final Rx<LoadingState<List<double>>?> dmTrend =
      Rx<LoadingState<List<double>>?>(null);

  /// 与 [dmTrend] 配套的 cid,防止切换视频瞬间把上一条的高能曲线画到新进度条上
  int? dmTrendCid;

  /// 高能曲线 30 分钟 LRU(归一化结果;空列表表示“已确认无曲线/需回退普通进度条”)
  static const Duration _dmTrendCacheTtl = Duration(minutes: 30);
  static const int _dmTrendCacheCap = 64;
  static final LinkedHashMap<int, ({List<double> values, DateTime cachedAt})>
      _dmTrendLru = LinkedHashMap<int, ({List<double> values, DateTime cachedAt})>();
  static final Map<int, Future<({List<double> values, DateTime cachedAt})?>>
      _dmTrendInflight = <int, Future<({List<double> values, DateTime cachedAt})?>>{};

  @override
  void onInit() {
    super.onInit();
    playerController.addPositionListener(_onPlayerPosition);
    playerController.addStatusLister(_onPlayerStatus);
  }

  void setFeedSeekPreview(bool value) {
    feedSeekPreview.value = value;
    GStorage.setting.put(SettingBoxKey.featureFeedSeekPreview, value);
    if (value &&
        (_activeCid == null || videoShot.value?.dataOrNull == null)) {
      unawaited(
        _loadVideoShot(_activeBvid, _activeCid, _playSession),
      );
    }
  }

  void setFeedDmChart(bool value) {
    feedDmChart.value = value;
    GStorage.setting.put(SettingBoxKey.featureFeedDmChart, value);
    if (!value) {
      feedDmChartAlways.value = false;
      GStorage.setting.put(SettingBoxKey.featureFeedDmChartAlways, false);
      return;
    }
    if (dmTrendCid != _activeCid || dmTrend.value == null) {
      unawaited(
        _loadDmTrend(
          _activeBvid,
          _activeAid,
          _activeCid,
          _playSession,
          _activeTotalMs ~/ 1000,
        ),
      );
    }
  }

  void setFeedDmChartAlways(bool value) {
    feedDmChartAlways.value = value;
    GStorage.setting.put(SettingBoxKey.featureFeedDmChartAlways, value);
    if (value && !feedDmChart.value) {
      setFeedDmChart(true);
    }
  }

  void setFeedAutoResume(bool value) {
    feedAutoResume.value = value;
    GStorage.setting.put(SettingBoxKey.featureFeedAutoResume, value);
  }

  void setFeedAutoNext(bool value) {
    feedAutoNext.value = value;
    GStorage.setting.put(SettingBoxKey.featureFeedAutoNext, value);
    if (!value) cancelPendingAutoNext();
  }

  /// 手动滑走 / 切视频 / 关闭开关时立即取消尚未执行的自动连播
  void cancelPendingAutoNext() {
    _autoNextEpoch++;
    _autoNextDelayTimer?.cancel();
    _autoNextDelayTimer = null;
  }

  void _onPlayerPosition(Duration position) {
    if (isClosed || position.inMilliseconds <= 0) return;
    final now = DateTime.now();
    if (now.difference(_lastProgressWrite).inSeconds < 5) return;
    _lastProgressWrite = now;
    saveLocalProgress();
  }

  int? _readSavedMs(int cid, String? bvid) {
    if (bvid != null && bvid.isNotEmpty) {
      final v = _watchProgress.get('${bvid}_$cid');
      if (v is int) return v;
    }
    final v = _watchProgress.get(cid.toString());
    return v is int ? v : null;
  }

  /// 已播完判定阈值:片尾 5% 且夹在 [3s, 10s],落在此区间视为看完从头播
  int _endThresholdMs(int totalMs) =>
      math.min(10000, math.max(3000, (totalMs * 0.05).round()));

  /// 把当前正在播放的视频实时进度写入本地 watchProgress(per-cid 与 bvid_cid 双键,
  /// cid 键与视频详情页 #2916 的续播记录互通,不新建数据库)
  void saveLocalProgress() {
    final cid = _activeCid;
    if (cid == null) return;
    // PlPlayerController 是全局单例,被其它页面接管后不要写串号
    if (playerController.cid != null && playerController.cid != cid) return;
    var ms = playerController.positionInMilliseconds;
    // positionInMilliseconds 在 player 尚未就绪时返回 0,回退到播放流维护的 position
    if (ms <= 0) ms = playerController.position.value * 1000;
    if (playerController.playerStatus.isCompleted) {
      final totalMs = _activeTotalMs > 0
          ? _activeTotalMs
          : playerController.durationInMilliseconds;
      if (totalMs > 0) ms = totalMs;
    }
    if (ms > 0) {
      _watchProgress.put(cid.toString(), ms);
      final bvid = _activeBvid;
      if (bvid != null && bvid.isNotEmpty) {
        _watchProgress.put('${bvid}_$cid', ms);
      }
    }
  }

  void _onPlayerStatus(PlayerStatus status) {
    if (isClosed || !status.isCompleted) return;
    saveLocalProgress();
    if (!feedAutoNext.value || !isFeedVisible) return;
    if (PlPlayerController.playOwner?.tag != 'featureFeed') return;
    final now = DateTime.now();
    // media_kit 在 open 边界偶发连发两次 completed,1.5s 内去重防止连跳两集
    if (now.difference(_lastAutoNextAt).inMilliseconds < 1500) return;
    _lastAutoNextAt = now;
    final epoch = ++_autoNextEpoch;
    _autoNextDelayTimer?.cancel();
    // 450ms 后执行;期间手动滑走会 cancelPendingAutoNext 取消本次切条
    _autoNextDelayTimer = Timer(const Duration(milliseconds: 450), () {
      _autoNextDelayTimer = null;
      if (isClosed || epoch != _autoNextEpoch) return;
      if (!feedAutoNext.value || !isFeedVisible) return;
      if (PlPlayerController.playOwner?.tag != 'featureFeed') return;
      if (playerController.cid != _activeCid) return;
      final cb = onAutoNext;
      if (cb != null) {
        unawaited(Future<void>(() async {
          try {
            await cb();
          } catch (_) {
            // 连播失败保持当前页停住即可,不阻断后续手动切页
          }
        }));
      }
    });
  }

  Future<void> _loadVideoShot(String? bvid, int? cid, int session) async {
    if (bvid == null || cid == null) return;
    if (_videoShotLoadingCid == cid) return;
    _videoShotLoadingCid = cid;
    videoShot.value = LoadingState.loading();
    try {
      final res = await VideoHttp.videoshot(bvid: bvid, cid: cid);
      if (isClosed || session != _playSession || cid != _activeCid) return;
      videoShot.value = res;
      if (res case Success<VideoShotData>()) {
        updatePreviewFrame(_lastPreviewSec);
      }
    } catch (_) {
      if (isClosed || session != _playSession || cid != _activeCid) return;
      videoShot.value = const Error(null);
    } finally {
      if (_videoShotLoadingCid == cid) _videoShotLoadingCid = null;
    }
  }

  /// 拖动/悬停到 [seconds] 时同步更新帧预览索引:二分查找 O(log n),只改 RxInt,
  /// 不触发网络请求、不排队异步任务,不会随快速移动堆积。
  void updatePreviewFrame(int seconds) {
    _lastPreviewSec = seconds;
    final st = videoShot.value;
    if (st == null) {
      if (feedSeekPreview.value) {
        unawaited(_loadVideoShot(_activeBvid, _activeCid, _playSession));
      }
      return;
    }
    final data = st.dataOrNull;
    if (data == null || data.index.length <= 1 || data.image.isEmpty) return;
    final list = data.index;
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid] <= seconds) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final maxFrame = math.max(0, list.length - 2);
    final idx = (lo - 2).clamp(0, maxFrame);
    if (previewFrameIndex.value != idx) {
      previewFrameIndex.value = idx;
    }
  }

  void clearPreviewCache() {
    final old = previewCache;
    previewCache = <String, ui.Image?>{};
    // 延后回收,避免上一帧仍在 paint 的 ui.Image 被立即 dispose
    unawaited(Future<void>.delayed(const Duration(seconds: 3), () {
      for (final img in old.values) {
        img?.dispose();
      }
    }));
  }

  Future<List<double>> _loadDmTrend(
    String? bvid,
    int? aid,
    int? cid,
    int session,
    int expectedSec,
  ) async {
    if (bvid == null || cid == null) return const <double>[];
    dmTrendCid = null;
    if (session == _playSession && !isClosed) {
      dmTrend.value = LoadingState.loading();
    }
    try {
      final values = await _getDmTrendNormalized(
        bvid: bvid,
        aid: aid,
        cid: cid,
        expectedSec: expectedSec,
      );
      if (isClosed || session != _playSession || cid != _activeCid) {
        return const <double>[];
      }
      dmTrendCid = cid;
      dmTrend.value = Success(values);
      return values;
    } catch (_) {
      if (isClosed || session != _playSession || cid != _activeCid) {
        return const <double>[];
      }
      // 接口失败静默回退普通进度条,不弹错误提示
      dmTrendCid = cid;
      dmTrend.value = const Success(<double>[]);
      return const <double>[];
    }
  }

  Future<List<double>> _getDmTrendNormalized({
    required String bvid,
    required int? aid,
    required int cid,
    required int expectedSec,
  }) async {
    final now = DateTime.now();
    final hit = _dmTrendLru[cid];
    if (hit != null) {
      if (now.difference(hit.cachedAt) < _dmTrendCacheTtl) {
        // LRU touch:移到末尾
        _dmTrendLru.remove(cid);
        _dmTrendLru[cid] = hit;
        return hit.values;
      }
      _dmTrendLru.remove(cid);
    }

    final inflight = _dmTrendInflight[cid];
    if (inflight != null) {
      return (await inflight)?.values ?? const <double>[];
    }

    final fut = _fetchDmTrendEntry(
      bvid: bvid,
      aid: aid,
      cid: cid,
      expectedSec: expectedSec,
    );
    _dmTrendInflight[cid] = fut;
    try {
      final entry = await fut;
      if (entry != null) {
        _dmTrendLru.remove(cid);
        _dmTrendLru[cid] = entry;
        while (_dmTrendLru.length > _dmTrendCacheCap) {
          _dmTrendLru.remove(_dmTrendLru.keys.first);
        }
      }
      return entry?.values ?? const <double>[];
    } finally {
      _dmTrendInflight.remove(cid);
    }
  }

  /// 拉取并一次性归一化;返回 null 表示网络类失败(不进 30min LRU,下次可重试);
  /// 返回空 values 表示确定无曲线/有章节/时长不符,进 LRU 避免反复打接口。
  Future<({List<double> values, DateTime cachedAt})?> _fetchDmTrendEntry({
    required String bvid,
    required int? aid,
    required int cid,
    required int expectedSec,
  }) async {
    final now = DateTime.now();
    try {
      // 有章节或互动分 P 节点时不画线性热度曲线;playInfo 失败不阻断 pbp 请求
      try {
        final info = await VideoHttp.playInfo(bvid: bvid, cid: cid);
        final data = info.dataOrNull;
        if (data != null) {
          final hasChapter =
              data.viewPoints != null && data.viewPoints!.isNotEmpty;
          final isStein = data.interaction?.graphVersion != null;
          if (hasChapter || isStein) {
            return (values: const <double>[], cachedAt: now);
          }
        }
      } catch (_) {}

      final res = await Request().get(
        'https://bvc.bilivideo.com/pbp/data',
        queryParameters: {
          'aid': ?aid,
          'bvid': bvid,
          'cid': cid,
          'r': 'loader',
        },
        options: Options(
          headers: {
            'user-agent': BrowserUa.pc,
            'origin': 'https://www.bilibili.com',
            'referer': 'https://www.bilibili.com/video/$bvid',
          },
        ),
      );

      Map<String, dynamic>? jsonMap;
      final rawData = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (rawData is Map) {
        final rootMap = rawData.cast<String, dynamic>();
        final directParams = rootMap['params'];
        if (directParams is Map && directParams['data'] is Map) {
          jsonMap = (directParams['data'] as Map).cast<String, dynamic>();
        }
        if (jsonMap == null) {
          final modules = rootMap['modules'] as List?;
          final modParams = modules?.firstOrNull?['params'];
          if (modParams is Map && modParams['data'] is Map) {
            jsonMap = (modParams['data'] as Map).cast<String, dynamic>();
          }
        }
        jsonMap ??= rootMap;
      }
      if (jsonMap == null) return (values: const <double>[], cachedAt: now);

      final pbp = PbpData.fromJson(jsonMap);
      var stepSec = pbp.stepSec ?? 0;
      List<double> rawList = pbp.events?.eDefault ?? const <double>[];
      if (stepSec == 0 || rawList.isEmpty) {
        final ev = jsonMap['events'];
        final defList = ev is Map ? ev['default'] : null;
        final rawStep = jsonMap['step_sec'] ?? jsonMap['stepSec'];
        if (rawStep is num) stepSec = rawStep.toInt();
        if (defList is List) {
          rawList = [for (final e in defList) (e as num).toDouble()];
        }
      }
      if (stepSec <= 0 || rawList.isEmpty) {
        return (values: const <double>[], cachedAt: now);
      }

      // 数据与视频时长明显不符(串 cid / 截断数据)时回退普通进度条
      if (expectedSec > 0) {
        final coveredSec = stepSec * rawList.length;
        if (coveredSec < expectedSec * 0.45 ||
            coveredSec > expectedSec * 2.2 + 30) {
          return (values: const <double>[], cachedAt: now);
        }
      }

      var maxVal = 0.0;
      for (final v in rawList) {
        if (v > maxVal) maxVal = v;
      }
      if (maxVal <= 0) return (values: const <double>[], cachedAt: now);
      final normalized = [
        for (final v in rawList) (v / maxVal).clamp(0.0, 1.0).toDouble(),
      ];
      return (values: List<double>.unmodifiable(normalized), cachedAt: now);
    } catch (_) {
      return null;
    }
  }

  /// 注册"自动播放"回调。
  ///
  /// **这一步不能省**:`PlPlayerController.setDataSource(autoplay: true)` 内部
  /// 最终走的是 `_initializePlayer()` → `playIfExists()` → `_playCallBack?.call()`,
  /// 也就是**靠外部注册的回调真正开始播放**。视频详情页/直播间都会
  /// `setPlayCallBack(...)`,精选页以前没注册,于是 `_autoPlay` 是 true 却调了个
  /// 空回调 —— 表现就是"打开不自动播放、切下一个也不自动播放"。
  void bindAutoPlay() {
    PlPlayerController.setPlayCallBack(
      () => playerController.play(),
      playOwner: (tag: 'featureFeed', type: runtimeType),
    );
  }

  void unbindAutoPlay() {
    PlPlayerController.setPlayCallBack(null);
  }

  /// 播放第 index 个视频。
  ///
  /// 两个必须守住的性质:
  /// 1. **有界退出**:无论成功失败都要把状态落到终态,不能静默 return;
  /// 2. **首帧补救**:setDataSource 之后播放器可能已经建好纹理但宽高仍是
  ///    0x0,此时画面是一层均匀的浅色(用户描述为"糊了一层白")。上游那个
  ///    兜底要等 10 秒且只在播放中生效,这里提前主动重开输出。
  Future<void> playAt(int index, {bool autoplay = true}) {
    if (index < 0 || index >= feedList.length) return Future<void>.value();
    final session = ++_playSession;
    cancelPendingAutoNext();
    _frameFix?.cancel();

    final prev = _switchChain.catchError((Object _) {});
    final completer = Completer<void>();
    _switchChain = prev.then((_) async {
      try {
        await _runPlaySession(index, autoplay: autoplay, session: session);
      } catch (_) {
        // 错误已在 _runPlaySession 内落入 playerError,这里兜底防止链条断掉
      } finally {
        if (!completer.isCompleted) completer.complete();
      }
    });
    return completer.future;
  }

  Future<void> _runPlaySession(
    int index, {
    required bool autoplay,
    required int session,
  }) async {
    // 排队期间用户已滑到更新的视频:整条任务直接跳过,不碰播放器也不发请求
    if (isClosed || session != _playSession) return;
    final item = feedList[index];

    // 切走前记录上一条本地进度(此刻 playerController.cid 仍是上一条)
    saveLocalProgress();
    playerError.value = '';

    try {
      final built = await _buildPlaySource(index).timeout(
        const Duration(seconds: 20),
      );
      if (isClosed || session != _playSession) return;
      if (built == null) {
        playerError.value = '这条推荐暂时取不到播放地址';
        return;
      }
      final totalMs = (built.timeLength != null && built.timeLength! > 0)
          ? built.timeLength!
          : (item.duration > 0 ? item.duration * 1000 : 0);

      // 正式换源前保存一次最新位置并切换会话归属
      saveLocalProgress();
      _activeBvid = item.bvid;
      _activeAid = item.aid;
      _activeCid = item.cid;
      _activeTotalMs = totalMs;

      // 切下一条时重置帧预览缓存与高能曲线状态
      clearPreviewCache();
      videoShot.value = null;
      previewFrameIndex.value = 0;
      _lastPreviewSec = 0;
      dmTrend.value = null;
      dmTrendCid = null;
      resumeNoticeMs.value = null;
      _resumeNoticeTimer?.cancel();

      // 自动续播:读 bvid+cid(或 cid)本地进度,已播完(片尾阈值内)从头播
      var seekTo = Duration.zero;
      final cid = item.cid;
      if (feedAutoResume.value && cid != null && totalMs > 0) {
        final saved = _readSavedMs(cid, item.bvid);
        if (saved != null &&
            saved > 0 &&
            saved < totalMs - _endThresholdMs(totalMs)) {
          seekTo = Duration(milliseconds: saved);
        }
      }

      await playerController
          .setDataSource(
            built.source,
            autoplay: autoplay,
            seekTo: seekTo,
            duration: totalMs > 0 ? Duration(milliseconds: totalMs) : null,
            // aid/bvid/cid 必须带上:播放器心跳走
            // VideoHttp.heartBeat(cid: required Object, ...),
            // 不传就每 5 秒抛一次 "type 'Null' is not a subtype of type 'Object'"。
            aid: item.aid,
            bvid: item.bvid,
            cid: item.cid,
            videoType: VideoType.ugc,
          )
          .timeout(const Duration(seconds: 30));
      if (isClosed || session != _playSession) return;

      // 续播恢复成功:短暂亮出播放条 + 显示“已从上次位置继续”提示
      if (seekTo.inMilliseconds > 0) {
        resumeNoticeMs.value = seekTo.inMilliseconds;
        _resumeNoticeTimer = Timer(const Duration(milliseconds: 3500), () {
          resumeNoticeMs.value = null;
        });
      }

      _fixFirstFrame(index);
      if (feedDmChart.value) {
        unawaited(
          _loadDmTrend(
            item.bvid,
            item.aid,
            item.cid,
            session,
            (totalMs / 1000).round(),
          ),
        );
      }
      // 预拉体积很小的帧预览索引,真正雪碧图在首次悬停/拖动时才下载
      if (feedSeekPreview.value) {
        unawaited(_loadVideoShot(item.bvid, item.cid, session));
      }
    } catch (e) {
      if (isClosed || session != _playSession) return;
      playerError.value = '$e';
    }
  }

  /// 1.2 秒还没有画面尺寸就 refreshPlayer() 重开一次输出,最多两次
  void _fixFirstFrame(int index) {
    var tries = 0;
    _frameFix = Timer.periodic(const Duration(milliseconds: 1200), (t) {
      if (isClosed) {
        t.cancel();
        return;
      }
      final player = playerController.videoPlayerController;
      if (player == null) return;
      if (player.state.width > 0 && player.state.height > 0) {
        t.cancel();
        _frameFix = null;
        return;
      }
      if (tries >= 2) {
        t.cancel();
        _frameFix = null;
        return;
      }
      tries++;
      playerController.refreshPlayer();
    });
  }

  /// 取指定视频的播放地址(默认画质,音视频分离)
  Future<NetworkSource?> buildSource(int index) async {
    final built = await _buildPlaySource(index);
    return built?.source;
  }

  Future<({NetworkSource source, int? timeLength})?> _buildPlaySource(
    int index,
  ) async {
    final item = feedList[index];
    if (item.bvid == null || item.cid == null) {
      return null;
    }
    _fetchDetail(index);
    final res = await VideoHttp.videoUrl(
      bvid: item.bvid,
      cid: item.cid!,
      qn: Pref.defaultVideoQa,
      tryLook: true,
      videoType: VideoType.ugc,
    );
    if (res case Success(:final response)) {
      final source = _pickSource(response);
      if (source != null) {
        return (source: source, timeLength: response.timeLength);
      }
    }
    return null;
  }

  NetworkSource? _pickSource(PlayUrlModel data) {
    try {
      final video = data.dash!.video!.first;
      final videoUrl = VideoUtils.getCdnUrl(video.playUrls);
      String? audioUrl;
      final audio = data.dash?.audio;
      if (audio != null && audio.isNotEmpty) {
        audioUrl = VideoUtils.getCdnUrl(audio.first.playUrls, isAudio: true);
      }
      return NetworkSource(
        videoSource: videoUrl,
        audioSource: audioUrl,
      );
    } catch (_) {
      return null;
    }
  }

  // ---- 互动:点赞 / 投币 / 评论区(像抖音那样右侧展开) ----

  /// 按页下标记录已赞/已投币,避免翻页回来状态丢失
  final RxMap<int, bool> liked = <int, bool>{}.obs;
  final RxMap<int, bool> coined = <int, bool>{}.obs;

  /// 右侧评论区是否展开,以及当前评论的是哪条视频
  final RxBool showReply = false.obs;
  final RxString replyBvid = ''.obs;

  /// 评论区需要一个稳定的 tag(与视频详情页同款控制器,收藏/展开状态都靠它)
  String replyTagFor(String bvid) => 'featureFeedReply_$bvid';

  bool get isLogin => Accounts.main.isLogin;

  String shareLink(int index) {
    final bvid = feedList[index].bvid;
    return bvid == null ? '' : 'https://www.bilibili.com/video/$bvid';
  }

  /// 已收藏的下标(三连里的"收藏"没有稳定的查询字段,只记录本地事实)
  final RxMap<int, bool> faved = <int, bool>{}.obs;

  /// 已经查过关系状态的下标(来回翻页时不重复请求)
  final Set<int> _relationSynced = {};

  /// 首次进入某条视频时拉一次关系状态(是否已赞/已投币)
  Future<void> syncRelation(int index) async {
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null || !isLogin) return;
    if (!_relationSynced.add(index)) return;
    try {
      final res = await VideoHttp.videoRelation(bvid: bvid);
      if (res case Success(:final response)) {
        liked[index] = response.like ?? false;
        coined[index] = (response.coin ?? 0) > 0;
        if (response.favorite != null) faved[index] = response.favorite!;
      }
    } catch (_) {
      // 关系状态拿不到不影响播放
    }
  }

  /// 点赞/取消点赞
  Future<void> toggleLike(int index) async {
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    final next = !(liked[index] ?? false);
    final res = await VideoHttp.likeVideo(bvid: bvid, type: next);
    if (res case Success()) {
      liked[index] = next;
      final detail = details[index];
      if (detail != null) {
        final stat = detail.stat;
        final base = stat?.like ?? 0;
        if (stat != null) {
          stat.like = next ? base + 1 : (base > 0 ? base - 1 : 0);
        }
        details[index] = detail;
      }
      SmartDialog.showToast(next ? '点赞成功' : '已取消点赞');
    } else {
      res.toast();
    }
  }

  /// 投币(面板里选好数量后回调)
  Future<void> coin(
    int index,
    int multiply, {
    bool coinWithLike = false,
  }) async {
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null) return;
    final res = await VideoHttp.coinVideo(
      bvid: bvid,
      multiply: multiply,
      selectLike: coinWithLike ? 1 : 0,
    );
    if (res case Success()) {
      coined[index] = true;
      final detail = details[index];
      final stat = detail?.stat;
      if (stat != null) {
        stat.coin += multiply;
        if (coinWithLike && !(liked[index] ?? false)) stat.like++;
      }
      if (coinWithLike) liked[index] = true;
      if (detail != null) details[index] = detail;
      GlobalData().afterCoin(multiply);
      SmartDialog.showToast('投币成功');
    } else {
      res.toast();
    }
  }

  /// 防重复点击的下标集合
  final Set<int> _favBusy = {};

  /// 收藏/取消收藏(快速收藏到默认收藏夹,与详情页快速收藏同一套接口)
  Future<void> toggleFav(int index) async {
    if (index < 0 || index >= feedList.length) return;
    final rid = feedList[index].aid;
    if (rid == null) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    if (!_favBusy.add(index)) return;
    try {
      final query = await FavHttp.videoInFolder(
        mid: Accounts.main.mid,
        rid: rid,
        type: 2,
      );
      if (query case Success(:final response)) {
        final folders = response.list ?? const [];
        if (folders.isEmpty) {
          SmartDialog.showToast('未找到可用收藏夹');
          return;
        }
        final inFolder = folders.any((e) => e.favState == 1);
        final LoadingState<void> result;
        if (inFolder) {
          result = await FavHttp.unfavAll(rid: rid, type: 2);
        } else {
          final presetId = Pref.quickFavId;
          final targetId =
              presetId != null && folders.any((e) => e.id == presetId)
              ? presetId
              : folders.first.id;
          result = await FavHttp.favVideo(
            resources: '$rid:2',
            addIds: targetId.toString(),
          );
        }
        if (result.isSuccess) {
          final next = !inFolder;
          faved[index] = next;
          final detail = details[index];
          final stat = detail?.stat;
          if (stat != null) {
            stat.favorite = next
                ? stat.favorite + 1
                : (stat.favorite > 0 ? stat.favorite - 1 : 0);
            details[index] = detail!;
          }
          SmartDialog.showToast(next ? '收藏成功' : '取消收藏成功');
        } else {
          result.toast();
        }
      } else {
        query.toast();
      }
    } catch (_) {
      SmartDialog.showToast('收藏操作失败');
    } finally {
      _favBusy.remove(index);
    }
  }

  /// 长按点赞 → 一键三连(点赞 + 投币 + 收藏)
  ///
  /// 接口与视频详情页一致(`/x/web-interface/archive/like/triple`),
  /// 返回体逐个说明本次真正生效的动作,所以按 response 回填而不是
  /// 乐观地把三个状态都置 true —— 已投过币/硬币不足时 coin 会是 false。
  Future<void> triple(int index) async {
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null) return;
    if (!isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    if ((liked[index] ?? false) &&
        (coined[index] ?? false) &&
        (faved[index] ?? false)) {
      SmartDialog.showToast('已三连');
      return;
    }
    final res = await VideoHttp.ugcTriple(bvid: bvid);
    if (res case Success(:final response)) {
      final detail = details[index];
      final stat = detail?.stat;
      var changed = false;
      if (response.like == true && !(liked[index] ?? false)) {
        liked[index] = true;
        if (stat != null) stat.like++;
        changed = true;
      }
      if (response.coin == true && !(coined[index] ?? false)) {
        coined[index] = true;
        if (stat != null) stat.coin += 2;
        GlobalData().afterCoin(2);
        changed = true;
      }
      if (response.fav == true && !(faved[index] ?? false)) {
        faved[index] = true;
        if (stat != null) stat.favorite++;
        changed = true;
      }
      if (detail != null) details[index] = detail;
      if (!changed) {
        SmartDialog.showToast('已三连');
      } else if (response.coin == true) {
        SmartDialog.showToast('三连成功');
      } else {
        SmartDialog.showToast('投币失败');
      }
    } else {
      res.toast();
    }
  }

  /// 切到第 index 条视频时,把展开中的评论区一起搬过去
  ///
  /// 旧实现切页只换播放器,replyBvid 还是上一条 —— 面板照旧显示旧视频的
  /// 评论,用户看到的就是"评论区没跟着切"。
  void followReply(int index) {
    if (!showReply.value) return;
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null) {
      // 新视频没有 bvid(广告/番剧卡片之类),没有评论可看,直接收起
      showReply.value = false;
      return;
    }
    if (replyBvid.value != bvid) replyBvid.value = bvid;
  }

  /// 展开/收起右侧评论区
  void openReply(int index) {
    if (index < 0 || index >= feedList.length) return;
    final bvid = feedList[index].bvid;
    if (bvid == null) {
      SmartDialog.showToast('这条推荐暂时没有评论区');
      return;
    }
    if (showReply.value && replyBvid.value == bvid) {
      showReply.value = false;
      return;
    }
    replyBvid.value = bvid;
    showReply.value = true;
  }

  @override
  void onClose() {
    _playSession++;
    _frameFix?.cancel();
    cancelPendingAutoNext();
    _resumeNoticeTimer?.cancel();
    playerController.removePositionListener(_onPlayerPosition);
    playerController.removeStatusLister(_onPlayerStatus);
    saveLocalProgress();
    playerController
      ..pause(notify: false)
      ..dispose();
    final cache = previewCache;
    previewCache = <String, ui.Image?>{};
    for (final img in cache.values) {
      img?.dispose();
    }
    super.onClose();
  }
}
