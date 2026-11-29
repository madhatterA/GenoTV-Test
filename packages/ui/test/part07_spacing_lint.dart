import 'dart:io';

/// Finds raw numeric literals in spacing/radius positions under lib/src
/// (outside theme/). Shared by the phase 03 lint test and the evidence dump.
final _calls = RegExp(
  r'(EdgeInsets(?:Directional)?\.\w+|BorderRadius\.circular|Radius\.circular|Radius\.elliptical|SizedBox|Positioned(?:\.\w+)?)\(',
);
final _named = RegExp(r'^(top|left|right|bottom|start|end|width|height)\s*:');
final _literal = RegExp(r'(?<![\w.])(\d+(?:\.\d+)?)(?![\w])');

List<String> spacingViolations(Directory root, Set<String> allowed) {
  final out = <String>[];
  for (final f in root.listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart') || f.path.contains('/theme/')) continue;
    final src = f.readAsStringSync();
    final lines = src.split('\n');
    final clean = src.replaceAll(RegExp(r'//[^\n]*'), '');
    for (final m in _calls.allMatches(clean)) {
      final name = m.group(1)!;
      var depth = 1, i = m.end;
      final args = <String>[];
      var start = i;
      while (i < clean.length && depth > 0) {
        final c = clean[i];
        if (c == '(' || c == '[' || c == '{') depth++;
        if (c == ')' || c == ']' || c == '}') depth--;
        if ((c == ',' && depth == 1) || depth == 0) {
          args.add(clean.substring(start, i).trim());
          start = i + 1;
        }
        i++;
      }
      final isBox = name == 'SizedBox' || name.startsWith('Positioned');
      // Pure spacers only: a SizedBox with a child or both sides is a fixed
      // dimension, a Positioned width/height is a size, not an offset.
      final dims = args.where((a) => RegExp(r'^(width|height)\s*:').hasMatch(a)).length;
      if (name == 'SizedBox' && (dims != 1 || args.any((a) => a.startsWith('child')))) continue;
      for (final a in args) {
        if (isBox && !_named.hasMatch(a)) continue;
        if (name.startsWith('Positioned') && RegExp(r'^(width|height)').hasMatch(a)) continue;
        final body = a.replaceFirst(RegExp(r'^\w+\s*:'), '');
        for (final l in _literal.allMatches(body)) {
          if (l.group(1) == '0' || l.group(1) == '0.0') continue;
          // A scale factor (x * 2, w / 2) is derived from a size, not a gap.
          final pre = body.substring(0, l.start).trimRight();
          final post = body.substring(l.end).trimLeft();
          if (pre.endsWith('*') || pre.endsWith('/')) continue;
          if (post.startsWith('*') || post.startsWith('/')) continue;
          final line =
              clean.substring(0, m.start).split('\n').length;
          final key = '${f.path.split('lib/src/').last}|${lines[line - 1].trim()}';
          if (allowed.contains(key)) continue;
          out.add('${f.path.split('lib/src/').last}:$line  $name ${a.replaceAll(RegExp(r'\s+'), ' ')}');
        }
      }
    }
  }
  return out;
}

void main() {
  final v = spacingViolations(Directory('lib/src'), {});
  stdout.writeln(v.join('\n'));
  stdout.writeln('TOTAL ${v.length}');
}
