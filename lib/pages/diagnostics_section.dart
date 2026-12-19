import 'package:flutter/material.dart';

import '../api/engine_api.dart';
import '../utils/diagnostics_lines.dart';

/// 「诊断信息」小节：把引擎的只读快照渲染成几行，加一个刷新按钮。
///
/// 只读：打开或刷新只调 `/diagnostics`，不触发重建、不改任何设置或监听状态。
class DiagnosticsSection extends StatefulWidget {
  const DiagnosticsSection({super.key, this.load, this.diagnose});

  /// 可注入的数据源（测试用）；默认走 [EngineApi.diagnostics]。
  final Future<Map<String, Object?>> Function()? load;

  /// 可注入的路径诊断（测试用）；默认走 [EngineApi.diagnosePath]。
  final Future<Map<String, Object?>> Function(String path)? diagnose;

  @override
  State<DiagnosticsSection> createState() => _DiagnosticsSectionState();
}

class _DiagnosticsSectionState extends State<DiagnosticsSection> {
  final _api = EngineApi();
  Map<String, Object?>? _data;
  String? _error;
  bool _loading = false;
  final _pathController = TextEditingController();
  Map<String, Object?>? _diagnosis;
  String? _diagnosisError;
  bool _diagnosing = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final load = widget.load ?? _api.diagnostics;
      final data = await load();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读不到诊断信息：$e';
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _pathController.dispose();
    super.dispose();
  }

  /// 只读：问引擎这个路径为什么没被索引。不改设置、不触发同步。
  Future<void> _diagnosePath() async {
    final path = _pathController.text.trim();
    if (path.isEmpty || _diagnosing) return;
    setState(() {
      _diagnosing = true;
      _diagnosisError = null;
    });
    try {
      final run = widget.diagnose ?? _api.diagnosePath;
      final result = await run(path);
      if (!mounted) return;
      setState(() {
        _diagnosis = result;
        _diagnosing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _diagnosisError = '诊断失败：$e';
        _diagnosing = false;
      });
    }
  }

  Widget _pathDiagnosis() {
    final textTheme = Theme.of(context).textTheme;
    final result = _diagnosis;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _pathController,
            decoration: InputDecoration(
              isDense: true,
              labelText: '诊断某个路径（只读）',
              hintText: '/storage/emulated/0/Download/a.pdf',
              suffixIcon: IconButton(
                tooltip: '诊断',
                onPressed: _diagnosing ? null : _diagnosePath,
                icon: _diagnosing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.troubleshoot),
              ),
            ),
            onSubmitted: (_) => _diagnosePath(),
          ),
          if (_diagnosisError != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_diagnosisError!, style: textTheme.bodySmall),
            ),
          if (result != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final line in diagnosisLines(result))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(line, style: textTheme.bodySmall),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final data = _data;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: Text('诊断信息',
                    style: textTheme.labelMedium?.copyWith(
                        color: Theme.of(context).colorScheme.primary)),
              ),
              if (_loading)
                const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
              else
                TextButton(
                  onPressed: _refresh,
                  child: const Text('刷新'),
                ),
            ],
          ),
        ),
        if (_error != null)
          ListTile(
            leading: const Icon(Icons.report_gmailerrorred),
            title: Text(_error!, style: textTheme.bodySmall),
          )
        else if (data == null)
          const ListTile(
            title: Text('正在读取…', style: TextStyle(fontSize: 13)),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in diagnosticsLines(data))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(line, style: textTheme.bodySmall),
                  ),
                const SizedBox(height: 4),
                Text('只读快照：不会触发重建或改动设置。',
                    style: textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.outline)),
              ],
            ),
          ),
        _pathDiagnosis(),
      ],
    );
  }
}
