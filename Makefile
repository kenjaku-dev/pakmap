# pakmap — Pure Zig + pure-zig-webui Makefile
PREFIX ?= /usr/local
PAKMAP_BIN ?= zig/zig-out/bin/pakmap-zig

.PHONY: help build release test fmt rpc-test install install-assets clean run aur-guard gui-dev gui-release gui-e2e install-gui install-gui-assets uninstall-gui zig-build zig-release zig-test zig-fmt install-zig update-db

help:  ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

build: zig-build ## Debug build of native Zig CLI + libvaxis TUI + RPC
release: zig-release ## Portable ReleaseSmall Zig CLI + TUI + RPC (~1.8 MB)
test: zig-test ## Format check + all Zig unit tests (offline)
fmt: zig-fmt ## Format Zig sources
install: install-zig ## Build and install CLI + TUI + completions + man page

zig-build: ## Debug build of the native Zig CLI/TUI/RPC binary
	cd zig && zig build

zig-release: ## Optimized portable ReleaseSmall Zig CLI/TUI/RPC binary (~1.8 MB)
	cd zig && zig build -Doptimize=ReleaseSmall -Dcpu=baseline
	@ls -lh zig/zig-out/bin/pakmap-zig

zig-test: ## Format check + all Zig unit tests (offline)
	cd zig && zig fmt --check . && PAKMAP_SKIP_LIVE=1 zig build test --summary all

rpc-test: zig-build ## Run 23-command GUI/RPC parity suite
	cd zig && PAKMAP_SKIP_LIVE=1 python3 tests/parity/phase7_rpc.py

zig-fmt: ## Format Zig sources
	cd zig && zig fmt .

install-zig: zig-release ## Install native Zig pakmap binary + completions/man (DESTDIR/PREFIX aware)
	install -Dm755 zig/zig-out/bin/pakmap-zig $(DESTDIR)$(PREFIX)/bin/pakmap
	$(MAKE) install-assets PAKMAP_BIN=zig/zig-out/bin/pakmap-zig DESTDIR=$(DESTDIR) PREFIX=$(PREFIX)
	@echo "Installed pakmap to $(DESTDIR)$(PREFIX)/bin/pakmap"

install-assets: ## Generate + install bash/zsh/fish completions and man page
	@test -x $(PAKMAP_BIN) || { echo "$(PAKMAP_BIN) not built — run 'make release' first"; exit 1; }
	@tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	  $(PAKMAP_BIN) --generate-completions bash > "$$tmp/pakmap" && \
	  $(PAKMAP_BIN) --generate-completions zsh  > "$$tmp/_pakmap" && \
	  $(PAKMAP_BIN) --generate-completions fish > "$$tmp/pakmap.fish" && \
	  $(PAKMAP_BIN) --generate-man              > "$$tmp/pakmap.1" && \
	  install -Dm644 "$$tmp/pakmap"      $(DESTDIR)$(PREFIX)/share/bash-completion/completions/pakmap && \
	  install -Dm644 "$$tmp/_pakmap"     $(DESTDIR)$(PREFIX)/share/zsh/site-functions/_pakmap && \
	  install -Dm644 "$$tmp/pakmap.fish" $(DESTDIR)$(PREFIX)/share/fish/vendor_completions.d/pakmap.fish && \
	  install -Dm644 "$$tmp/pakmap.1"    $(DESTDIR)$(PREFIX)/share/man/man1/pakmap.1

gui-dev: ## Run the desktop GUI in dev mode (Vite HMR + pure-zig-webui)
	@echo "Start Vite with: pnpm --dir gui dev"
	@echo "Then run: PAKMAP_GUI_DEV_URL=http://127.0.0.1:5173/ ./zig/zig-out/bin/pakmap-gui"

gui-release: ## Release build of the pure-zig-webui GUI binary (gui/dist/ embedded in Zig ~1.8 MB)
	cd gui && pnpm install --frozen-lockfile
	cd gui && pnpm build
	cd zig && zig build -Dgui=true -Doptimize=ReleaseSmall -Dcpu=baseline
	@ls -lh zig/zig-out/bin/pakmap-gui

gui-e2e: ## GUI battery (typecheck + lint + Vitest + Playwright E2E/axe)
	cd gui && pnpm typecheck && pnpm lint && pnpm test && pnpm exec playwright test

install-gui: ## Install GUI + .desktop + hicolor icons (run `make gui-release` as your user first)
	@test -x zig/zig-out/bin/pakmap-gui || { \
	  echo "zig/zig-out/bin/pakmap-gui not built yet."; \
	  echo "Run 'make gui-release' as your user first — NOT under sudo:"; \
	  echo "sudo strips PATH (~/.local/bin), so the pnpm build cannot run there."; \
	  exit 1; \
	}
	install -Dm755 zig/zig-out/bin/pakmap-gui $(DESTDIR)$(PREFIX)/bin/pakmap-gui
	$(MAKE) install-gui-assets DESTDIR=$(DESTDIR) PREFIX=$(PREFIX)
	@echo "Installed pakmap-gui to $(DESTDIR)$(PREFIX)/bin"

install-gui-assets: ## .desktop + icons + AppStream metadata (AUR package() reuses this)
	install -Dm644 gui/desktop/pakmap-gui.desktop $(DESTDIR)$(PREFIX)/share/applications/pakmap-gui.desktop
	install -Dm644 gui/desktop/pakmap-gui.metainfo.xml $(DESTDIR)$(PREFIX)/share/metainfo/pakmap-gui.metainfo.xml
	install -Dm644 gui/desktop/screenshots/pakmap-search.png  $(DESTDIR)$(PREFIX)/share/doc/pakmap-gui/screenshots/pakmap-search.png
	install -Dm644 gui/desktop/screenshots/pakmap-updates.png $(DESTDIR)$(PREFIX)/share/doc/pakmap-gui/screenshots/pakmap-updates.png
	install -Dm644 gui/desktop/icons/32x32.png      $(DESTDIR)$(PREFIX)/share/icons/hicolor/32x32/apps/pakmap-gui.png
	install -Dm644 gui/desktop/icons/128x128.png    $(DESTDIR)$(PREFIX)/share/icons/hicolor/128x128/apps/pakmap-gui.png
	install -Dm644 gui/desktop/icons/128x128@2x.png $(DESTDIR)$(PREFIX)/share/icons/hicolor/256x256/apps/pakmap-gui.png

uninstall-gui: ## Remove GUI binary + .desktop + icons + metadata (same DESTDIR/PREFIX)
	rm -f $(DESTDIR)$(PREFIX)/bin/pakmap-gui
	rm -f $(DESTDIR)$(PREFIX)/share/applications/pakmap-gui.desktop
	rm -f $(DESTDIR)$(PREFIX)/share/metainfo/pakmap-gui.metainfo.xml
	rm -rf $(DESTDIR)$(PREFIX)/share/doc/pakmap-gui
	rm -f $(DESTDIR)$(PREFIX)/share/icons/hicolor/{32x32,128x128,256x256}/apps/pakmap-gui.png

aur-guard: ## Fail-closed AUR publish pre-flight: make aur-guard V=v2.3.0
	scripts/aur-publish-guard.sh "$(V)"

clean: ## Clean Zig and GUI build outputs
	rm -rf zig/zig-out zig/.zig-cache gui/dist

run: ## Quick run, e.g. make run Q=firefox
	cd zig && zig build run -- $(Q) --limit 5

update-db: ## Refresh pacman DB (needed for repo search)
	sudo pacman -Sy
