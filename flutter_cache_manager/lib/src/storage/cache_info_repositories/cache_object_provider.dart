import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/src/storage/cache_info_repositories/cache_info_repository.dart';
import 'package:flutter_cache_manager/src/storage/cache_info_repositories/helper_methods.dart';
import 'package:flutter_cache_manager/src/storage/cache_object.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

const _tableCacheObject = 'cacheObject';
const _indexCacheObjectKey = '$_tableCacheObject${CacheObject.columnKey}';
const _indexCacheObjectTouched =
    '$_tableCacheObject${CacheObject.columnTouched}';
const _deleteBatchSize = 500;

typedef DatabaseOpener = Future<Database> Function(
  String path, {
  int? version,
  OnDatabaseConfigureFn? onConfigure,
  OnDatabaseCreateFn? onCreate,
  OnDatabaseVersionChangeFn? onUpgrade,
});

class CacheObjectProvider extends CacheInfoRepository
    with CacheInfoRepositoryHelperMethods {
  Database? db;
  String? _path;
  String? databaseName;
  final DatabaseOpener _openDatabaseFn;
  final Future<String> Function()? _pathResolver;

  Map<String, CacheObject>? _memoryIndex;
  final Map<int, String> _idToKey = <int, String>{};

  /// Either the path or the database name should be provided.
  /// If the path is provider it should end with '{databaseName}.db',
  /// for example: /data/user/0/com.example.example/databases/imageCache.db
  CacheObjectProvider({
    String? path,
    this.databaseName,
    @visibleForTesting DatabaseOpener? databaseOpener,
    @visibleForTesting Future<String> Function()? pathResolver,
  })  : _path = path,
        _openDatabaseFn = databaseOpener ?? _defaultOpenDatabase,
        _pathResolver = pathResolver;

  static Future<Database> _defaultOpenDatabase(
    String path, {
    int? version,
    OnDatabaseConfigureFn? onConfigure,
    OnDatabaseCreateFn? onCreate,
    OnDatabaseVersionChangeFn? onUpgrade,
  }) {
    return openDatabase(
      path,
      version: version,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
    );
  }

  @visibleForTesting
  bool get isMemoryIndexLoaded => _memoryIndex != null;

  @visibleForTesting
  int get memoryIndexLength => _memoryIndex?.length ?? 0;

  void _clearMemoryIndex() {
    _memoryIndex = null;
    _idToKey.clear();
  }

  void _putInMemoryIndex(CacheObject cacheObject) {
    final index = _memoryIndex;
    if (index == null) return;
    final id = cacheObject.id;
    if (id != null) {
      final previousKeyForId = _idToKey[id];
      if (previousKeyForId != null && previousKeyForId != cacheObject.key) {
        index.remove(previousKeyForId);
      }
    }
    final previousForKey = index[cacheObject.key];
    if (previousForKey?.id != null && previousForKey!.id != id) {
      _idToKey.remove(previousForKey.id);
    }
    index[cacheObject.key] = cacheObject;
    if (id != null) {
      _idToKey[id] = cacheObject.key;
    }
  }

  void _removeIdFromMemoryIndex(int id) {
    final key = _idToKey.remove(id);
    if (key == null) return;
    final index = _memoryIndex;
    if (index == null) return;
    final existing = index[key];
    if (existing == null || existing.id == id) {
      index.remove(key);
    }
  }

  void _touchInMemoryIndex(
    Iterable<CacheObject> cacheObjects,
    DateTime touchedAt,
  ) {
    final index = _memoryIndex;
    if (index == null) return;
    for (final obj in cacheObjects) {
      final id = obj.id;
      if (id == null) continue;
      final key = _idToKey[id] ?? obj.key;
      final current = index[key];
      if (current == null || current.id != id) continue;
      index[key] = CacheObject(
        current.url,
        key: current.key,
        id: current.id,
        relativePath: current.relativePath,
        validTill: current.validTill,
        eTag: current.eTag,
        length: current.length,
        touched: touchedAt,
      );
    }
  }

  Future<void> _preloadMemoryIndex(Database database) async {
    final rows = await database.query(_tableCacheObject, columns: null);
    final index = <String, CacheObject>{};
    _idToKey.clear();
    for (final row in rows) {
      final obj = CacheObject.fromMap(row.cast<String, dynamic>());
      final previous = index[obj.key];
      if (previous?.id != null && previous!.id != obj.id) {
        _idToKey.remove(previous.id);
      }
      index[obj.key] = obj;
      if (obj.id != null) {
        _idToKey[obj.id!] = obj.key;
      }
    }
    _memoryIndex = index;
  }

  @visibleForTesting
  static Future<void> configureDatabase(Database db) async {
    for (final pragma in const [
      'PRAGMA journal_mode=WAL',
      'PRAGMA synchronous=NORMAL',
      'PRAGMA busy_timeout=5000',
    ]) {
      try {
        await db.rawQuery(pragma);
      } catch (_) {
        // Ignore unsupported PRAGMA errors on quirky Android/TV ROMs so DB open never fails.
      }
    }
  }

  @visibleForTesting
  static Future<void> createTables(Database db) async {
    await db.execute('''
      create table $_tableCacheObject (
        ${CacheObject.columnId} integer primary key,
        ${CacheObject.columnUrl} text,
        ${CacheObject.columnKey} text,
        ${CacheObject.columnPath} text,
        ${CacheObject.columnETag} text,
        ${CacheObject.columnValidTill} integer,
        ${CacheObject.columnTouched} integer,
        ${CacheObject.columnLength} integer
      )
    ''');
    await db.execute('''
      create unique index if not exists $_indexCacheObjectKey
        on $_tableCacheObject (${CacheObject.columnKey})
    ''');
    await db.execute('''
      create index if not exists $_indexCacheObjectTouched
        on $_tableCacheObject (${CacheObject.columnTouched})
    ''');
  }

  @visibleForTesting
  static Future<void> upgradeTables(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    // Migration for adding the optional key, does the following:
    // Adds the new column
    // Creates a unique index for the column
    // Migrates over any existing URLs to keys
    if (oldVersion <= 1) {
      var alreadyHasKeyColumn = false;
      try {
        await db.execute('''
          alter table $_tableCacheObject
          add ${CacheObject.columnKey} text;
        ''');
      } on DatabaseException catch (e) {
        if (!e.isDuplicateColumnError(CacheObject.columnKey)) rethrow;
        alreadyHasKeyColumn = true;
      }
      await db.execute('''
        update $_tableCacheObject
          set ${CacheObject.columnKey} = ${CacheObject.columnUrl}
          where ${CacheObject.columnKey} is null;
      ''');

      if (!alreadyHasKeyColumn) {
        await db.execute('''
          create index if not exists $_indexCacheObjectKey
            on $_tableCacheObject (${CacheObject.columnKey});
        ''');
      }
    }
    if (oldVersion <= 2) {
      try {
        await db.execute('''
          alter table $_tableCacheObject
          add ${CacheObject.columnLength} integer;
        ''');
      } on DatabaseException catch (e) {
        if (!e.isDuplicateColumnError(CacheObject.columnLength)) rethrow;
      }
    }
    if (oldVersion < 4) {
      await db.execute('''
        update $_tableCacheObject
          set ${CacheObject.columnKey} = ${CacheObject.columnUrl}
          where ${CacheObject.columnKey} is null
      ''');
      await db.execute('''
        delete from $_tableCacheObject
          where ${CacheObject.columnId} not in (
            select max(${CacheObject.columnId})
            from $_tableCacheObject
            group by ${CacheObject.columnKey}
          )
      ''');
      await db.execute('drop index if exists $_indexCacheObjectKey');
      await db.execute('''
        create unique index if not exists $_indexCacheObjectKey
          on $_tableCacheObject (${CacheObject.columnKey})
      ''');
      await db.execute('''
        create index if not exists $_indexCacheObjectTouched
          on $_tableCacheObject (${CacheObject.columnTouched})
      ''');
    }
  }

  @override
  Future<bool> open() async {
    if (!shouldOpenOnNewConnection()) {
      return openCompleter!.future;
    }
    try {
      final path = await (_pathResolver != null ? _pathResolver!() : _getPath());
      await File(path).parent.create(recursive: true);
      final database = await _openDatabaseFn(
        path,
        version: 4,
        onConfigure: configureDatabase,
        onCreate: (Database db, int version) => createTables(db),
        onUpgrade: upgradeTables,
      );
      db = database;
      await _preloadMemoryIndex(database);
      return opened();
    } catch (e, st) {
      _clearMemoryIndex();
      final completer = openCompleter;
      openConnections = 0;
      openCompleter = null;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(e, st);
      }
      rethrow;
    }
  }

  @override
  Future<dynamic> updateOrInsert(CacheObject cacheObject) {
    if (cacheObject.id == null) {
      return insert(cacheObject);
    } else {
      return update(cacheObject);
    }
  }

  @override
  Future<CacheObject> insert(CacheObject cacheObject,
      {bool setTouchedToNow = true}) async {
    final map = cacheObject.toMap(setTouchedToNow: setTouchedToNow);
    final id = await db!.insert(
      _tableCacheObject,
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    final stored = CacheObject.fromMap({...map, CacheObject.columnId: id});
    _putInMemoryIndex(stored);
    return stored;
  }

  @override
  Future<CacheObject?> get(String key) async {
    final index = _memoryIndex;
    if (index != null) {
      return index[key];
    }
    final List<Map<dynamic, dynamic>> maps = await db!.query(
      _tableCacheObject,
      columns: null,
      where: '${CacheObject.columnKey} = ?',
      whereArgs: [key],
    );
    if (maps.isNotEmpty) {
      return CacheObject.fromMap(maps.first.cast<String, dynamic>());
    }
    return null;
  }

  @override
  Future<int> delete(int id) async {
    final deleted = await db!.delete(_tableCacheObject,
        where: '${CacheObject.columnId} = ?', whereArgs: [id]);
    _removeIdFromMemoryIndex(id);
    return deleted;
  }

  @override
  Future<int> deleteAll(Iterable<int> ids) async {
    final idList = ids.toList(growable: false);
    if (idList.isEmpty) return 0;
    var deleted = 0;
    for (var i = 0; i < idList.length; i += _deleteBatchSize) {
      final end = i + _deleteBatchSize < idList.length
          ? i + _deleteBatchSize
          : idList.length;
      final chunk = idList.sublist(i, end);
      deleted += await db!.delete(
        _tableCacheObject,
        where: '${CacheObject.columnId} IN (${chunk.join(',')})',
      );
    }
    for (final id in idList) {
      _removeIdFromMemoryIndex(id);
    }
    return deleted;
  }

  @override
  Future<int> update(CacheObject cacheObject,
      {bool setTouchedToNow = true}) async {
    final map = cacheObject.toMap(setTouchedToNow: setTouchedToNow);
    final updatedRows = await db!.update(
      _tableCacheObject,
      map,
      where: '${CacheObject.columnId} = ?',
      whereArgs: [cacheObject.id],
    );
    if (updatedRows > 0 && cacheObject.id != null) {
      _putInMemoryIndex(
        CacheObject.fromMap({...map, CacheObject.columnId: cacheObject.id!}),
      );
    }
    return updatedRows;
  }

  @override
  Future<void> touchAll(Iterable<CacheObject> cacheObjects) async {
    final database = db;
    if (database == null || !database.isOpen) return;
    final list = cacheObjects.where((e) => e.id != null).toList(growable: false);
    if (list.isEmpty) return;
    final nowMillis = clock.now().millisecondsSinceEpoch;
    final batch = database.batch();
    for (final cacheObject in list) {
      batch.update(
        _tableCacheObject,
        {CacheObject.columnTouched: nowMillis},
        where: '${CacheObject.columnId} = ?',
        whereArgs: [cacheObject.id!],
      );
    }
    await batch.commit(noResult: true);
    _touchInMemoryIndex(
      list,
      DateTime.fromMillisecondsSinceEpoch(nowMillis),
    );
  }

  @override
  Future<List<CacheObject>> getAllObjects() async {
    return CacheObject.fromMapList(
      await db!.query(_tableCacheObject, columns: null),
    );
  }

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) async {
    return CacheObject.fromMapList(await db!.query(
      _tableCacheObject,
      columns: null,
      orderBy: '${CacheObject.columnTouched} DESC',
      where: '${CacheObject.columnTouched} < ?',
      whereArgs: [
        DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch
      ],
      limit: 100,
      offset: capacity,
    ));
  }

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) async {
    return CacheObject.fromMapList(await db!.query(
      _tableCacheObject,
      where: '${CacheObject.columnTouched} < ?',
      columns: null,
      whereArgs: [DateTime.now().subtract(maxAge).millisecondsSinceEpoch],
      limit: 100,
    ));
  }

  @override
  Future<bool> close() async {
    if (!shouldClose()) return false;
    _clearMemoryIndex();
    await db!.close();
    return true;
  }

  @override
  Future<void> deleteDataFile() async {
    _clearMemoryIndex();
    await (_pathResolver != null ? _pathResolver!() : _getPath());
  }

  @override
  Future<bool> exists() async {
    final path = await _getPath();
    return File(path).exists();
  }

  Future<String> _getPath() async {
    Directory directory;
    if (_path != null) {
      directory = File(_path!).parent;
    } else {
      directory = await getApplicationSupportDirectory();
    }
    await directory.create(recursive: true);
    if (_path == null || !_path!.endsWith('.db')) {
      _path = join(directory.path, '$databaseName.db');
    }
    await _migrateOldDbPath(_path!);
    return _path!;
  }

  // Migration for pre-V2 path on iOS and macOS
  Future<void> _migrateOldDbPath(String newDbPath) async {
    final oldDbPath = join(await getDatabasesPath(), '$databaseName.db');
    if (oldDbPath != newDbPath && await File(oldDbPath).exists()) {
      try {
        await File(oldDbPath).rename(newDbPath);
      } on FileSystemException {
        // If we can not read the old db, a new one will be created.
      }
    }
  }
}
