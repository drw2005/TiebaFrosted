import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show VelocityTracker, kTouchSlop;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/icons/icons.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:provider/provider.dart';

import '../../core/html_text.dart';
import '../../data/image_cache.dart';
import '../../data/media_saver.dart';
import '../../data/settings.dart';
import '../image_fit.dart';
import '../thread_images.dart';
import '../widgets/common.dart';
import '../widgets/glyphs.dart';
import '../widgets/press_scale.dart';
import '../widgets/remote_image.dart';

/// 看图页的「还有后续图片」加载器。
///
/// 帖子与楼中楼都是分页的，滑到末尾时由调用方去拉下一页楼层，把新出现的
/// 图片按顺序交回来；[hasMore] 为 false 表示后面没有了，看图页不再追问。
typedef ImageBatchLoader =
    Future<({List<RichImageNode> images, bool hasMore})> Function();

class ImageViewerPage extends StatefulWidget {
  const ImageViewerPage({
    super.key,
    required this.images,
    this.imageMetas = const [],
    this.initialIndex = 0,
    this.hasMore = false,
    this.eagerLoadMore = false,
    this.onLoadMore,
    this.onLocateFloor,
  });

  final List<RichImageNode> images;
  final List<ViewerImageMeta> imageMetas;
  final int initialIndex;

  /// 后面还有没加载进来的图片（帖子 / 楼中楼还有下一页）。
  final bool hasMore;

  /// 打开看图页时立刻在后台拉取第一批后续图片（即使当前不在列表末尾）。
  final bool eagerLoadMore;

  /// 滑到末尾时调用，返回新增图片与「还有没有」。
  final ImageBatchLoader? onLoadMore;

  /// 点楼层胶囊时跳回所属楼层。
  final void Function(int postId, int floor)? onLocateFloor;

  @override
  State<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<ImageViewerPage> {
  /// 松手时走过屏宽多少比例、或甩出的速度够多少，就翻到相邻图片。
  ///
  /// 原来是 0.25 屏宽 + 500px/s，要拖出近四分之一屏才肯换页，手指短一点
  /// 几乎像「滑不动」；收紧到约 1/9 屏宽，轻扫也能跟手翻页（issue #38-3）。
  static const double _commitFraction = 0.11;
  static const double _commitVelocity = 280.0;

  late final int _safeInitial = widget.images.isEmpty
      ? 0
      : widget.initialIndex.clamp(0, widget.images.length - 1);
  late final PageController _page = PageController(initialPage: _safeInitial);
  late int _index = _safeInitial;

  /// 当前看图页手里的图片：初始是调用方给的快照，滑到末尾后按批追加。
  final List<RichImageNode> _images = [];

  /// 是否还有后续图片可以拉；加载器返回 false 后就固定下来。
  late bool _hasMore = widget.hasMore && widget.onLoadMore != null;
  bool _loadingMore = false;
  bool _loadMoreFailed = false;
  bool _loadMoreNoImagesYet = false;

  final Set<int> _originIndexes = {};
  final ValueNotifier<double> _backdropAlpha = ValueNotifier<double>(1.0);
  bool _saving = false;
  bool _savingAll = false;
  int _saveAllDone = 0;
  int _saveAllTotal = 0;
  bool _sharing = false;

  /// 当前屏幕上按下的手指。
  final Set<int> _activePointers = <int>{};

  /// 按页隔离的横向可平移余量查询器：
  /// - 避免预构建相邻长图时自动放大污染当前页的翻页判定；
  /// - 当长图铺满屏宽或放大图贴到左右边缘时，横滑直接交给外层翻页切换楼层图片。
  final Map<int, bool Function(double dx)> _canPanXByIndex = {};

  bool _currentSlideCanPanX(double dx) =>
      _canPanXByIndex[_index]?.call(dx) ?? false;

  /// 翻页由自己数指针实现：PageView 自带的横向拖动会抢在捏合之前赢下手势，
  /// 第一根手指先横向动过的「错峰捏合」就会失效，所以它只负责渲染。
  int? _swipePointer;
  int _swipeFromIndex = 0;
  Offset _swipeStart = Offset.zero;
  VelocityTracker? _swipeVelocityTracker;
  double _swipeStartPixels = 0;
  bool _swiping = false;

  @override
  void initState() {
    super.initState();
    _images.addAll(widget.images);
    HardwareKeyboard.instance.addHandler(_onKey);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _images.isEmpty) return;
      if (context.read<FrostedSettings>().loadOriginImage) {
        setState(() {
          for (var i = 0; i < _images.length; i++) {
            if (_images[i].originUrl.isNotEmpty) {
              _originIndexes.add(i);
            }
          }
        });
      }
      _prefetchNeighbors(_index);
      // 打开就停在末尾附近，或动态页预看需要立刻补齐整帖其余图片时，后台直接开拉。
      if (_hasMore && (widget.eagerLoadMore || _index >= _images.length - 2)) {
        unawaited(_requestMore());
      }
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _page.dispose();
    _backdropAlpha.dispose();
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    final key = event.logicalKey;
    final maxPage = _hasMore ? _images.length : _images.length - 1;
    if (maxPage <= 0) return false;
    if (key == LogicalKeyboardKey.arrowRight && _index < maxPage) {
      _animateToPage(_index + 1);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft && _index > 0) {
      _animateToPage(_index - 1);
      return true;
    }
    return false;
  }

  RichImageNode? get _current =>
      _index >= 0 && _index < _images.length ? _images[_index] : null;

  /// 末尾的「正在加载」占位页：`_hasMore` 时比图片多一页。
  bool get _onLoaderPage => _hasMore && _index >= _images.length;

  String _urlFor(int i) {
    if (i < 0 || i >= _images.length) return '';
    final img = _images[i];
    if (_originIndexes.contains(i) && img.originUrl.isNotEmpty) {
      return img.originUrl;
    }
    return img.url.isNotEmpty ? img.url : img.originUrl;
  }

  void _prefetchNeighbors(int center) {
    if (_images.isEmpty) return;
    for (final delta in const [-1, 1]) {
      final target = center + delta;
      if (target >= 0 && target < _images.length) {
        final url = _urlFor(target);
        if (url.isNotEmpty) {
          unawaited(TiebaImageCache.instance.prefetch(url));
        }
      }
    }
  }

  /// 双指放大到一定倍率后自动换原图：缩略图放大约 1.6 倍就只剩马赛克。
  void _upgradeToOrigin(int index) {
    if (index < 0 || index >= _images.length) return;
    if (_originIndexes.contains(index)) return;
    final img = _images[index];
    if (img.originUrl.isEmpty || img.originUrl == img.url) return;
    setState(() => _originIndexes.add(index));
  }

