import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

///Flutter Cache Manager
///Copyright (c) 2019 Rene Floor
///Released under MIT License.

class CacheStore {
  Duration cleanupRunMinInterval = const Duration(seconds: 60);
  Duration touchUpdateMinAge = const Duration(hours: 6);
  Duration touchFlushDelay = const Duration(seconds: 2);

  final _futureCache = <String, Future<CacheObject?>>{};
  final _memCache = <String, CacheObject>{};
  final _pendingTouches = <String, CacheObject>{};

  FileSystem fileSystem;

  final Config _config;

  String get storeKey => _config.cacheKey;
  final Future<CacheInfoRepository> _cacheInfoRepository;

  int get _capacity => _config.maxNrOfCacheObjects;

  Duration get _maxAge => _config.stalePeriod;

  DateTime lastCleanupRun = DateTime.now();
  Timer? _scheduledCleanup;
  Timer? _touchFlushTimer;
  bool _disposed = false;

  CacheStore(Config config)
      : _config = config,
        fileSystem = config.fileSystem,
        _cacheInfoRepository = config.repo.open().then((value) => config.repo);

  Future<FileInfo?> getFile(String key, {bool ignoreMemCache = false}) async {
    final cacheObject =
        await retrieveCacheData(key, ignoreMemCache: ignoreMemCache);
    if (cacheObject == null) {
      return null;
    }
    final file = await fileSystem.createFile(cacheObject.relativePath);
    cacheLogger.log(
        'CacheManager: Loaded $key from cache', CacheManagerLogLevel.verbose);

    return FileInfo(
      file,
      FileSource.Cache,
      cacheObject.validTill,
      cacheObject.url,
    );
  }

  Future<void> putFile(CacheObject cacheObject) async {
    _pendingTouches.remove(cacheObject.key);
    _memCache[cacheObject.key] = cacheObject;
    final dynamic out = await _updateCacheDataInDatabase(cacheObject);

    // We update the cache object with the id if returned by the repository
    if (out is CacheObject && out.id != null) {
      _memCache[cacheObject.key] = cacheObject.copyWith(id: out.id);
    }
  }

  Future<CacheObject?> retrieveCacheData(String key,
      {bool ignoreMemCache = false}) async {
    if (!ignoreMemCache && _memCache.containsKey(key)) {
      if (await _fileExists(_memCache[key])) {
        return _memCache[key];
      }
    }
    if (!_futureCache.containsKey(key)) {
      final completer = Completer<CacheObject?>();
      _getCacheDataFromDatabase(key).then((cacheObject) async {
        if (cacheObject?.id != null && !await _fileExists(cacheObject)) {
          final provider = await _cacheInfoRepository;
          await provider.delete(cacheObject!.id!);
          cacheObject = null;
        }

        if (cacheObject == null) {
          _memCache.remove(key);
        } else {
          _memCache[key] = cacheObject;
        }
        completer.complete(cacheObject);
        _futureCache.remove(key);
      });
      _futureCache[key] = completer.future;
    }
    return _futureCache[key];
  }

  Future<FileInfo?> getFileFromMemory(String key) async {
    final cacheObject = _memCache[key];
    if (cacheObject == null) {
      return null;
    }
    final file = await fileSystem.createFile(cacheObject.relativePath);
    return FileInfo(
        file, FileSource.Cache, cacheObject.validTill, cacheObject.url);
  }

  Future<bool> _fileExists(CacheObject? cacheObject) async {
    if (cacheObject == null) {
      return false;
    }
    final file = await fileSystem.createFile(cacheObject.relativePath);
    return file.exists();
  }

  Future<CacheObject?> _getCacheDataFromDatabase(String key) async {
    final provider = await _cacheInfoRepository;
    final data = await provider.get(key);
    if (data != null && await _fileExists(data)) {
      _scheduleTouchUpdate(data);
    }
    _scheduleCleanup();
    return data;
  }

  void _scheduleTouchUpdate(CacheObject cacheObject) {
    if (_disposed) return;
    final touched = cacheObject.touched;
    if (touched != null &&
        clock.now().difference(touched) < touchUpdateMinAge) {
      return;
    }
    _pendingTouches[cacheObject.key] = cacheObject;
    _touchFlushTimer ??= Timer(touchFlushDelay, () {
      unawaited(_flushPendingTouches());
    });
  }

