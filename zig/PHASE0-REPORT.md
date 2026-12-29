# المرحلة 0 (Phase 0 Spike & Research Report) — `pakmap` Rust → Zig `0.17.1`

> **التاريخ:** 2026-12-29
> **البيئة المقاسة:** Arch/CachyOS `x86_64` · `4` أنوية · `7.6 GiB RAM` · `zig 0.17.1` · `libalpm 16.0.1` · `libpcre2-8 0.17.0` · `rustc 1.99.0`
> **المهارات المطبّقة:** `prototype` (`/home/achraf/.agents/skills/prototype/SKILL.md`) + `research` (`/home/achraf/.agents/skills/research/SKILL.md`)
> **ملفات الـ Spike:** `zig/build.zig`, `zig/build.zig.zon`, `zig/c/{alpm,pcre2}.h`, `zig/src/{main,alpm_spike,aur_spike,regex_spike}.zig`

---

## 1. القرار التنفيذي (Exit Gate Verdict): **GO ✅**

جميع فرضيات المرحلة 0 تم إثباتها عملياً على الجهاز الفعلي مع **0 تعديلات** على شيفرة Rust أو GUI الحالية:

| البند | النتيجة العملية | المصدر الأولي / الدليل | القرار المعماري المعتمد للمراحل 1–8 |
| :--- | :---: | :--- | :--- |
| **Spike #1 (`libalpm 16.0.1`)** | **نجح ✅** | `b.addTranslateC` على `/usr/include/alpm.h` + `-lalpm`؛ `vercmp("1.10-1","1.9-1")=1`؛ قراءة `1818` حزمة محلية + `3` قواعد sync؛ `0` تسرب ذاكرة | اعتماد `TranslateC` + `-lalpm` مباشرة (لا حاجة لأي wrapper خارجي) |
| **Spike #2 (`std.http.Client`)** | **نجح ✅** | `/usr/lib/zig/std/http/Client.zig`؛ طلب AUR RPC v5 حي عبر HTTPS + TLS + `gzip` + `HEAD` warm-up + `std.json`؛ إعادة فحص كل hop عبر `.redirect_behavior = .unhandled` + حد بث صارم (`readBounded`) + حارس `NaN/±inf` | اعتماد `std.http.Client`؛ **ملاحظة مهمة:** `connectTcpOptions.timeout` لا يُمرّر بعد إلى `host.connect` في `0.17.1` (السطر 1468 من `Client.zig`) — في المرحلة 1 نضيف timeout عبر `Io` cancellation أو `SO_RCVTIMEO`/`SO_SNDTIMEO` |
| **Spike #3a (`libpcre2-8` vs `<regex.h>`)** | **حُسِم ✅** | glibc `/usr/include/regex.h` يترجم `struct re_pattern_buffer` كنوع `opaque` (bitfields) في `TranslateC`؛ بينما `libpcre2-8` يترجم نظيفاً ويدعم `\d`, `(?:...)`, `*?` مثل Rust | اعتماد **`libpcre2-8`** رسمياً لخيار `--regex` وحذف `<regex.h>` |
| **Spike #3b (`libvaxis` على `0.17.1`)** | **نجح ✅** | اختبار بناء معزول لـ `git+https://github.com/rockorager/libvaxis` (`vaxis-0.6.0`) ← `BUILD rc=0` | اعتماد **`libvaxis`** للمرحلة 6 (TUI) مع تثبيت الـ hash في `build.zig.zon` |
| **Spike #3c (`zig-clap` على `0.17.1`)** | **فشل ❌** | اختبار بناء معزول لـ `git+https://github.com/Hejsil/zig-clap` (`clap-0.12.0`) ← `BUILD rc=1` (`no field named 'package' in struct 'Build'` في `build.zig:53`) | اعتماد **الخطة البديلة**: محلل CLI مخصص وخفيف (~250 سطر) في `zig/src/cli/` يتحكم بـ `subcommand_precedence_over_arg` ومولدات `completions`/`man` من جدول واحد |

