import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/viewfile_core.dart';
import 'design.dart';
import 'kit.dart';

/// 预览的判定规则：哪些扩展名按文本预览、哪些按图片，以及各自的大小上限。
///
/// 文本只读开头 [textHeadBytes]，不整份下载；图片整份下载到临时目录再显示缩略图。
abstract final class PreviewRules {
  /// 文本文件的大小上限：超过就不预览（读前 64 KB 在 512 KB 的文件里已足够看出内容）。
  static const textLimitBytes = 512 * 1024;

  /// 文本预览真正读取的字节数。
  static const textHeadBytes = 64 * 1024;

  /// 最多显示多少行；再多只显示前 [textMaxLines] 行并提示截断。
  static const textMaxLines = 200;

  /// 单行最多显示多少字符，超出用省略号。
  static const textMaxLineChars = 300;

  /// 图片预览的大小上限（整份下载，决定内存与传输成本）。
  static const imageLimitBytes = 8 * 1024 * 1024;

  /// 按文本预览的扩展名（都是纯文本，不需要额外解码器）。
  static const textExtensions = <String>{
    'txt', 'log', 'md', 'json', 'xml', 'csv', 'yaml', 'yml', 'ini', 'conf',
    'properties', 'toml', 'cfg', 'sh', 'bat', 'ps1', 'gradle', 'kts',
    'dart', 'kt', 'java', 'js', 'ts', 'py', 'c', 'h', 'cpp', 'rs', 'go',
    'html', 'css', 'sql', 'gitignore', 'editorconfig',
  };

  /// 按图片预览的扩展名（Flutter 的 Image 能直接解码的格式）。
  static const imageExtensions = <String>{'png', 'jpg', 'jpeg', 'webp', 'gif'};

  /// 从文件名取扩展名（小写）；没有扩展名时返回空串。
  static String extensionOf(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  /// 该条目能预览成什么；[size] 是索引里的大小（0 表示未知，按可预览处理，
  /// 真正的上限在读取时由 [textHeadBytes] / 下载前的大小检查兜住）。
  static PreviewKind kindFor(String name, int size) {
    final extension = extensionOf(name);
    if (imageExtensions.contains(extension)) {
      return size > imageLimitBytes ? PreviewKind.imageTooLarge : PreviewKind.image;
    }
    if (textExtensions.contains(extension)) {
      return size > textLimitBytes ? PreviewKind.textTooLarge : PreviewKind.text;
    }
    return PreviewKind.unsupported;
  }
}

/// 预览的结论。
enum PreviewKind {
  /// 文本：读前 [PreviewRules.textHeadBytes] 字节。
  text,

  /// 文本但超过大小上限。
  textTooLarge,

  /// 图片：整份下载后显示缩略图。
  image,

  /// 图片但超过大小上限。
  imageTooLarge,

  /// 其它类型（音视频、压缩包、PDF 等）不预览。
  unsupported,
}

/// 一次文本预览的结果。
class PreviewText {
  const PreviewText(this.text, {required this.truncated});

  final String text;

  /// 读到的内容是否因为只读了前 64 KB 而被切断。
  final bool truncated;
}

/// 预览缓存：同一路径 + 同样大小/修改时间只取一次；超出条数按 LRU 丢弃。
///
/// 图片落在临时目录里，被丢弃时连目录一起删；文本只缓存字符串。
class PreviewCache {
  PreviewCache({
    this.textEntries = 8,
    this.imageEntries = 24,
    Directory? directory,
  }) : _directory = directory;

  /// 界面用的共享缓存。测试会替换成小容量版本并在用例结束后复位。
  static PreviewCache shared = PreviewCache();

  final int textEntries;
  final int imageEntries;
  Directory? _directory;
  int _counter = 0;

  final _texts = <String, PreviewText>{};
  final _images = <String, File>{};

  static String key(String path, int size, int mtimeMs) =>
      '$path|$size|$mtimeMs';

