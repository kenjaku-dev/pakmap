# خطة الترحيل الكاملة لمشروع `pakmap` من Rust إلى Zig

> **الحالة الحالية (فحص فعلي للمستودع والجهاز):**
> - **المسار:** `/home/achraf/projects/pakmap`
> - **الأدوات المثبتة:** `zig 0.17.1` · `libalpm 16.0.1` (`/usr/include/alpm.h`) · `libpcre2-8` (`0.17.0`) · `rustc 1.99.0` · `x86_64` (Arch/CachyOS، `7.6 GiB RAM` / `4` أنوية)
> - **إصدار المشروع:** `0.13.1` (Rust edition 2024, MSRV 1.90)
> - **منهج الترحيل:** **Strangler Fig** (بناء تدريجي متوازٍ داخل مجلد `zig/` مع إبقاء نسخة Rust عاملة وقابلة للنشر في كل مرحلة حتى يكتمل التطابق 100%).
> - **تنبيه خط الأساس:** توجد 5 ملفات معدّلة غير ملتزم بها حالياً في شجرة Rust (`Cargo.toml`, `Cargo.lock`, `Makefile`, `gui/src-tauri/Cargo.toml`, `setup-rust-build.sh`) لتحسين زمن البناء؛ يجب توثيق خط الأساس بوضوح عند قياس مقارنة الأداء في المرحلة 0.

---

## 0. خريطة المهارات المخصّصة لكل مرحلة (Skills Matrix)

كل مرحلة في هذه الخطة مربوطة بمهارات فعلية مثبتة على الجهاز تُقرأ وتُطبّق قبل تنفيذ المرحلة لضمان أعلى جودة هندسية ومنع الانحراف عن عقود المشروع:

| المرحلة | المهارة الأساسية (Primary Skill) | المهارة المساندة (Supporting Skill) | سبب الاختيار للمرحلة |
| :--- | :--- | :--- | :--- |
| **المرحلة 0 (Spike وإثبات الجدوى)** | `prototype` (`~/.agents/skills/prototype/SKILL.md`) | `research` (`~/.agents/skills/research/SKILL.md`) | بناء Spike قابل للاستغناء يجيب عملياً على أسئلة `libalpm` و`std.http.Client` وتوافق `zig 0.17.1` من المصادر الأولية |
| **المرحلة 1 (النموذج و`libalpm` والبحث)** | `domain-modeling` (`~/.agents/skills/domain-modeling/SKILL.md`) | `codebase-design` (`~/.agents/skills/codebase-design/SKILL.md`) | تثبيت نموذج المجال المشترك (`Package`/`Source`/`SortOrder`) وتصميم وحدات عميقة نظيفة حول `alpm` و`search` |
| **المرحلة 2 (`safety` و`process` و`config`)** | `codebase-design` (`~/.agents/skills/codebase-design/SKILL.md`) | `code-review` (`~/.agents/skills/code-review/SKILL.md`) | تصميم حدود أمنية ضيقة وقابلة للاختبار في `safety/*` و`process.zig`، متبوعة بمراجعة ثنائية (Standards + Spec) |
| **المرحلة 3 (`install` وCLI الكامل)** | `better-writing` (`~/.gemini/config/skills/better-writing/SKILL.md`) | `codebase-design` (`~/.agents/skills/codebase-design/SKILL.md`) | الحفاظ على دقة نصوص `--help` ورسائل الخطأ والتأكيدات و`readonly` و`man` مع فصل طبقة CLI عن الإخراج |
| **المرحلة 4 (`flatpak` و`appimage`)** | `code-review` (`~/.agents/skills/code-review/SKILL.md`) | `research` (`~/.agents/skills/research/SKILL.md`) | تدقيق أمني صارم لمحلل ELF/SquashFS وروابط التنزيل والـ redirects و`flock` والتحقق من المواصفات الأصلية |
| **المرحلة 5 (`settings` و`docs/settings.md`)** | `domain-modeling` (`~/.agents/skills/domain-modeling/SKILL.md`) | `code-review` (`~/.agents/skills/code-review/SKILL.md`) | حفظ كتالوج الـ 79 مفتاحاً بـ `comptime` وقواعد الأولويات والتطابق بايت-ببايت في `write.zig` و`docs/settings.md` |
| **المرحلة 6 (واجهة TUI التفاعلية)** | `better-layout` + `better-accessibility` + `better-colors` (`~/.gemini/config/skills/better-*/SKILL.md`) | `codebase-design` (`~/.agents/skills/codebase-design/SKILL.md`) | ضمان الاستجابة (`60x14`..`200x50`) ولوحة المفاتيح فقط وتباين WCAG و`NO_COLOR`، وتفكيك `app.rs` إلى وحدات عميقة |
| **المرحلة 7 (جسر GUI وCI والتعبئة)** | `better-interface` (`~/.gemini/config/skills/better-interface/SKILL.md`) | `wizard` (`~/.agents/skills/wizard/SKILL.md`) | فحص جودة الواجهة الرسومية الشاملة بعد التحول إلى `--rpc` وتحديث مسار الإصدار/AUR التفاعلي |
| **المرحلة 8 (التطابق والقطع النهائي)** | `code-review` (`~/.agents/skills/code-review/SKILL.md`) | `writing-for-agents` + `retro` (`~/.agents/skills/*/SKILL.md`) | اعتماد نهائي ثنائي المحور (Standards + Spec) ثم تحديث `AGENTS.md`/التوثيق وتوثيق دروس الترحيل |

---

