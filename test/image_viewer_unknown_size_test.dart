import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tieba_frosted/core/html_text.dart';
import 'package:tieba_frosted/data/image_cache.dart';
import 'package:tieba_frosted/data/media_saver.dart';
import 'package:tieba_frosted/data/settings.dart';
import 'package:tieba_frosted/ui/pages/image_viewer_page.dart';
import 'package:tieba_frosted/ui/theme.dart';

class _BytesAdapter implements HttpClientAdapter {
  _BytesAdapter(this.bytes);

  final Uint8List bytes;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromBytes(bytes, 200);

  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets('主楼长图没带宽高数据时，解码出真实尺寸后照样按屏宽铺满', (tester) async {
    // 8×120 的 PNG（1:15 长图），模拟接口没给 bsize 的超长图。
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAgAAAB4CAIAAABATyQdAAADBElEQVR42nXWQ5AdQBhF4RPbtm3btm3btm3btm07mXDCCSeccGJ3Ol1v0f2//V1+detAwvx1e8/cfuVdxPRlW49cfvTB7/h5a/ecvpVQKYo1GbRg360vMbJV6TRh3ZlnIZIVaTRg3h6soc+b8GlLtxy+9DDW0PdTtCyVOoxbcwpr6Pczbu6a3aduvog19A+WpFCDfnN2XccaBoRNXbL50MUH72INA6NkqtBuzKoTj7GG32PnrN518sbzL7GGQRIVqNdn1o6r77GGoVMWbzp44f7bX7GGkTKUazNqxbGHf7CGMbNX7Txx/dnnIbGGCfLV6TVj2+W3EbCGyYs2Hjh/783P0bGG6cq0GrHsyP1f8bCGWSt3HL/29NPgSbGGeWr1mLbl0utwabCGhRv2n7v7xseombGGpVoMW3Lo3o84ubCGFduPXX3ySdDEBbGGNbpN2XThVZhUJbCG9fvO3nntQ+SM5bGGzYYsOnDnW6wc1bCGbUevPP7onzWsYZdJG869+GcNa+hBiTX0oMQaelBiDT0ocZgblDjMDUoc5gYlDnODEoe5QYnD3KDEYW5Q4jA3KHGYG5Q4zA1KHOYGJQ5zgxKHuUGJw9ygxGFuUOIwNyhxmBuUOMwNShzmBiUOc4MSh7lBicPcoMRhblDiMDcocZgblDjMDUoc5gYlDnODEuGkNUqEk9YoEU5ao0Q4aY0S4aQ1SoST1igRTlqjRDhpjRLhpDVKhJPWKBFOWqNEOGmNEuGkNUqEk9YoEU5ao0Q4aY0S4aQ1SoST1igRTlqjRDhpjRLhpDVKhJPWKBFO+j9K4aQ1SoST1igRTlqjRDhpjRLhpDVKxMRQ1hATQ1lDTAxlDTExlDXExFDWEBNDWUNMDGUNMTGUNcTEUNYQE0NZQ0wMZQ0xMZQ1xMRQ1hATQ1lDTAxlDTExlDXExFDWEBNDWUNMDGUNMTGUNcTEUNYQE0NZQ0wMZQ0xMZQ1xMRQ1hATQ1lDTAxlDTExlDVvgeyDl0D2xUsg++ElkP3xEsgBeAnkwL/Bl5os3h31CQAAAABJRU5ErkJggg==',
    );
    TiebaImageCache.instance.configure(
      dio: Dio()..httpClientAdapter = _BytesAdapter(png),
    );
    // 预热字节缓存（Dio 在 fake_async 测试区里不会自己跑，必须在 runAsync 里完成）。
    await tester.runAsync(
      () => TiebaImageCache.instance.getBytes(
        'https://example.com/unknown_size_long.png',
      ),
    );

    SharedPreferences.setMockInitialValues({});
    final settings = FrostedSettings(await SharedPreferences.getInstance());
    final base = frostedTheme(
      brightness: Brightness.light,
      accentArgb: defaultAccent.toARGB32(),
    );
    const unknownSize = [
      RichImageNode(
        url: 'https://example.com/unknown_size_long.png',
        originUrl: 'https://example.com/unknown_size_long.png',
      ),
    ];
    await tester.binding.setSurfaceSize(const Size(400, 800));
    await tester.pumpWidget(
      ChangeNotifierProvider<FrostedSettings>.value(
        value: settings,
        child: Provider<MediaSaver>.value(
          value: MediaSaver(Dio()),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(400, 800)),
              child: Theme(
                data: base,
                child: Navigator(
                  onGenerateInitialRoutes: (_, _) => <Route<dynamic>>[
                    PageRouteBuilder<dynamic>(
                      pageBuilder: (_, _, _) => const SizedBox.expand(),
                    ),
                    PageRouteBuilder<dynamic>(
                      pageBuilder: (_, _, _) => const ImageViewerPage(
                        images: unknownSize,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final viewer = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer).last,
    );
    final controller = viewer.transformationController!;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    for (var i = 0; i < 30 && controller.value.getMaxScaleOnAxis() <= 1.05; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
    }

    // 400×800 画布下 1:15 长图 contain 后宽 800/15≈53.3，铺满屏宽需要 7.5×。
    expect(controller.value.getMaxScaleOnAxis(), closeTo(7.5, 0.02));
    expect(
      controller.value.getTranslation().x,
      closeTo(400 * (1 - 7.5) / 2, 1),
      reason: '铺满后左边缘应贴齐屏幕',
    );
    final viewerAfter = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer).last,
    );
    expect(viewerAfter.maxScale, greaterThanOrEqualTo(7.5));
  });

  testWidgets('接口宽高把长图错报成普通比例时，也以解码真实尺寸为准铺满屏宽', (tester) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAgAAAB4CAIAAABATyQdAAADBElEQVR42nXWQ5AdQBhF4RPbtm3btm3btm3btm07mXDCCSeccGJ3Ol1v0f2//V1+detAwvx1e8/cfuVdxPRlW49cfvTB7/h5a/ecvpVQKYo1GbRg360vMbJV6TRh3ZlnIZIVaTRg3h6soc+b8GlLtxy+9DDW0PdTtCyVOoxbcwpr6Pczbu6a3aduvog19A+WpFCDfnN2XccaBoRNXbL50MUH72INA6NkqtBuzKoTj7GG32PnrN518sbzL7GGQRIVqNdn1o6r77GGoVMWbzp44f7bX7GGkTKUazNqxbGHf7CGMbNX7Txx/dnnIbGGCfLV6TVj2+W3EbCGyYs2Hjh/783P0bGG6cq0GrHsyP1f8bCGWSt3HL/29NPgSbGGeWr1mLbl0utwabCGhRv2n7v7xseombGGpVoMW3Lo3o84ubCGFduPXX3ySdDEBbGGNbpN2XThVZhUJbCG9fvO3nntQ+SM5bGGzYYsOnDnW6wc1bCGbUevPP7onzWsYZdJG869+GcNa+hBiTX0oMQaelBiDT0ocZgblDjMDUoc5gYlDnODEoe5QYnD3KDEYW5Q4jA3KHGYG5Q4zA1KHOYGJQ5zgxKHuUGJw9ygxGFuUOIwNyhxmBuUOMwNShzmBiUOc4MSh7lBicPcoMRhblDiMDcocZgblDjMDUoc5gYlDnODEuGkNUqEk9YoEU5ao0Q4aY0S4aQ1SoST1igRTlqjRDhpjRLhpDVKhJPWKBFOWqNEOGmNEuGkNUqEk9YoEU5ao0Q4aY0S4aQ1SoST1igRTlqjRDhpjRLhpDVKhJPWKBFO+j9K4aQ1SoST1igRTlqjRDhpjRLhpDVKxMRQ1hATQ1lDTAxlDTExlDXExFDWEBNDWUNMDGUNMTGUNcTEUNYQE0NZQ0wMZQ0xMZQ1xMRQ1hATQ1lDTAxlDTExlDXExFDWEBNDWUNMDGUNMTGUNcTEUNYQE0NZQ0wMZQ0xMZQ1xMRQ1hATQ1lDTAxlDTExlDVvgeyDl0D2xUsg++ElkP3xEsgBeAnkwL/Bl5os3h31CQAAAABJRU5ErkJggg==',
    );
    TiebaImageCache.instance.configure(
      dio: Dio()..httpClientAdapter = _BytesAdapter(png),
    );
    await tester.runAsync(
      () => TiebaImageCache.instance.getBytes(
        'https://example.com/wrong_size_long.png',
      ),
    );

    SharedPreferences.setMockInitialValues({});
    final settings = FrostedSettings(await SharedPreferences.getInstance());
    final base = frostedTheme(
      brightness: Brightness.light,
      accentArgb: defaultAccent.toARGB32(),
    );
    // 接口报 658×440（普通横图比例），实际像素是 8×120 的 1:15 长图。
    const wrongSize = [
      RichImageNode(
        url: 'https://example.com/wrong_size_long.png',
        originUrl: 'https://example.com/wrong_size_long.png',
        width: 658,
        height: 440,
      ),
    ];
    await tester.binding.setSurfaceSize(const Size(400, 800));
    await tester.pumpWidget(
      ChangeNotifierProvider<FrostedSettings>.value(
        value: settings,
        child: Provider<MediaSaver>.value(
          value: MediaSaver(Dio()),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(400, 800)),
              child: Theme(
                data: base,
                child: Navigator(
                  onGenerateInitialRoutes: (_, _) => <Route<dynamic>>[
                    PageRouteBuilder<dynamic>(
                      pageBuilder: (_, _, _) => const SizedBox.expand(),
                    ),
                    PageRouteBuilder<dynamic>(
                      pageBuilder: (_, _, _) => const ImageViewerPage(
                        images: wrongSize,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final controller = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer).last)
        .transformationController!;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    for (var i = 0; i < 30 && controller.value.getMaxScaleOnAxis() <= 1.05; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
    }

    expect(controller.value.getMaxScaleOnAxis(), closeTo(7.5, 0.02));
    expect(
      controller.value.getTranslation().x,
      closeTo(400 * (1 - 7.5) / 2, 1),
      reason: '铺满后左边缘应贴齐屏幕',
    );
  });
}