  Directory get directory {
    final existing = _directory;
    if (existing != null) return existing;
    final created = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}viewfile-preview',
    );
    _directory = created;
    return created;
  }

  PreviewText? text(String key) {
    final hit = _texts.remove(key);
    if (hit == null) return null;
    // 重新插到末尾，保持「最近用过」的顺序。
    _texts[key] = hit;
    return hit;
  }

  void putText(String key, PreviewText value) {
    _texts[key] = value;
    while (_texts.length > textEntries) {
      _texts.remove(_texts.keys.first);
    }
  }

  File? image(String key) {
    final hit = _images.remove(key);
    if (hit == null) return null;
    _images[key] = hit;
    return hit;
  }

  /// 为一次图片下载开一个独立目录（同名文件不会互相覆盖）。
  Directory newImageDirectory() {
    final folder = Directory(
      '${directory.path}${Platform.pathSeparator}p${_counter++}'
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
    );
    folder.createSync(recursive: true);
    return folder;
  }

  void putImage(String key, File file) {
    _images[key] = file;
    while (_images.length > imageEntries) {
      final dropped = _images.remove(_images.keys.first);
      if (dropped != null) deleteQuietly(dropped.parent);
    }
  }

  void clear() {
    _texts.clear();
    for (final file in _images.values) {
      deleteQuietly(file.parent);
    }
    _images.clear();
  }

  static void deleteQuietly(Directory directory) {
    try {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录删不掉不影响预览，最坏是下次启动前留一个残留。
    }
  }
}

/// 测试用：恢复成默认容量并清空内容。
@visibleForTesting
void resetPreviewCacheForTest() {
  PreviewCache.shared.clear();
  PreviewCache.shared = PreviewCache();
}

/// 详情窗格里的「预览」一块：单选一个文件时按需加载。
class PreviewSection extends StatefulWidget {
  const PreviewSection({
    super.key,
    required this.adb,
    required this.device,
    required this.path,
    required this.name,
    required this.size,
    required this.mtimeMs,
  });

  final DesktopAdb adb;
  final DesktopDevice? device;
  final String path;
  final String name;
  final int size;
  final int mtimeMs;

  @override
  State<PreviewSection> createState() => _PreviewSectionState();
}

/// 组件当前在做什么。
enum _Phase { loading, ready, message }

