# GenoTV Test

[فارسی](#فارسی)

GenoTV Test runs an automated test suite inside the real GenoTV app. It was built so contributors can quickly check a commit on different operating systems and devices, catch regressions, and see whether a change made the app slower. It uses the same screens and playback engine as GenoTV and keeps its own app data.

## What it tests

- **Browsing and search** — App launch, sidebar navigation, scrolling, search, and movie and series detail pages.
- **Playback** — Finding a source, time to first frame, player controls, seeking, audio and subtitle tracks, and compatibility with different playback formats.
- **Controls and recovery** — Touch and TV remote navigation, rapid taps and Back presses, settings, network routes, and how the app handles errors.
- **Performance and layout** — Load times, responsiveness, scrolling, and device-specific layout and relaunch checks where supported.

## Run tests

Open **Test** in the sidebar and choose **Run all tests** for the full suite. To check one area, select its row. After a run, use **Run rerun list** when it appears to run the selected follow-up checks. The app reports passes, failures, slow steps, and checks that could not run on the device, along with timings and a log.

To run from source, set up [Flutter](https://docs.flutter.dev/install) and the target device’s toolchain, then run:

```bash
cd test_app
flutter pub get
flutter run -d <device-id>
```

Developers can also set `--dart-define=GENOTV_AUTORUN=P` to run only the playback engine section at launch. See the [test app notes](test_app/README.md) for device drivers and platform-specific details.

## Playback fixtures

Playback checks use a hand-picked catalog of public reference clips hosted on Cloudflare R2 for fast delivery across devices. The catalog spans formats such as H.264, HEVC, AV1, HDR, Dolby Vision, multichannel audio, and several subtitle formats. The [R2 fixture catalog](test_app/TEST_MEDIA_LINKS.md) lists the files used by the suite, and the [fixture inventory](test_app/TEST_FILES.md) describes the formats and scenarios.

Use public-domain clips or clips with an open license that permits redistribution, and keep any required credits. For example, Blender’s [Sintel](https://durian.blender.org/about/) is available under CC BY 3.0.

## License

See [LICENSE](LICENSE).

## فارسی

<div dir="rtl">

<p>گنو تیوی تست مجموعه‌ای از آزمون‌های خودکار است که داخل خود برنامهٔ گنو تیوی اجرا می‌شود. آن را ساختیم تا مشارکت‌کنندگان بتوانند هر کامیت را سریع روی دستگاه‌ها و سیستم‌عامل‌های مختلف بررسی کنند، اشکال‌هایی را که تغییرات جدید ایجاد کرده‌اند پیدا کنند و ببینند آیا برنامه کندتر شده است. نسخهٔ تست از همان صفحه‌ها و موتور پخش گنو تیوی استفاده می‌کند و داده‌های خودش را جداگانه نگه می‌دارد.</p>

<h3>چه چیزهایی آزموده می‌شوند؟</h3>

<ul>
<li><strong>مرور و جست‌وجو</strong> — راه‌اندازی برنامه، منوی کناری، پیمایش، جست‌وجو و صفحهٔ جزئیات فیلم و سریال.</li>
<li><strong>پخش ویدیو</strong> — یافتن منبع پخش، زمان نمایش اولین تصویر، کنترل‌های پخش، جلو و عقب رفتن در ویدیو، انتخاب صدا و زیرنویس و سازگاری با قالب‌های مختلف.</li>
<li><strong>کنترل‌ها و بازیابی از خطا</strong> — لمس و کنترل تلویزیون، ضربه‌های سریع و چند بار زدن دکمهٔ بازگشت، تنظیمات، مسیرهای شبکه و واکنش برنامه به خطاها.</li>
<li><strong>سرعت و چیدمان</strong> — زمان بارگذاری، پاسخ‌گویی، روانی پیمایش و، در صورت پشتیبانی دستگاه، چیدمان و اجرای دوبارهٔ برنامه.</li>
</ul>

<h3>اجرای آزمون‌ها</h3>

<p>از منوی کناری وارد بخش <bdi>Test</bdi> شوید و برای اجرای کل مجموعه <bdi>Run all tests</bdi> را بزنید. برای بررسی یک بخش، همان ردیف را انتخاب کنید. پس از پایان، اگر گزینهٔ <bdi>Run rerun list</bdi> نمایش داده شد، می‌توانید آزمون‌های آن فهرست را دوباره اجرا کنید. گزارش برنامه آزمون‌های موفق، ناموفق، کند و اجرا‌نشده را همراه با زمان‌ها و گزارش رخدادها نشان می‌دهد.</p>

<p>برای اجرا از کد منبع، <a href="https://docs.flutter.dev/install">Flutter</a> و ابزارهای موردنیاز دستگاه مقصد را نصب کنید و از ریشهٔ مخزن این دستورها را اجرا کنید.</p>

<pre dir="ltr"><code>cd test_app
flutter pub get
flutter run -d &lt;device-id&gt;</code></pre>

<p>توسعه‌دهندگان می‌توانند با <code dir="ltr">--dart-define=GENOTV_AUTORUN=P</code> در زمان راه‌اندازی فقط آزمون موتور پخش را اجرا کنند. جزئیات مربوط به دستگاه‌ها در <a href="test_app/README.md">یادداشت‌های برنامهٔ تست</a> آمده است.</p>

<h3>ویدیوهای مرجع</h3>

<p>برای آزمون پخش، مجموعه‌ای از ویدیوهای مرجع عمومی را انتخاب کرده‌ایم و برای دسترسی سریع از دستگاه‌های مختلف، روی Cloudflare R2 قرار داده‌ایم. نمونه‌ها قالب‌هایی مثل H.264، HEVC، AV1، HDR و Dolby Vision، صدای چندکاناله و چند قالب زیرنویس را پوشش می‌دهند. نام فایل‌ها را در <a href="test_app/TEST_MEDIA_LINKS.md">فهرست فایل‌های R2</a> و جزئیات قالب‌ها و سناریوها را در <a href="test_app/TEST_FILES.md">فهرست نمونه‌های آزمایشی</a> ببینید.</p>

<p>برای افزودن نمونه، از آثار در مالکیت عمومی یا آثاری با مجوز بازِ قابل بازنشر استفاده کنید و نام و اعتبار پدیدآورندگان را طبق مجوز حفظ کنید. برای نمونه، <a href="https://durian.blender.org/about/">Sintel</a> از بلندر با مجوز CC BY 3.0 منتشر شده است.</p>

<h3>مجوز</h3>

<p>به <a href="LICENSE">فایل مجوز</a> مراجعه کنید.</p>

</div>
