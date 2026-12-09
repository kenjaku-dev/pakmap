#!/usr/bin/env bash
set -euo pipefail

# ============================================
#  سكربت تحسين نظام بناء Rust
#  الاستخدام: ./setup-rust-build.sh /مسار/مشروعك
# ============================================

PROJECT_DIR="${1:-.}"
GREEN='\033[1;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
step() { echo -e "\n${GREEN}===> $1${NC}"; }

# 1) تثبيت الأدوات (mold + clang + sccache)
step "1/6 تثبيت الأدوات..."
sudo pacman -S --needed --noconfirm mold clang sccache

# 2) ضبط ~/.cargo/config.toml (mold + sccache + target-cpu)
step "2/6 ضبط إعدادات Cargo العامة..."
CARGO_CONF="$HOME/.cargo/config.toml"
mkdir -p "$HOME/.cargo"
if [ -f "$CARGO_CONF" ] && grep -q "fuse-ld=mold" "$CARGO_CONF"; then
    echo "    مُضبطة مسبقاً — تخطي."
else
    [ -f "$CARGO_CONF" ] && cp "$CARGO_CONF" "$CARGO_CONF.bak-$(date +%F)" && echo "    نسخة احتياطية: $CARGO_CONF.bak"
    cat > "$CARGO_CONF" <<'EOF'
[target.x86_64-unknown-linux-gnu]
linker = "clang"
rustflags = ["-C", "link-arg=-fuse-ld=mold", "-C", "target-cpu=native"]

[build]
rustc-wrapper = "sccache"
EOF
    echo "    تم إنشاء الإعدادات."
fi

# 3) إضافة Profiles المحسّنة لملف المشروع
step "3/6 تحديث Cargo.toml للمشروع: $PROJECT_DIR"
CARGO_TOML="$PROJECT_DIR/Cargo.toml"
if [ -f "$CARGO_TOML" ]; then
    if grep -q "^\[profile.dev\]" "$CARGO_TOML"; then
        echo -e "    ${YELLOW}[profile.dev] موجود مسبقاً — لن أعدّله، عدّله يدوياً إن أردت.${NC}"
    else
        cat >> "$CARGO_TOML" <<'EOF'

[profile.dev]
debug = "line-tables-only"
incremental = true

[profile.release]
lto = "thin"
codegen-units = 16
EOF
        echo "    تمت إضافة Profiles المحسّنة."
    fi
else
    echo -e "    ${YELLOW}لا يوجد Cargo.toml هنا — تخطي.${NC}"
fi

# 4) اختصارات مفيدة في الشل (إن لم توجد)
step "4/6 إضافة اختصارات cargo..."
RC_FILE="$HOME/.zshrc"; [ -f "$RC_FILE" ] || RC_FILE="$HOME/.bashrc"
if ! grep -q "alias cc=" "$RC_FILE"; then
    cat >> "$RC_FILE" <<'EOF'
alias cc="cargo check"
alias ccl="cargo clippy"
alias cb="cargo build"
alias cr="cargo run"
EOF
    echo "    أُضيفت الاختصارات إلى $RC_FILE (فعّلها: source $RC_FILE)"
fi

# 5) تشغيل sccache والتحقق من zram
step "5/6 تشغيل sccache والتحقق من zram..."
sccache --start-server >/dev/null 2>&1 || true
swapon --show 2>/dev/null | grep -q zram \
    && echo "    zram مفعّل ✅" \
    || echo -e "    ${YELLOW}zram غير مفعّل — فعّله: sudo systemctl enable --now systemd-zram-setup@zram0${NC}"

# 6) اختبار سريع
step "6/6 اختبار البناء..."
if [ -f "$CARGO_TOML" ]; then
    (cd "$PROJECT_DIR" && cargo check && echo "    cargo check نجح ✅")
fi

echo -e "\n${GREEN}✔ انتهى! نظام البناء الجديد جاهز.${NC}"
echo "   دورة التطوير الجديدة: cc (فحص سريع) → ccl (تحليل) → cr (تشغيل)"
echo "   للبناء النهائي: cargo build --release"
echo "   لمراقبة الكاش: sccache --show-stats"
