import 'package:flutter/widgets.dart';

/// Farsi names of every TMDB movie and TV genre. The backend keeps English
/// (TMDB, matching, storage); only the label shown in Farsi mode is
/// translated here, keyed by TMDB id or by the English name.
const List<(int, String, String)> tmdbGenres = [
  (28, 'Action', 'اکشن'),
  (12, 'Adventure', 'ماجراجویی'),
  (16, 'Animation', 'انیمیشن'),
  (35, 'Comedy', 'کمدی'),
  (80, 'Crime', 'جنایی'),
  (99, 'Documentary', 'مستند'),
  (18, 'Drama', 'درام'),
  (10751, 'Family', 'خانوادگی'),
  (14, 'Fantasy', 'فانتزی'),
  (36, 'History', 'تاریخی'),
  (27, 'Horror', 'ترسناک'),
  (10402, 'Music', 'موسیقی'),
  (9648, 'Mystery', 'رازآلود'),
  (10749, 'Romance', 'عاشقانه'),
  (878, 'Science Fiction', 'علمی‌تخیلی'),
  (10770, 'TV Movie', 'فیلم تلویزیونی'),
  (53, 'Thriller', 'هیجان‌انگیز'),
  (10752, 'War', 'جنگی'),
  (37, 'Western', 'وسترن'),
  (10759, 'Action & Adventure', 'اکشن و ماجراجویی'),
  (10762, 'Kids', 'کودکان'),
  (10763, 'News', 'اخبار'),
  (10764, 'Reality', 'واقعی'),
  (10765, 'Sci-Fi & Fantasy', 'علمی‌تخیلی و فانتزی'),
  (10766, 'Soap', 'سریال روزانه'),
  (10767, 'Talk', 'گفت‌وگو'),
  (10768, 'War & Politics', 'جنگ و سیاست'),
];

/// The Farsi name for a TMDB genre [id] or English [name]; null when unknown.
String? genreNameFa({int? id, String? name}) {
  for (final (gid, en, fa) in tmdbGenres) {
    if (gid == id || (name != null && en.toLowerCase() == name.toLowerCase())) {
      return fa;
    }
  }
  return null;
}

/// The genre label to show: Farsi in Farsi mode, otherwise (or when the genre
/// is unknown) the English [name].
String genreLabel(BuildContext context, String name, {int? id}) =>
    Localizations.localeOf(context).languageCode == 'fa'
    ? genreNameFa(id: id, name: name) ?? name
    : name;

/// Canonical alias map for deduplicating legacy genre labels such as
/// `Reality-TV` -> `Reality` or `Talk-Show` -> `Talk` (Phase 05 S12).
const Map<String, String> _canonicalGenreAliases = <String, String>{
  'reality-tv': 'reality',
  'talk-show': 'talk',
  'sci-fi': 'science fiction',
  'action & adventure': 'action & adventure',
};

/// Normalizes a genre name to its canonical lowercase key for deduplication.
String canonicalGenreKey(String name) {
  final lower = name.trim().toLowerCase();
  return _canonicalGenreAliases[lower] ?? lower;
}

/// English and Farsi labels for preserved title `tags` (`Biography`, `Sport`,
/// `Musical`, `Film-Noir`, `anime`, `kdrama`, `bollywood`, etc.) rendered on
/// detail pages (Phase 05 S12).
const Map<String, (String en, String fa)> _tagLabels =
    <String, (String, String)>{
      'biography': ('Biography', 'زندگی‌نامه'),
      'biopic': ('Biopic', 'زندگی‌نامه'),
      'sport': ('Sport', 'ورزشی'),
      'musical': ('Musical', 'موزیکال'),
      'film-noir': ('Film-Noir', 'فیلم نوآر'),
      'short': ('Short', 'کوتاه'),
      'anime': ('Anime', 'انیمه'),
      'kdrama': ('K-Drama', 'سریال کره‌ای'),
      'k-drama': ('K-Drama', 'سریال کره‌ای'),
      'bollywood': ('Bollywood', 'بالیوود'),
      'reality-tv': ('Reality-TV', 'واقعی'),
      'talk-show': ('Talk-Show', 'گفت‌وگو'),
      'game-show': ('Game-Show', 'مسابقه تلویزیونی'),
      'news': ('News', 'اخبار'),
      'documentary': ('Documentary', 'مستند'),
      'standup': ('Stand-Up', 'استندآپ'),
      'stand-up': ('Stand-Up', 'استندآپ'),
      'concert': ('Concert', 'کنسرت'),
      'miniseries': ('Miniseries', 'مینی‌سریال'),
      'superhero': ('Superhero', 'ابرقهرمانی'),
    };