  Future<void> _flushPendingTouches() async {
    _touchFlushTimer = null;
    if (_disposed || _pendingTouches.isEmpty) {
      _pendingTouches.clear();
      return;
    }
    final batch = _pendingTouches.values.toList(growable: false);
    _pendingTouches.clear();
    try {
      final provider = await _cacheInfoRepository;
      if (_disposed) return;
      await provider.touchAll(batch);
    } catch (_) {
      // Ignore errors from deferred touch flushes (e.g. store closed during flush).
    }
  }

  void _scheduleCleanup() {
    if (_disposed || _scheduledCleanup != null) {
      return;
    }
    _scheduledCleanup = Timer(cleanupRunMinInterval, () {
      _scheduledCleanup = null;
      if (!_disposed) {
        unawaited(_cleanupCache());
      }
    });
  }

  Future<dynamic> _updateCacheDataInDatabase(CacheObject cacheObject) async {
    final provider = await _cacheInfoRepository;
    return provider.updateOrInsert(cacheObject);
  }

  Future<void> _cleanupCache() async {
    if (_disposed) return;
    try {
      final toRemove = <int>[];
      final provider = await _cacheInfoRepository;
      if (_disposed) return;

      final overCapacity = await provider.getObjectsOverCapacity(_capacity);
      for (final cacheObject in overCapacity) {
        await _removeCachedFile(cacheObject, toRemove);
      }

      final oldObjects = await provider.getOldObjects(_maxAge);
      for (final cacheObject in oldObjects) {
        await _removeCachedFile(cacheObject, toRemove);
      }

      if (!_disposed && toRemove.isNotEmpty) {
        await provider.deleteAll(toRemove);
      }
    } catch (_) {
      // Ignore cleanup errors if the store was closed or disk access failed.
    }
  }

  Future<void> emptyCache() async {
    _pendingTouches.clear();
    final provider = await _cacheInfoRepository;
    final toRemove = <int>[];
    final allObjects = await provider.getAllObjects();
    var futures = <Future>[];
    for (final cacheObject in allObjects) {
      futures.add(_removeCachedFile(cacheObject, toRemove));
    }
    await Future.wait(futures);
    if (toRemove.isNotEmpty) {
      await provider.deleteAll(toRemove);
    }
  }

  void emptyMemoryCache() {
    _memCache.clear();
  }

  Future<void> removeCachedFile(CacheObject cacheObject) async {
    final provider = await _cacheInfoRepository;
    final toRemove = <int>[];
    await _removeCachedFile(cacheObject, toRemove);
    if (toRemove.isNotEmpty) {
      await provider.deleteAll(toRemove);
    }
  }

  Future<void> _removeCachedFile(
      CacheObject cacheObject, List<int> toRemove) async {
    if (cacheObject.id == null || toRemove.contains(cacheObject.id)) return;

    toRemove.add(cacheObject.id!);
    _pendingTouches.remove(cacheObject.key);
    if (_memCache.containsKey(cacheObject.key)) {
      _memCache.remove(cacheObject.key);
    }
    if (_futureCache.containsKey(cacheObject.key)) {
      await _futureCache.remove(cacheObject.key);
    }
    final file = await fileSystem.createFile(cacheObject.relativePath);

    if (await file.exists()) {
      try {
        await file.delete();
        // ignore: unused_catch_clause
      } on PathNotFoundException catch (e) {
        // File has already been deleted. Do nothing #184
      }
    }
  }

  bool memoryCacheContainsKey(String key) {
    return _memCache.containsKey(key);
  }

  Future<void> dispose() async {
    _disposed = true;
    _touchFlushTimer?.cancel();
    _touchFlushTimer = null;
    _pendingTouches.clear();
    _scheduledCleanup?.cancel();
    _scheduledCleanup = null;
    final provider = await _cacheInfoRepository;
    await provider.close();
  }

  Future<int> getCacheSize() async {
    final provider = await _cacheInfoRepository;
    final allObjects = await provider.getAllObjects();
    int total = 0;
    for (var cacheObject in allObjects) {
      total += cacheObject.length ?? 0;
    }
    return total;
  }
}
