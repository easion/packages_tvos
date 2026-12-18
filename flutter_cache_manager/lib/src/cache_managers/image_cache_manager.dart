import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file/file.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

const supportedFileNames = ['jpg', 'jpeg', 'png', 'tga', 'cur', 'ico'];

mixin ImageCacheManager on BaseCacheManager {
  /// Returns a resized image file to fit within maxHeight and maxWidth. It
  /// tries to keep the aspect ratio. It stores the resized image by adding
  /// the size to the key or url. For example when resizing
  /// https://via.placeholder.com/150 to max width 100 and height 75 it will
  /// store it with cacheKey resized_w100_h75_https://via.placeholder.com/150.
  ///
  /// When the resized file is not found in the cache the original is fetched
  /// from the cache or online and stored in the cache. Then it is resized
  /// and returned to the caller.
  Stream<FileResponse> getImageFile(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
    int? maxHeight,
    int? maxWidth,
  }) async* {
    if (maxHeight == null && maxWidth == null) {
      yield* getFileStream(url,
          key: key, headers: headers, withProgress: withProgress);
      return;
    }
    key ??= url;

    var resizedKey = 'resized';
    if (maxWidth != null) resizedKey += '_w$maxWidth';
    if (maxHeight != null) resizedKey += '_h$maxHeight';
    resizedKey += '_$key';

    final fromCache = await getFileFromCache(resizedKey);
    if (fromCache != null) {
      yield fromCache;
      if (fromCache.validTill.isAfter(DateTime.now())) {
        return;
      }
      withProgress = false;
    }

    // Use a shared Future instead of a broadcast Stream so concurrent callers
    // never miss already-emitted FileInfo events and cancelled/failed callers
    // never strand a dead stream inside the map.
    final running = _runningResizes[resizedKey];
    if (running != null) {
      final result = await running;
      if (result != null) {
        yield result;
        return;
      }
      // First caller cancelled before emitting FileInfo; fall through and fetch
      // cleanly instead of completing with zero frames.
    }

    final completer = Completer<FileInfo?>();
    // Prevent unhandled zone errors when no concurrent waiter is attached.
    completer.future.ignore();
    _runningResizes[resizedKey] = completer.future;
    FileInfo? lastFileInfo;
    try {
      await for (final response in _fetchedResizedFile(
        url,
        key,
        resizedKey,
        headers,
        withProgress,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
      )) {
        if (response is FileInfo) {
          lastFileInfo = response;
        }
        yield response;
      }
      if (!completer.isCompleted) {
        completer.complete(lastFileInfo);
      }
    } catch (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
      rethrow;
    } finally {
      if (!completer.isCompleted) {
        // Caller cancelled stream early (e.g. scrolled out of view): resolve
        // with whatever FileInfo we already had (or null) and always clean up.
        completer.complete(lastFileInfo);
      }
      if (identical(_runningResizes[resizedKey], completer.future)) {
        _runningResizes.remove(resizedKey);
      }
    }
  }

  final Map<String, Future<FileInfo?>> _runningResizes = {};

  Future<FileInfo> _resizeImageFile(
    FileInfo originalFile,
    String key,
    int? maxWidth,
    int? maxHeight,
  ) async {
    final originalFileName = originalFile.file.path;
    final fileExtension = originalFileName.split('.').last.toLowerCase();
    if (!supportedFileNames.contains(fileExtension)) {
      return originalFile;
    }

    final bytes = await originalFile.file.readAsBytes();
    final ui.Image image = await _decodeImageBytes(bytes);
    final int imageWidth;
    final int imageHeight;
    try {
      imageWidth = image.width;
      imageHeight = image.height;
    } finally {
      image.dispose();
    }

    final shouldResize = (maxWidth != null && imageWidth > maxWidth) ||
        (maxHeight != null && imageHeight > maxHeight);
    if (!shouldResize) return originalFile;

    int? targetWidth = maxWidth;
    int? targetHeight = maxHeight;
    if (targetWidth != null && targetHeight != null) {
      final resizeFactorWidth = imageWidth / targetWidth;
      final resizeFactorHeight = imageHeight / targetHeight;
      final resizeFactor = max(resizeFactorHeight, resizeFactorWidth);

      targetWidth = max(1, (imageWidth / resizeFactor).round());
      targetHeight = max(1, (imageHeight / resizeFactor).round());
    }

    final resized = await _decodeImageBytes(
      bytes,
      width: targetWidth,
      height: targetHeight,
    );
    final Uint8List resizedFile;
    try {
      final byteData = await resized.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return originalFile;
      resizedFile = byteData.buffer.asUint8List();
    } finally {
      resized.dispose();
    }

    final rawAge = originalFile.validTill.difference(DateTime.now());
    final maxAge = rawAge.isNegative ? const Duration(days: 30) : rawAge;

    final file = await putFile(
      originalFile.originalUrl,
      resizedFile,
      key: key,
      maxAge: maxAge,
      fileExtension: fileExtension,
    );

    return FileInfo(
      file,
      originalFile.source,
      originalFile.validTill,
      originalFile.originalUrl,
    );
  }

  Stream<FileResponse> _fetchedResizedFile(
    String url,
    String originalKey,
    String resizedKey,
    Map<String, String>? headers,
    bool withProgress, {
    int? maxWidth,
    int? maxHeight,
  }) async* {
    await for (final response in getFileStream(
      url,
      key: originalKey,
      headers: headers,
      withProgress: withProgress,
    )) {
      if (response is DownloadProgress) {
        yield response;
      }
      if (response is FileInfo) {
        yield await _resizeImageFile(
          response,
          resizedKey,
          maxWidth,
          maxHeight,
        );
      }
    }
  }
}

/// Decodes image bytes directly via [ui.instantiateImageCodec] without touching
/// Flutter's global [ImageCache], disposing the codec immediately and surfacing
/// decode errors cleanly so callers never hang or leak native image memory.
Future<ui.Image> _decodeImageBytes(
  Uint8List bytes, {
  int? width,
  int? height,
}) async {
  final codec = await ui.instantiateImageCodec(
    bytes,
    targetWidth: width,
    targetHeight: height,
  );
  try {
    final frame = await codec.getNextFrame();
    return frame.image;
  } finally {
    codec.dispose();
  }
}