## 1. جرد المشروع الحالي (الأرقام الدقيقة)

| المكوّن | عدد الملفات | الأسطر | مصير المكوّن في الترحيل |
| :--- | ---: | ---: | :--- |
| **`src/` (`pakmap` lib + CLI + TUI)** | 65 `.rs` | **30,316** | يُرحَّل إلى Zig (المراحل 1–7) |
| **`tests/` (تكامل + Snapshot + عقود)** | 11 `.rs` + 12 snapshot | **3,303** | يُعاد تنفيذه في `zig test` + سكربت تطابق (Parity) |
| **`gui/src-tauri/` (`pakmap-gui`)** | 8 `.rs` | **3,454** | **لا يُعاد بناؤه في Zig** — يتحول إلى غلاف Tauri رقيق فوق نواة Zig (انظر القسم 4) |
| **`gui/` (React 19 + Vite + Tailwind + Playwright)** | — | — | **يبقى كما هو 100%** (71 vitest + 55+ E2E) |
| **`pakmap-landing/` (Next.js)** | — | — | **يبقى كما هو 100%** (مع تحديث مصدر الإصدار فقط) |
| **إجمالي Rust** | 84 ملف | **37,073** | — |

### أكبر الملفات (مناطق الخطر الزمني والتعقيد)

| الملف | الأسطر | سبب التعقيد |
| :--- | ---: | :--- |
| `src/tui/app.rs` | 4,807 | إدارة حالة الـ TUI والخيوط الخلفية والـ generation guard |
| `src/tui/keys.rs` | 2,559 | كل اختصارات لوحة المفاتيح والحالات المنبثقة |
| `src/settings/write.rs` | 1,553 | تعديل ملفات TOML **ذرياً مع الحفاظ على التعليقات والتنسيق** (line surgery) |
| `src/sources/flatpak.rs` | 1,510 | تحليل مخرجات `flatpak`، الكاش (memoization)، التحديث/التثبيت/الإزالة |
| `gui/src-tauri/src/lib.rs` | 1,408 | أوامر Tauri IPC، `tray`، فحص الإقلاع (`PAKMAP_GUI_SMOKE_MS`) |
| `src/settings/catalog.rs` | 1,366 | مصدر الحقيقة الوحيد لكل المفاتيح + بوابة عدم الانحراف مع `docs/settings.md` |
| `gui/src-tauri/src/ops.rs` | 1,091 | عمليات `pkexec`/flatpak المتدفقة إلى الواجهة الرسومية |
| `tests/tui_snapshot.rs` | 1,041 | 12 ملف snapshot ذهبي بأحجام طرفية مختلفة (`60x14` حتى `200x50`) |
| `src/main.rs` | 995 | تنسيق الأوامر، `readonly` (exit 2)، التأكيدات، التوازي |
| `src/config.rs` | 957 | قراءة/دمج الإعدادات والأولويات (`defaults < user < project < CLI`) |
| `src/tui/settings.rs` | 929 | نافذة الإعدادات التفاعلية داخل الـ TUI |
| `src/settings/mod.rs` | 878 | طبقة التجميع (resolver) وتصدير API موحد |
| `src/install/clean.rs` | 787 | معاينة وتنظيف `paccache` + `flatpak` + `AUR clones` + تقارير JSON |

---

## 2. خريطة البدائل التقنية (Rust Crates → Zig 0.17.1)

