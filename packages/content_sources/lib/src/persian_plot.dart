/// Plot text in Persian for the detail page (Farsi mode only), first hit wins:
/// TMDB fa-IR (GenoMeta), then CCloud, then MovieJavan, then the English TMDB plot.
/// Every step is optional; a step that throws, has only metadata/release junk,
/// or returns no Persian text falls through to the next one.
Future<String?> persianPlot({
  required Future<String?> Function() tmdbFa,
  required Future<String?> Function() cCloud,
  required Future<String?> Function() movieJavan,
  required String? english,
}) async {
  for (final step in [tmdbFa, cCloud, movieJavan]) {
    try {
      final text = await step();
      final cleaned = storyAfter(text);
      if (cleaned != null && isPersianText(cleaned)) return cleaned;
    } on Object {
      // A provider that is down must not hide the plot behind it.
    }
  }
  return english;
}

/// Whether [text] is mostly Arabic-script letters (Persian), not English.
bool isPersianText(String text) {
  final letters = RegExp(r'\p{L}', unicode: true).allMatches(text).length;
  final persian = RegExp(
    r'[\u0600-\u06FF\uFB50-\uFDFF\uFE70-\uFEFF]',
  ).allMatches(text).length;
  return letters > 0 && persian * 2 >= letters;
}

/// Extracts only the clean story/plot text from a provider description.
///
/// Recognizes Persian story markers (`خلاصه داستان`, `خلاصه داستان فیلم/سریال`,
/// `خلاصه فیلم/سریال`, `داستان فیلم/سریال`, `درباره فیلم/سریال`, plus an
/// optional caller-supplied [marker]) with optional colons, spaces, ZWNJ, or
/// line breaks. Strips scraped metadata headers, quality/size specs, download
/// and subtitle/dub boilerplate, and trailing cast/status sections. Collapses
/// leading and excessive blank lines so line 1 is immediately the plot.
/// Returns `null` when nothing meaningful remains.
String? storyAfter(String? description, [String? marker]) {
  if (description == null) return null;
  final normalizedLineBreaks = description
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');
  if (normalizedLineBreaks.trim().isEmpty) return null;

  // Slice after the earliest story marker found in a 1:1 normalized copy so
  // returned text preserves original characters (including ZWNJ).
  final searchable = _normalizeOneToOne(normalizedLineBreaks);
  final bestStart = _earliestStoryEnd(searchable, marker);
  final body = bestStart != null
      ? normalizedLineBreaks.substring(bestStart)
      : normalizedLineBreaks;

  final out = <String>[];
  var sawStory = false;
  for (final rawLine in body.split('\n')) {
    final trimmed = _stripInvisibleEdge(rawLine).trim();
    if (trimmed.isEmpty) {
      if (sawStory && out.isNotEmpty && out.last.isNotEmpty) {
        out.add('');
      }
      continue;
    }
    final norm = _normalizeLine(trimmed);
    if (norm.isEmpty) continue;
    if (sawStory && _isTrailingSectionLine(norm)) break;
    if (_isJunkLine(norm)) continue;
    out.add(trimmed);
    sawStory = true;
  }

  while (out.isNotEmpty && out.last.isEmpty) {
    out.removeLast();
  }
  if (out.isEmpty) return null;
  final result = out.join('\n').trim();
  if (!_hasLetters.hasMatch(result)) return null;
  return result;
}

int? _earliestStoryEnd(String searchable, String? explicitMarker) {
  int? bestStart;
  int? bestEnd;
  void pick(int start, int end) {
    if (bestStart == null || start < bestStart!) {
      bestStart = start;
      bestEnd = end;
    }
  }

  for (final pattern in _storyMarkerPatterns) {
    final m = pattern.firstMatch(searchable);
    if (m != null) pick(m.start, m.end);
  }
  if (explicitMarker != null && explicitMarker.trim().isNotEmpty) {
    final needle = _normalizeOneToOne(explicitMarker.trim());
    final at = searchable.indexOf(needle);
    if (at >= 0) pick(at, at + needle.length);
  }
  return bestEnd;
}

// 1:1 character normalization (preserves string length and line breaks).
String _normalizeOneToOne(String text) => text
    .replaceAll('\u064A', '\u06CC') // Arabic ي -> Persian ی
    .replaceAll('\u0643', '\u06A9') // Arabic ك -> Persian ک
    .replaceAll('\u0629', '\u0647'); // Arabic ة -> ه

const String _sp = r'[ \t\u200C\u200B\u200E\u200F\uFEFF]';
const String _leadPunct = r'[•·▪▸►▶\-–—*]';
const String _storyTerms =
    'خلاصه$_sp+داستان$_sp+(?:مینی$_sp+سریال|فیلم|سریال|انیمیشن|انیمه)|'
    'خلاصه$_sp+داستان|'
    'خلاصه$_sp+(?:مینی$_sp+سریال|فیلم|سریال|انیمیشن|انیمه)|'
    'داستان$_sp+(?:مینی$_sp+سریال|فیلم|سریال|انیمیشن|انیمه)|'
    'درباره(?:$_sp*ی)?$_sp+(?:مینی$_sp+سریال|فیلم|سریال|انیمیشن|انیمه)';