---

## 2. قياسات الأداء واستهلاك الذاكرة والحجم (أرقام فعلية على الجهاز)

| القياس | `pakmap-zig` (Phase 0 Spike) | `pakmap` (Rust — المرجع) | الملاحظة |
| :--- | :---: | :---: | :--- |
| **التنسيق (`fmt --check`)** | **`0.04 s`** | — | فوري تقريباً |
| **بناء Debug التزايدي (دافئ)** | **`6.50 s – 8.51 s`** | `~2.8 s` (`cargo check` فقط بدون codegen) / `185.5 s` (إعادة فحص بارد بعد تعديل `Cargo.toml`) | Zig ينتج ثنائياً كاملاً قابلاً للتشغيل، وليس فحص أنواع فقط |
| **بناء `ReleaseSmall`** | **`36.12 s`** | عدة دقائق (`fat LTO` + `codegen-units=1`) | أسرع بشكل واضح وأخف على الرام |
| **بناء `ReleaseFast`** | **`90.65 s`** | — | بدون `strip` افتراضياً |
| **ذروة استهلاك الرام (Peak RSS)** | **`195 MiB`** (Debug+Tests) / **`529.8 MiB`** (يشمل `ReleaseFast`) | `390.8 MiB` (`cargo check` فقط) وأعلى بكثير مع LTO | مريح جداً على جهاز `7.6 GiB RAM` |
| **حجم الثنائي (`ReleaseSmall`)** | **`610,264 B` (~596 KiB)** | **`7,038,536 B` (~6.71 MB)** | أصغر بـ **11.5×** (مع الأخذ بالحسبان أن الـ Spike لا يحتوي بعد على TUI/Settings/AppImage) |
| **زمن تشغيل البحث المحلي (دافئ، offline)** | **`209.9 ms`** | `~145–440 ms` | فتح `libalpm` + مسح `core/extra/multilib` + `pcre2` |
| **زمن تشغيل البحث الحي (local + AUR HTTPS)** | **`1.13 s`** | `~0.49 s` (steady release) | يشمل في الـ Spike تشغيل `HEAD` warm-up بشكل متسلسل قبل `GET`؛ في المرحلة 1 سيعملان بالتوازي |

---

## 3. تفاصيل API الخاصة بـ Zig `0.17.1` المُكتشفة من المصادر الأولية

1. **نظام البناء:** استخدام `b.addTranslateC(.{ .root_source_file, .target, .optimize })` ثم `.createModule()` و`.linkSystemLibrary(...)` بدل `@cImport`.
2. **نقطة الدخول والـ IO:** `pub fn main(init: std.process.Init) !void` توفر `init.gpa` و`init.arena` و`init.io` و`init.minimal.args` و`init.environ_map`.
3. **الـ Allocator:** استُبدلت `dupeZ` بـ `dupeSentinel(u8, slice, 0)`.
4. **اختبارات الوحدة بدون تسرب:** `std.testing.allocator` نجح بـ **0 تسرب ذاكرة** في جميع اختبارات المرحلة 0 الـ 6 (`alpm_pkg_vercmp`, `alpm localdb`, `sanitizePopularity`, `validateExternalHopUrl`, `readBounded`, `matchPcre2`).

---

## 4. الخطوة التالية (بداية المرحلة 1)

بعد إغلاق بوابة المرحلة 0 بنجاح:
- البدء بـ **المرحلة 1** (`domain-modeling` + `codebase-design`): ترحيل `model.zig` (`Package`, `Source`, `AurBy`, `SortOrder`, `badges`, `sort_packages`)، محلل `pacman.conf` الكامل (مع `Include =`)، البحث المتوازي (`repo` + `AUR` مع timeout حقيقي)، و`info`/`orphans`/`stats`/`updates`/`news`/`diff`، ثم مقارنة مخرجات JSON مقابل نسخة Rust على 10 استعلامات.
