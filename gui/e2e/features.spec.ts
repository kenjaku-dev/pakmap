// v0.9 feature e2e — PKGBUILD review inside the detail pane (cache-first
// states, bounded fetch flow, fail-open on refresh failure) and the
// package-URL row actions. All against the scripted mock gateway; fixtures
// reuse the existing LEGS names so the search totals stay untouched.
import { expect, test, type Locator, type Page } from "@playwright/test";

const sectionOf = (page: Page) => page.getByRole("region", { name: "PKGBUILD review" });

async function openDetail(page: Page, rowText: RegExp): Promise<Locator> {
  await page.goto("/");
  await page.getByLabel("Search packages").fill("firefox");
  await page.getByLabel("Search packages").press("Enter");
  await expect(page.getByRole("status").first()).toContainText(/Found/, { timeout: 3_000 });
  await page.getByRole("option").filter({ hasText: rowText }).first().click();
  const pane = page.getByRole("complementary", { name: "Package detail" });
  await expect(pane).toBeVisible();
  return pane;
}

test("PKGBUILD review: cached clone renders content, diff and actions", async ({ page }) => {
  await openDetail(page, /Mozilla Firefox web browser/);
  // AUR leg → firefox-bin (installed, cached clone with local diff)
  await page.getByRole("option").filter({ hasText: "firefox-bin" }).first().click();
  const section = sectionOf(page);
  await expect(section).toBeVisible();
  await expect(section.getByText("pkgname=firefox-bin").first()).toBeVisible();
  await expect(section.getByRole("button", { name: "Open on AUR" })).toBeVisible();
  await expect(section.getByRole("button", { name: "Copy PKGBUILD" })).toBeVisible();
  // v0.9.1: the tokenizer colors keys/comments/etc; spans must exist and the
  // visible text is unchanged (keys still render verbatim, per the above).
  const pre = section.getByTestId("pkgbuild-highlighted");
  await expect(pre.locator("span[data-token-kind]").count()).resolves.toBeGreaterThan(5);
  await expect(pre.locator('span[data-token-kind="key"]').first()).toHaveText("pkgname");
  await section.getByText("Changes since last install").click();
  await expect(section).toContainText("+ pkgver=113.0");
});

test("PKGBUILD review: uncached package offers an explicit fetch, then renders fresh", async ({
  page,
}) => {
  await openDetail(page, /orphaned-thing/);
  const section = sectionOf(page);
  await expect(section).toBeVisible();
  await expect(section.getByText(/no cached clone for this package/)).toBeVisible();
  await section.getByRole("button", { name: "Fetch from AUR" }).click();
  await expect(section.getByText("pkgname=orphaned-thing")).toBeVisible();
  await expect(section.getByText("fresh from AUR")).toBeVisible();
});

test("package-URL row: open + copy actions for repository homepages", async ({ page }) => {
  const pane = await openDetail(page, /Mozilla Firefox web browser/);
  await expect(
    pane.getByRole("button", { name: /Open homepage: https:\/\/example\.org/ }),
  ).toBeVisible();
  await expect(pane.getByRole("button", { name: /Copy homepage URL/ })).toBeVisible();
  // validation lives in Rust (unit-tested); the mock opener is a no-op, so
  // clicking here only proves the wire round-trip holds.
  await pane.getByRole("button", { name: /Open homepage: https:\/\/example\.org/ }).click();
  await expect(pane).toBeVisible();
});

// B6 (v0.9.1): the stats row states how old the AUR count may be. The mock
// fixture checks 2 minutes ago (→ "just now"); the fixture has no per-call
// scenario hooks, so the fmt label is asserted loosely and the error-surfacing
// (aur_err banner) stays covered by the Rust tests.
test("AUR-checked chip shows a relative age in the stats row", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("tab", { name: "Updates" }).click();
  const chips = page.getByTestId("stats-chips");
  await expect(chips).toBeVisible();
  await expect(chips).toContainText("AUR checked");
  await expect(chips).toContainText(/just now|\d+ ?(s|m|h|d) ?ago/);
});

// ---------------------------------------------------------------------------
// v0.13.0 UX pass: Command Palette (Ctrl+K), sort & collapse, quick starters,
// interactive orphans list + forced re-check in Updates.
// ---------------------------------------------------------------------------

test("Ctrl+K command palette filters commands and switches tabs", async ({ page }) => {
  await page.goto("/");
  await page.keyboard.press("Control+k");
  const dialog = page.getByRole("dialog", { name: "Command palette" });
  await expect(dialog).toBeVisible();
  await dialog.getByLabel("Filter commands").fill("updates");
  await dialog.getByLabel("Filter commands").press("Enter");
  await expect(dialog).toBeHidden();
  await expect(page.getByRole("tabpanel", { name: "Updates" })).toBeVisible();
});

test("sort order reorders AUR rows and section headers collapse/expand", async ({ page }) => {
  await page.goto("/");
  await page.getByLabel("Search packages").fill("firefox");
  await page.getByLabel("Search packages").press("Enter");
  await expect(page.getByRole("status")).toHaveText(/Found 6/, { timeout: 3_000 });

  const sortGroup = page.getByRole("group", { name: "Sort results" });
  await sortGroup.getByRole("button", { name: "Name" }).click();
  const aurRows = page.getByRole("listbox", { name: "AUR results" }).getByRole("option");
  await expect(aurRows.first()).toContainText("firefox-bin");

  await sortGroup.getByRole("button", { name: "Votes" }).click();
  await expect(aurRows.first()).toContainText("firefox-bin");
  await expect(aurRows.first()).toContainText("+421");

  const toggle = page.getByRole("button", { name: "Toggle AUR results" });
  await toggle.click();
  await expect(toggle).toHaveAttribute("aria-expanded", "false");
  await expect(page.getByRole("listbox", { name: "AUR results" })).toHaveCount(0);
  await toggle.click();
  await expect(toggle).toHaveAttribute("aria-expanded", "true");
  await expect(page.getByRole("listbox", { name: "AUR results" })).toBeVisible();
});

test("updates screen exposes interactive orphan removal and forced re-check", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("tab", { name: "Updates" }).click();
  const orphanList = page.getByRole("list", { name: "Orphaned packages list" });
  await expect(orphanList).toBeVisible();
  await expect(orphanList.getByRole("button", { name: /Remove orphan / }).first()).toBeVisible();

  await page.getByRole("button", { name: "Re-check updates" }).click();
  await expect(page.getByRole("heading", { name: "Updates" })).toBeVisible();
});
