import 'package:flutter/material.dart';

import '../utils/recent_search_folders.dart';

class SearchFolderSheet extends StatelessWidget {
  const SearchFolderSheet({
    super.key,
    required this.recent,
    required this.bookmarks,
    required this.selected,
  });

  final List<String> recent;
  final List<String> bookmarks;
  final String? selected;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    Widget folder(String path, IconData icon) => ListTile(
      leading: Icon(icon),
      title: Text(RecentSearchFolders.nameOf(path)),
      subtitle: Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
      selected: path == selected,
      trailing: path == selected ? const Icon(Icons.check) : null,
      onTap: () => Navigator.pop(context, path),
    );

    return FractionallySizedBox(
      heightFactor: 0.76,
      child: SafeArea(
        top: false,
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text('搜索目录', style: textTheme.titleLarge),
              ),
            ),
            SliverToBoxAdapter(
              child: ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('浏览目录'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(context, ''),
              ),
            ),
            for (final (label, paths, icon) in [
              ('最近目录', recent, Icons.history),
              ('收藏位置', bookmarks, Icons.bookmark_outline),
            ])
              if (paths.isNotEmpty) ...[
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: Text(label, style: textTheme.titleSmall),
                  ),
                ),
                SliverList.builder(
                  itemCount: paths.length,
                  itemBuilder: (_, index) => folder(paths[index], icon),
                ),
              ],
          ],
        ),
      ),
    );
  }
}
