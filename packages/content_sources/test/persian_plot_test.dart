import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('storyAfter', () {
    test('extracts clean plot from real CCloud I Play Rocky description', () {
      const raw =
          'نام اصلی:      I Play Rocky\r\n\r\n'
          'امتیاز فیلم:  8.2/10\r\n\r\n'
          'نام پارسی:   من در نقش راکی\r\n\r\n'
          'ژانر :  کمدی , زندگی نامه , ورزشی , درام\r\n    \r\n'
          'محصول :   آمریکا , استرالیا\r\n\r\n'
          'تاریخ انتشار:   2026\r\n\r\n'
          'رده سنی:  16\r\n\r\n'
          'زبان: انگلیسی\r\n\r\n'
          'کارگردان :     Peter Farrelly\r\n\r\n'
          'ستارگان :  AnnaSophia Robb, Anthony Ippolito, Matt Dillon, P.J. Byrne, Stephan James\r\n\r\n'
          'فرمت:  mkv \r\n\r\n'
          'کیفیت:   480------720------1080\r\n\r\n'
          'حجم:   558 مگابایت + 1.5 گیگابایت + 2.5 گیگابایت\r\n\r\n\r\n'
          'خلاصه داستان : \r\n\r\n'
          'داستان واقعی و هیجان\u200cانگیز بازیگری گمنام با باوری تزلزل\u200cناپذیر که معتقد بود نه تنها برای نوشتن فیلم\u200cنامه راکی، بلکه برای بازی در نقش راکی بالبوآ ساخته شده است. سیلوستر استالونه که در هر قدم با پاسخ منفی مواجه می\u200cشود، همه چیز خود را روی خودش شرط\u200cبندی می\u200cکند و در برابر شانس\u200cهای بسیار کم، برای بازی در نقش اصلی مقاومت نشان می\u200cدهد و ... \r\n\r\n\r\n'
          'زیرنویس چسبیده پارسی';

      final plot = storyAfter(raw, 'درباره فیلم:');
      expect(
        plot,
        'داستان واقعی و هیجان\u200cانگیز بازیگری گمنام با باوری تزلزل\u200cناپذیر که معتقد بود نه تنها برای نوشتن فیلم\u200cنامه راکی، بلکه برای بازی در نقش راکی بالبوآ ساخته شده است. سیلوستر استالونه که در هر قدم با پاسخ منفی مواجه می\u200cشود، همه چیز خود را روی خودش شرط\u200cبندی می\u200cکند و در برابر شانس\u200cهای بسیار کم، برای بازی در نقش اصلی مقاومت نشان می\u200cدهد و ...',
      );
      expect(plot, isNot(contains('کیفیت')));
      expect(plot, isNot(contains('حجم')));
      expect(plot, isNot(contains('مگابایت')));
      expect(plot, isNot(contains('گیگابایت')));
      expect(plot, isNot(contains('زیرنویس')));
      expect(plot, isNot(contains('نام اصلی')));
      expect(plot, isNot(startsWith('\n')));
    });

    test('handles خلاصه داستان فیلم and trailing search promo', () {
      const raw =
          'نام اصلی: Mission Cross 2\r\n'
          'امتیاز فیلم: 6.0/10\r\n'
          'کیفیت: 480-----720-----1080\r\n'
          'حجم: 700 مگابایت + 1 گیگابایت + 2.1 گیگابایت\r\n\r\n'
          'خلاصه داستان فیلم : \r\n\r\n'
          'مأمور ویژه سابق برای پس گرفتن گنجینه ملی به خطرناک‌ترین مأموریت عمرش می‌رود.\r\n\r\n'
          'زیرنویس چسبیده پارسی\r\n\r\n'
          'برای تماشای قسمت دیگر فیلم این کلمه را سرچ کنید       Mission Cross';

      expect(
        storyAfter(raw, 'درباره فیلم:'),
        'مأمور ویژه سابق برای پس گرفتن گنجینه ملی به خطرناک‌ترین مأموریت عمرش می‌رود.',
      );
    });

    test('handles خلاصه سریال and stops at cast/info/status sections', () {
      const raw =
          'نام اصلی: On Your Ground\r\n'
          'کیفیت: 480-----720\r\n'
          'حجم: کیفیت 480 ( 261 مگابایت )\r\n'
          'کیفیت 720 ( 565 مگابایت )\r\n\r\n'
          'خلاصه سریال :\r\n\r\n'
          'کانگ هه هوان، ستاره سابق بیسبال، برای بازگشت به میدان تلاش می‌کند.\r\n\r\n'
          'اطلاعات بیشتر سریال: با بازی هان هیو جو.\r\n\r\n'
          'نقش\u200cهای اصلی:\r\n'
          'Gong Myoung در نقش Kang Hae Hwan\r\n\r\n'
          'سازندگان سریال:\r\n'
          'نویسنده: Hwang Hae-Yeon\r\n\r\n'
          'زیرنویس چسبیده پارسی\r\n'
          'وضعیت سریال: درحال پخش';

      expect(
        storyAfter(raw, 'درباره فیلم:'),
        'کانگ هه هوان، ستاره سابق بیسبال، برای بازگشت به میدان تلاش می‌کند.',
      );
    });

    test('handles missing colon, ZWNJ, Arabic letters, and inline marker', () {
      expect(
        storyAfter(
          'کیفیت: 1080p WEB-DL\n'
          'حجم: 2.1 GB\n\n'
          'خلاصه\u200cداستان\n\n'
          'داستان درباره دو برادر است که به دنبال حقیقت می‌گردند.\n'
          'دانلود رایگان با لینک مستقیم',
        ),
        'داستان درباره دو برادر است که به دنبال حقیقت می‌گردند.',
      );

      expect(
        storyAfter(
          'درباره\u200cی فیلم : یک کارآگاه جوان وارد پرونده‌ای مرموز می‌شود.\n'
          'دوبله فارسی بدون سانسور',
        ),
        'یک کارآگاه جوان وارد پرونده‌ای مرموز می‌شود.',
      );

      expect(
        storyAfter(
          'نام فيلم: Test\nكيفيت: 720p\nخلاصه داستان: قهرمان داستان به خانه باز می‌گردد.',
        ),
        'قهرمان داستان به خانه باز می‌گردد.',
      );

      expect(
        storyAfter(
          'کیفیت: 1080p حجم: 2 GB خلاصه داستان: یک سفر طولانی در دل کویر آغاز می‌شود.',
        ),
        'یک سفر طولانی در دل کویر آغاز می‌شود.',
      );
    });

    test('strips MovieJavan-style metadata headers when marker is missing', () {
      const raw =
          'امتیاز: 7.4/10\n'
          'ژانر: اکشن، درام\n'
          'محصول: آمریکا\n'
          'کارگردان: جان دو\n'
          'ستارگان: الف، ب\n'
          'سال انتشار: 2025\n'
          'مدت زمان: 120 دقیقه\n'
          'رده‌بندی: PG-13\n'
          'کیفیت: 1080p BluRay x265\n'
          'حجم: 1.8 GB\n'
          '\n'
          'پس از یک طوفان سهمگین، گروهی از بازماندگان برای نجات خود راهی کوهستان می‌شوند.\n'
          '\n'
          'دانلود فیلم با زیرنویس چسبیده فارسی';

      expect(
        storyAfter(raw, 'خلاصه داستان:'),
        'پس از یک طوفان سهمگین، گروهی از بازماندگان برای نجات خود راهی کوهستان می‌شوند.',
      );
    });

    test('strips junk lines appearing right after a marker', () {
      const raw =
          'خلاصه داستان:\n'
          '\n'
          'کیفیت 480-----720------1080\n'
          'کیفیت 720 (500 مگابایت)\n'
          '1080p WEB-DL x264 - 1.5 GB\n'
          '\n'
          'یک نقاش در پاریس راز نقاشی گمشده‌ای را کشف می‌کند.\n\n'
          'زیرنویس چسبیده فارسی';

      expect(
        storyAfter(raw),
        'یک نقاش در پاریس راز نقاشی گمشده‌ای را کشف می‌کند.',
      );
    });

    test('returns null for pure metadata or release boilerplate', () {
      const metadataOnly =
          'نام اصلی: Example Movie\r\n'
          'امتیاز فیلم: 7.2/10\r\n'
          'ژانر: درام\r\n'
          'محصول: آمریکا\r\n'
          'کارگردان: Director Name\r\n'
          'ستارگان: Actor One, Actor Two\r\n'
          'فرمت: mkv\r\n'
          'کیفیت: 480p / 720p / 1080p HDRip x264\r\n'
          'حجم: 500 MB + 1.1 GB + 2.4 GB\r\n'
          'دانلود با لینک مستقیم\r\n'
          'دوبله فارسی بدون سانسور\r\n'
          'زیرنویس چسبیده پارسی\r\n';

      expect(storyAfter(metadataOnly), isNull);
      expect(storyAfter(metadataOnly, 'درباره فیلم:'), isNull);
      expect(storyAfter('   \r\n\r\n  '), isNull);
      expect(storyAfter(null), isNull);
    });

    test('preserves normal prose that starts with similar words', () {
      expect(
        storyAfter('داستان فیلم درباره یک سرباز است که از جنگ بازمی‌گردد.'),
        'داستان فیلم درباره یک سرباز است که از جنگ بازمی‌گردد.',
      );
      expect(
        storyAfter('سال‌ها پیش در روستایی دور، خانواده‌ای زندگی می‌کردند.'),
        'سال‌ها پیش در روستایی دور، خانواده‌ای زندگی می‌کردند.',
      );
      expect(
        storyAfter('کیفیت زندگی مردم شهر پس از ساخت سد تغییر کرد.'),
        'کیفیت زندگی مردم شهر پس از ساخت سد تغییر کرد.',
      );
    });

    test('collapses excessive blank lines while preserving paragraphs', () {
      const raw =
          'خلاصه داستان:\n\n\n'
          'پاراگراف اول داستان اینجا است.\n\n\n\n'
          'پاراگراف دوم داستان اینجا ادامه دارد.\n\n\n';

      expect(
        storyAfter(raw),
        'پاراگراف اول داستان اینجا است.\n\nپاراگراف دوم داستان اینجا ادامه دارد.',
      );
    });
  });

  group('persianPlot', () {
    test('cleans returned provider text and falls through on pure metadata', () async {
      final result = await persianPlot(
        tmdbFa: () async => null,
        movieJavan: () async =>
            'کیفیت: 1080p BluRay\nحجم: 2.1 GB\nزیرنویس چسبیده فارسی',
        cCloud: () async =>
            'نام اصلی: I Play Rocky\r\n'
            'کیفیت: 480------720------1080\r\n'
            'حجم: 558 مگابایت + 1.5 گیگابایت\r\n\r\n'
            'خلاصه داستان :\r\n\r\n'
            'داستان واقعی بازیگری گمنام که برای بازی در نقش راکی تلاش می‌کند.\r\n\r\n'
            'زیرنویس چسبیده پارسی',
        english: 'English fallback plot.',
      );

      expect(
        result,
        'داستان واقعی بازیگری گمنام که برای بازی در نقش راکی تلاش می‌کند.',
      );
    });

    test('tries tmdbFa (our server), then cCloud, then movieJavan in order', () async {
      final calls = <String>[];
      final result = await persianPlot(
        tmdbFa: () async {
          calls.add('tmdbFa');
          return null;
        },
        cCloud: () async {
          calls.add('cCloud');
          return 'خلاصه داستان: داستان از سی‌کلود.';
        },
        movieJavan: () async {
          calls.add('movieJavan');
          return 'خلاصه داستان: داستان از مووی‌جوان.';
        },
        english: 'English fallback plot.',
      );

      expect(result, 'داستان از سی‌کلود.');
      expect(calls, ['tmdbFa', 'cCloud']);

      calls.clear();
      final fallbackResult = await persianPlot(
        tmdbFa: () async {
          calls.add('tmdbFa');
          return null;
        },
        cCloud: () async {
          calls.add('cCloud');
          return null;
        },
        movieJavan: () async {
          calls.add('movieJavan');
          return 'خلاصه داستان: داستان از مووی‌جوان.';
        },
        english: 'English fallback plot.',
      );

      expect(fallbackResult, 'داستان از مووی‌جوان.');
      expect(calls, ['tmdbFa', 'cCloud', 'movieJavan']);
    });

    test('falls back to English when all Persian sources are metadata only', () async {
      final result = await persianPlot(
        tmdbFa: () async => 'کیفیت: 1080p\nحجم: 1.5 GB',
        movieJavan: () async => 'دوبله فارسی بدون سانسور',
        cCloud: () async => 'نام اصلی: Test\nفرمت: mkv\nحجم: 700 مگابایت',
        english: 'English fallback plot.',
      );

      expect(result, 'English fallback plot.');
    });
  });
}
