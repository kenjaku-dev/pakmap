# سجل الثغرات والمشاكل المكتشفة أثناء إصلاح pakmap TUI (`BUGS.md`)

> يُحدَّث هذا الملف في **كل مرحلة** من مراحل خطة [pakmap-tui-fix-plan.md](file:///home/achraf/projects/pakmap/pakmap-tui-fix-plan.md) لتوثيق كل مشكلة خُطّط لها وكل ثغرة أو عيب إضافي اكتُشف أثناء التنفيذ والاختبار.

---

## المرحلة 1 — سلامة الذاكرة، التزامن، OOM، وتعقيم المدخلات (`code-review`)

### المشاكل المُعالَجة من الخطة
- **B01 (حرج — Use-After-Free في `SearchInbox`):** استبدال تدمير `inbox` المباشر في `App.deinit()` بـ `SearchInbox` ذي عدّاد مراجع ذرّي (`refs`) وعلم إغلاق (`closed`). كل خيط عامل يستدعي `acquire()` قبل الإطلاق و`release()` عند الإنهاء، و`push()` يرفض ويحرّر الرسائل المتأخرة أو بعد الإغلاق فوراً. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B02 (حرج — تحطّم تحرير نص ثابت في `settings.zig`):** إزالة `allocator.dupe(u8, up) catch ""` في `commitAll()`؛ الآن تُخصَّص `new_stored` و`new_origin_path` أولاً قبل أي تعديل، ويعود خطأ OOM صريح دون إسناد شريحة ثابتة لحقل مملوك. ([settings.zig](file:///home/achraf/projects/pakmap/zig/src/tui/settings.zig))
- **B03 (حرج — `catch ""` على حقول مملوكة في `ops.zig`):** تحويل `formatDuration` إلى مخزن مكدس `[32]u8` بلا تخصيص كومة، واستبدال تفريغ الاستعلامات المباشر بدالة `app.clearQueries()` التي تستخدم `replaceStr` الآمنة. ([ops.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ops.zig))
- **B04 (عالي — تسريب OOM جزئي في `logOp` + فجوة CWE-150):** إعادة كتابة `logOp` مع `errdefer` على كل حقل مخصّص؛ وتعميم تعقيم الطرفية عبر `sanitizePackage()` ليشمل **جميع** الحقول النصية والقوائم في `model.Package`: `name`, `version`, `repo`, `description`, `arch`, `url`, `maintainer`, `reason`, `depends`, `optdepends`, `required_by`, `optional_for`. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B05 (عالي — إخفاء أخطاء `cloneConfig` وتكرار الكود):** تصدير `settings.cloneConfig()` وإزالة `catch {}` داخل حلقة النسخ، وإزالة التكرار في `app.zig:initWithConfig`. ([settings.zig](file:///home/achraf/projects/pakmap/zig/src/tui/settings.zig), [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B06 (عالي — ترتيب تدمير الطرفية عند الخروج):** تهيئة `App` قبل `Terminal` في `mod.zig` بحيث يضمن `defer` استعادة الشاشة العادية وإغلاق raw mode قبل تحرير ذاكرة التطبيق. ([mod.zig](file:///home/achraf/projects/pakmap/zig/src/tui/mod.zig))

### ثغرات ومشاكل إضافية اكتُشفت أثناء تنفيذ المرحلة 1
- **N01 (عالي — تجاهل اختبارات `app.zig` و`ops.zig` في `zig build test`):** كتلة `test {}` في [mod.zig](file:///home/achraf/projects/pakmap/zig/src/tui/mod.zig) لم تكن تشير إلى `_ = app;` ولا `_ = ops;`، ما يعني أن أي اختبار يُكتب في هذين الملفين لن يُشغَّل أبداً! **تم الإصلاح فوراً في المرحلة 1.**
- **N02 (متوسط — قفزة `PageUp`/`PageDown` مضاعفة في الكثافات العالية):** أثناء فحص `app.zig:pageList()` تبيّن أنه يحسب `page = reg.results.height -| 2` بافتراض سطر واحد لكل حزمة، بينما `comfortable`/`wide` تستهلك سطرين لكل حزمة، فيقفز المستخدم شاشتين كاملتين بضغطة `PageDown` واحدة! *(تُعالج مع هندسة الكثافة في المرحلة 4.)*
- **N03 (متوسط — حقول `arch` و`optional_for` و`reason` مفقودة من خطة تعقيم CWE-150 الأصلية):** عند فحص [model.zig](file:///home/achraf/projects/pakmap/zig/src/model.zig) وُجدت 3 حقول نصية إضافية في `Package` لم تكن مذكورة في القائمة الأولية (`arch`, `reason`, `optional_for`). **تم تضمينها جميعاً في `sanitizePackage()` بالمرحلة 1.**

---

## المرحلة 2 — محرك الطرفية، فك تشفير الإدخال، التوازي، والتخزين المؤقت (`improve-codebase-architecture`)

### المشاكل المُعالَجة من الخطة
- **B07 (عالي — إسقاط المفاتيح المتلاحقة في `term.zig`):** تحويل `Terminal` لاستخدام مخزن إدخال مستمر `in_buf: [256]u8` مع دالة التدفق النقية `decodeNext(bytes, final)` التي تستهلك حدثاً واحداً وتحتفظ ببقية البايتات للنداء التالي (دون فقدان الكتابة السريعة، اللصق، أو سحب الفأرة). ([term.zig](file:///home/achraf/projects/pakmap/zig/src/tui/term.zig))
- **B08 (عالي — نقص فك تشفير الإدخال):** دعم UTF-8 المقسّم عبر استدعاءات `read()` مع مهلة 25ms قبل البت في `ESC` المنفرد، ودعم الأسهم المعدّلة (`CSI 1;<mod>A..H`), `F1–F12` (`SS3 P..S` و`CSI 11~..24~`), `Alt+<UTF-8>`, `Alt+Backspace`, `Ctrl+Space`, و`Ctrl+/`. كما أُضيفت `Ctrl+Left/Right`, `Ctrl+D`, و`Alt+Backspace` في [input.zig](file:///home/achraf/projects/pakmap/zig/src/tui/input.zig). ([term.zig](file:///home/achraf/projects/pakmap/zig/src/tui/term.zig))
- **B09 (متوسط — الوميض وتضارب خلايا `skip` وحجم الشاشة):** إحاطة `Terminal.present()` بتسلسل التحديث المتزامن `\x1b[?2026h` / `\x1b[?2026l`، وإعادة بث النصف الأيسر للحرف العريض إذا تغيّر علم `skip` للخلية المجاورة، وإضافة رجوع إلى `STDIN_FILENO` داخل `querySize()`. ([term.zig](file:///home/achraf/projects/pakmap/zig/src/tui/term.zig))
- **B10 (متوسط — `SIGWINCH` ومعدّل استطلاع المؤشر الدوّار):** تثبيت معالج `SIGWINCH` مع علم ذرّي يوقظ `pollEvent()` بحدث `.resize` فوري؛ وتقليص `poll_ms` إلى `min(poll_ms, 150)` أثناء `is_loading`. ([term.zig](file:///home/achraf/projects/pakmap/zig/src/tui/term.zig), [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B11 + B15 المبكّر (عالي — توازي مراحل البحث وتمرير الإعدادات والبيئة الفعلية):** استبدال `workerMain` التسلسلي بـ `BatchCtx` ذي عدّاد مراجع و`remaining_legs` يطلق خيوطاً مستقلة متوازية لـ `repo` و`aur` و`flatpak`، مع نسخة مملوكة من `config.Config` و`Environ.Map` (تخلّص مبكراً من `dummy_cfg` و`null` في `environ_map`). ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B12 (متوسط — التخزين المؤقت للنتائج):** إضافة `SearchCache` (32 مدخل FIFO مع `getClone`/`putClone`/`clear`) يُستعمل عند تكرار البحث أو تبديل التبويبات ويُفرَّغ عند أي عملية تعديل في [ops.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ops.zig). ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **صلابة OSC 52:** إضافة حد أقصى آمن للبيانات (`MAX_OSC52_RAW_BYTES = 74_994`) ومعالجة محدودة لـ `EAGAIN` في [osc52.zig](file:///home/achraf/projects/pakmap/zig/src/tui/osc52.zig).

### ثغرات ومشاكل إضافية اكتُشفت أثناء تنفيذ المرحلة 2
- **N04 (متوسط — إمكانية UAF على `environ_map` المكدسي في الخيوط المنفصلة):** عند تصميم `BatchCtx` تبيّن أن تمرير المؤشر الخام `app.environ_map` مباشرةً للخيوط المنفصلة قد يسبب UAF إذا انتهى سياق الاستدعاء قبل الخيط (خاصة في الاختبارات). **تم الحل بنسخ `Environ.Map` عبر `cloneEnvMap()` وامتلاكه داخل `BatchCtx` حتى تحرير آخر خيط.**
- **N05 (منخفض — بقاء بايتات عالقة في `in_buf` بعد `suspendForShell`/`resumeFromShell`):** مع إضافة مخزن `in_buf` المستمر، كان ضرورياً تصفير `self.in_len = 0` عند تعليق/استئناف الطرفية وإلا ستُعاد قراءة مفاتيح قديمة بعد العودة من `pacman`/`$EDITOR`. **تم الحل داخل `suspendForShell` و`resumeFromShell`.**

---

## المرحلة 3 — آلة الحالة، العمليات التفاعلية، الإعدادات، والاختصارات (`state-machine`)

### المشاكل المُعالَجة من الخطة
- **B13 (حرج — تعطيل `j`/`k` في لوحة الأوامر `Ctrl+P`):** تعديل ربط التنقل في `popup_palette` داخل [keys.zig](file:///home/achraf/projects/pakmap/zig/src/tui/keys.zig) إلى `Up`/`Down` و`Ctrl+K`/`Ctrl+J` بحيث تتجه `j` و`k` مباشرةً إلى `.char_no_mods` (`palette_type`) للكتابة داخل البحث (مثل `package` و`yank` و`key`).
- **B14 (عالي — تسرب `Ctrl`/`Alt` في `Press.key`):** اشتراط `!ev.modifiers.ctrl and !ev.modifiers.alt` لمطابقة `.char` في `Press.matches` بحيث لا يطابق `Ctrl+Q` أمر `q` ولا يطابق `Alt+S` أمر `s`. ([keys.zig](file:///home/achraf/projects/pakmap/zig/src/tui/keys.zig))
- **B15 (عالي — `dummy_cfg` و`environ_map = null`):** أُكمل عبر `BatchCtx` بالمرحلة 2 والتحقق في المرحلة 3 من تمرير الإعدادات والبيئة الفعلية لكل من البحث والتحديثات. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B16 (عالي — تجميد الواجهة عند `upgrade_all`):** نقل جلب أخبار Arch إلى خيط عامل غير متزامن (`newsWorkerMain`) يكتب النتيجة في `SearchInbox` مع عدّاد جيل `news_gen`، وتظهر نافذة التأكيد فوراً مع `"Checking Arch news..."` ثم تتحدّث تلقائياً دون حجب الطرفية. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig), [overlays.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/overlays.zig))
- **B17 (عالي — فرز/حد التحديثات وتقارير فشل المراحل والعدد المؤقت):** فرز التحديثات حسب `(repo, name)` وقصرها إلى `limit` عند `.done`؛ وتجميع أخطاء المراحل الفاشلة عبر `formatLegErrors()` لإظهارها بحالة `.warn`؛ وتحديث شريط الحالة بالعدد المؤقت عند وصول كل مرحلة. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B18 (عالي — صلابة `ops.zig` والرسائل وتجزئة `$EDITOR`):**
  - استبدال `resumeFromShell() catch {}` بدالة `resumeTerminalOrQuit()` التي تُنهي التطبيق بأمان وتبلّغ الخطأ بدل ترك الطرفية معطوبة.
  - إضافة `friendlyError()` لرسائل خطأ مفهومة مع تلميحات إصلاح بدل `@errorName(err)` الخام.
  - تخصيص رسالة التثبيت/الحذف/التنظيف حسب المصدر الفعلي (`pacman`/`AUR`/`flatpak`/`paccache`)، وتسجيل فشل `updateAllFlatpak` كتحذير صريح بدل `catch {}`، وتضمين `+ N AUR clone dirs` و`+ flatpak unused` في ملخص `doClean`.
  - إضافة `splitEditorArgs()` لتجزئة معاملات واقتباسات `VISUAL`/`EDITOR` (مثل `code --wait` و`nvim -u 'NONE'`) والإبلاغ عن فشل تشغيل المحرر. ([ops.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ops.zig))
- **B19 (متوسط — مزامنة `saveSettings` وحالة `toggle_orphans`):** تحديث `self.config` و`border_type` و`styles`/`styles_mono` و`readonly` بعد الحفظ وإظهار `s.warnings` بحالة `.warn`؛ وتصفير `selected_remembered` و`list_state` عند `toggle_orphans`. ([app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B20 (متوسط — `PAKMAP_NOCONFIRM` و`-kN` الثابت):** تمرير `app.environ_map` الحقيقية إلى جميع دوال `*Noconfirm()` في نوافذ التأكيد، وطباعة `-k{clean_keep}` الفعلي بدل `-kN`. ([overlays.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/overlays.zig))
- **B21 (متوسط — حدود النجاح في وضع ASCII):** قبول البادئة `"+ "` بجانب `"✓"` داخل `drawMessagePopup`. ([overlays.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/overlays.zig))
- **B22 (متوسط — `alpm_pkg_vercmp` ومطابقة Unicode):** رفع مخزن مقارنة الإصدارات في `lens.zig` إلى `512` بايت وإضافة `containsCi` بدعم طيّ حروف Latin-1/Cyrillic/Greek ومطابقة UTF-8. ([lens.zig](file:///home/achraf/projects/pakmap/zig/src/tui/lens.zig))

### ثغرات ومشاكل إضافية اكتُشفت أثناء تنفيذ المرحلة 3
- **N06 (متوسط — تسريب `pkg` عند OOM في `.confirm_selected` لوضع التحديثات):** في `app.zig` كان `upgradeOldVersion` يستدعي `dupe(...) catch return` بعد نسخ `pkg` دون تحريره عند فشل التخصيص. **تم الإصلاح بتحرير `pkg.deinit(self.allocator)` داخل فرع الخطأ.**
- **N07 (منخفض — استمرار `news_checking` دون تقليص `poll_ms`):** عند نقل جلب أخبار Arch للخيط الخلفي كان `poll_ms` يتقلص فقط لـ `is_loading`؛ لو ضغط المستخدم `U` أثناء الخمول لانتظر تحديث تحذير الأخبار حتى 1000ms. **تم الإصلاح بتضمين `self.news_checking` في شرط `poll_ms = @min(base_poll, 150)`.**

---

## المرحلة 4 — التخطيط، التمرير، النقر بالفأرة، المؤشر، وعرض Unicode/RTL (`better-layout`)

### المشاكل المُعالَجة من الخطة
- **B23 + N02 (عالي — `list_state.offset` الثابت وإصابة الفأرة وقفزة `PageUp`/`PageDown`):**
  - تمرير `app: *App` إلى `body.drawResults` وحفظ `app.list_state.offset = state.offset` فعلياً بعد الرسم.
  - تحديث `handleMouse` لحساب الكثافة الحقيقية (`compact` = 1 سطر، `comfortable`/`wide` = سطران)، وإزاحة `column_header`، وتجاهل النقرات داخل لوحة المعاينة `preview_pane`.
  - تحديث `pageList()` ليقسم الارتفاع المتاح على `item_h` (1 أو 2) بحيث لا تقفز `PageDown`/`PageUp` شاشتين في `comfortable`/`wide`. ([body.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/body.zig), [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig))
- **B24 (عالي — إزاحة مؤشر الكتابة عند الاقتصاص من اليسار):** إضافة `layout.tailCursorOffset()` وتوحيد حساب موضع المؤشر في [body.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/body.zig) و[chrome.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/chrome.zig) و[settings_overlay.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/settings_overlay.zig) بحيث يراعي عرض `"..."` (3 أعمدة) وحالات `w <= 3` ولا ينزاح داخل النقاط أو خارج الحقل.
- **B25 (عالي — لوحة الأوامر و`palette_backspace` متعدد البايت):**
  - إصلاح `palette_backspace` في [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig) لحذف codepoint UTF-8 كامل (تخطي بايتات الاستمرار `0x80..0xBF`) بدلاً من بايت واحد.
  - تثبيت سطر `> query` في أعلى النافذة مع مؤشر حي وتمرير قائمة الأوامر فقط عبر `buf.drawList` في [overlays.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/overlays.zig).
- **B26 (متوسط — عيوب `layout.zig`):** احترام `results_min` في `regions()` بتقليص `search_h` قبل تجويع النتائج، وإضافة فرع `"wide"` الصريح في `resolveRowDensity()`، واقتصاص `tail()` فعلياً عند `w <= 3` بدلاً من إرجاع السلسلة كاملةً. ([layout.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/layout.zig))
- **B27 (متوسط — التمرير الأفقي لمحرر الإعدادات):** تطبيق `layout.tail()` على نص المحرر/الفلتر في `drawDetail()` متزامناً مع `tailCursorOffset()`. ([settings_overlay.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/settings_overlay.zig))
- **B28 (متوسط — عرض التشكيل العربي و`useAscii` وألوان xterm-256 وتفكيك تذييل الاختصارات):**
  - إضافة مجالات التشكيل العربية (`U+0610–061A`, `U+064B–065F`, `U+0670`, `U+06D6–06ED`) بعرض `0` في [buffer.zig](file:///home/achraf/projects/pakmap/zig/src/tui/buffer.zig).
  - قراءة `TERM`/`LC_ALL` من `app.environ_map` أولاً في [chrome.zig](file:///home/achraf/projects/pakmap/zig/src/tui/ui/chrome.zig).
  - حساب RGB القياسي لألوان `xterm-256` (`.indexed`) في [style.zig](file:///home/achraf/projects/pakmap/zig/src/tui/style.zig).
  - تفكيك رموز `footer_tokens` المدمجة في [keys.zig](file:///home/achraf/projects/pakmap/zig/src/tui/keys.zig) لإسقاطها تدريجياً على الشاشات المتوسطة دون كسر اللقطات الذهبية.

### ثغرات ومشاكل إضافية اكتُشفت أثناء تنفيذ المرحلة 4
- **N08 (متوسط — `j`/`k`/`g`/`G` لا تحرّك العنصر المحدّد في نافذة `History`):** أثناء مراجعة `overlays.zig:buildScrollPopup` و`app.zig:execute` تبيّن أن ضغط `j`/`k`/`Up`/`Down`/`g`/`G` داخل نافذة السجل (`H`) كان يغيّر `popup_scroll` فقط دون تعديل `self.popup.history`، فلم يكن ممكناً اختيار أي بحث سابق عدا الأول! **تم الإصلاح في [app.zig](file:///home/achraf/projects/pakmap/zig/src/tui/app.zig).**
- **N09 (منخفض — النقر بالفأرة داخل لوحة المعاينة `preview_pane` كان يختار صفوف القائمة):** `handleMouse` لم يكن يستدعي `layout.splitPreview()`، فالنقر في النصف الأيمن (لوحة المعاينة) كان يغيّر الصف المختار خطأً. **تم الإصلاح بالتحقق من حدود `split.list` قبل التحديد.**

---

## المرحلة 5 — اختبار الإجهاد العدواني، اللقطات الذهبية، والتحقق النهائي (`break`)

### جناح اختبار الإجهاد المُضاف
- [stress_test.zig](file:///home/achraf/projects/pakmap/zig/src/tui/stress_test.zig) (مرتبط في [mod.zig](file:///home/achraf/projects/pakmap/zig/src/tui/mod.zig)):
  - مصفوفة أحجام `0×0` حتى `200×60` عبر جميع الكثافات (`auto`/`compact`/`comfortable`/`wide`) مع `column_header`, `preview_pane`, نوافذ التأكيد/السجل/المساعدة/لوحة الأوامر/الإعدادات، والتحقق من بقاء المؤشر داخل حدود المخزن دائماً.
  - مدخلات CSI/UTF-8 مبتورة وفاسدة وتدفقات سريعة للتأكد من عدم الدخول في حلقة لا نهائية أو تحطّم.
  - اختبار بيئة `TERM=linux` + `LC_ALL=C` + علامة النجاح ASCII `"+ "` والتحقق من لون الحد الأخضر لا الأحمر.
  - اختبار دورة حياة متزامنة `triggerSearch -> cancel -> deinit` متكررة تحت `std.testing.allocator`.

### ثغرات حرجة اكتُشفت أثناء تنفيذ المرحلة 5 (`break`)
- **N10 (حرج — تحطّم `General protection exception` / `SIGSEGV` بسبب `ArrayList.deinit` في Zig 0.17):**
  - كشف اختبار الإجهاد المتزامن في المرحلة 5 أن [model.zig:193](file:///home/achraf/projects/pakmap/zig/src/model.zig#L193) (`deinitPackages`) كان يستدعي `pkgs.deinit(allocator)` دون إعادة تعيين `pkgs.* = .empty;`.
  - في Zig `0.17.1` يضبط `ArrayList.deinit()` الحقول إلى `undefined` (`0xaaaaaaaaaaaaaaaa`)؛ وعند استدعاء `clearStagedAndLegs()` أو `switchModeTo()` أو `App.deinit()` أكثر من مرة على `staged_packages` أو `packages` كان يحدث **تحطّم فوري (GPF)**!
  - **تم الإصلاح جذرياً** بجعل `model.deinitPackages()` و`updates.deinitUpdates()` و`news.deinitNews()` تُعيد تعيين القائمة إلى `.empty` بعد التحرير (`list.* = .empty;`) لتصبح آمنة وIdempotent في المشروع كله. ([model.zig](file:///home/achraf/projects/pakmap/zig/src/model.zig#L193-L197), [updates.zig](file:///home/achraf/projects/pakmap/zig/src/updates.zig#L29-L33), [news.zig](file:///home/achraf/projects/pakmap/zig/src/news.zig#L35-L39))
- **N11 (متوسط — مسار الثنائي في `scripts/pakmap-update.sh --from-source`):** أثناء اختبار دخان PTY في المرحلة 5 تبيّن أن `zig/build.zig` يُنتج `zig/zig-out/bin/pakmap-zig` وليس `zig/zig-out/bin/pakmap`، ما كان سيفشل خيار `--from-source` في سكريبت التحديث الذاتي. **تم الإصلاح في [pakmap-update.sh](file:///home/achraf/projects/pakmap/scripts/pakmap-update.sh) بدعم `pakmap-zig` أولاً مع fallback إلى `pakmap`.**

---

## ملخص شامل لـ `BUGS.md`
- **عيوب الخطة المُصلَحة:** 28/28 (`B01`–`B28`)
- **ثغرات وعيوب إضافية اكتُشفت وأُصلِحت أثناء التنفيذ:** 11 (`N01`–`N11`، بينها ثغرة تحطّم حرجة `N10` كشفها اختبار الإجهاد في المرحلة 5)
- **نتيجة الاختبارات النهائية:**
  - `zig fmt --check .`: نجاح
  - `PAKMAP_SKIP_LIVE=1 zig build test --summary all`: **`111/111`** ناجحة (12/12 لقطات ذهبية + اختبارات المراحل 1–5، 0 تسريبات)
  - `zig build -Doptimize=ReleaseSmall -Dcpu=baseline`: نجاح (`zig/zig-out/bin/pakmap-zig`, `1,466,344 B`)
  - `python3 zig/tests/parity/phase7_rpc.py`: **`11/11`** ناجحة
  - اختبار دخان PTY الحي: `rc=0`، تم التحقق من `altscreen (?1049h/l)`، التحديث المتزامن `(?2026h/l)`، كتابة `"pack"` داخل `Ctrl+P` (`k` تعمل بلا تعطيل مع diff خلية واحدة)، وفتح نافذة الإعدادات `S`.
