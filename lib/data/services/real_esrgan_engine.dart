import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart' show rootBundle;
import 'package:image/image.dart' as img;
import 'package:onnxruntime_plus/onnxruntime_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants/app_constants.dart';
import 'ai_enhancement_types.dart';

/// Real-ESRGAN x4 inference engine.
///
/// The bundled ONNX model is executed locally with ONNX Runtime. Images are
/// processed in fixed 64x64 tiles so large phone photos do not require one
/// enormous tensor in memory. The model uses NCHW RGB float32 input in [0, 1]
/// and returns NCHW RGB output.
class RealESRGANEngine {
  RealESRGANEngine._internal();

  static final RealESRGANEngine instance = RealESRGANEngine._internal();

  OrtSession? _session;
  Future<void>? _loadFuture;

  final _uuid = const Uuid();

  Future<void> _ensureLoaded() => _loadFuture ??= _load();

  Future<void> _load() async {
    OrtEnv.instance.init();
    try {
      final options = OrtSessionOptions();
      final raw = await rootBundle.load(AppConstants.realEsrganModelAsset);
      final bytes = raw.buffer.asUint8List();
      _session = OrtSession.fromBuffer(bytes, options);
      options.release();

      final inputNames = _session!.inputNames;
      final outputNames = _session!.outputNames;
      if (inputNames.isEmpty || outputNames.isEmpty) {
        throw StateError('Real-ESRGAN model has no inputs or outputs.');
      }
      print(
        'PIXUP REAL-ESRGAN LOADED: ${inputNames.first} -> ${outputNames.first}',
      );
    } catch (e) {
      _loadFuture = null;
      throw StateError('Failed to load Real-ESRGAN ONNX model: $e');
    }
  }

  void dispose() {
    _session?.release();
    _session = null;
    _loadFuture = null;
    try {
      OrtEnv.instance.release();
    } catch (_) {}
  }

  Future<File> enhance(File inputFile, {ProgressCallback? onProgress}) async {
    final bytes = await inputFile.readAsBytes();
    var source = img.decodeImage(bytes);
    if (source == null) {
      throw const FormatException('Could not decode the selected image.');
    }

    // EXIF orientation is baked into the decoded pixels where supported.
    final longest = max(source.width, source.height);
    if (longest > AppConstants.realEsrganMaxInputDimension) {
      final ratio = AppConstants.realEsrganMaxInputDimension / longest;
      source = img.copyResize(
        source,
        width: max(1, (source.width * ratio).round()),
        height: max(1, (source.height * ratio).round()),
        interpolation: img.Interpolation.cubic,
      );
    }

    final result = await upscale(source, onProgress: onProgress);
    final dir = await getApplicationDocumentsDirectory();
    final enhancedDir = Directory(p.join(dir.path, 'enhanced'));
    await enhancedDir.create(recursive: true);

    final out = File(p.join(enhancedDir.path, '${_uuid.v4()}_enhanced.png'));
    await out.writeAsBytes(img.encodePng(result), flush: true);
    onProgress?.call(1.0);
    return out;
  }

  Future<img.Image> upscale(
    img.Image source, {
    ProgressCallback? onProgress,
  }) async {
    await _ensureLoaded();
    final session = _session!;

    final scale = AppConstants.realEsrganScale;
    final tileSize = AppConstants.realEsrganTileSize;
    final pad = AppConstants.realEsrganTilePad;

    if (tileSize <= pad * 2) {
      throw StateError('Tile size must be greater than twice the overlap.');
    }

    final stride = tileSize - pad * 2;
    final tilesX = (source.width + stride - 1) ~/ stride;
    final tilesY = (source.height + stride - 1) ~/ stride;
    final total = max(1, tilesX * tilesY);
    var done = 0;

    final output = img.Image(
      width: source.width * scale,
      height: source.height * scale,
    );

    final inputName = session.inputNames.first;
    final outputName = session.outputNames.first;

    if (inputName != AppConstants.realEsrganInputName ||
        outputName != AppConstants.realEsrganOutputName) {
      throw StateError('Unexpected model tensors: $inputName -> $outputName');
    }

    for (var ty = 0; ty < tilesY; ty++) {
      for (var tx = 0; tx < tilesX; tx++) {
        final dstX = tx * stride;
        final dstY = ty * stride;
        final validW = min(stride, source.width - dstX);
        final validH = min(stride, source.height - dstY);

        // Each fixed-size model tile includes surrounding context.
        // Only its central, non-overlapping region is copied to the result.
        final input = _toNchw(
          source,
          dstX - pad,
          dstY - pad,
          tileSize,
          tileSize,
        );

        final inputValue = OrtValueTensor.createTensorWithDataList(input, [
          1,
          3,
          tileSize,
          tileSize,
        ]);
        final runOptions = OrtRunOptions();
        List<OrtValue?>? outputs;

        try {
          outputs = await session.runAsync(runOptions, {inputName: inputValue});
        } finally {
          inputValue.release();
          runOptions.release();
        }

        if (outputs == null || outputs.isEmpty || outputs.first == null) {
          for (final value in outputs ?? const <OrtValue?>[]) {
            value?.release();
          }
          throw StateError('Real-ESRGAN returned no output.');
        }

        try {
          final raw = outputs.first!.value;
          if (raw is! List) {
            throw StateError('Model output is not a tensor list.');
          }

          final enhanced = _outputToImage(raw);
          if (enhanced.width != tileSize * scale ||
              enhanced.height != tileSize * scale) {
            throw StateError(
              'Unexpected output: ${enhanced.width}x${enhanced.height}; '
              'expected ${tileSize * scale}x${tileSize * scale}.',
            );
          }

          final cropped = img.copyCrop(
            enhanced,
            x: pad * scale,
            y: pad * scale,
            width: validW * scale,
            height: validH * scale,
          );

          img.compositeImage(
            output,
            cropped,
            dstX: dstX * scale,
            dstY: dstY * scale,
          );
        } finally {
          for (final value in outputs) {
            value?.release();
          }
        }

        done++;
        onProgress?.call(done / total);
      }
    }

    return output;
  }

