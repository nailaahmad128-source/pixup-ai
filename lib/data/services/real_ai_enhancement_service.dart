import 'dart:io';

import 'ai_enhancement_types.dart';
import 'ffmpeg_video_enhancer.dart';
import 'litert_esrgan_engine.dart';

/// Main enhancement service used by the UI.
///
/// Photo enhancement is genuine local Real-ESRGAN inference. Video
/// enhancement uses a short-clip Real-ESRGAN frame pipeline and falls back to
/// a real FFmpeg restoration/upscale pipeline for longer or memory-heavy clips.
/// No API key or paid cloud service is required.
class RealAIEnhancementService implements AIEnhancementService {
  final FFmpegVideoEnhancer _videoEnhancer = FFmpegVideoEnhancer();

  @override
  Future<File> enhancePhoto(
    File input, {
    ProgressCallback? onProgress,
  }) async {
    onProgress?.call(0.02);
    final result = await LiteRTEsrganEngine.instance.enhance(
      input,
      onProgress: (p) => onProgress?.call(0.05 + p * 0.93),
    );
    onProgress?.call(1.0);
    return result;
  }

  @override
  Future<File> enhanceVideo(
    File input, {
    ProgressCallback? onProgress,
  }) async {
    return _videoEnhancer.enhance(
      input,
      onProgress: onProgress,
    );
  }
}
