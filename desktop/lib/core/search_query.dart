part of 'index.dart';

typedef _SearchMatch = bool Function(_SearchRow row);

const _categories = {
  'image': {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'heic',
    'heif',
    'bmp',
    'dng',
    'avif',
  },
  'video': {
    'mp4',
    'mkv',
    'avi',
    'mov',
    'webm',
    '3gp',
    'm4v',
    'flv',
    'ts',
    'mpeg',
    'mpg',
  },
  'audio': {
    'mp3',
    'flac',
    'wav',
    'ogg',
    'm4a',
    'aac',
    'opus',
    'amr',
    'wma',
    'mid',
  },
  'doc': {
    'pdf',
    'doc',
    'docx',
    'xls',
    'xlsx',
    'ppt',
    'pptx',
    'txt',
    'md',
    'epub',
    'mobi',
    'csv',
    'json',
    'xml',
    'html',
    'htm',
  },
  'apk': {'apk', 'xapk', 'apks'},
  'archive': {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'},
};

String _extension(String name) {
  final dot = name.lastIndexOf('.');
  return dot < 0 || dot == name.length - 1
      ? ''
      : name.substring(dot + 1).toLowerCase();
}

class _SearchRow {
  _SearchRow(this.dataset);
  final _DesktopSearchDataset dataset;
  late DesktopEntry entry;
  String? _path;
  String? _lowerPath;
  String? _ext;

  void use(DesktopEntry candidate) {
    entry = candidate;
    _path = null;
    _lowerPath = null;
    _ext = null;
  }

  String get path => _path ??= dataset.pathOf(entry);
  String get lowerPath => _lowerPath ??= path.toLowerCase();
  String get lowerName => dataset.lowerName(entry.name);
  String get ext => _ext ??= _extension(entry.name);
  bool get hidden => entry.name.startsWith('.');
}

enum _SearchTokenKind { word, left, right, and, or, not }

class _SearchToken {
  const _SearchToken(
    this.kind, [
    this.value = '',
    this.literal = false,
    this.ranged = false,
  ]);
  final _SearchTokenKind kind;
  final String value;
  final bool literal;
  final bool ranged;
}

List<_SearchToken> _tokenizeSearch(String input) {
  if (input.length > 8192) {
    throw const FormatException('查询过长。');
  }
  final tokens = <_SearchToken>[];
  var offset = 0;
  bool space(String value) => value.trim().isEmpty;
  final delimiters = {
    '(': _SearchTokenKind.left,
    ')': _SearchTokenKind.right,
    '|': _SearchTokenKind.or,
    '&': _SearchTokenKind.and,
    '!': _SearchTokenKind.not,
  };
  while (offset < input.length) {
    final ch = input[offset];
    if (space(ch)) {
      offset++;
      continue;
    }
    if (delimiters[ch] case final token?) {
      offset++;
      if ((ch == '|' || ch == '&') &&
          offset < input.length &&
          input[offset] == ch) {
        offset++;
      }
      tokens.add(_SearchToken(token));
      continue;
    }

    final value = StringBuffer();
    var quoted = false;
    var hadQuotes = false;
    final startsQuoted = ch == '"';
    while (offset < input.length) {
      final char = input[offset];
      if (char == '"') {
        quoted = !quoted;
        hadQuotes = true;
        offset++;
        continue;
      }
      if (quoted &&
          char == '\\' &&
          offset + 1 < input.length &&
          (input[offset + 1] == '"' || input[offset + 1] == '\\')) {
        value.write(input[offset + 1]);
        offset += 2;
        continue;
      }
      if (!quoted &&
          (space(char) || (char != '!' && delimiters.containsKey(char)))) {
        break;
      }
      value.write(char);
      offset++;
    }
    if (quoted) throw const FormatException('引号未闭合。');
    final text = value.toString();
    if (text.isEmpty) throw const FormatException('引号内请输入搜索词。');
    final kind = hadQuotes
        ? _SearchTokenKind.word
        : switch (text.toLowerCase()) {
            'and' => _SearchTokenKind.and,
            'or' => _SearchTokenKind.or,
            'not' => _SearchTokenKind.not,
            _ => _SearchTokenKind.word,
          };
    tokens.add(_SearchToken(kind, text, startsQuoted, !hadQuotes));
  }
  if (tokens.length > 256) {
    throw const FormatException('查询词过多。');
  }
  return tokens;
}

class _SearchParser {
  _SearchParser(this.request, this.now) {
    caseSensitive = request.caseSensitive;
    showHidden = request.showHidden;
    for (final token in _tokenizeSearch(request.query)) {
      final part = token.value.split(':');
      if (token.literal || !token.ranged || part.length != 2) {
        tokens.add(token);
        continue;
      }
      final key = part.first.toLowerCase();
      final value = part.last.toLowerCase();
      if (key == 'case') {
        caseSensitive = _switch(value, 'case');
      } else if (key == 'hidden' && value != 'only') {
        showHidden = _switch(value, 'hidden');
      } else {
        if (key == 'hidden' && value == 'only') showHidden = true;
        tokens.add(token);
      }
    }
  }

  final DesktopSearch request;
  final DateTime now;
  final tokens = <_SearchToken>[];
  var _position = 0;
  late bool caseSensitive;
  late bool showHidden;

  static bool _switch(String word, String label) {
    return switch (word) {
      'yes' || 'on' || 'true' || '1' => true,
      'no' || 'off' || 'false' || '0' => false,
      _ => throw FormatException('$label 请输入 yes 或 no。'),
    };
  }

  _SearchTokenKind? get _next =>
      _position < tokens.length ? tokens[_position].kind : null;

  _SearchMatch compile() {
    final filter = tokens.isEmpty ? null : _or();
    if (_position < tokens.length) {
      throw const FormatException('请检查搜索词、运算符和括号。');
    }
    final min = request.minimumBytes;
    final max = request.maximumBytes;
    final from = request.fromMs;
    final before = request.beforeMs;
    if (max != null && max < min) {
      throw const FormatException('最大大小应大于或等于最小大小。');
    }
    if (from != null && before != null && from >= before) {
      throw const FormatException('结束日期应晚于开始日期。');
    }
    final type = request.type;
    final categories = _categories[request.category];
    return (row) {
      final entry = row.entry;
      if (!showHidden && row.hidden ||
          type == 'file' && entry.isDirectory ||
          type == 'folder' && !entry.isDirectory ||
          entry.size < min ||
          max != null && entry.size > max ||
          from != null && entry.mtimeMs < from ||
          before != null && entry.mtimeMs >= before ||
          categories != null &&
              (entry.isDirectory || !categories.contains(row.ext))) {
        return false;
      }
      return filter?.call(row) ?? true;
    };
  }

  _SearchMatch _or() {
    final expressions = <_SearchMatch>[_and()];
    while (_next == _SearchTokenKind.or) {
      _position++;
      expressions.add(_and());
    }
    return expressions.length == 1
        ? expressions.single
        : (row) => expressions.any((match) => match(row));
  }

  _SearchMatch _and() {
    final expressions = <_SearchMatch>[_unary()];
    while (true) {
      if (_next == _SearchTokenKind.and) {
        _position++;
      } else if (_next != _SearchTokenKind.word &&
          _next != _SearchTokenKind.not &&
          _next != _SearchTokenKind.left) {
        break;
      }
      expressions.add(_unary());
    }
    return expressions.length == 1
        ? expressions.single
        : (row) => expressions.every((match) => match(row));
  }

  _SearchMatch _unary() {
    if (_next == _SearchTokenKind.not) {
      _position++;
      final filter = _unary();
      return (row) => !filter(row);
    }
    if (_next == _SearchTokenKind.left) {
      _position++;
      final filter = _or();
      if (_next != _SearchTokenKind.right) {
        throw const FormatException('括号未闭合。');
      }
      _position++;
      return filter;
    }
    if (_next != _SearchTokenKind.word) {
      throw const FormatException('请在运算符后输入搜索词。');
    }
    return _word(tokens[_position++]);
  }

  _SearchMatch _word(_SearchToken token) {
    final value = token.value;
    if (!token.literal) {
      final colon = value.indexOf(':');
      if (colon > 0) {
        final field = value.substring(0, colon).toLowerCase();
        final content = value.substring(colon + 1);
        switch (field) {
          case 'name':
          case 'path':
            if (content.isEmpty) throw FormatException('$field 请输入搜索词。');
            return _text(content, field == 'path');
          case 'ext':
          case 'extension':
            final extensions = content
                .toLowerCase()
                .split(RegExp(r'[,;]'))
                .map(
                  (value) =>
                      value.trim().replaceFirst(RegExp(r'^\.|^\*\.'), ''),
                )
                .where((value) => value.isNotEmpty)
                .toSet();
            if (extensions.isEmpty) {
              throw const FormatException('请输入扩展名，例如 ext:jpg,png。');
            }
            return (row) =>
                !row.entry.isDirectory && extensions.contains(row.ext);
          case 'type':
            final type = content.toLowerCase();
            final group = _categories[type];
            if (group != null) {
              return (row) => !row.entry.isDirectory && group.contains(row.ext);
            }
            return switch (type) {
              'file' => (row) => !row.entry.isDirectory,
              'folder' ||
              'dir' ||
              'directory' => (row) => row.entry.isDirectory,
              _ => throw const FormatException(
                '类型请输入 file、folder 或 image 等文件分类。',
              ),
            };
          case 'size':
            return _size(content, explicit: true)!;
          case 'date':
          case 'modified':
          case 'mtime':
            return _date(content, explicit: true)!;
          case 'hidden':
            if (content.toLowerCase() == 'only') return (row) => row.hidden;
            throw const FormatException('hidden 请输入 yes、no 或 only。');
        }
      }
      if (token.ranged) {
        final range = _size(value) ?? _date(value);
        if (range != null) return range;
      }
    }
    return _text(value, request.target == 'path');
  }

  _SearchMatch _text(String term, bool path) {
    if (caseSensitive) {
      if (!path) return (row) => row.entry.name.contains(term);
      if (term.contains('/')) return (row) => row.path.contains(term);
      return (row) =>
          row.dataset.folderPath(row.entry.parentId).contains(term) ||
          row.entry.name.contains(term);
    }
    final folded = term.toLowerCase();
    if (!path) return (row) => row.lowerName.contains(folded);
    if (folded.contains('/')) return (row) => row.lowerPath.contains(folded);
    return (row) =>
        row.dataset.foldedFolderPath(row.entry.parentId).contains(folded) ||
        row.lowerName.contains(folded);
  }

  static final _sizeCompare = RegExp(
    r'^(>=|<=|>|<)?(\d+(?:\.\d+)?)([kmgt]?i?b)$',
    caseSensitive: false,
  );
  static final _dateCompare = RegExp(
    r'^(>=|<=|>|<)?(\d{4})(?:[-/](\d{2}))?(?:[-/](\d{2}))?$',
  );

  int _bytes(String number, String unit) {
    final unitPower = 'kmgt'.indexOf(unit[0].toLowerCase()) + 1;
    final amount = double.parse(number) * (1 << (10 * unitPower));
    if (!amount.isFinite || amount >= 9223372036854775808.0) {
      throw const FormatException('文件大小超出可搜索范围。');
    }
    return amount.floor();
  }

  _SearchMatch? _size(String token, {bool explicit = false}) {
    final parts = token.split('..');
    if (parts.length == 2) {
      final left = _sizeCompare.firstMatch(parts.first);
      final right = _sizeCompare.firstMatch(parts.last);
      if (left != null &&
          right != null &&
          left[1] == null &&
          right[1] == null) {
        final min = _bytes(left[2]!, left[3]!);
        final max = _bytes(right[2]!, right[3]!);
        if (min > max) throw const FormatException('大小范围应由小到大。');
        return (row) => row.entry.size >= min && row.entry.size <= max;
      }
    }
    final match = _sizeCompare.firstMatch(token);
    if (match != null && (explicit || match[1] != null)) {
      final value = _bytes(match[2]!, match[3]!);
      return switch (match[1]) {
        '>=' => (row) => row.entry.size >= value,
        '<=' => (row) => row.entry.size <= value,
        '>' => (row) => row.entry.size > value,
        '<' => (row) => row.entry.size < value,
        _ => (row) => row.entry.size == value,
      };
    }
    if (explicit) {
      throw const FormatException('请输入大小，例如 size:>10mb 或 1mb..50mb。');
    }
    return null;
  }

  _SearchMatch? _date(String token, {bool explicit = false}) {
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final relative = switch (token.toLowerCase()) {
      'today' => (today, tomorrow),
      'yesterday' => (DateTime(now.year, now.month, now.day - 1), today),
      'thisweek' => (
        DateTime(now.year, now.month, now.day - today.weekday + 1),
        tomorrow,
      ),
      'thismonth' => (DateTime(now.year, now.month), tomorrow),
      'thisyear' => (DateTime(now.year), tomorrow),
      _ => null,
    };
    if (relative != null) {
      return _dateWindow(relative.$1, relative.$2);
    }
    final match = _dateCompare.firstMatch(token);
    if (match == null || (!explicit && match[1] == null)) {
      if (explicit) {
        throw const FormatException('请输入日期，例如 date:2025-06 或 today。');
      }
      return null;
    }
    final year = int.parse(match[2]!);
    final month = int.parse(match[3] ?? '1');
    final day = int.parse(match[4] ?? '1');
    final start = DateTime(year, month, day);
    if (start.year != year || start.month != month || start.day != day) {
      throw const FormatException('日期超出日历范围。');
    }
    final end = match[4] != null
        ? DateTime(year, month, day + 1)
        : match[3] != null
        ? DateTime(year, month + 1)
        : DateTime(year + 1);
    return switch (match[1]) {
      '>' => _dateWindow(end, null),
      '>=' => _dateWindow(start, null),
      '<' => _dateWindow(null, start),
      '<=' => _dateWindow(null, end),
      _ => _dateWindow(start, end),
    };
  }

  _SearchMatch _dateWindow(DateTime? from, DateTime? before) {
    final low = from?.millisecondsSinceEpoch;
    final high = before?.millisecondsSinceEpoch;
    return (row) =>
        (low == null || row.entry.mtimeMs >= low) &&
        (high == null || row.entry.mtimeMs < high);
  }
}