  /// 滑到末尾时向调用方要下一批图片；单飞，失败后留在加载页可点重试。
  Future<void> _requestMore() async {
    final loader = widget.onLoadMore;
    if (loader == null || !_hasMore || _loadingMore) return;
    setState(() {
      _loadingMore = true;
      _loadMoreFailed = false;
      _loadMoreNoImagesYet = false;
    });
    try {
      final batch = await loader();
      if (!mounted) return;
      final loadOrigin = context.read<FrostedSettings>().loadOriginImage;
      final startIndex = _images.length;
      setState(() {
        _images.addAll(batch.images);
        if (loadOrigin) {
          for (var i = startIndex; i < _images.length; i++) {
            if (_images[i].originUrl.isNotEmpty) {
              _originIndexes.add(i);
            }
          }
        }
        _hasMore = batch.hasMore;
        _loadingMore = false;
        _loadMoreNoImagesYet = batch.images.isEmpty && _hasMore;
      });
      if (_index >= _images.length) {
        if (!_hasMore) {
          // 后面没有更多图片了，且当前停在已消失的加载页上：退回最后一张，避免角标越界。
          final last = _images.length - 1;
          if (last >= 0) {
            setState(() => _index = last);
            _animateToPage(last);
          }
        }
      } else {
        _prefetchNeighbors(_index);
      }
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _loadMoreFailed = true;
      });
    }
  }

  void _onPointerDown(PointerDownEvent event) {
    _activePointers.add(event.pointer);
    if (_activePointers.length > 1) {
      _cancelSwipe();
      return;
    }
    if (!_page.hasClients) return;
    // 边缘返回兜底激活时，把边缘 24dp 条带内的起手留给外层边缘返回识别器，
    // 避免看图页提前在 12px 抢跑翻图、与右缘/左缘返回打架。
    if (PredictiveBack.coordinator.fallbackInProgress ||
        PredictiveBack.coordinator.isPointInArmedEdgeStrip(
          event.position,
          MediaQuery.sizeOf(context),
          Directionality.of(context),
        )) {
      return;
    }
    _swipePointer = event.pointer;
    _swipeFromIndex = _index;
    _swipeStart = event.position;
    _swipeStartPixels = _page.position.pixels;
    _swipeVelocityTracker = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.position);
    _swiping = false;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _swipePointer) return;
    if (_activePointers.length > 1 ||
        PredictiveBack.coordinator.fallbackInProgress) {
      _cancelSwipe();
      return;
    }
    final delta = event.position - _swipeStart;
    if (!_swiping) {
      if (delta.distance < 12) return;
      // 当前页在放大态且该横向方向上仍可继续平移图片内容：把拖动留给图片，
      // 同时推进起点，等拖到边缘后再继续横滑即可在同次手势里无缝衔接翻页。
      if (_currentSlideCanPanX(delta.dx)) {
        _swipeStart = event.position;
        _swipeStartPixels = _page.position.pixels;
        _swipeVelocityTracker = VelocityTracker.withKind(event.kind)
          ..addPosition(event.timeStamp, event.position);
        return;
      }
      // 以竖向为主：交给本页的上下拖关闭或长图竖向阅读，不翻页。
      if (delta.dx.abs() <= delta.dy.abs() * 1.2) {
        _swipePointer = null;
        _swipeVelocityTracker = null;
        return;
      }
      _swiping = true;
      _swipeFromIndex = _index;
      _swipeStartPixels = _page.position.pixels;
    }
    _swipeVelocityTracker?.addPosition(event.timeStamp, event.position);
    final position = _page.position;
    position.jumpTo(
      (_swipeStartPixels - delta.dx).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  void _onPointerEnd(PointerEvent event) {
    _activePointers.remove(event.pointer);
    if (event.pointer != _swipePointer) return;
    final wasSwiping = _swiping;
    final isCancel = event is PointerCancelEvent;
    final velocity = isCancel
        ? 0.0
        : (_swipeVelocityTracker?.getVelocity().pixelsPerSecond.dx ?? 0.0);
    _swipePointer = null;
    _swiping = false;
    _swipeVelocityTracker = null;
    if (!wasSwiping || !_page.hasClients) return;
    if (isCancel) {
      _animateToPage(_swipeFromIndex);
      return;
    }
    final metrics = _page.position;
    final width = metrics.viewportDimension;
    final deltaPages = (metrics.pixels - _swipeStartPixels) / width;
    var target = _swipeFromIndex;
    if (deltaPages > _commitFraction || velocity < -_commitVelocity) {
      target = _swipeFromIndex + 1;
    } else if (deltaPages < -_commitFraction || velocity > _commitVelocity) {
      target = _swipeFromIndex - 1;
    }
    final maxPage = _hasMore ? _images.length : _images.length - 1;
    _animateToPage(maxPage < 0 ? 0 : target.clamp(0, maxPage));
  }

  void _cancelSwipe() {
    final wasSwiping = _swiping;
    _swipePointer = null;
    _swiping = false;
    _swipeVelocityTracker = null;
    if (wasSwiping) _animateToPage(_swipeFromIndex);
  }

  void _animateToPage(int target) {
    if (!_page.hasClients) return;
    // disableAnimations 下绝不能给 animateToPage 传 Duration.zero：
    // Flutter 的 DrivenScrollActivity 构造期同步回调 _tick() 读取 late
    // _controller 会抛 LateInitializationError（Debug 命中 assert），
    // 导致翻页中途失败并退回底层回弹。直接走 jumpToPage 即时翻页。
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _page.jumpToPage(target);
      return;
    }
    _page.animateToPage(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _saveCurrent() async {
    final current = _current;
    if (_saving || current == null) return;
    setState(() => _saving = true);
    try {
      final url = current.originUrl.isNotEmpty
          ? current.originUrl
          : current.url;
      final saved = await context.read<MediaSaver>().saveImageFromUrl(url);
      if (mounted) {
        Haptics.lightImpact();
        showFrostedToast(
          context,
          MediaSaver.savedMessage(saved, '已保存到系统相册'),
        );
      }
    } on Object catch (e) {
      if (mounted) {
        showFrostedToast(context, cleanError(e), level: BannerLevel.error);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveAll() async {
    if (_savingAll || _images.isEmpty) return;
    final urls = <String>[];
    final seen = <String>{};
    for (final img in _images) {
      final url = img.originUrl.isNotEmpty ? img.originUrl : img.url;
      if (url.isNotEmpty && seen.add(url)) urls.add(url);
    }
    if (urls.isEmpty) return;
    setState(() {
      _savingAll = true;
      _saveAllDone = 0;
      _saveAllTotal = urls.length;
    });
    final saver = context.read<MediaSaver>();
    var okCount = 0;
    var failCount = 0;
    try {
      for (final url in urls) {
        try {
          await saver.saveImageFromUrl(url);
          okCount++;
        } on Object {
          failCount++;
        }
        if (mounted) {
          setState(() => _saveAllDone = okCount + failCount);
        }
      }
      if (mounted) {
        Haptics.lightImpact();
        final msg = failCount == 0
            ? '已保存全部 $okCount 张图片'
            : '已保存 $okCount/${urls.length} 张，$failCount 张失败';
        showFrostedToast(
          context,
          msg,
          level: failCount == urls.length
              ? BannerLevel.error
              : BannerLevel.info,
        );
      }
    } finally {
      if (mounted) setState(() => _savingAll = false);
    }
  }

  Future<void> _shareCurrent() async {
    final current = _current;
    if (_sharing || current == null) return;
    setState(() => _sharing = true);
    try {
      final url = current.originUrl.isNotEmpty
          ? current.originUrl
          : current.url;
      final ok = await context.read<MediaSaver>().shareImageFromUrl(url);
      if (!ok && mounted) {
        showFrostedToast(context, '分享图片失败', level: BannerLevel.error);
      }
    } on Object catch (e) {
      if (mounted) {
        showFrostedToast(context, cleanError(e), level: BannerLevel.error);
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  Future<void> _showActions() async {
    final current = _current;
    if (current == null) return;
    Haptics.mediumImpact();
    final picked = await showFrostedChoices<String>(
      context,
      title: '图片操作',
      showActionIcons: true,
      choices: [
        const FrostedChoice(value: 'save', label: '保存到相册'),
        if (_images.length > 1)
          FrostedChoice(
            value: 'select_save',
            label: '多选保存（${_images.length} 张）',
          ),
        if (_images.length > 1)
          FrostedChoice(
            value: 'save_all',
            label: '保存全部图片（${_images.length} 张）',
          ),
        const FrostedChoice(value: 'share', label: '分享图片'),
        const FrostedChoice(value: 'origin', label: '查看原图'),
        const FrostedChoice(value: 'copy', label: '复制图片链接'),
      ],
    );
    if (picked == null || !mounted) return;
    switch (picked) {
      case 'save':
        await _saveCurrent();
      case 'select_save':
        await _openMultiSelectSave();
      case 'save_all':
        await _saveAll();
      case 'share':
        await _shareCurrent();
      case 'origin':
        setState(() => _originIndexes.add(_index));
      case 'copy':
        final url = current.originUrl.isNotEmpty
            ? current.originUrl
            : current.url;
        await Clipboard.setData(ClipboardData(text: url));
        if (mounted) showFrostedToast(context, '已复制图片链接');
    }
  }

  ViewerImageMeta? get _currentMeta =>
      _index >= 0 && _index < widget.imageMetas.length
      ? widget.imageMetas[_index]
      : null;

  Future<void> _openMultiSelectSave() async {
    final pickedIndexes = await showFloatingDialog<List<int>>(
      context: context,
      child: _MultiSelectImagesDialog(images: _images),
    );
    if (pickedIndexes == null || pickedIndexes.isEmpty || !mounted) return;
    final saver = context.read<MediaSaver>();
    setState(() {
      _savingAll = true;
      _saveAllDone = 0;
      _saveAllTotal = pickedIndexes.length;
    });
    var okCount = 0;
    try {
      for (final idx in pickedIndexes) {
        if (!mounted || idx < 0 || idx >= _images.length) break;
        final img = _images[idx];
        final url = img.originUrl.isNotEmpty ? img.originUrl : img.url;
        try {
          await saver.saveImageFromUrl(url);
          okCount++;
        } on Object {
          // 单张失败继续
        }
        if (mounted) setState(() => _saveAllDone++);
      }
      if (mounted) {
        showFrostedToast(
          context,
          '已保存 $okCount / ${pickedIndexes.length} 张所选图片',
        );
      }
    } finally {
      if (mounted) setState(() => _savingAll = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    final bottom = MediaQuery.paddingOf(context).bottom;
    final current = _current;
    final meta = _currentMeta;

    return ValueListenableBuilder<double>(
      valueListenable: _backdropAlpha,
      builder: (context, alpha, child) => ColoredBox(
        color: Color.fromRGBO(0, 0, 0, alpha.clamp(0.0, 1.0)),
        child: child,
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerEnd,
              onPointerCancel: _onPointerEnd,
              child: PageView.builder(
                controller: _page,
                // 翻页手势由本页的 Listener 接管，PageView 只渲染与承接
                // 程序化的 jumpTo / animateToPage；关掉 pageSnapping，避免
                // 拖动途中每次 jumpTo 末尾的 goBallistic(0.0) 触发 PageScrollPhysics
                // 的 50% 屏宽回弹弹簧与跟手滑动打架（issue #38-3）。
                physics: const NeverScrollableScrollPhysics(),
                pageSnapping: false,
                itemCount: _images.length + (_hasMore ? 1 : 0),
                onPageChanged: (i) {
                  setState(() => _index = i);
                  _prefetchNeighbors(i);
                  // 快到最后几张时提前拉下一批，滑过去就是现成的。
                  if (_hasMore && i >= _images.length - 2) {
                    unawaited(_requestMore());
                  }
                },
                itemBuilder: (context, i) {
                  if (i >= _images.length) {
                    return _LoadMorePage(
                      failed: _loadMoreFailed,
                      noImagesYet: _loadMoreNoImagesYet,
                      onRetry: _requestMore,
                    );
                  }
                  final img = _images[i];
                  final canUpgrade =
                      !_originIndexes.contains(i) &&
                      img.originUrl.isNotEmpty &&
                      img.originUrl != img.url;
                  return _ZoomableImageSlide(
                    key: ValueKey('viewer-slide-$i'),
                    url: _urlFor(i),
                    aspect: aspectRatioOf(img.width, img.height),
                    canUpgrade: canUpgrade,
                    onUpgrade: () => _upgradeToOrigin(i),
                    onTap: () => Navigator.of(context).maybePop(),
                    onLongPress: _showActions,
                    onBindCanPanX: (probe, {required bool attach}) {
                      if (attach) {
                        _canPanXByIndex[i] = probe;
                      } else if (identical(_canPanXByIndex[i], probe)) {
                        _canPanXByIndex.remove(i);
                      }
                    },
                    onPinchStart: () {
                      if (i == _index) _cancelSwipe();
                    },
                    onDismissProgress: (alpha) => _backdropAlpha.value = alpha,
                    onDismissed: () => Navigator.of(context).maybePop(),
                  );
                },
              ),
            ),
          ),
          ValueListenableBuilder<double>(
            valueListenable: _backdropAlpha,
            builder: (context, alpha, child) {
              final chromeOpacity = ((alpha - 0.55) / 0.45).clamp(0.0, 1.0);
              return IgnorePointer(
                ignoring: chromeOpacity < 0.2,
                child: Opacity(opacity: chromeOpacity, child: child),
              );
            },
            child: Stack(
              children: [
                Positioned(
                  left: 12,
                  right: 12,
                  top: top + 8,
                  child: Row(
                    children: [
                      PressScale(
                        scale: 0.92,
                        child: FrostedTapSurface(
                          onPressed: () => Navigator.of(context).maybePop(),
                          pill: true,
                          fill: const Color(0x66000000),
                          child: const Padding(
                            padding: EdgeInsets.all(8),
                            child: GlyphIcon(
                              Glyphs.chevronBack,
                              size: 22,
                              color: Color(0xFFFFFFFF),
                            ),
                          ),
                        ),
                      ),
                      const Spacer(),
                      if (meta != null && meta.isValid) ...[
                        PressScale(
                          scale: 0.94,
                          enabled: widget.onLocateFloor != null,
                          child: FrostedTapSurface(
                            onPressed: widget.onLocateFloor == null
                                ? null
                                : () {
                                    Navigator.of(context).maybePop();
                                    widget.onLocateFloor!(
                                      meta.postId,
                                      meta.floor,
                                    );
                                  },
                            pill: true,
                            fill: const Color(0x66000000),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              child: Text(
                                widget.onLocateFloor != null
                                    ? '${meta.label} ↗'
                                    : meta.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTextStyle.caption1
                                    .of(context)
                                    .copyWith(color: const Color(0xFFFFFFFF)),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: const ShapeDecoration(
                          color: Color(0x66000000),
                          shape: AppShape.full,
                        ),
                        child: Text(
                          _onLoaderPage
                              ? '加载中'
                              : '${_index + 1} / ${_images.length}',
                          style: AppTextStyle.footnote
                              .of(context)
                              .copyWith(color: const Color(0xFFFFFFFF)),
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: bottom + 16,
                  child: Row(
                    children: [
                      if (current != null &&
                          !_originIndexes.contains(_index) &&
                          current.originUrl.isNotEmpty &&
                          current.originUrl != current.url)
                        PressScale(
                          scale: 0.94,
                          child: FrostedTapSurface(
                            onPressed: () {
                              Haptics.selectionClick();
                              setState(() => _originIndexes.add(_index));
                            },
                            pill: true,
                            fill: const Color(0x77000000),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              child: Text(
                                '查看原图',
                                style: AppTextStyle.footnote
                                    .of(context)
                                    .copyWith(color: const Color(0xFFFFFFFF)),
                              ),
                            ),
                          ),
                        ),
                      const Spacer(),
                      if (_images.length > 1) ...[
                        PressScale(
                          scale: 0.94,
                          enabled: !_savingAll,
                          child: FrostedTapSurface(
                            key: const ValueKey('viewer-save-all-button'),
                            onPressed: _savingAll ? null : _saveAll,
                            pill: true,
                            fill: const Color(0x77000000),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_savingAll) ...[
                                    const ActivityIndicator(size: 14),
                                    const SizedBox(width: 6),
                                  ],
                                  Text(
                                    _savingAll
                                        ? '保存中 $_saveAllDone/$_saveAllTotal'
                                        : '保存全部 (${_images.length})',
                                    style: AppTextStyle.footnote
                                        .of(context)
                                        .toTabular
                                        .copyWith(
                                          color: const Color(0xFFFFFFFF),
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      PressScale(
                        scale: 0.94,
                        enabled: !_saving && current != null,
                        child: FrostedTapSurface(
                          onPressed: (_saving || current == null)
                              ? null
                              : _saveCurrent,
                          pill: true,
                          fill: const Color(0x77000000),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_saving)
                                  const ActivityIndicator(size: 14)
                                else
                                  const GlyphIcon(
                                    FrostedGlyphs.download,
                                    size: 16,
                                    color: Color(0xFFFFFFFF),
                                  ),
                                const SizedBox(width: 6),
                                Text(
                                  _saving ? '保存中' : '保存',
                                  style: AppTextStyle.footnote
                                      .of(context)
                                      .copyWith(color: const Color(0xFFFFFFFF)),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MultiSelectImagesDialog extends StatefulWidget {
  const _MultiSelectImagesDialog({required this.images});

  final List<RichImageNode> images;

  @override
  State<_MultiSelectImagesDialog> createState() =>
      _MultiSelectImagesDialogState();
}

class _MultiSelectImagesDialogState extends State<_MultiSelectImagesDialog> {
  final Set<int> _selected = {};

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final allSelected =
        widget.images.isNotEmpty && _selected.length == widget.images.length;
    return AlertDialog(
      title: '多选保存（已选 ${_selected.length}/${widget.images.length}）',
      actions: [
        TextButton(
          onPressed: () => setState(() {
            if (allSelected) {
              _selected.clear();
            } else {
              _selected.addAll([
                for (var i = 0; i < widget.images.length; i++) i,
              ]);
            }
          }),
          child: Text(allSelected ? '全不选' : '全选'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: _selected.isEmpty
              ? null
              : () {
                  final out = _selected.toList()..sort();
                  Navigator.of(context).pop(out);
                },
          child: const Text('保存所选'),
        ),
      ],
      child: SizedBox(
        height: 260,
        child: GridView.builder(
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            mainAxisSpacing: 6,
            crossAxisSpacing: 6,
          ),
          itemCount: widget.images.length,
          itemBuilder: (context, i) {
            final img = widget.images[i];
            final active = _selected.contains(i);
            return GestureDetector(
              onTap: () => setState(() {
                if (active) {
                  _selected.remove(i);
                } else {
                  _selected.add(i);
                }
              }),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  RemoteImage(
                    url: img.url.isNotEmpty ? img.url : img.originUrl,
                    fit: BoxFit.cover,
                    radius: 8,
                  ),
                  if (active)
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: scheme.primary, width: 2),
                      ),
                    ),
                  Positioned(
                    right: 4,
                    top: 4,
                    child: Container(
                      width: 20,
                      height: 20,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: active ? scheme.primary : const Color(0x88000000),
                      ),
                      child: Text(
                        active ? '✓' : '${i + 1}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Color(0xFFFFFFFF),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

enum _ZoomPanMode { none, undecided, panning, delegated }

/// 单张可缩放、双击定点放大、未放大时上下拖跟手关闭的大图画布。
class _ZoomableImageSlide extends StatefulWidget {
  const _ZoomableImageSlide({
    super.key,
    required this.url,
    required this.aspect,
    required this.canUpgrade,
    required this.onUpgrade,
    required this.onTap,
    required this.onLongPress,
    required this.onBindCanPanX,
    required this.onPinchStart,
    required this.onDismissProgress,
    required this.onDismissed,
  });

  final String url;

  /// 图片真实宽高比（拿不到时为 null）：长图据此自动放大到铺满宽度。
  final double? aspect;

  /// 这张图还有更清晰的原图可换：深度放大时由 [onUpgrade] 触发。
  final bool canUpgrade;
  final VoidCallback onUpgrade;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final void Function(bool Function(double dx) probe, {required bool attach})
  onBindCanPanX;
  final VoidCallback onPinchStart;
  final ValueChanged<double> onDismissProgress;
  final VoidCallback onDismissed;

  @override
  State<_ZoomableImageSlide> createState() => _ZoomableImageSlideState();
}

class _ZoomableImageSlideState extends State<_ZoomableImageSlide>
    with TickerProviderStateMixin {
  /// 双击目标倍率：够看清文字，又不至于一下糊成马赛克。
  static const double _doubleTapScale = 2.4;

  /// 低于这个倍率视为没放大，松手弹回 1x。
  static const double _zoomResetScale = 1.08;

  /// 超过这个倍率换原图，缩略图到这里已经没有细节了。
  static const double _upgradeScale = 1.6;

  final TransformationController _transform = TransformationController();
  late final AnimationController _zoomAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late final CurvedAnimation _zoomCurve = CurvedAnimation(
    parent: _zoomAnim,
    curve: Curves.easeOutCubic,
  );
  late final AnimationController _dragReturnAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  late final CurvedAnimation _dragReturnCurve = CurvedAnimation(
    parent: _dragReturnAnim,
    curve: Curves.easeOutCubic,
  );

  final ValueNotifier<Offset> _dragOffset = ValueNotifier<Offset>(Offset.zero);
  Matrix4Tween? _matrixTween;
  Offset _doubleTapLocal = Offset.zero;
  Offset _returnStart = Offset.zero;
  bool _upgradeRequested = false;
  bool _autoZoomApplied = false;

  /// 解码量出来的真实宽高比。接口的宽高字段有时为空、有时不准（长图被报成
  /// 普通比例），一律以实际解码尺寸为准，量到后覆盖接口值重新判断长图。
  double? _resolvedAspect;

  /// 解码后的真实像素宽度：用来算「文字清晰」的放大上限（像素 1:1 上屏）。
  int? _resolvedPixelWidth;
  ImageStream? _aspectStream;
  ImageStreamListener? _aspectListener;

  /// 本张长图开场自动放大到铺满屏宽的倍率（普通图为 1.0）。
  /// 用来给 InteractiveViewer 放宽 maxScale，避免初始倍率超过上限后一捏合就跳回。
  double _autoZoomScale = 1.0;

  /// 最近一次真正写进 transform 的自动放大倍率（用于尺寸修正后还原）。
  double _appliedAutoZoom = 1.0;

  /// 用户一旦碰过屏幕（点按 / 拖动 / 捏合），就不再让后台量到的尺寸改动缩放。
  bool _autoZoomLocked = false;

  /// 本张图上的手指。下拉关闭自己数指针、自己算位移，不再挂
  /// `onVerticalDrag*`：竖向捏合时那套识别器会先抢到第一根手指，导致捏合失效。
  final Set<int> _pointers = <int>{};

  int? _dragPointer;
  Offset _dragStart = Offset.zero;
  Offset? _lastMovePosition;
  Duration? _lastMoveTime;
  double _dragVelocity = 0;
  bool _dragCandidate = false;
  bool _dragging = false;

  /// 放大态自己接管平移：`InteractiveViewer` 的边界按「画布」算，会把图片拖进
  /// 上下留白，也不认竖向权重；这里按图片内容算边界，长图竖向再按权重加速。
  int? _panPointer;
  Offset _panStart = Offset.zero;
  Offset? _panLastPosition;
  Offset _edgeOverscroll = Offset.zero;
  _ZoomPanMode _panMode = _ZoomPanMode.none;

  /// 当前画布尺寸（`LayoutBuilder` 每帧给的最新值），平移夹取要用。
  Size _viewport = Size.zero;

  late final bool Function(double dx) _panXProbe = _canPanHorizontally;

  /// 当前生效的宽高比：解码出的真实尺寸优先，接口宽高只作图片解码完成前的初值。
  double? get _aspect => _resolvedAspect ?? widget.aspect;

  bool get _isLongImage => isLongImage(_aspect);

  bool _canPanHorizontally(double dx) {
    if (!_isZoomed || _viewport.isEmpty) return false;
    final scale = _transform.value.getMaxScaleOnAxis();
    final content = containedImageSize(
      viewport: _viewport,
      aspect: _aspect,
    );
    if (content.isEmpty) return false;
    return canPanHorizontally(
      dx: dx,
      scale: scale,
      translationX: _transform.value.getTranslation().x,
      viewportWidth: _viewport.width,
      contentWidth: content.width,
    );
  }

  void _onPointerDown(PointerDownEvent event) {
    _autoZoomLocked = true;
    setState(() => _pointers.add(event.pointer));
    if (_pointers.length > 1) {
      _cancelDismissDrag();
      return;
    }
    if (PredictiveBack.coordinator.fallbackInProgress ||
        PredictiveBack.coordinator.isPointInArmedEdgeStrip(
          event.position,
          MediaQuery.sizeOf(context),
          Directionality.of(context),
        )) {
      return;
    }
    if (_isZoomed) {
      // 放大后先待定方向：横滑贴边（或长图铺满屏宽）时把控制权让给外层翻页，
      // 其余情况全量按单指平移处理，不吞掉起步偏移。
      _panPointer = event.pointer;
      _panStart = event.position;
      _panLastPosition = event.position;
      _edgeOverscroll = Offset.zero;
      _panMode = _ZoomPanMode.undecided;
      _dragVelocity = 0;
      _lastMovePosition = event.position;
      _lastMoveTime = event.timeStamp;
      _dragReturnAnim.stop();
      _zoomAnim.stop();
      return;
    }
    _dragPointer = event.pointer;
    _dragStart = event.position;
    _lastMovePosition = event.position;
    _lastMoveTime = event.timeStamp;
    _dragVelocity = 0;
    _dragCandidate = true;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (PredictiveBack.coordinator.fallbackInProgress) {
      _cancelDismissDrag();
      return;
    }
    if (event.pointer == _panPointer) {
      if (_pointers.length > 1) {
        _panPointer = null;
        _panLastPosition = null;
        _panMode = _ZoomPanMode.none;
        return;
      }
      if (_panMode == _ZoomPanMode.delegated) return;
      if (_panMode == _ZoomPanMode.undecided) {
        final total = event.position - _panStart;
        if (total.distance < 12) return;
        if (total.dx.abs() > total.dy.abs() * 1.2 &&
            !_canPanHorizontally(total.dx)) {
          _panMode = _ZoomPanMode.delegated;
          return;
        }
        _panMode = _ZoomPanMode.panning;
        // 从按下点开始算第一步，起步那段下拉/平移量也要跟手、不被吞掉。
        _panLastPosition = _panStart;
      }
      final last = _panLastPosition;
      _panLastPosition = event.position;
      if (last != null) {
        final step = event.position - last;
        final lastTime = _lastMoveTime;
        if (lastTime != null) {
          final elapsed = (event.timeStamp - lastTime).inMicroseconds / 1e6;
          if (elapsed > 0.001) {
            _dragVelocity = (event.position.dy - last.dy) / elapsed;
          }
        }
        _lastMovePosition = event.position;
        _lastMoveTime = event.timeStamp;
        if (!_canPanHorizontally(step.dx)) {
          _edgeOverscroll += step;
          if (_edgeOverscroll.distance >= 12 &&
              _edgeOverscroll.dx.abs() > _edgeOverscroll.dy.abs() * 1.2) {
            _panMode = _ZoomPanMode.delegated;
            return;
          }
        } else {
          _edgeOverscroll = Offset.zero;
        }
        _applyZoomedDrag(step);
      }
      return;
    }
    if (event.pointer != _dragPointer) return;
    if (!_dragCandidate || _pointers.length > 1 || _isZoomed) return;
    final delta = event.position - _dragStart;
    if (!_dragging) {
      if (delta.distance < kTouchSlop) return;
      // 以竖向为主才算下拉关闭；横向为主留给 PageView 翻页。
      if (delta.dx.abs() > delta.dy.abs() * 1.2) {
        _dragCandidate = false;
        return;
      }
      // 只认「向下拉」关闭（手指往下、内容跟着往下）。向上推不退出：
      // 图片已经完整显示时，用户常上推一下确认下面还有没有内容，
      // 以前一推就瞬间退出，翻回来还得重新点开。想退出单击图片即可。
      if (delta.dy <= 0) {
        _dragCandidate = false;
        return;
      }
      _dragging = true;
      _dragReturnAnim.stop();
    }
    final last = _lastMovePosition;
    final lastTime = _lastMoveTime;
    if (last != null && lastTime != null) {
      final elapsed = (event.timeStamp - lastTime).inMicroseconds / 1e6;
      if (elapsed > 0.001) _dragVelocity = (event.position.dy - last.dy) / elapsed;
    }
    _lastMovePosition = event.position;
    _lastMoveTime = event.timeStamp;
    final offset = Offset(0, delta.dy);
    _dragOffset.value = offset;
    widget.onDismissProgress(_alphaForOffset(offset));
  }

  void _onPointerEnd(PointerEvent event) {
    final wasDragging = _dragging;
    final pointer = event.pointer;
    setState(() => _pointers.remove(pointer));
    if (pointer == _panPointer) {
      final pulled = _dragOffset.value.dy;
      _panPointer = null;
      _panLastPosition = null;
      _panMode = _ZoomPanMode.none;
      _lastMovePosition = null;
      _lastMoveTime = null;
      if (pulled > 0) {
        // 长图（或放大图）到顶后继续下拉的松手判定，与普通图同一套阈值：
        // 超过距离或带向下速度就关闭，否则弹回原位。
        if (event is PointerCancelEvent) {
          _springDragBack();
        } else if (pulled > 110 || _dragVelocity > 650) {
          Haptics.selectionClick();
          widget.onDismissed();
          return;
        } else {
          _springDragBack();
        }
      }
    }
    if (pointer != _dragPointer) return;
    _dragPointer = null;
    _dragCandidate = false;
    _dragging = false;
    _lastMovePosition = null;
    _lastMoveTime = null;
    if (!wasDragging) return;
    if (event is PointerCancelEvent) {
      _springDragBack();
      return;
    }
    final dy = _dragOffset.value.dy;
    // 只有向下拉到阈值（或带向下速度甩出）才关闭；反过来往上甩不算。
    if (dy > 110 || (dy > 0 && _dragVelocity > 650)) {
      Haptics.selectionClick();
      widget.onDismissed();
      return;
    }
    _springDragBack();
  }

  void _cancelDismissDrag() {
    _dragCandidate = false;
    _dragging = false;
    _dragPointer = null;
    _panPointer = null;
    _panLastPosition = null;
    _panMode = _ZoomPanMode.none;
    _lastMovePosition = null;
    _lastMoveTime = null;
    if (_dragOffset.value != Offset.zero) _springDragBack();
  }

  /// 放大态单指拖动：正常是平移图片；图片已经在顶端（继续往下拉也没法再移）时，
  /// 被边界挡住的下拉量转成跟手下拉（和普通图一样跟手、背景变淡），
  /// 松手超过阈值即可关闭看图页。
  void _applyZoomedDrag(Offset step) {
    // 只有纵向真的超出屏高（长图 / 深度放大后内容比屏高）才有可能「到顶」；
    // 内容本来就在一屏内的放大图继续锁居中，不参与下拉关闭。
    var overflowsY = false;
    final content = containedImageSize(viewport: _viewport, aspect: _aspect);
    if (!content.isEmpty && _viewport.height > 0) {
      final scale = _transform.value.getMaxScaleOnAxis();
      overflowsY = content.height * scale > _viewport.height + 0.5;
    }
    if (_dragOffset.value.dy > 0) {
      // 已进入下拉跟手：继续往下拉累积位移，往回推先把下拉量收回去。
      final next = _dragOffset.value.dy + step.dy;
      if (next > 0) {
        _dragOffset.value = Offset(0, next);
        widget.onDismissProgress(_alphaForOffset(_dragOffset.value));
      } else {
        _dragOffset.value = Offset.zero;
        widget.onDismissProgress(1.0);
        if (next < 0) _panBy(Offset(step.dx, next));
      }
      return;
    }
    if (step.dy > 0) {
      final beforeY = _transform.value.getTranslation().y;
      _panBy(step);
      if (!overflowsY) return;
      final movedY = _transform.value.getTranslation().y - beforeY;
      final weight = verticalPanWeight(_aspect);
      final leftover = step.dy * weight - movedY;
      if (leftover > 0.5) {
        // 被顶边挡住的那部分按手指 1:1 转成跟手下拉，权重放大的部分不叠进去。
        final pull = leftover / weight;
        if (pull > 0) {
          _dragOffset.value = Offset(0, pull);
          widget.onDismissProgress(_alphaForOffset(_dragOffset.value));
        }
      }
      return;
    }
    _panBy(step);
  }

  /// 放大态的单指平移：只允许把图片内容拖到画布内，拖不进上下 / 左右留白；
  /// 长图的竖向位移按 [verticalPanWeight] 加权，一屏接一屏地看更快。
  void _panBy(Offset delta) {
    final viewport = _viewport;
    if (viewport.isEmpty) return;
    final matrix = _transform.value.clone();
    final scale = matrix.getMaxScaleOnAxis();
    if (scale <= 1.0) return;
    final content = containedImageSize(
      viewport: viewport,
      aspect: _aspect,
    );
    if (content.isEmpty) return;
    final translation = matrix.getTranslation();
    final nextX = _panAxis(
      current: translation.x,
      delta: delta.dx,
      scale: scale,
      viewportExtent: viewport.width,
      contentExtent: content.width,
    );
    final nextY = _panAxis(
      current: translation.y,
      delta: delta.dy * verticalPanWeight(_aspect),
      scale: scale,
      viewportExtent: viewport.height,
      contentExtent: content.height,
    );
    if (nextX == translation.x && nextY == translation.y) return;
    matrix.setTranslationRaw(nextX, nextY, 0);
    _transform.value = matrix;
  }

  /// 单轴夹取：内容比画布窄就锁居中；当前值已经越界时只许往回拉，避免手指一动就跳。
  double _panAxis({
    required double current,
    required double delta,
    required double scale,
    required double viewportExtent,
    required double contentExtent,
  }) {
    final bounds = panBoundsForAxis(
      scale: scale,
      viewportExtent: viewportExtent,
      contentExtent: contentExtent,
    );
    final min = bounds.min < current ? bounds.min : current;
    final max = bounds.max > current ? bounds.max : current;
    return (current + delta).clamp(min, max);
  }

  void _springDragBack() {
    _returnStart = _dragOffset.value;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _dragOffset.value = Offset.zero;
      widget.onDismissProgress(1.0);
      return;
    }
    _dragReturnAnim
      ..stop()
      ..value = 0
      ..forward();
  }

  bool get _isZoomed => _transform.value.getMaxScaleOnAxis() > 1.04;

  @override
  void initState() {
    super.initState();
    _zoomAnim.addListener(_tickZoom);
    _dragReturnAnim.addListener(_tickDragReturn);
    widget.onBindCanPanX(_panXProbe, attach: true);
    _resolveAspectIfNeeded();
  }

  @override
  void didUpdateWidget(covariant _ZoomableImageSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onBindCanPanX != widget.onBindCanPanX) {
      widget.onBindCanPanX(_panXProbe, attach: true);
    }
    // 缩略图换原图后要重新量原图尺寸：像素宽度变了，清晰放大上限也跟着变。
    if (oldWidget.url != widget.url) {
      _resolveAspectIfNeeded();
    }
  }

  @override
  void dispose() {
    _detachAspectListener();
    widget.onBindCanPanX(_panXProbe, attach: false);
    _zoomAnim.removeListener(_tickZoom);
    _dragReturnAnim.removeListener(_tickDragReturn);
    _zoomCurve.dispose();
    _zoomAnim.dispose();
    _dragReturnCurve.dispose();
    _dragReturnAnim.dispose();
    _transform.dispose();
    _dragOffset.dispose();
    super.dispose();
  }

  void _tickZoom() {
    final tween = _matrixTween;
    if (tween == null) return;
    _transform.value = tween.evaluate(_zoomCurve);
  }

  void _tickDragReturn() {
    final next = Offset.lerp(_returnStart, Offset.zero, _dragReturnCurve.value)!;
    _dragOffset.value = next;
    widget.onDismissProgress(_alphaForOffset(next));
  }

  double _alphaForOffset(Offset offset) =>
      (1.0 - (offset.dy.abs() / 320.0)).clamp(0.15, 1.0);

  void _handleDoubleTap() {
    _autoZoomLocked = true;
    final Matrix4 target;
    if (_isZoomed) {
      target = Matrix4.identity();
    } else {
      final x = -_doubleTapLocal.dx * (_doubleTapScale - 1);
      final y = -_doubleTapLocal.dy * (_doubleTapScale - 1);
      target = Matrix4.identity()
        ..translateByDouble(x, y, 0, 1)
        ..scaleByDouble(_doubleTapScale, _doubleTapScale, 1, 1);
      _maybeUpgrade(_doubleTapScale);
    }
    _animateTo(target);
  }

  void _animateTo(Matrix4 target) {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _transform.value = target;
      return;
    }
    _matrixTween = Matrix4Tween(begin: _transform.value.clone(), end: target);
    _zoomAnim
      ..stop()
      ..value = 0
      ..forward();
  }

  /// 放大到能看清细节时把缩略图换成原图；每张图只请求一次。
  void _maybeUpgrade(double scale) {
    if (_upgradeRequested || !widget.canUpgrade || scale < _upgradeScale) {
      return;
    }
    _upgradeRequested = true;
    widget.onUpgrade();
  }

  /// 长图开场就撑满宽度：contain 之后只剩细细一条，不放大根本看不清内容。
  /// 顶部对齐，看得见开头；用户可继续捏合或下滑到后面。
  ///
  /// 因为接口宽高可能为空或不准，这个函数会在解码拿到真实尺寸后被再次调用：
  /// 倍率变了就按新倍率重新铺满；之前按不准确尺寸放过大的，会还原成 1x。
  void _maybeAutoZoom(Size viewport) {
    if (_autoZoomLocked) return;
    final aspect = _aspect;
    // 完全不知道宽高：等图片解码量出真实尺寸后再判断，先别标记完成。
    if (aspect == null) return;
    final fitWidth = longImageAutoScale(aspect: aspect, viewport: viewport);
    var scale = fitWidth;
    // 铺满屏宽若需要把源图拉伸上屏（物理像素超过源图宽度），字就会发虚：
    // 自动放大封顶在源图像素 1:1 的上限，宁可左右留点边，先保证文字清晰。
    final pixelWidth = _resolvedPixelWidth;
    if (fitWidth > 1.001 && pixelWidth != null && pixelWidth > 0) {
      final crisp = crispImageScaleLimit(
        sourcePixelWidth: pixelWidth,
        viewport: viewport,
        aspect: aspect,
        devicePixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0,
      );
      if (crisp < scale) scale = crisp;
      if (scale < 1.0) scale = 1.0;
    }
    if (_autoZoomApplied && (scale - _autoZoomScale).abs() < 0.01) return;
    _autoZoomApplied = true;
    _autoZoomScale = scale;
    if (scale <= 1.001) {
      // 真实尺寸其实不是长图，但之前按接口的错误宽高放大过：恢复原始大小。
      if (_appliedAutoZoom > 1.001) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _autoZoomLocked) return;
          _appliedAutoZoom = 1.0;
          _transform.value = Matrix4.identity();
        });
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _autoZoomLocked) return;
      _appliedAutoZoom = scale;
      _transform.value = Matrix4.identity()
        ..translateByDouble(viewport.width * (1 - scale) / 2, 0, 0, 1)
        ..scaleByDouble(scale, scale, 1, 1);
      _maybeUpgrade(scale);
    });
  }

  /// 监听图片流拿解码后的真实像素尺寸：接口没给宽高、或给的宽高不准时，
  /// 都靠这里的真实比例决定要不要按屏宽铺满。
  void _resolveAspectIfNeeded() {
    if (widget.url.trim().isEmpty) return;
    _detachAspectListener();
    final provider = TiebaCachedImageProvider(widget.url);
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        final w = info.image.width;
        final h = info.image.height;
        // ImageInfo 是引用计数对象，拿到尺寸后立刻释放，别把整帧图扣在 listener 里。
        info.dispose();
        if (identical(_aspectListener, listener)) _detachAspectListener();
        if (!mounted) return;
        final aspect = aspectRatioOf(w, h);
        if (aspect == null || aspect <= 0) return;
        final prev = _resolvedAspect;
        if (prev != null &&
            (prev - aspect).abs() < 1e-4 &&
            _resolvedPixelWidth == w) {
          return;
        }
        setState(() {
          _resolvedAspect = aspect;
          _resolvedPixelWidth = w;
        });
      },
      onError: (Object _, StackTrace? _) {
        if (identical(_aspectListener, listener)) _detachAspectListener();
      },
    );
    _aspectListener = listener;
    _aspectStream = stream;
    stream.addListener(listener);
  }

  void _detachAspectListener() {
    final stream = _aspectStream;
    final listener = _aspectListener;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
    _aspectStream = null;
    _aspectListener = null;
  }

  void _onInteractionStart(ScaleStartDetails details) {
    _autoZoomLocked = true;
    // 1x 下 pan 已关闭，收到多指手势基本就是双指缩放：先把翻页锁住，
    // 免得 PageView 在第二根手指落下前把第一根手指抢走。
    if (details.pointerCount >= 2) {
      widget.onPinchStart();
    }
  }

  void _onInteractionUpdate(ScaleUpdateDetails details) {
    _maybeUpgrade(_transform.value.getMaxScaleOnAxis());
  }

  void _onInteractionEnd(ScaleEndDetails details) {
    final scale = _transform.value.getMaxScaleOnAxis();
    if (scale < _zoomResetScale) {
      // 差一点点没放大成功的直接弹回 1x，别留在「既没放大又翻不了页」的状态。
      if (scale != 1.0) _animateTo(Matrix4.identity());
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : 0,
          constraints.maxHeight.isFinite ? constraints.maxHeight : 0,
        );
        _viewport = viewport;
        _maybeAutoZoom(viewport);
        return _buildCanvas(context);
      },
    );
  }

  Widget _buildCanvas(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onPointerDown,
          onPointerMove: _onPointerMove,
          onPointerUp: _onPointerEnd,
          onPointerCancel: _onPointerEnd,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _pointers.length > 1 ? null : widget.onTap,
            // 双指落下后摘掉长按识别器：按住不动再捏合时，它会把第一根手指抢走。
            onLongPress: _pointers.length > 1 ? null : widget.onLongPress,
            onDoubleTapDown: (d) => _doubleTapLocal = d.localPosition,
            onDoubleTap: _handleDoubleTap,
            child: ValueListenableBuilder<Offset>(
              valueListenable: _dragOffset,
              builder: (context, offset, child) {
                final dragFraction = (offset.dy.abs() / 360.0).clamp(0.0, 1.0);
                final scale = 1.0 - 0.18 * dragFraction;
                return Transform.translate(
                  offset: offset,
                  child: Transform.scale(scale: scale, child: child),
                );
              },
              child: InteractiveViewer(
                transformationController: _transform,
                // 单指平移交给外层 Listener：按图片内容夹边界，长图还能按权重加速。
                // 这里只负责双指缩放与焦点跟手，避免两套平移互相打架。
                panEnabled: false,
                minScale: 1.0,
                // 超长图按屏宽自适应可能需要远大于 8 倍的初始倍率，上限要跟着放宽，
                // 否则初始倍率超过 maxScale 后，用户一捏合就会被硬拉回上限。
                maxScale: _isLongImage
                    ? math.max(8.0, _autoZoomScale * 2)
                    : 5.0,
                onInteractionStart: _onInteractionStart,
                onInteractionUpdate: _onInteractionUpdate,
                onInteractionEnd: _onInteractionEnd,
                child: Center(
                  child: RemoteImage(
                    url: widget.url,
                    fit: BoxFit.contain,
                    resizeCache: false,
                    transparentPlaceholder: true,
                    fadeIn: false,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}



/// 末尾的加载页：滑到这儿就开始拉下一批楼层，拉到后原地换成新图。
class _LoadMorePage extends StatelessWidget {
  const _LoadMorePage({
    required this.failed,
    required this.noImagesYet,
    required this.onRetry,
  });

  final bool failed;
  final bool noImagesYet;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (failed || noImagesYet)
            PressScale(
              scale: 0.94,
              child: FrostedTapSurface(
                onPressed: () => onRetry(),
                pill: true,
                fill: const Color(0x77000000),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 9,
                  ),
                  child: Text(
                    failed ? '加载失败，点此重试' : '后续楼层暂无图片，点此继续查找',
                    style: AppTextStyle.footnote
                        .of(context)
                        .copyWith(color: const Color(0xFFFFFFFF)),
                  ),
                ),
              ),
            )
          else ...[
            const ActivityIndicator(size: 20),
            const SizedBox(height: 10),
            Text(
              '正在加载后面的图片…',
              style: AppTextStyle.footnote
                  .of(context)
                  .copyWith(color: const Color(0xB3FFFFFF)),
            ),
          ],
        ],
      ),
    );
  }
}
