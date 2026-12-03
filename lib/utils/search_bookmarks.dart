import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class SearchBookmark {
  const SearchBookmark({
    required this.name,
    required this.query,
    this.directory,
    this.appScope,
    this.caseSensitive = false,
    this.category,
    this.sizeMin = '',
    this.sizeMax = '',
    this.dateMode,
    this.dateFrom = '',
    this.dateTo = '',
    this.showHidden = false,
    this.sortKey = 'name',
    this.sortDesc = false,
  });

  final String name;
  final String query;
  final String? directory;
  final Map<String, dynamic>? appScope;
  final bool caseSensitive;
  final String? category;
  final String sizeMin;
  final String sizeMax;
  final String? dateMode;
  final String dateFrom;
  final String dateTo;
  final bool showHidden;
  final String sortKey;
  final bool sortDesc;

  factory SearchBookmark.fromJson(Map<String, dynamic> data) => SearchBookmark(
    name: data['name'] as String,
    query: data['query'] as String,
    directory: data['directory'] as String?,
    appScope: data['appScope'] as Map<String, dynamic>?,
    caseSensitive: data['caseSensitive'] == true,
    category: data['category'] as String?,
    sizeMin: data['sizeMin'] as String? ?? '',
    sizeMax: data['sizeMax'] as String? ?? '',
    dateMode: data['dateMode'] as String?,
    dateFrom: data['dateFrom'] as String? ?? '',
    dateTo: data['dateTo'] as String? ?? '',
    showHidden: data['showHidden'] == true,
    sortKey: data['sortKey'] as String? ?? 'name',
    sortDesc: data['sortDesc'] == true,
  );

  Map<String, dynamic> _toJson() => {
    'name': name,
    'query': query,
    'directory': directory,
    'appScope': appScope,
    'caseSensitive': caseSensitive,
    'category': category,
    'sizeMin': sizeMin,
    'sizeMax': sizeMax,
    'dateMode': dateMode,
    'dateFrom': dateFrom,
    'dateTo': dateTo,
    'showHidden': showHidden,
    'sortKey': sortKey,
    'sortDesc': sortDesc,
  };
}

class SearchBookmarks {
  static const _key = 'searchBookmarks';

  static Future<List<SearchBookmark>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final bookmarks = <SearchBookmark>[];
    for (final row in prefs.getStringList(_key) ?? const <String>[]) {
      try {
        bookmarks.add(
          SearchBookmark.fromJson(jsonDecode(row) as Map<String, dynamic>),
        );
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return bookmarks;
  }

  static Future<void> save(List<SearchBookmark> bookmarks) async {
    final prefs = await SharedPreferences.getInstance();
    final rows = bookmarks.map((entry) => jsonEncode(entry._toJson())).toList();
    if (!await prefs.setStringList(_key, rows)) {
      throw StateError('无法更新搜索书签');
    }
  }
}
