final _csvSpecial = RegExp('[,"\r\n]');
final _formulaPrefix = RegExp(r'^[\t\r\n]|^[\s\uFEFF]*[=+@＝＋－＠-]');

String escapeSearchCsvCell(Object? value, {bool spreadsheetText = false}) {
  var text = value?.toString() ?? '';
  if (spreadsheetText && _formulaPrefix.hasMatch(text)) text = "'$text";
  return _csvSpecial.hasMatch(text) ? '"${text.replaceAll('"', '""')}"' : text;
}