/// Returns the Farsi translation for a preserved title [tag], or null when
/// unknown.
String? tagNameFa(String tag) {
  final key = tag.trim().toLowerCase();
  return _tagLabels[key]?.$2 ?? genreNameFa(name: tag);
}

/// Localized label for a preserved title [tag]: Farsi when in Farsi mode,
/// canonical English display label when known, otherwise the original [tag].
String tagLabel(BuildContext context, String tag) {
  final key = tag.trim().toLowerCase();
  if (Localizations.localeOf(context).languageCode == 'fa') {
    return _tagLabels[key]?.$2 ?? genreNameFa(name: tag) ?? tag;
  }
  return _tagLabels[key]?.$1 ?? tag;
}

/// Standardized 36 ISO-3166-1 alpha-2 country names aligned with
/// `server/genometa/discover_countries.go` (Phase 05 T04).
const Map<String, (String en, String fa)> isoCountryLabels =
    <String, (String, String)>{
      'AR': ('Argentina', 'آرژانتین'),
      'AU': ('Australia', 'استرالیا'),
      'AT': ('Austria', 'اتریش'),
      'BE': ('Belgium', 'بلژیک'),
      'BR': ('Brazil', 'برزیل'),
      'CA': ('Canada', 'کانادا'),
      'CN': ('China', 'چین'),
      'DK': ('Denmark', 'دانمارک'),
      'EG': ('Egypt', 'مصر'),
      'FI': ('Finland', 'فنلاند'),
      'FR': ('France', 'فرانسه'),
      'DE': ('Germany', 'آلمان'),
      'HK': ('Hong Kong', 'هنگ‌کنگ'),
      'IN': ('India', 'هند'),
      'IR': ('Iran', 'ایران'),
      'IE': ('Ireland', 'ایرلند'),
      'IL': ('Israel', 'اسرائیل'),
      'IT': ('Italy', 'ایتالیا'),
      'JP': ('Japan', 'ژاپن'),
      'MX': ('Mexico', 'مکزیک'),
      'NL': ('Netherlands', 'هلند'),
      'NZ': ('New Zealand', 'نیوزیلند'),
      'NG': ('Nigeria', 'نیجریه'),
      'NO': ('Norway', 'نروژ'),
      'PL': ('Poland', 'لهستان'),
      'RU': ('Russia', 'روسیه'),
      'ZA': ('South Africa', 'آفریقای جنوبی'),
      'KR': ('South Korea', 'کره جنوبی'),
      'ES': ('Spain', 'اسپانیا'),
      'SE': ('Sweden', 'سوئد'),
      'CH': ('Switzerland', 'سوئیس'),
      'TW': ('Taiwan', 'تایوان'),
      'TH': ('Thailand', 'تایلند'),
      'TR': ('Turkey', 'ترکیه'),
      'GB': ('United Kingdom', 'بریتانیا'),
      'US': ('United States', 'ایالات متحده'),
    };

/// Localized country name for an ISO-2 [code] (e.g. `IR`, `US`, `GB`, `KR`).
String countryLabel(BuildContext context, String code, {String? fallback}) {
  final entry = isoCountryLabels[code.trim().toUpperCase()];
  if (entry == null) return fallback ?? code.trim().toUpperCase();
  return Localizations.localeOf(context).languageCode == 'fa'
      ? entry.$2
      : entry.$1;
}