| الاعتمادية في Rust (`Cargo.toml`) | البديل في Zig 0.17.1 | ملاحظات ومخاطر |
| :--- | :--- | :--- |
| `alpm = "5"` | `@cImport` / `translate-c` لـ `<alpm.h>` + ربط `-lalpm` | **ميزة كبيرة لـ Zig** — ربط مباشر بـ `libalpm 16.0.1` بدون wrapper ثقيل |
| `pacmanconf = "3"` | محلل `pacman.conf` بسيط في Zig (أو استدعاء `pacman-conf` كـ fallback) | `pacman.conf` بصيغة INI بسيطة جداً (~120–200 سطر) مع دعم `Include =` |
| `tokio` | `std.Thread` / thread pool بسيط + `std.Io` | `pakmap` لا يحتاج async runtime ضخم؛ كل التوازي هو 3 استعلامات (repo + AUR + flatpak) |
| `reqwest` + `rustls` + `aws-lc-sys` | `std.http.Client` (مدمج مع TLS) | **أكبر مكسب في سرعة البناء والرام!** يجب اختبار: `connect_timeout=5s`، `HEAD` warm-up، `gzip`، إعادة التحقق من redirects، وتجاهل `NaN/±inf` |
| `serde` + `serde_json` | `std.json` (مع دوال serialization يدوية خفيفة للعقود) | حافظ على جميع الحقول المتوافقة للخلف (`num_votes`، الحقول الاختيارية) |
| `sha2 = "0.10"` | `std.crypto.hash.sha2.Sha256` | مدمج في المكتبة القياسية |
| `getrandom = "0.3"` | `std.crypto.random` (ملفات مؤقتة بصلاحيات `0o600`) | مدمج في المكتبة القياسية |
| `url = "2"` | `std.Uri` + قواعد التحقق في `safety/url.rs` | تحقق صارم من `http/https`، حظر المضيفات الداخلية/redirect غير الآمنة |
| `dirs = "7"` | دوال XDG صغيرة (`XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `HOME`) | ~60 سطر Zig |
| `nix` (`user`, `fs`) | `std.posix` / `@cImport` لـ `<unistd.h>` | مدمج لعمليات `isatty`، الصلاحيات، `stat` |
| `signal-hook` | `std.posix.sigaction` (`SIGINT`, `SIGTERM`, `SIGWINCH`, `SIGPIPE`) | مدمج |
| `regex = "1"` | **فجوة مهمة:** ربط `libpcre2-8` (مثبت على الجهاز: `0.17.0`) **أو** POSIX `<regex.h>` عبر `@cImport` | **يفضل `libpcre2-8`** لتطابق أنماط Rust (`\d`, `\s`, `*?`, `(?:...)`)، مع `<regex.h>` كخيار احتياطي أخف إن لزم |
| `toml = "0.8"` | محلل TOML صغير في Zig (subset يغطي أنواع `config.toml`) + نقل منطق `write.rs` حرفياً | تجنّب أي dependency كبيرة غير مختبرة؛ خط الكتابة الذرية أصلاً يدوي (`line surgery`) |
| `clap` (derive) | `zig-clap` (`Hejsil/zig-clap`) **أو** محلل args مخصص صغير | في `pakmap` يوجد خيار `subcommand_precedence_over_arg` (`pakmap config` vs `pakmap firefox`) — اختبره مبكراً مع `zig-clap` على `0.17.1` |
| `clap_complete` + `clap_mangen` | **غير متوفر جاهزاً في Zig** — مولّدات قوالب ثابتة من تعريف واحد للأوامر | نفس ميزة `PAKMAP_REGEN_DOCS` — مولّد bash/zsh/fish + صفحة `man` (roff) من جدول الأوامر |
| `ratatui` + `crossterm` + `tui-input` + `unicode-width` | `libvaxis` (`rockorager/libvaxis`) | **يجب اختبار توافق `libvaxis` مع Zig `0.17.1` في المرحلة 0**! (مع دعم `NO_COLOR` ووضع الاختبار الصوري Headless) |
| `colored` + `indicatif` | مساعد ANSI صغير + spinner بسيط على `stderr` | ~100 سطر فقط |
| `tracing` + `tracing-subscriber` | `std.log` + scoped logger مخصص يحترم `PAKMAP_LOG` / مستوى `-v` | أخف بكثير من `tracing` |
| `anyhow` + `thiserror` + `color-eyre` | Error Unions الأصلية في Zig (`error{...}`) + رسائل خطأ سياقية | تصميم Zig الأصلي يمنع الـ panic بالأساس (بديل طبيعي لقاعدة حظر `unwrap/expect`) |

---

## 3. المعمارية المستهدفة لنسخة Zig

```text
pakmap/
├── zig/                        # (مؤقتاً أثناء الترحيل؛ يصبح الجذر بعد القطع النهائي)
│   ├── build.zig               # بناء pakmap-zig، اختبارات، بوابات، libalpm، cross-flags
│   ├── build.zig.zon           # تثبيت الإصدار (minimum_zig_version = "0.17.1") والاعتماديات
│   ├── src/
│   │   ├── main.zig            # نقطة الدخول، الأوامر، exit codes (0/1/2)، BrokenPipe
│   │   ├── version.zig         # مصدر الإصدار الواحد (يُحدَّث مع sync-version)
│   │   ├── cli/                # parser، subcommands، generators (completions + man)
│   │   ├── model.zig           # Package, Source, AurBy, SortOrder, badges, sort
│   │   ├── config.zig          # تحميل ودمج الإعدادات والأولويات
│   │   ├── safety/             # fs, names, net, text, url (ترجمة 1:1 صارمة)
│   │   ├── process.zig         # bounded spawn (15s/30s/300s)، drain threads، 8 MiB cap
│   │   ├── alpm/               # cImport(alpm.h)، pacman.conf، vercmp، open_alpm
│   │   ├── search/             # repo.zig, aur.zig (HTTP warm-up + NaN guard)
│   │   ├── sources/            # flatpak.zig (+ memoization cache)
│   │   ├── install/            # repo, aur, remove, upgrade, refresh, clean
│   │   ├── info.zig, updates.zig, orphans.zig, stats.zig, news.zig, diff.zig
│   │   ├── appimage/           # elf, download, extract, desktop, scratch, store, service, command
│   │   ├── settings/           # catalog, origin, scanner, validate, write, command, docs
│   │   ├── output.zig          # جدول ملون + JSON envelopes + CleanReport
│   │   ├── rpc_server.zig      # (اختياري للاستراتيجية A) NDJSON IPC لـ pakmap-gui
│   │   └── tui/                # app, keys, lens, ops, osc52, settings, style, ui/*
│   └── tests/
│       ├── parity/             # مقارنة مخرجات Zig vs Rust لنفس الأوامر والمدخلات
│       └── snapshots/          # ربط مع ../tests/snapshots/tui/ (الـ 12 ملف الذهبي!)
├── gui/                        # React + Tauri (انظر القسم 4)
├── src/                        # نسخة Rust الحالية (تبقى خضراء حتى المرحلة 8)
└── docs/settings.md            # بوابة عدم انحراف مشتركة
```

---

## 4. استراتيجية الواجهة الرسومية (`gui/src-tauri` — قرار معماري حاسم)

الـ GUI (`gui/src-tauri`) يستهلك `pakmap` حالياً كمكتبة Rust (`default-features = false`) ويشمل:
- عقد IPC كامل في `docs/gui-architecture.md`
- 71 اختبار `vitest` + 55+ اختبار `Playwright`
- حارس إقلاع (`PAKMAP_GUI_SMOKE_MS` بأكواد خروج `0`/`3`/`4`)
- حد أقصى لحجم الثنائي `≤ 10.5 MB` (مع `fat LTO`)
- سقوط آمن لصينية النظام (`libayatana-appindicator` غير متوفرة في حاوية CI)
- بصمة CSP مضمّنة في `tauri.conf.json`

### الخيارات المتاحة

| الاستراتيجية | الوصف | التكلفة والمخاطر | التوصية |
| :--- | :--- | :--- | :---: |
| **A. غلاف Tauri رقيق + بروتوكول NDJSON مع `pakmap` Zig** | يبقى `gui/src/` و`tauri` كما هما تماماً، وتستدعي `gui/src-tauri` ثنائي `pakmap` (أو وضع `--rpc`) مع تدفق أحداث البحث/العمليات كسطور JSON | منخفضة جداً؛ صفر تعديل في React/Playwright؛ نفس الحجم تقريباً بل أصغر (لن يرتبط `pakmap-gui` بـ `reqwest`/`aws-lc-sys`/`alpm`!) | **مُوصى بها بشدة ✅** |
| **B. مكتبة C-ABI (`libpakmap.a`) من Zig داخل Tauri** | بناء نواة Zig كمكتبة ثابتة وتصدير دوال `extern "C"` تستدعيها `gui/src-tauri` | أسرع بـ ~1–2 ms لكل استدعاء، لكنها تعقّد إدارة الذاكرة (`malloc/free` عبر الحدود) والـ unwinding وتُبقي البناء مربوطاً بالطرفين | خيار ثانوي |
| **C. إعادة كتابة GUI في Zig بالكامل** | استبدال React + Tauri بواجهة Zig/GPU | ضخمة جداً وتخسر كل اختبارات Playwright والتكامل المكتبي | **خارج النطاق ❌** |

> **مكسب إضافي للاستراتيجية A:** بمجرد فصل `pakmap-gui` عن `reqwest`/`rustls`/`aws-lc-sys`/`alpm`، حتى بناء `gui/src-tauri` نفسه في Rust سيصبح **أسرع وأخف بكثير**!

---

## 5. خارطة المراحل التفصيلية (الترحيل التدريجي)

```mermaid
flowchart LR
    P0["المرحلة 0: Spike وتثبيت Zig 0.17.1"] --> P1["المرحلة 1: النواة و libalpm والبحث"]
    P1 --> P2["المرحلة 2: الأمان والعمليات والإعدادات"]
    P2 --> P3["المرحلة 3: CLI الكامل والتقارير"]
    P3 --> P4["المرحلة 4: Flatpak و AppImage"]
    P4 --> P5["المرحلة 5: محرك Settings و docs"]
    P5 --> P6["المرحلة 6: واجهة TUI (libvaxis)"]
    P6 --> P7["المرحلة 7: جسر GUI و CI والإصدار"]
    P7 --> P8["المرحلة 8: التطابق الكامل والقطع النهائي"]
```

### المرحلة 0: Spike وإثبات الجدوى (يوم – يومان)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `prototype` (`/home/achraf/.agents/skills/prototype/SKILL.md`) — بناء Spike سريع يُثبت الافتراضات عملياً قبل كتابة أي شيفرة إنتاجية.
  - **المساندة:** `research` (`/home/achraf/.agents/skills/research/SKILL.md`) — الرجوع المباشر إلى ترويسات `/usr/include/alpm.h` ومكتبة Zig `0.17.1` القياسية (`std.http`, `std.Io`, `build.zig`).
- **الهدف:** إزالة أكبر 4 مخاطر تقنية قبل كتابة أي ميزة حقيقية.
1. إنشاء `zig/build.zig` و`zig/build.zig.zon` مع تثبيت `zig 0.17.1`.
2. **Spike #1 (`libalpm`):** ربط `<alpm.h>` وفتح `/var/lib/pacman` وتنفيذ `alpm_pkg_vercmp("1.10-1", "1.9-1")` وقراءة الحزم المثبتة/المستودعات.
3. **Spike #2 (`std.http.Client`):** اختبار طلب `https://aur.archlinux.org/rpc/v5/search/firefox` بمهلة اتصال 5s + `gzip` + JSON parsing + معالجة `NaN` + التحقق من **إعادة فحص كل hop في الـ redirects** وسقف البث `≤ 1 GiB` وشهادات CA على Arch.
4. **Spike #3 (التوافق المكتبي و`regex`):** اختبار توافق `libvaxis` و`zig-clap` مع **`zig 0.17.1` تحديداً**، واختبار ربط `libpcre2-8` مقابل `<regex.h>`.
   - *خطة بديلة إن لم يتوافق أحدهما:* تثبيت commit متوافق، أو كتابة محلل CLI يدوي (~250 سطر — نظيف جداً)، أو طبقة طرفية خفيفة/نسخة متوافقة من `libvaxis`.
5. **بوابة الخروج:** قياس **زمن البناء البارد والتزايدي واستهلاك الرام وحجم الثنائي** على جهازك (`7.6 GiB RAM` / `4` أنوية) ومقارنته مباشرة بأرقام Rust (مع تثبيت خط الأساس).

---

### المرحلة 1: النموذج المشترك (`model`)، `libalpm`، والبحث (`search`) (~3–5 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `domain-modeling` (`/home/achraf/.agents/skills/domain-modeling/SKILL.md`) — تثبيت مصطلحات وهياكل المجال بدقة (`Package`, `Source`, `AurBy`, `SortOrder`, `badges`, `NaN` guards) لتطابق Rust حرفياً.
  - **المساندة:** `codebase-design` (`/home/achraf/.agents/skills/codebase-design/SKILL.md`) — تصميم وحدات عميقة (`alpm/`, `search/`) بواجهات ضيقة قابلة للاختبار المعزول.
1. ترحيل `src/model.rs` (254 سطر): `Package`, `Source`, `AurBy`, `SortOrder`, `badges()`, `sort_packages()` (مع معالجة `NaN`/`±inf` و`alpm_pkg_vercmp`).
2. ترحيل `src/search/repo.rs` (495 سطر): محلل `pacman.conf` (مع `Include`), `open_alpm`, `contains_ci` (بدون تخصيص ذاكرة لحالة ASCII), fallback `pacman -Ss`.
3. ترحيل `src/search/aur.rs` (466 سطر): عميل HTTP مشترك، `HEAD` warm-up، `AUR_CONNECT_TIMEOUT_SECS = 5`، `PAKMAP_SKIP_LIVE`، تعامل `NaN`/`±inf` (`tests/aur_nan.rs`).
4. ترحيل `src/info.rs` (96)، `src/orphans.rs` (155)، `src/stats.rs` (142)، `src/updates.rs` (434)، `src/news.rs` (419)، `src/diff.rs` (334).
5. **بوابة الخروج:**
   - بناء ثنائي تجريبي ينفذ `search` و`--info` و`--updates` و`--orphans` و`--stats`.
   - تمرير `zig test` + مقارنة JSON مخرجات Zig مع Rust على 10 استعلامات حقيقية (تطابق المفاتيح والترتيب).

---

### المرحلة 2: طبقة الأمان (`safety`)، العمليات (`process`)، والإعدادات الأساسية (`config`) (~4–6 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `codebase-design` (`/home/achraf/.agents/skills/codebase-design/SKILL.md`) — حصر كل سياسات الأمان والعمليات خلف وحدات عميقة لا يمكن تجاوزها من الـ CLI أو الـ GUI.
  - **المساندة:** `code-review` (`/home/achraf/.agents/skills/code-review/SKILL.md`) — تدقيق ثنائي المحور (Standards + Spec) لكل قاعدة أمنية ومنع تسرب الذاكرة والـ zombies.
> **تحذير أمني:** لا تختصر أي قاعدة في `src/safety/*` — هذه الطبقة مشتركة بين CLI وGUI.

1. ترحيل `src/safety/` (**1,330 سطر** عبر 6 ملفات):
   - `fs.rs` (567): رفض symlinks/non-regular files، التحقق من المسارات، صلاحيات `0o700`.
   - `names.rs` (163): تحقق أسماء الحزم ومعرّفات Flatpak.
   - `net.rs` (175) و`url.rs` (225): حظر المخططات غير `http/https` وإعادة التحقق من redirects (متطابق مع `gui/src/lib/urlGateCases.json`).
   - `text.rs` (185): `sanitize_terminal()` لإزالة escape sequences الخبيثة من عناوين الأخبار/الأوصاف.
2. ترحيل `src/process.rs` (323 سطر):
   - `has_tool()` (بدون استدعاء `which` الخارجي).
   - `QUICK_TIMEOUT = 15s`, `NETWORK_TIMEOUT = 30s`, `CLONE_TIMEOUT = 300s`.
   - **منع Deadlock الأنابيب (>64 KiB):** خيوط تفريغ متزامنة (`drain_stream`) لكل من `stdout` و`stderr` بحد `PIPE_CAP_BYTES = 8 MiB` + مهلة `DRAIN_GRACE = 2s`، و`kill + wait` لمنع العمليات اليتيمة (zombies).
3. ترحيل `src/config.rs` (957 سطر) + `src/confirm.rs` (54) + `src/logging.rs` (138) + `src/timing.rs` (74) + `src/error.rs` (19).
   - الحفاظ على أولويات الدمج: `defaults < user config < project config < CLI flags`.
   - الحفاظ على الاسم القديم المهجور `[behavior].bottom_up`.
4. **بوابة الخروج:** اختبارات وحدة كاملة لجميع حالات الأمان الحرجة + محاكاة `tests/chaos_shims.rs` (أطفال عالقة تتجاوز timeout ومخرجات تتجاوز 8 MiB).

---

### المرحلة 3: أوامر التثبيت والـ CLI الكامل (~4–6 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `better-writing` (`/home/achraf/.gemini/config/skills/better-writing/SKILL.md`) — مطابقة صياغة رسائل `--help`، رسائل الرفض (`readonly`/لا TTY)، التأكيدات، ومحتوى صفحة `man` بدقة ووضوح.
  - **المساندة:** `codebase-design` (`/home/achraf/.agents/skills/codebase-design/SKILL.md`) — فصل محلل الخيارات (`cli/`) عن التنسيق (`output.zig`) ومنطق الأوامر (`main.zig`).
1. ترحيل `src/install/` (**1,305 سطر** عبر 7 ملفات):
   - `repo.rs` (85), `aur.rs` (242), `remove.rs` (96), `upgrade.rs` (54), `refresh.rs` (35) (تشغيل تفاعلي يرث stdio بدون timeout حتى يعمل Ctrl-C بشكل صحيح).
   - `clean.rs` (787 سطر): `preview_clean`, `scan_stale_clones`, `prune_stale_clones`, `launch_maintenance`, وهياكل `CleanReport` / `CleanAction`.
2. ترحيل `src/cli.rs` (280 سطر) + `src/output.rs` (555) + `src/main.rs` (995):
   - أولوية الأوامر الفرعية (`config` و`appimage`) على معامل البحث الموضعي (`pakmap firefox`).
   - دعم `BrokenPipe` كنجاح (`pakmap --generate-completions bash | head`).
   - أكواد الخروج المطابقة: `0` نجاح · `1` فشل · `2` رفض في وضع `readonly` أو غياب TTY بدون `PAKMAP_NOCONFIRM=1`.
   - تنفيذ مولدات `--generate-completions` (`bash`, `zsh`, `fish`, `powershell`, `elvish`) و`--generate-man`.
   - التوازي في `run_search` / `run_updates` / `run_stats` عبر 3 خيوط `std.Thread` + `AUR` warm-up.
3. **بوابة الخروج:** تمرير مكافئات اختبارات `tests/info.rs`, `tests/generators.rs`, `tests/integration_search.rs`, ومقارنة JSON/exit-code شاملة بين Rust وZig.

---

### المرحلة 4: المصادر والتكاملات الثقيلة (`flatpak` + `appimage`) (~5–7 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `code-review` (`/home/achraf/.agents/skills/code-review/SKILL.md`) — تدقيق أمني ومعماري دقيق لمحلل ELF، استخراج `unsquashfs`، التحقق من redirects، وقفل `flock`.
  - **المساندة:** `research` (`/home/achraf/.agents/skills/research/SKILL.md`) — مراجعة مواصفات AppImage Type-2 وfreedesktop desktop/AppStream وتفاصيل `std.elf` في Zig `0.17.1`.
1. ترحيل `src/sources/` (**1,529 سطر** — `flatpak.rs` 1,510 + `mod.rs` 19):
   - `list_installed_cached`, `search_flatpak_with_config` (بما في ذلك قراءة `appstream.xml` المحلية + السقوط الآمن), `check_flatpak_updates_cached`, التثبيت/الإزالة/التحديث/التنظيف، مع `invalidate_*_memo()`.
2. ترحيل `src/appimage/` (**2,104 سطر** عبر 9 ملفات):
   - `elf.rs` (277): التحقق الدقيق من Type 2 ELF64 LE، البايتات `41 49 02` عند offset 8، حساب `max(e_shoff + e_shnum * e_shentsize, last_section.sh_offset + sh_size)`، والتحقق من `hsqs` superblock بدون تشغيل الملف! *(ممتاز في Zig مع `std.elf` وفحوص overflow الصريحة).*
   - `download.rs` (275): تنزيل HTTPS محدد الحجم (`≤ 1 GiB`)، إعادة التحقق من كل hop في redirects (رفض العناوين الخاصة/loopback)، والتحقق من SHA-256 أثناء الكتابة.
   - `scratch.rs`, `extract.rs` (`unsquashfs -lls`/`-cat` بحد 64 KiB/4 MiB), `desktop.rs`, `store.rs` (617، مع `flock`), `service.rs`, `command.rs`.
3. **بوابة الخروج:** تمرير مكافئ `tests/appimage_cli.rs` و`tests/desktop_metadata.rs` (مع `desktop-file-validate` و`appstreamcli`).

---

### المرحلة 5: نظام الإعدادات الموحد (`src/settings/*` — 5,220 سطر) (~5–8 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `domain-modeling` (`/home/achraf/.agents/skills/domain-modeling/SKILL.md`) — نمذجة كتالوج الـ 79 مفتاحاً + 5 متغيرات بيئة وقواعد الأولويات والـ origin بدقة `comptime`.
  - **المساندة:** `code-review` (`/home/achraf/.agents/skills/code-review/SKILL.md`) — تدقيق الحالات الحدية في `write.zig` (تعديل TOML الذري مع حفظ التعليقات وبوابة fingerprint) وتطابق `docs/settings.md`.
> هذا ثاني أكبر وأدق جزء بعد الـ TUI.

1. ترحيل `catalog.rs` (1,366): جدول `comptime` واحد لكل المفاتيح (79 مفتاحاً)، الأنواع (`Bool/U16/U32/U64/Usize/Enum/Style/Text/OptText/PairU16`)، `Group`، `Danger`، `Surfaces`، وصفوف `ENV_ROWS`.
   - **ميزة Zig القوية هنا:** `comptime` يسمح بالتحقق من تطابق الكتالوج مع حقول `Config` **وقت الترجمة**!
2. ترحيل `origin.rs` (65), `scanner.rs` (409), `validate.rs` (306), `mod.rs` (878).
3. ترحيل `write.rs` (1,553): **تعديل الأسطر الذري مع الحفاظ على التعليقات والتنسيق** — نقل المنطق والحالات الحدية كما هي تماماً (استخدم نفس ملفات الاختبار).
4. ترحيل `command.rs` (643): أوامر `pakmap config list/get/set/unset/validate/path/docs` + مولّد `docs/settings.md` ببوابة عدم الانحراف (`PAKMAP_REGEN_DOCS=1`).
5. **بوابة الخروج:** تمرير مكافئ `tests/config_cli.rs` (581 سطر) + مطابقة **بايت-ببايت (byte-for-byte)** لملف `docs/settings.md` المُولَّد مع نسخة Rust!

---

### المرحلة 6: واجهة التيرمينال التفاعلية (`src/tui/*` — **12,538 سطر**) (~2–4 أسابيع)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:**
    - `better-layout` (`/home/achraf/.gemini/config/skills/better-layout/SKILL.md`) — هندسة الشبكة المستجيبة (`60x14` حتى `200x50`، كثافة الصفوف `compact`/`comfortable`/`wide`، النوافذ المنبثقة بحجم المحتوى، وتكيّف نافذة الإعدادات).
    - `better-accessibility` (`/home/achraf/.gemini/config/skills/better-accessibility/SKILL.md`) — قابلية التشغيل الكامل بلوحة المفاتيح، حلقة التركيز بدون الاعتماد على اللون وحده، ووضع `NO_COLOR`/ASCII.
    - `better-colors` (`/home/achraf/.gemini/config/skills/better-colors/SKILL.md`) — فحص نسب تباين WCAG للوحة الألوان الافتراضية و`theme.preset = "high-contrast"` ودعم `#RRGGBB` و256 لوناً.
  - **المساندة:** `codebase-design` (`/home/achraf/.agents/skills/codebase-design/SKILL.md`) — تفكيك `app.rs` (4,807 سطر) إلى وحدات عميقة معزولة وقابلة للاختبار الصوري (Headless).
> **المرحلة الأطول** — يُنصح بتقسيمها إلى 3 شرائح عمودية حتى لا تتحول إلى عمل مفتوح بلا نهاية:

- **الشريحة 6أ — النواة والتصميم (أسبوع):**
  - `tui/style.rs` (682) + `tui/osc52.rs` (47) + `tui/lens.rs` (289) + `tui/ui/layout.rs` (530) + `tui/ui/chrome.rs` (375) + `tui/ui/body.rs` (544).
  - بناء طبقة تصيير قابلة للاختبار بدون TTY (Render to text grid + FNV-1a cell hash) لمقارنتها بملفات `tests/snapshots/tui/*.txt`.
- **الشريحة 6ب — الحلقة الحية والاختصارات (1–2 أسبوع):**
  - `tui/app.rs` (4,807) — **فرصة ممتازة لإعادة التقسيم النظيف** إلى وحدات أصغر (state / workers / render-dispatch / generation-guard).
  - `tui/keys.rs` (2,559) + `tui/ops.rs` (343) + `tui/mod.rs` (139): تعليق الـ TUI (`suspend_and_run`)، تحرير الفأرة وaltscreen وraw mode دائماً عند الخروج أو الخطأ، وتفريغ الأحداث المعلقة قبل إعادة التشغيل.
- **الشريحة 6ج — النوافذ المنبثقة وإعدادات TUI (أسبوع):**
  - `tui/ui/overlays.rs` (705) + `tui/ui/settings_overlay.rs` (497) + `tui/settings.rs` (929).
- **بوابة الخروج:** مطابقة **جميع الـ 12 snapshot ذهبي** في `tests/snapshots/tui/` (أو فروق بصرية موثقة ومتعمدة فقط) + تجربة يدوية فعلية لـ suspend/resume مع `sudo pacman` والفأرة و`NO_COLOR`.

---

### المرحلة 7: ربط الواجهة الرسومية (`gui/src-tauri`) + CI + التعبئة (~4–6 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `better-interface` (`/home/achraf/.gemini/config/skills/better-interface/SKILL.md`) — التحقق الشامل من تجربة الواجهة الرسومية وإمكانية الوصول والتخطيط والأداء بعد استبدال المحرك الخلفي بـ `pakmap --rpc`.
  - **المساندة:** `wizard` (`/home/achraf/.agents/skills/wizard/SKILL.md`) — تحديث مسارات النشر التفاعلية (`scripts/aur-publish-wizard.sh`) وخطوط CI والإصدار والتعبئة.
1. إضافة وضع **`pakmap --rpc`** (NDJSON على stdin/stdout، مع حسم دورة حياة العملية: خادم فرعي طويل العمر قابل لإعادة التشغيل عند التعطل + إلغاء نظيف لكل `op_id`) يغطي كامل جدول IPC في `docs/gui-architecture.md`:
   - `search` (بث مرحلي: `repo → aur → flatpak` مع `generation` و`cancel`)
   - `run_op` (مع `op_id` وإلغاء وبث أسطر الإخراج)
   - `get_updates`, `get_news`, `get_stats`, `package_info`, `get_pkgbuild`
   - `appimage_list/integrate/install/remove`
   - `settings` (list/get/set/unset/validate/docs)
2. تحديث `gui/src-tauri/src/{lib,ops,settings,appimage,pkgbuild}.rs` لاستدعاء ثنائي `pakmap` (Zig) بدلاً من `use pakmap::...`، مع إزالة اعتمادية `pakmap` من `gui/src-tauri/Cargo.toml` وتحديث بوابة `gui/src-tauri/tests/command_context.rs`.
   - **تأكد من عدم كسر:** `boot smoke` (exit `0`/`3`/`4` وميزانية `PAKMAP_GUI_FPBUDGET_MS=3000`)، حد الحجم `≤ 10.5 MB` (ومراجعة تعبئة الثنائيين في حزمة GUI/AUR)، سقوط `tray` الآمن، وبصمة CSP في `tauri.conf.json`.
3. تحديث البنية التحتية:
   - `Makefile`: أهداف `zig-build`, `zig-release`, `zig-test`, `zig-fmt`, `install-assets`
   - `scripts/version-sync.sh` و`pakmap-landing/scripts/sync-version.mjs`: مزامنة `zig/src/version.zig` و`zig/build.zig.zon`
   - `.github/workflows/ci.yml`: إضافة job `zig` داخل `archlinux:latest` (`zig fmt --check`, `zig build`, `zig build test`, `PAKMAP_SKIP_LIVE=1`)
   - `.github/workflows/release.yml`, `install.sh` (`SHASUMS256.txt`), و`packaging/aur/`
4. **بوابة الخروج:** تشغيل بطارية التحقق الكاملة (`zig` + `gui` vitest + Playwright E2E + `xvfb` smoke test + `install_script` test).

---

### المرحلة 8: التطابق الكامل والقطع النهائي (~2–4 أيام)
- **المهارات المعتمدة للمرحلة:**
  - **الأساسية:** `code-review` (`/home/achraf/.agents/skills/code-review/SKILL.md`) — مراجعة نهائية شاملة على محوري Standards + Spec ومقارنة نتائج التطابق قبل القطع.
  - **المساندة:** `writing-for-agents` (`/home/achraf/.agents/skills/writing-for-agents/SKILL.md`) + `retro` (`/home/achraf/.agents/skills/retro/SKILL.md`) — إعادة كتابة `AGENTS.md` وتحديث التوثيق للوكلاء المستقبليين، وتوثيق الدروس المستفادة.
1. تشغيل **سكربت التطابق (Parity Harness)** لمدة أسبوع استخدام يومي حقيقي على جهازك مقارنةً بنسخة Rust.
2. فحص الأداء: زمن البدء البارد، استهلاك الذاكرة وقت التشغيل، **زمن البناء البارد والتزايدي، واستهلاك الرام أثناء البناء**.
3. عند نجاح كل البوابات:
   - نقل ملفات `zig/*` إلى جذر المستودع (إن أردت استبدال Rust كلياً).
   - أرشفة نسخة Rust في `git tag rust-final-v0.13.x` للرجوع إليها دائماً.
   - تحديث `README.md`, `AGENTS.md`, `docs/gui-architecture.md`, و`docs/context.md`.

---

## 6. التقدير الزمني الواقعي (للمطور الواحد)

| المسار | المدة التقديرية |
| :--- | :--- |
| **المرحلة 0 (Spike + قياس سرعة البناء)** | **1–2 يوم** |
| **المراحل 1–3 (نواة + أمان + CLI كامل جاهز للاستخدام)** | **2–3 أسابيع** |
| **المراحل 4–5 (Flatpak + AppImage + Settings الكامل)** | **1.5–2.5 أسبوع** |
| **المرحلة 6 (TUI كاملة مطابقة للـ snapshots)** | **2–4 أسابيع** |
| **المراحل 7–8 (ربط GUI + CI + قطع نهائي)** | **1–2 أسبوع** |
| **الإجمالي الكلي للترحيل الكامل 1:1** | **~7 إلى 12 أسبوع عمل متواصل** |

> [!TIP]
> **أذكى نقطة قرار مبكرة:** لا تتجاوز **المرحلة 0 + نموذج المرحلة 1** قبل قياس **الفرق الفعلي** في سرعة الـ compile واستهلاك الرام على جهازك. إذا كان الفرق أقل مما توقعت بسبب استدعاء LLVM/linking، ستعرف ذلك في **يومين** بدلاً من **شهرين**!

---

## 7. أبرز المخاطر وكيف نحمي المشروع منها

| الخطر | الأثر | خطة التخفيف |
| :--- | :---: | :--- |
| تغييرات API في Zig قبل 1.0 | متوسط–عالٍ | تثبيت `0.17.1` في `build.zig.zon` وعدم الترقية في منتصف الترحيل |
| عدم توافق `libvaxis` أو `zig-clap` مع `zig 0.17.1` | عالٍ | يُفحص في **المرحلة 0**؛ CLI له بديل يدوي سهل (~250 سطر) |
| تسرب ذاكرة أو use-after-free (غياب borrow checker) | عالٍ | استخدام `std.heap.DebugAllocator` / `ArenaAllocator` في **جميع** اختبارات `zig test` (فحص leak تلقائي!) |
| اختلاف دقيق في `write.rs` (TOML) أو `safety/*` | عالٍ | ترحيل الاختبارات الأصلية + مقارنة بايت-ببايت على ملفات fixture |
| كسر عقد `pakmap-gui` أو اختبارات Playwright | متوسط | إبقاء `gui/src/` كما هو، وبوابة Playwright + `xvfb` smoke إلزامية |
| فقدان `clap_complete` / `clap_mangen` | منخفض | مولّد قوالب ثابت من جدول الأوامر الموحد في `cli/` |
| تباين سلوك `std.http.Client` عن `reqwest` (`gzip`/redirects/TLS) | متوسط | اختبارات محلية ضد خادم mock + التحقق من `tests/aur_nan.rs` |
| بطء/نقص اختبار `tui` مقارنة بـ `ratatui` | متوسط | اختبار Grid بدون TTY ومقارنة مباشرة بملفات `tests/snapshots/tui/*.txt` |

---

## 8. أول خطوة عملية مقترحة الآن
إذا أردت البدء، الخطوة الصحيحة التالية هي **تنفيذ المرحلة 0 فقط (Spike داخل `pakmap/zig/`)**:
1. فحص توافق `libvaxis` و`zig-clap` مع `zig 0.17.1` المثبت عندك.
2. بناء برنامج Zig صغير يربط `libalpm.so` ويبحث في مستودعات النظام + AUR RPC v5.
3. قياس **زمن البناء البارد / التزايدي / الرام / حجم الثنائي** مقارنةً بـ Rust.

لا يُلمَس أي ملف من ملفات Rust أو GUI الحالية خلال المرحلة 0.
