# خطة إصلاح pakmap TUI الكاملة (5 مراحل)

> **النطاق:** معالجة جميع العيوب المكتشفة في واجهة الطرفية الأصلية المكتوبة بلغة Zig (`zig/src/tui/*`) بعد إطلاق `v2.0.1`.  
> **الحالة:** خطة موثّقة وجاهزة للتنفيذ — لم يبدأ تعديل ملفات `zig/src/tui/*` بعد.  
> **ملفات مرجعية:** [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig) · [term.zig](file:///home/achraf/projects/pakmap/zig/src/tui/term.zig) · [ops.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ops.zig) · [settings.zig](file:///home/achraf/projects/pakmap/zig/src/tui/settings.zig) · [keys.zig](file:///home/achraf/projects/pakmap/zig/src/tui/keys.zig) · [lens.zig](file:///home/achraf/projects/pakmap/zig/src/tui/lens.zig) · [buffer.zig](file:///home/achraf/projects/pakmap/zig/src/tui/buffer.zig) · [body.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/body.zig) · [chrome.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/chrome.zig) · [layout.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/layout.zig) · [overlays.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/overlays.zig) · [settings_overlay.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/settings_overlay.zig)

---

## خريطة المراحل والمهارات المخصّصة

```mermaid
flowchart LR
    P1["المرحلة 1\nسلامة الذاكرة والتزامن\n(code-review)"]
    P2["المرحلة 2\nمحرك الطرفية والإدخال والأداء\n(improve-codebase-architecture)"]
    P3["المرحلة 3\nصحة الحالة والعمليات\n(state-machine)"]
    P4["المرحلة 4\nالتخطيط والتمرير والترميز\n(better-layout)"]
    P5["المرحلة 5\nاختبار الإجهاد والتأكد النهائي\n(break)"]
    P1 --> P2 --> P3 --> P4 --> P5
```

| المرحلة | المحور | المهارة المخصّصة | مسار المهارة |
| --- | --- | --- | --- |
| **1** | سلامة الذاكرة، التزامن، OOM، وتعقيم المدخلات | `code-review` | [SKILL.md](file:///home/achraf/.agents/skills/code-review/SKILL.md) |
| **2** | محرك الطرفية، فك تشفير الإدخال، التوازي، والتخزين المؤقت | `improve-codebase-architecture` | [SKILL.md](file:///home/achraf/.agents/skills/improve-codebase-architecture/SKILL.md) |
| **3** | آلة الحالة، العمليات التفاعلية، الإعدادات، والاختصارات | `state-machine` | [SKILL.md](file:///home/achraf/.gemini/config/skills/state-machine/SKILL.md) |
| **4** | التخطيط، التمرير، النقر بالفأرة، المؤشر، وعرض Unicode/RTL | `better-layout` | [SKILL.md](file:///home/achraf/.gemini/config/skills/better-layout/SKILL.md) |
| **5** | اختبار الإجهاد العدواني، اللقطات الذهبية، والتحقق الشامل | `break` | [SKILL.md](file:///home/achraf/.gemini/config/skills/break/SKILL.md) |

---

## سجل العيوب الكامل (الموثّق من قراءة الكود مباشرة)

| # | الخطورة | الملف والسطر | العيب | المرحلة |
| --- | --- | --- | --- | --- |
| B01 | **حرج** | `app.zig:387, 969` | **Use-After-Free:** خيوط البحث تنطلق عبر `.detach()` وتحمل مؤشراً خاماً `*SearchInbox`؛ عند `App.deinit()` يُحرَّر `inbox` فوراً بينما قد يقرأ الخيط `active_id` أو يستدعي `push()`. | 1 |
| B02 | **حرج** | `settings.zig:438` | **تحطم عند تحرير الذاكرة:** `r.origin = .{ .user_file = allocator.dupe(u8, up) catch "" }` تخزّن نصاً ثابتاً `""` ثم يحاول `origin.deinit()` استدعاء `allocator.free()` عليه عند فشل التخصيص. | 1 |
| B03 | **حرج** | `ops.zig:29, 42-48` | **تحطم عند OOM:** `resetQueriesAndRefresh` و`fmtElapsed` يعيّنان نصاً ثابتاً `""` لحقول مملوكة تُحرَّر لاحقاً بـ `a.free()`. | 1 |
| B04 | **عالي** | `app.zig:451-460, 1010` | **تسريب جزئي + فجوة CWE-150:** `logOp` قد يسرّب `elapsed`/`action` عند فشل تخصيص `target`؛ و`applyResults` يعقّم `name`/`version`/`description` دون `url`/`maintainer`/`depends`/`optdepends`/`required_by`. | 1 |
| B05 | **عالي** | `settings.zig:72-81, 424-428` | **إخفاء أخطاء الإعدادات:** `cloneConfig` يتجاهل أخطاء `fieldSet`؛ و`commitAll` عند فشل `dupe(u8, val)` يترك `r.stored` على القيمة القديمة بصمت دون إرجاع خطأ. | 1 |
| B06 | **عالي** | `mod.zig:32-47` | **ترتيب التدمير عند الخروج:** `state.deinit()` يعمل قبل `terminal.deinit()`؛ أي فشل أو طباعة أثناء التحرير تحدث داخل alt-screen وفي raw mode. | 1 |
| B07 | **عالي** | `term.zig:252-266` | **فقدان المفاتيح والمزج:** `pollEvent` يقرأ 64 بايت مرة واحدة ويستدعي `decodeInput` متجاهلاً بقية البايتات في `buf`؛ الكتابة السريعة، اللصق، أو سحب الفأرة تُسقط الأحداث اللاحقة. | 2 |
| B08 | **عالي** | `term.zig:313-400` | **نقص فك تشفير الإدخال:** لا يعالج تسلسلات UTF-8 المقسّمة عبر استدعاءات `read()`، ولا `Alt+<UTF-8>`، ولا الأسهم المعدّلة (`CSI 1;5A`)، ولا `F1–F12` عدا `F5` (`SS3` / `CSI`)، ولا `Ctrl+/` أو `Ctrl+Space`. | 2 |
| B09 | **متوسط** | `term.zig:197-249` | **ومضة الشاشة ومشكلات العرض:** لا يرسل `present()` تسلسل المزامنة `\x1b[?2026h` / `\x1b[?2026l` رغم التعليق، ولا يعالج تضارب `skip` عند استبدال حرف عريض بحرف عادي، و`querySize()` لا يرجع إلى `STDIN_FILENO` عند توجيه `stdout`. | 2 |
| B10 | **متوسط** | `term.zig:117-120, app.zig:1530` | **تأخير تغيير الحجم والمؤشّر الدوار:** لا يوجد علم `SIGWINCH` فوري يوقظ `poll()`، ومعدل `poll_ms` الافتراضي (200ms) يبطئ إطار المؤشر الدوار أثناء التحميل. | 2 |
| B11 | **عالي** | `app.zig:784-863` | **بحث تسلسلي بلا توازي:** `workerMain` يشغّل `repo` ثم `aur` ثم `flatpak` بالتسلسل في خيط واحد؛ أي بطء أو timeout في AUR يعطّل Flatpak كلياً. | 2 |
| B12 | **متوسط** | `app.zig` (عام) | **غياب التخزين المؤقت للنتائج:** لا يوجد `search_cache` (32 خانة FIFO مثل نسخة Rust)، لذا كل تبديل تبويب أو إعادة استعلام يضرب `libalpm` + AUR HTTPS + Flatpak من جديد. | 2 |
| B13 | **حرج** | `keys.zig:302-304` | **تعطيل الحرفين `j` و`k` في لوحة الأوامر:** ربط `pc('j')`/`pc('k')` قبل `.char_no_mods` في `popup_palette` يمنع المستخدم من كتابة `j` أو `k` داخل مربع بحث `Ctrl+P` (مثل `package` أو `yank` أو `key`). | 3 |
| B14 | **عالي** | `keys.zig:147` | **تسرب المعدّلات في `Press.key`:** مطابقة `.char` لا تتحقق من `!ev.modifiers.ctrl and !ev.modifiers.alt`، ما يسمح بتفعيل اختصارات مفردة خطأً مع `Ctrl`/`Alt` (مثل `Ctrl+Q` يطابق `q`). | 3 |
| B15 | **عالي** | `app.zig:804-806, 853-855` | **إعدادات Flatpak ومتغيرات البيئة مُتجاهَلة:** يمرّر `workerMain` كائن `dummy_cfg = Config.initDefault` و`environ_map = null` بدلاً من إعدادات المستخدم الفعلية (`flatpak_remote`/`flatpak_enabled`/`XDG_DATA_HOME`/`PATH`). | 3 |
| B16 | **عالي** | `app.zig:1335-1345` | **تجميد الواجهة عند `upgrade_all`:** استدعاء `news_mod.fetchArchNews` يتم تزامنياً داخل خيط الواجهة، ما قد يجمّد TUI حتى 15–30 ثانية. | 3 |
| B17 | **عالي** | `app.zig:1005-1042` | **فرز/حد التحديثات + إسقاط أخطاء المراحل:** لا تُفرز التحديثات حسب `(repo, name)` ولا تُقصَّر إلى `limit` عند `.done`؛ كما تُبتلع `leg.err` دون إظهارها في سطر الحالة ولا يظهر العدد المؤقت أثناء وصول المراحل. | 3 |
| B18 | **عالي** | `ops.zig:127,162,193,220,224,265,302` | **ابتلاع أخطاء العمليات + محرر بلا معاملات:** `resumeFromShell() catch {}` و`updateAllFlatpak(...) catch {}` تُبتلع بصمت؛ `editSettingsFile` لا يجزّئ معاملات `VISUAL`/`EDITOR` (مثل `code --wait`)؛ الرسائل تطبع `@errorName(err)` الخام، و`doInstall` يقول دائماً `"Running pacman"` حتى لـ AUR/Flatpak، و`doClean` يغفل عدد مجلدات AUR وflatpak unused. | 3 |
| B19 | **متوسط** | `app.zig:1048-1072, 1360` | **تحديث الإعدادات وحالة orphans:** `saveSettings()` يتجاهل `s.warnings` ولا يحدّث `self.config.theme` ولا يتحقق من `styles_mono`/`no_color_cli`؛ و`toggle_orphans` لا يعيد ضبط `selected_remembered`/`list_state`. | 3 |
| B20 | **متوسط** | `overlays.zig:343,347,361,382-383,427-430` | **تجاهل `PAKMAP_NOCONFIRM` و`-kN` الثابت:** نوافذ التأكيد تمرّر `null` لـ `environ_map` فتتجاهل `PAKMAP_NOCONFIRM=1`، ونافذة التنظيف تطبع `-kN` حرفياً بدلاً من `app.config.behavior.clean_keep`. | 3 |
| B21 | **متوسط** | `overlays.zig:249` | **حدود حمراء للنجاح في وضع ASCII:** التحقق `std.mem.startsWith(u8, msg, "✓")` يفشل مع رمز النجاح ASCII `+` في وضع `NO_COLOR`/ASCII. | 3 |
| B22 | **متوسط** | `lens.zig:33, 68-80` · `keys.zig:739` | **مقارنة إصدارات وفلترة محدودتان:** `version_desc` يسقط إلى ترتيب معجمي خام إذا تجاوز طول الإصدار 128 بايت؛ و`containsCi` مقتصر على ASCII فقط (يحتاج دعماً أفضل لمقارنة Unicode). | 3 |
| B23 | **عالي** | `ui/body.zig:254` · `app.zig:1110-1135` | **النقر بالفأرة معطوب عند التمرير وفي الكثافات العالية:** `var state = app.list_state;` ينسخ `list_state` بالقيمة فيبقى `app.list_state.offset` صفراً دائماً! كما يحسب `handleMouse` سطراً طرفياً واحداً لكل عنصر، ما يخطئ في `comfortable`/`wide` (سطران) ومع `column_header`. | 4 |
| B24 | **عالي** | `ui/body.zig:40` · `ui/chrome.zig:162-163` | **إزاحة مؤشر الكتابة 3 أعمدة:** عند تجاوز طول النص `width` تضيف `tail()` بادئة `"..."` (عرض 3)، بينما يُحسَب `hidden = input_w -| disp_w` دون إضافة `3`، فيظهر المؤشر مزاحاً 3 أعمدة نحو اليمين. | 4 |
| B25 | **عالي** | `ui/overlays.zig:461` · `app.zig:1204` | **لوحة الأوامر والتفريغ UTF-8:** `palette_backspace` يستدعي `query.pop()` (بايت واحد!) فيفسد النصوص العربية/CJK/الإيموجي؛ و`drawCommandPalette` يمرّر `offset` يمرّر سطر `> query` خارج الشاشة ويحسب السطر كعنصر واحد لا أسطر ملتفة. | 4 |
| B26 | **متوسط** | `ui/layout.zig:44, 163, 191-214` | **ثلاثة عيوب في التخطيط:** `regions()` يتجاهل `results_min`؛ `resolveRowDensity()` يتجاهل قيمة `"wide"` ويسقط إلى `"auto"`؛ و`tail()` يعيد النص كاملاً غير مقصوص إذا كان `w <= 3`. | 4 |
| B27 | **متوسط** | `ui/settings_overlay.zig:270-275` | **المؤشر في محرر الإعدادات:** لا يقصّ بداية النص أفقياً عند التجاوز (`buf_w > avail`)، فينزاح المؤشر يساراً بينما يبقى النص مبدوءاً من العمود 0 ومقصوصاً من اليمين. | 4 |
| B28 | **متوسط** | `buffer.zig:124` · `ui/chrome.zig:30` · `style.zig:394` · `keys.zig:511-512` | **عرض علامات التشكيل العربية وبيئة ASCII والتباين:** `codepointWidth()` يفتقر لمجالات التشكيل العربية (`U+0610–061A`, `U+064B–065F`, `U+0670`, `U+06D6–06ED`)؛ `useAscii` يقرأ `std.c.getenv` مباشرة بدلاً من `environ_map`؛ `referenceRgb` يضع `.indexed` على `{0,0,0}`؛ و`footer_tokens` يدمج عدة اختصارات معاً فتُسقط دفعة واحدة عند ضيق الشاشة. | 4 |

*(ملاحظة إضافية للمرحلة 5: `keys.zig:409,444` تحتوي `"Tab:remover"` — تُحفظ ما لم تُعدَّل اللقطات الذهبية `tests/snapshots/tui/*.txt` معاً عن قصد. كذلك `input.zig` يفتقر لاختصارات تحرير مثل `Ctrl+Left/Right`، `Ctrl+D`، `Alt+Backspace`. و`osc52.zig` يحتاج تعاملاً أنظف مع `EAGAIN` وحد الطول.)*

---

## تفاصيل المراحل الخمس

### المرحلة 1: سلامة الذاكرة، التزامن، OOM، وتعقيم المدخلات
- **المهارة المخصّصة:** `code-review` ([SKILL.md](file:///home/achraf/.agents/skills/code-review/SKILL.md))
- **الهدف:** إغلاق جميع أعطال الذاكرة والسباقات قبل أي إعادة هيكلة أو تحسين سلوكي.
- **المهام:**
  1. **إلغاء UAF في `SearchInbox` (`B01`):** استبدال `.detach()` بآلية ملكية آمنة بعمر مضمون (`refcount` ذرّي على `SearchInbox` + تحرير مشترك عند آخر مرجع بين `App` والعامل، أو `join` محدود)، مع إبقاء `active_id` لإلغاء النتائج المتقادمة فوراً.
  2. **إزالة النصوص الثابتة المُحرَّرة (`B02`, `B03`):**
     - `settings.zig:438`: منع إسناد `""` ثابت لـ `r.origin.user_file`؛ إرجاع خطأ OOM صريح أو الاحتفاظ بـ `origin` السابق دون تحرير نص ثابت.
     - `ops.zig:29, 42-48`: إرجاع `![]u8` أو تصفير آمن بدلاً من `catch ""` على حقول مملوكة.
  3. **إصلاح التسريب الجزئي والتعقيم (`B04`):** استخدام `errdefer` في `logOp()`، وتطبيق دالة تعقيم CWE-150 على `url`, `maintainer`, `depends`, `optdepends`, `required_by` أيضاً في `applyResults()`.
  4. **ضمان شفافية أخطاء الإعدادات (`B05`):** عدم تجاهل أخطاء `fieldSet` داخل `cloneConfig()`، وعدم إبقاء `r.stored` قديماً بصمت عند فشل `dupe` في `commitAll()`.
  5. **عكس ترتيب التدمير (`B06`):** في `mod.zig`، التأكد من استعادة الطرفية أو عزل تحرير `App` عن أي كتابة ANSI بعد `terminal.deinit()` مع الحفاظ على `errdefer` نظيف.
- **بوابة الخروج:**
  - `cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all` (صفر تسريبات ذاكرة من `std.testing.allocator`).
  - اختبار وحدة جديد يطلق عدة عمليات بحث سريعة متتابعة ويستدعي `App.deinit()` مباشرةً أثناء عمل الخيط دون UAF/تسريب.

---

### المرحلة 2: محرك الطرفية، فك تشفير الإدخال، التوازي، والتخزين المؤقت
- **المهارة المخصّصة:** `improve-codebase-architecture` ([SKILL.md](file:///home/achraf/.agents/skills/improve-codebase-architecture/SKILL.md))
- **الهدف:** بناء طبقة إدخال وعرض غير قابلة لفقدان الأحداث أو الوميض، واستعادة الأداء التوازي والذاكرة المؤقتة مثل نسخة Rust.
- **المهام:**
  1. **مخزن بايتات مستمر في `Terminal` (`B07`, `B08`):** تحويل `pollEvent` لقراءة دفعية في مخزن حلقي/متبقي (`pending: [256]u8` + `pending_len`) وإرجاع حدث واحد لكل استدعاء دون إضاعة البقية. دعم:
     - تجميع UTF-8 المقسّم بين استدعاءات `read()`.
     - الأسهم المعدّلة (`CSI 1;5A/B/C/D`, `CSI 1;3A/B/C/D`)، `F1–F12` (`SS3 P/Q/R/S` و`CSI ...~`)، `Alt+<UTF-8>`، `Ctrl+/`، `Ctrl+Space`.
     - معالجة `Ctrl+Left/Right`، `Ctrl+D`، `Alt+Backspace` في `input.zig`.
  2. **عرض متزامن واستقرار الحجم (`B09`, `B10`):**
     - إحاطة `Terminal.present()` بـ `\x1b[?2026h` و`\x1b[?2026l` (synchronized output).
     - معالجة تغيّر `skip` في diff الخلايا عند الكتابة فوق حرف عريض.
     - جعل `querySize()` يعود لـ `STDIN_FILENO` إن فشل `STDOUT_FILENO`.
     - تثبيت معالج `SIGWINCH` مع `atomic` flag يقطع/يعيد الرسم فوراً، وخفض `poll_ms` إلى `min(poll_ms, 150)` أثناء `is_loading`.
  3. **توازي مراحل البحث (`B11`):** تشغيل `repo` و`aur` و`flatpak` في خيوط متوازية (أو pool صغير مرتبط بـ `SearchInbox` الآمن من المرحلة 1) لتفادي حجب `flatpak` خلف بطء `aur`.
  4. **تخزين مؤقت للنتائج (`B12`):** إضافة `SearchCache` (32 مدخل FIFO مع `clear`) يُفحص عند تبديل التبويبات وتكرار الاستعلام.
  5. **صلابة `osc52.zig`:** احترام حدود الطول وعدم التعليق على `EAGAIN`.
- **بوابة الخروج:**
  - اختبارات وحدة لمخزن `Terminal` (تدفق متلاصق من مفاتيح + mouse + UTF-8 مقسّم على بايتين + `F1–F12` + `Ctrl+Left`).
  - اختبار قياس زمني يثبت وصول `repo` و`flatpak` دون انتظار `aur`.
  - `cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all`.

---

### المرحلة 3: آلة الحالة، العمليات التفاعلية، الإعدادات، والاختصارات
- **المهارة المخصّصة:** `state-machine` ([SKILL.md](file:///home/achraf/.gemini/config/skills/state-machine/SKILL.md))
- **الهدف:** جعل جميع انتقالات الحالة، الأوامر، والإعدادات متّسقة، غير محجوبة، وذات رسائل خطأ واضحة.
- **المهام:**
  1. **إصلاح جدول المفاتيح (`B13`, `B14`):**
     - في `keys.zig:302-304` (`popup_palette`): تقديم `.char_no_mods` أو حصر التنقل بـ `Up`/`Down` و`Ctrl+J`/`Ctrl+K` حتى يكتب المستخدم `j` و`k` بحرية داخل مربع البحث!
     - في `keys.zig:147`: اشتراط `!ev.modifiers.ctrl and !ev.modifiers.alt` في `Press.key` عند مطابقة `.char`.
  2. **تمرير الإعدادات والبيئة الفعلية (`B15`):** حذف `dummy_cfg` في `app.zig:804, 853` وتمرير نسخة آمنة من إعدادات المستخدم و`environ_map` إلى عمال البحث والتحديثات.
  3. **جلب أخبار Arch بشكل غير متزامن (`B16`):** نقل `news_mod.fetchArchNews` عند `upgrade_all` إلى خيط عامل يعيد النتيجة عبر القناة دون تجميد TUI، مع إظهار حالة `"Checking Arch news…"` حتى تصل أو تتجاوز المهلة.
  4. **فرز/حد التحديثات وتقارير المراحل (`B17`):** عند `.done` في وضع `updates` فرز النتائج حسب `(repo, name)` وقصرها على `self.limit`؛ وتجميع `leg.err` في نص الحالة النهائي، وإظهار عدد النتائج المؤقت أثناء تدفّق المراحل في البحث.
  5. **صلابة العمليات ووضوح الرسائل (`B18`):**
     - عدم ابتلاع `resumeFromShell()` أو `updateAllFlatpak()`؛ إرجاع تحذير/خطأ صريح واستعادة الشاشة بأمان.
     - تحويل `@errorName(err)` الخام إلى رسائل مفهومة للمستخدم مع تلميح إصلاح.
     - تخصيص رسالة `doInstall` حسب المصدر (`pacman` / `AUR` / `flatpak`)، وتضمين عدد مجلدات `AUR clone dirs` و`flatpak unused` في ملخص `doClean`.
     - تحليل معاملات `VISUAL`/`EDITOR` في `editSettingsFile` (مثل `code --wait`).
  6. **إكمال مزامنة الإعدادات والنوافذ (`B19`, `B20`, `B21`, `B22`):**
     - في `saveSettings()`: إظهار `s.warnings`، وتحديث `self.config.theme`، والتحقق من `no_color_cli` و`styles_mono`.
     - إعادة ضبط `selected_remembered` و`list_state` في `toggle_orphans`.
     - تمرير `app.environ_map` الحقيقية إلى دوال `*Noconfirm()` في `overlays.zig`، واستبدال `-kN` بالقيمة الفعلية `app.config.behavior.clean_keep`.
     - قبول علامة النجاح ASCII `+` إلى جانب `✓` في `drawMessagePopup`.
     - رفع حد مخزن `alpm_pkg_vercmp` في `lens.zig` إلى تخصيص ديناميكي عند الطول ≥ 128، وتحسين مطابقة `containsCi` لـ Unicode.
- **بوابة الخروج:**
  - اختبارات آلة حالة لكتابة `"package"` و`"yank"` داخل `Ctrl+P`، ومنع `Ctrl+Q` من مطابقة `q`، وفرز/حد التحديثات، وفشل مرحلة واحدة، وتفسير `EDITOR="nvim -u NONE"`, ورسالة نجاح ASCII `+`.
  - `cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all`.

---

### المرحلة 4: التخطيط، التمرير، النقر بالفأرة، المؤشر، وعرض Unicode/RTL
- **المهارة المخصّصة:** `better-layout` ([SKILL.md](file:///home/achraf/.gemini/config/skills/better-layout/SKILL.md))
- **الهدف:** مطابقة هندسة العرض مع التفاعل (الفأرة، المؤشر، التمرير) في جميع الأحجام والكثافات ومع النصوص العربية/الضيّقة.
- **المهام:**
  1. **إصلاح `list_state.offset` وإصابة الفأرة (`B23`):** تحديث `app.list_state.offset` الفعلي أثناء الرسم (عبر دالة تحديث هندسة منفصلة قبل/مع الرسم دون كسر `const App` في التواقيع إن أمكن)، وحساب صف العنصر في `handleMouse` حسب الكثافة الحقيقية (`1` في `compact`، `2` في `comfortable`/`wide`) وإزاحة `column_header` عند تفعيله.
  2. **إصلاح إزاحة مؤشر الكتابة (`B24`):** تصحيح `hidden` في `body.zig:40` و`chrome.zig:162-163` ليأخذ عرض `"..."` (3 أعمدة) في الحسبان عند الاقتصاص من اليسار، بحيث يطابق المؤشر آخر حرف دائماً.
  3. **إصلاح لوحة الأوامر والـ Backspace متعدد البايت (`B25`):**
     - استبدال `query.pop()` في `palette_backspace` بحذف codepoint UTF-8 كامل.
     - تثبيت سطر `> query` خارج منطقة التمرير في `drawCommandPalette` وتمرير أسطر الأوامر وحدها مع حساب ارتفاع الأسطر الملتفة على الشاشات الضيقة.
  4. **إصلاح `layout.zig` (`B26`):**
     - احترام `results_min` عند تقليص ارتفاع `regions()`.
     - إضافة فرع `"wide"` الصريح في `resolveRowDensity()`.
     - في `tail()`: عندما `w <= 3` و`total_w > w`، اقتصاص النص فعلياً إلى `w` بدلاً من إرجاع السلسلة كاملةً.
  5. **تمرير أفقي لنص التفصيل في الإعدادات (`B27`):** في `settings_overlay.zig:270-275`، استخدام `layout.tail` لعرض الجزء المرئي من `text` متزامناً مع موضع المؤشر.
  6. **تحسين Unicode والبيئة والتذييل (`B28`):**
     - إضافة مجالات التشكيل العربية (`U+0610–061A`, `U+064B–065F`, `U+0670`, `U+06D6–06ED`) في `buffer.zig:codepointWidth()` بعرض `0`.
     - قراءة `TERM`/`LC_ALL` من `app.environ_map` في `chrome.zig:useAscii`.
     - تفكيك `footer_tokens` المدمجة في `keys.zig:511-512` إلى رموز مستقلة تُحذف تدريجياً حسب الأولوية.
     - حساب ألوان xterm-256 القياسية داخل `style.zig:referenceRgb` لتحسين دقة فحص التباين (مع عدم تغيير القيم الافتراضية المقفلة باللقطات).
- **بوابة الخروج:**
  - اختبارات هندسة وتفاعل لـ: `compact`/`comfortable`/`wide` + `column_header`، النقر بعد التمرير، `tail(s, 2)`، `palette_backspace` على `"بحث"`، مؤشر `drawSearch`/`drawFilterLine` عند طول > `width`، ومقارنة عرض الكلمات العربية المشكّلة.
  - مراجعة اللقطات الذهبية الـ 12 (`golden_test.zig`) — إما مطابقة تامة 12/12 أو تحديث موثّق إن تغيّر التخطيط المقصود.

---

### المرحلة 5: اختبار الإجهاد العدواني، اللقطات الذهبية، والتحقق النهائي
- **المهارة المخصّصة:** `break` ([SKILL.md](file:///home/achraf/.gemini/config/skills/break/SKILL.md))
- **الهدف:** محاولة كسر جميع الإصلاحات السابقة بمدخلات قاسية وبيئات حافة، ثم إقفال الجودة النهائية والتحديث الذاتي.
- **المهام:**
  1. **مصفوفة إجهاد التخطيط والتكبير/التصغير:** اختبار أحجام `0×0`, `39×9`, `40×10`, `60×14`, `80×24`, `119×30`, `120×30`, `200×60` مع `show_tabs`، `filter`، `preview_pane`، `column_header`، ونوافذ التأكيد ولوحة الأوامر.
  2. **إجهاد الإدخال والطرفية (PTY):**
     - ضخ دفعات سريعة (> 256 بايت)، تسلسلات CSI مبتورة/مشوّهة، UTF-8 مقسّم عبر بايتين، أحداث فأرة متكررة، `SIGWINCH` أثناء التحميل.
     - تشغيل بوضع `NO_COLOR=1` و`TERM=linux` و`LC_ALL=C` والتحقق من خلو المخرجات من رموز Unicode غير صالحة أو حدود حمراء لرسائل النجاح `+`.
  3. **إجهاد التزامن والذاكرة:** تشغيل متكرر لـ `init -> triggerSearch -> cancel -> deinit` تحت `std.testing.allocator` للتحقق من `0 leaks` و`0 UAF`؛ وفحص سلوك `ops` عند فشل أو غياب `EDITOR`/`paccache`/`flatpak`.
  4. **بوابة التحقق الكاملة وإصدار البناء:**
     - `cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all`
     - `cd zig && zig build -Doptimize=ReleaseSmall -Dcpu=baseline`
     - `python3 zig/tests/parity/phase7_rpc.py`
     - اختبار دخان PTY حقيقي: دخول alt-screen، البحث، فتح `Ctrl+P` وكتابة `"yank"`، فتح `S` (الإعدادات)، وخروج نظيف `rc=0`.
  5. **مراجعة `update.sh` (ملاحظة مستقلة):** ملف [update.sh](file:///home/achraf/projects/pakmap/update.sh) لا يزال Rust-only؛ يُوصى بتحديثه أو توثيق استبداله بـ [pakmap-update.sh](file:///home/achraf/projects/pakmap/scripts/pakmap-update.sh) عند التحضير للإصدار القادم `v2.0.2` / `v2.1.0`.
- **بوابة الخروج:** نجاح كل الاختبارات 100% بلا تسريبات، نجاح بناء `ReleaseSmall -Dcpu=baseline`، ونجاح دخان PTY، وتحديث [docs/context.md](file:///home/achraf/projects/pakmap/docs/context.md) بعد التنفيذ.

---

## أداة التحديث الذاتي عبر CLI

أُنشئ سكريبت تحديث ذاتي مستقل يعمل من أي مجلد:
- المصدر: [pakmap-update.sh](file:///home/achraf/projects/pakmap/scripts/pakmap-update.sh)
- الأمر المثبّت: `~/.local/bin/pakmap-update` (رابط رمزي للسكريبت)

```bash
pakmap-update
```

خيارات مساعدة: `--check`، `--gui`، `--no-gui`، `--version vX.Y.Z`، `--from-source`، `--user`، `--prefix <dir>`، `--force`، `--yes`.