class _PreviewSectionState extends State<PreviewSection> {
  /// 每次换目标 +1；迟到的结果凭它丢弃，不做无谓的 setState。
  int _token = 0;
  _Phase _phase = _Phase.loading;
  String? _message;
  PreviewText? _text;
  File? _image;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(PreviewSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.size != widget.size ||
        oldWidget.mtimeMs != widget.mtimeMs ||
        oldWidget.device?.serial != widget.device?.serial) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    // 让还在路上的结果失效；缓存里的文件由缓存自己按 LRU 清理。
    _token++;
    super.dispose();
  }

  Future<void> _load() async {
    final token = ++_token;
    final kind = PreviewRules.kindFor(widget.name, widget.size);
    setState(() {
      _phase = _Phase.loading;
      _message = null;
      _text = null;
      _image = null;
    });
    if (widget.device == null) {
      _finish(token, _Phase.message, message: '快照模式下不加载预览。');
      return;
    }
    final cache = PreviewCache.shared;
    final cacheKey = PreviewCache.key(widget.path, widget.size, widget.mtimeMs);
    switch (kind) {
      case PreviewKind.unsupported:
        _finish(token, _Phase.message, message: '该类型不预览。');
        return;
      case PreviewKind.textTooLarge:
        _finish(
          token,
          _Phase.message,
          message:
              '文本文件过大（${bytesLabel(widget.size)}，超过 '
              '${bytesLabel(PreviewRules.textLimitBytes)} 上限）。',
        );
        return;
      case PreviewKind.imageTooLarge:
        _finish(
          token,
          _Phase.message,
          message:
              '图片过大（${bytesLabel(widget.size)}，超过 '
              '${bytesLabel(PreviewRules.imageLimitBytes)} 上限）。',
        );
        return;
      case PreviewKind.image:
        final hit = cache.image(cacheKey);
        if (hit != null) {
          _finish(token, _Phase.ready, image: hit);
          return;
        }
        if (!DesktopAdb.canWrite(widget.path)) {
          _finish(token, _Phase.message, message: '只有共享存储里的图片可以预览。');
          return;
        }
        try {
          final folder = cache.newImageDirectory();
          await widget.adb.pull(
            widget.device!,
            widget.path,
            folder.path,
            directory: false,
            bytes: widget.size,
          );
          final file = File(
            '${folder.path}${Platform.pathSeparator}'
            '${widget.path.substring(widget.path.lastIndexOf('/') + 1)}',
          );
          if (token != _token) {
            PreviewCache.deleteQuietly(folder);
            return;
          }
          if (!file.existsSync()) {
            PreviewCache.deleteQuietly(folder);
            _finish(token, _Phase.message, message: '下载后找不到文件。');
            return;
          }
          cache.putImage(cacheKey, file);
          _finish(token, _Phase.ready, image: file);
        } catch (error) {
          _finish(token, _Phase.message, message: _brief(error));
        }
        return;
      case PreviewKind.text:
        final hit = cache.text(cacheKey);
        if (hit != null) {
          _finish(token, _Phase.ready, text: hit);
          return;
        }
        try {
          final head = await widget.adb.readHeadText(
            widget.device!,
            widget.path,
            PreviewRules.textHeadBytes,
          );
          // 索引里的大小大于读取上限，说明后面还有内容没读。
          final truncated = widget.size > PreviewRules.textHeadBytes;
          final value = PreviewText(head, truncated: truncated);
          if (token != _token) return;
          cache.putText(cacheKey, value);
          _finish(token, _Phase.ready, text: value);
        } catch (error) {
          _finish(token, _Phase.message, message: _brief(error));
        }
        return;
    }
  }

  void _finish(
    int token,
    _Phase phase, {
    String? message,
    PreviewText? text,
    File? image,
  }) {
    if (!mounted || token != _token) return;
    setState(() {
      _phase = phase;
      _message = message;
      _text = text;
      _image = image;
    });
  }

  static String _brief(Object error) {
    final text = error is StateError ? error.message : '$error';
    final firstLine = text.split('\n').first.trim();
    return firstLine.isEmpty ? '读取失败。' : firstLine;
  }

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 17, thickness: 1, color: c.line),
        const VfSectionLabel('预览', padding: 0),
        const SizedBox(height: 6),
        switch (_phase) {
          _Phase.loading => Text('正在读取…', style: VfText.caption(c.tertiary)),
          _Phase.message => Text(_message ?? '无法预览。', style: VfText.caption(c.tertiary)),
          _Phase.ready => _image != null ? _imageView(c) : _textView(c),
        },
      ],
    );
  }

  Widget _imageView(WorkspaceColors c) {
    return Container(
      decoration: BoxDecoration(
        color: c.stripe,
        border: Border.all(color: c.line),
        borderRadius: BorderRadius.circular(6),
      ),
      clipBehavior: Clip.antiAlias,
      constraints: const BoxConstraints(maxHeight: 200),
      child: Image.file(
        _image!,
        key: const ValueKey('preview-image'),
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, _, _) =>
            Text('图片无法解码。', style: VfText.caption(c.tertiary)),
      ),
    );
  }

  Widget _textView(WorkspaceColors c) {
    final value = _text;
    if (value == null) return const SizedBox.shrink();
    final lines = value.text.split('\n');
    final shown = lines.take(PreviewRules.textMaxLines).toList();
    final mono = VfText.caption(c.ink).copyWith(
      fontFamily: 'Consolas',
      fontFamilyFallback: const ['Menlo', 'DejaVu Sans Mono', 'monospace'],
      height: 1.45,
    );
    final numbers = VfText.micro(c.tertiary).copyWith(
      fontFamily: 'Consolas',
      fontFamilyFallback: const ['Menlo', 'DejaVu Sans Mono', 'monospace'],
      height: 1.45,
    );
    final notes = <String>[
      if (value.truncated) '只读了前 ${bytesLabel(PreviewRules.textHeadBytes)}',
      if (lines.length > PreviewRules.textMaxLines)
        '只显示前 ${PreviewRules.textMaxLines} 行（共 ${lines.length} 行）',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          key: const ValueKey('preview-text'),
          decoration: BoxDecoration(
            color: c.stripe,
            border: Border.all(color: c.line),
            borderRadius: BorderRadius.circular(6),
          ),
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < shown.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 26,
                        child: Text(
                          '${i + 1}',
                          textAlign: TextAlign.right,
                          style: numbers,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _clampLine(shown[i]),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: mono,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(notes.join(' · '), style: VfText.micro(c.tertiary)),
        ],
      ],
    );
  }

  /// 单行太长时截断，避免一行宽到把面板撑开。
  static String _clampLine(String line) {
    final clean = line.replaceAll('\r', '');
    if (clean.length <= PreviewRules.textMaxLineChars) return clean;
    return '${clean.substring(0, PreviewRules.textMaxLineChars)}…';
  }
}