  List<List<List<List<double>>>> _toNchw(
    img.Image source,
    int x,
    int y,
    int width,
    int height,
  ) {
    final r = List.generate(
      height,
      (yy) => List.generate(width, (xx) {
        final sx = (x + xx).clamp(0, source.width - 1).toInt();
        final sy = (y + yy).clamp(0, source.height - 1).toInt();
        final px = source.getPixel(sx, sy);
        return px.r.toDouble() / 255.0;
      }),
    );
    final g = List.generate(
      height,
      (yy) => List.generate(width, (xx) {
        final sx = (x + xx).clamp(0, source.width - 1).toInt();
        final sy = (y + yy).clamp(0, source.height - 1).toInt();
        final px = source.getPixel(sx, sy);
        return px.g.toDouble() / 255.0;
      }),
    );
    final b = List.generate(
      height,
      (yy) => List.generate(width, (xx) {
        final sx = (x + xx).clamp(0, source.width - 1).toInt();
        final sy = (y + yy).clamp(0, source.height - 1).toInt();
        final px = source.getPixel(sx, sy);
        return px.b.toDouble() / 255.0;
      }),
    );
    return [
      [r, g, b],
    ];
  }

  img.Image _outputToImage(List nested) {
    dynamic value = nested;
    while (value is List && value.length == 1) {
      value = value[0];
    }
    if (value is! List || value.isEmpty) {
      throw StateError('Invalid Real-ESRGAN output tensor.');
    }

    // Standard export: [3, H, W]. Also accept [H, W, 3] so the engine is
    // resilient to another valid Real-ESRGAN ONNX export.
    final first = value[0];
    if (first is! List || first.isEmpty) {
      throw StateError('Unexpected Real-ESRGAN output layout.');
    }

    final isNchw = value.length == 3 && first.isNotEmpty && first[0] is List;

    final result = isNchw ? _fromNchw(value) : _fromNhwc(value);

    if (result.width == 0 || result.height == 0) {
      throw StateError('Empty Real-ESRGAN output.');
    }
    return result;
  }

  img.Image _fromNchw(List channels) {
    final height = (channels[0] as List).length;
    final width = ((channels[0] as List)[0] as List).length;
    final result = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      final rr = channels[0][y] as List;
      final gg = channels[1][y] as List;
      final bb = channels[2][y] as List;
      for (var x = 0; x < width; x++) {
        result.setPixelRgb(x, y, _byte(rr[x]), _byte(gg[x]), _byte(bb[x]));
      }
    }
    return result;
  }

  img.Image _fromNhwc(List rows) {
    final height = rows.length;
    final width = (rows[0] as List).length;
    final result = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      final row = rows[y] as List;
      for (var x = 0; x < width; x++) {
        final px = row[x] as List;
        result.setPixelRgb(x, y, _byte(px[0]), _byte(px[1]), _byte(px[2]));
      }
    }
    return result;
  }

  int _byte(dynamic value) {
    if (value is! num || !value.isFinite) {
      throw StateError('Real-ESRGAN returned a non-finite pixel value.');
    }
    final normalized = value.toDouble().clamp(0.0, 1.0);
    return (normalized * 255.0).round().clamp(0, 255);
  }
}
