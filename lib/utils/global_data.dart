import 'package:PiliPlus/utils/storage_pref.dart';

class GlobalData {
  late int imgQuality = Pref.picQuality;

  num? coins;

  void afterCoin(num coin) {
    if (coins != null) {
      coins = coins! - coin;
    }
  }

  late Set<int> blackMids = Pref.blackMids;

  late bool dynamicsWaterfallFlow = Pref.dynamicsWaterfallFlow;

  late bool showMedal = Pref.showMedal;

  late bool horizontalScreen = Pref.horizontalScreen;

  // 稍后再看本地状态缓存(aid -> 是否已加入)。
  // 服务端没有"单个视频是否在稍后再看"的查询接口(#3139),
  // 因此记录本端每次增删成功的结果, 再次进入视频页时用它纠正按钮态。
  static const int _laterCacheLimit = 800;
  final Map<int, bool> _laterState = {};

  bool? isLater(int? aid) => aid == null ? null : _laterState[aid];

  void setLater(int? aid, bool later) {
    if (aid == null) return;
    if (_laterState.length >= _laterCacheLimit) _laterState.clear();
    _laterState[aid] = later;
  }

  // 私有构造函数
  GlobalData._();

  // 单例实例
  static final GlobalData _instance = GlobalData._();

  // 获取全局实例
  factory GlobalData() => _instance;
}

extension IterableExt<E> on Iterable<E> {
  Iterable<E> whereNotBlocked(Object? /* mid */ Function(E element) test) =>
      where((e) => !GlobalData().blackMids.contains(test(e)));
}
