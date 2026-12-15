import 'dart:io';

import 'package:flutter_litert/flutter_litert.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ai_enhancement_types.dart';

class LiteRTEsrganEngine {
  LiteRTEsrganEngine._();

  static final LiteRTEsrganEngine instance = LiteRTEsrganEngine._();

  Interpreter? _interpreter;
  Future<void>? _loading;

  Future<void> _load() async {
    if (_interpreter != null) return;

    _loading ??= () async {
      final interpreter = await Interpreter.fromAsset(
        'assets/models/ESRGAN.tflite',
      );
      interpreter.allocateTensors();

      final input = interpreter.getInputTensor(0);
      final output = interpreter.getOutputTensor(0);

      if (input.type.toString().toLowerCase().contains('float32') == false ||
          output.type.toString().toLowerCase().contains('float32') == false) {
        interpreter.close();
        throw UnsupportedError(
          'ESRGAN model must use float32 input and output.',
        );
      }

      final a = input.shape;
      final b = output.shape;

      if (a.length != 4 ||
          b.length != 4 ||
          a[0] != 1 ||
          b[0] != 1 ||
          a[3] != 3 ||
          b[3] != 3 ||
          a[1] <= 0 ||
          a[2] <= 0 ||
          b[1] <= 0 ||
          b[2] <= 0) {
        interpreter.close();
        throw UnsupportedError(
          'Unsupported ESRGAN tensor layout: $a -> $b',
        );
      }

      if (b[1] % a[1] != 0 || b[2] % a[2] != 0) {
        interpreter.close();
        throw UnsupportedError('Invalid ESRGAN output scale.');
      }

      _interpreter = interpreter;
    }();

    try {
      await _loading;
    } catch (_) {
      _loading = null;
      rethrow;
    }
  }

  Future<File> enhance(
    File inputFile, {
    ProgressCallback? onProgress,
  }) async {
    await _load();

    final interpreter = _interpreter!;
    final decoded = img.decodeImage(await inputFile.readAsBytes());

    if (decoded == null) {
      throw Exception('Could not decode selected image.');
    }

    final inputShape = interpreter.getInputTensor(0).shape;
    final outputShape = interpreter.getOutputTensor(0).shape;

    final tileH = inputShape[1];
    final tileW = inputShape[2];
    final outputH = outputShape[1];
    final outputW = outputShape[2];

    final scaleY = outputH ~/ tileH;
    final scaleX = outputW ~/ tileW;

    if (scaleX != scaleY || scaleX < 1) {
      throw Exception('Unsupported ESRGAN scaling ratio.');
    }

    final scale = scaleX;
    final result = img.Image(
      width: decoded.width * scale,
      height: decoded.height * scale,
    );

    final totalTiles =
        ((decoded.width + tileW - 1) ~/ tileW) *
        ((decoded.height + tileH - 1) ~/ tileH);

    var completed = 0;

    for (var top = 0; top < decoded.height; top += tileH) {
      for (var left = 0; left < decoded.width; left += tileW) {
        final input = [
          List.generate(
            tileH,
            (y) => List.generate(
              tileW,
              (x) {
                final sx = (left + x).clamp(0, decoded.width - 1);
                final sy = (top + y).clamp(0, decoded.height - 1);
                final pixel = decoded.getPixel(sx, sy);

                return [
                  pixel.r.toDouble() / 255.0,
                  pixel.g.toDouble() / 255.0,
                  pixel.b.toDouble() / 255.0,
                ];
              },
            ),
          ),
        ];

        final output = [
          List.generate(
            outputH,
            (_) => List.generate(
              outputW,
              (_) => List<double>.filled(3, 0),
            ),
          ),
        ];

        interpreter.run(input, output);

        var minValue = double.infinity;
        var maxValue = double.negativeInfinity;

        for (final row in output[0]) {
          for (final pixel in row) {
            for (final value in pixel) {
              if (value < minValue) minValue = value;
              if (value > maxValue) maxValue = value;
            }
          }
        }

        for (var y = 0; y < outputH; y++) {
          for (var x = 0; x < outputW; x++) {
            final dx = left * scale + x;
            final dy = top * scale + y;

            if (dx >= result.width || dy >= result.height) continue;

            final values = output[0][y][x];

            double convert(double value) {
              if (minValue >= 0 && maxValue <= 1.5) {
                return (value * 255).clamp(0, 255).toDouble();
              }
              if (minValue >= -1.1 && maxValue <= 1.1) {
                return ((value + 1) * 127.5).clamp(0, 255).toDouble();
              }
              return value.clamp(0, 255).toDouble();
            }

            result.setPixelRgb(
              dx,
              dy,
              convert(values[0]),
              convert(values[1]),
              convert(values[2]),
            );
          }
        }

        completed++;
        onProgress?.call(completed / totalTiles);
      }
    }

    final directory = await getTemporaryDirectory();
    final outputFile = File(
      p.join(
        directory.path,
        'pixup_esrgan_${DateTime.now().millisecondsSinceEpoch}.png',
      ),
    );

    await outputFile.writeAsBytes(img.encodePng(result));
    return outputFile;
  }

  void dispose() {
    _interpreter?.close();
    _interpreter = null;
    _loading = null;
  }
}