final List<RegExp> _storyMarkerPatterns = [
  // Marker followed by a colon (matches start of line or inline after metadata).
  RegExp('(?:^|[\\s:：•·|\\-–—*▪])(?:$_storyTerms)$_sp*[:：]$_sp*'),
  // Marker alone on its own line (missing colon).
  RegExp(
    '^$_sp*(?:$_leadPunct$_sp*)?(?:$_storyTerms)$_sp*[:：\\-–—]?$_sp*\$',
    multiLine: true,
  ),
  // Story marker starting a line with a dash separator instead of a colon.
  RegExp(
    '^$_sp*(?:$_leadPunct$_sp*)?(?:$_storyTerms)$_sp+[\\-–—]$_sp*',
    multiLine: true,
  ),
];

final RegExp _hasLetters = RegExp(r'\p{L}', unicode: true);
final RegExp _edgeInvisible = RegExp(
  r'^[\u200B\u200E\u200F\u202A-\u202E\uFEFF]+|[\u200B\u200E\u200F\u202A-\u202E\uFEFF]+$',
);

String _stripInvisibleEdge(String line) => line.replaceAll(_edgeInvisible, '');

/// Normalized single-line form for metadata/boilerplate checks only.
String _normalizeLine(String line) => line
    .replaceAll('\u064A', '\u06CC')
    .replaceAll('\u0643', '\u06A9')
    .replaceAll('\u0629', '\u0647')
    .replaceAll('\u0640', '') // tatweel
    .replaceAll(RegExp(r'[\u200B\u200E\u200F\u202A-\u202E\uFEFF]'), '')
    .replaceAll('\u200C', ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim()
    .toLowerCase();

// Lines that start a post-story metadata/cast/download block.
final RegExp _trailingSectionPattern = RegExp(
  r'^(?:'
  r'اطلاعات بیشتر(?:\s+(?:فیلم|سریال|مینی سریال|انیمه|انیمیشن))?\s*(?:[:：]|$)|'
  r'نقش\s*های\s*(?:اصلی|مکمل|فرعی)\s*(?:[:：]|$)|'
  r'سازندگان(?:\s+(?:فیلم|سریال))?\s*(?:[:：]|$)|'
  r'عوامل(?:\s+(?:فیلم|سریال))?\s*(?:[:：]|$)|'
  r'بازیگران\s+و\s+نقش|'
  r'(?:برای|جهت)\s+(?:تماشای|دانلود)\s+|'
  r'لینک(?:\s*های)?\s+دانلود|'
  r'دانلود\s+(?:فیلم|سریال|مستقیم|رایگان|با\s+کیفیت|انیمه|انیمیشن)|'
  r'وضعیت(?:\s+(?:سریال|مینی سریال|پخش|فیلم))?\s*[:：]|'
  r'(?:نویسنده|نویسندگان|کارگردان|کارگردانان|ستارگان|بازیگران|تهیه\s*کننده|کیفیت|حجم|فرمت|انکود|انکودر|کدک)\s*[:：]'
  r')',
);

bool _isTrailingSectionLine(String norm) =>
    _trailingSectionPattern.hasMatch(norm);

// Key-value metadata headers (require colon so prose like "سال ها پیش..." stays).
final RegExp _metadataHeaderPattern = RegExp(
  r'^(?:'
  r'نام(?:\s+(?:اصلی|پارسی|فارسی|انگلیسی|فیلم|سریال|دیگر|مینی سریال))*|'
  r'سایر عناوین|دیگر عناوین|عناوین دیگر|'
  r'هانگول|ژاپنی|چینی|'
  r'امتیاز(?:\s+(?:فیلم|سریال|مینی سریال|imdb|کاربران|سایت))*|'
  r'ژانر(?:\s+ها)?|سبک|موضوع|'
  r'محصول(?:\s+کشور)?|کشور(?:\s+سازنده)?|'
  r'سال(?:\s+(?:انتشار|ساخت|تولید|پخش))*|'
  r'تاریخ(?:\s+(?:انتشار|پخش))?|'
  r'مدت(?:\s+زمان)?|زمان(?:\s+پخش)?|روز\s+پخش|'
  r'رده\s*(?:بندی)?(?:\s+سنی)?|درجه\s+سنی|مخاطب|'
  r'زبان(?:\s+اصلی)?|'
  r'کارگردان(?:ان)?|نویسنده(?:گان)?|نویسنده و کارگردان|'
  r'تهیه\s*کننده(?:گان)?|تولید|'
  r'ستارگان|بازیگران|صداپیشگان|'
  r'(?:پخش\s+از\s+)?شبکه|'
  r'تعداد\s+(?:قسمت|فصل)(?:\s*ها)?|فصل|قسمت|'
  r'وضعیت(?:\s+(?:سریال|مینی سریال|پخش|فیلم))?|'
  r'فرمت|کدک|انکود(?:ر)?|کیفیت|حجم|'
  r'زیرنویس|دوبله|صوت|سانسور|'
  r'لینک(?:\s*های)?\s*دانلود|منبع|'
  r'imdb|rotten\s*tomatoes|metacritic|'
  r'quality|size|format|genre|director|stars|cast|'
  r'language|country|runtime|duration|encoder|release|subtitle|audio'
  r')\s*[:：]',
);

// Quality / size lines without colons (e.g. "کیفیت 480-----720------1080").
final RegExp _keylessQualityOrSizePattern = RegExp(
  r'^(?:'
  r'کیفیت\s+(?:\d{3,4}p?|\d\s*k|web|blu|hd|bd|dvd|cam)|'
  r'حجم\s+(?:\d|تقریبی|حدود)'
  r')',
);

final RegExp _qualityToken = RegExp(
  r'\b(?:480|720|1080|2160|4320)p\b|'
  r'\b[248]k\b|'
  r'\bweb[\s\-]?dl\b|\bweb[\s\-]?rip\b|\bblu[\s\-]?ray\b|'
  r'\bbdrip\b|\bhdrip\b|\bhdtv\b|\bdvdrip\b|\bcamrip\b|\bhdcam\b|'
  r'\bx26[45]\b|\bh\.?26[45]\b|\bhevc\b|\bavc\b|\b10bit\b|\bmkv\b|\bmp4\b|'
  r'\b(?:480|720|1080|2160)[\s\-_/|]+(?:480|720|1080|2160)\b',
);

final RegExp _sizeToken = RegExp(
  r'(?:\d+(?:[.,]\d+)?|[۰-۹]+(?:[.,٫][۰-۹]+)?)\s*(?:مگابایت|گیگابایت|ترابایت|مگا بایت|گیگا بایت|mb|gb|tb|kb)\b',
);

final RegExp _boilerplatePrefixPattern = RegExp(
  r'^(?:'
  r'(?:دارای|با)?\s*زیرنویس(?:\s+چسبیده)?(?:\s+(?:پارسی|فارسی|انگلیسی|هماهنگ))?|'
  r'(?:دارای|با)?\s*(?:دوبله(?:\s+(?:پارسی|فارسی))?|دوزبانه|دو\s+زبانه)|'
  r'(?:نسخه\s+)?(?:بدون\s+سانسور|سانسور\s+شده|با\s+حذفیات|بدون\s+حذفیات)|'
  r'(?:برای|جهت)\s+(?:تماشای|دانلود)\s+|'
  r'لینک(?:\s*های)?\s+دانلود|'
  r'دانلود\s+(?:فیلم|سریال|مستقیم|رایگان|با\s+کیفیت|انیمه|انیمیشن)|'
  r'(?:کانال\s+)?تلگرام|'
  r'https?://|t\.me/|@[a-z0-9_]{3,}'
  r')',
);

final Set<String> _releaseTagWords = <String>{
  'دارای',
  'نسخه',
  'زیرنویس',
  'چسبیده',
  'پارسی',
  'فارسی',
  'انگلیسی',
  'هماهنگ',
  'دوبله',
  'دوزبانه',
  'دو',
  'زبانه',
  'بدون',
  'سانسور',
  'شده',
  'حذفیات',
  'مترجم',
  'با',
  'و',
  'یا',
  'کیفیت',
  'حجم',
  'فرمت',
  'دانلود',
  'رایگان',
  'مستقیم',
  'فیلم',
  'سریال',
  'لینک',
  'های',
};

final RegExp _tagSeparators = RegExp(r'[\s\d۰-۹\-–—+|/:：.,()[\]•·_*]+');
final RegExp _onlyPunctOrDigits = RegExp(r'^[\s\d۰-۹\-–—+|/:：.,()[\]•·_*]+$');

bool _isOnlyReleaseTags(String norm) {
  final tokens = norm.split(_tagSeparators).where((t) => t.isNotEmpty);
  return tokens.isNotEmpty && tokens.every(_releaseTagWords.contains);
}

bool _isJunkLine(String norm) {
  if (_onlyPunctOrDigits.hasMatch(norm)) return true;
  if (_metadataHeaderPattern.hasMatch(norm)) return true;
  if (_keylessQualityOrSizePattern.hasMatch(norm)) return true;
  if (_boilerplatePrefixPattern.hasMatch(norm) && norm.length <= 140) {
    return true;
  }
  if (_isOnlyReleaseTags(norm)) return true;
  final hasQuality = _qualityToken.hasMatch(norm);
  final hasSize = _sizeToken.hasMatch(norm);
  final wordCount = norm.split(' ').length;
  if ((hasQuality || hasSize) && wordCount <= 14) return true;
  if (hasQuality && hasSize) return true;
  return false;
}
