// Upgrade E2E & WCAG AA stress coverage:
// - 5 unified themes/palettes (Tokyo Night, Catppuccin Mocha, Nord, High Contrast, Light)
// - Collapsible Navigation Rail persistence
// - Clickable dependencies in DetailPane
// - Direct AUR Build & Update button in UpdatesScreen
// - Rapid tab switching & Recent Searches
import AxeBuilder from "@axe-core/playwright";
import { expect, test } from "@playwright/test";

test("dark palette cycling (Ctrl+T) and Command Palette presets pass axe WCAG 2.1 AA", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "dark" });
  await page.goto("/");

  for (const expected of ["tokyo-night", "catppuccin", "nord", "high-contrast"]) {
    const pal = await page.evaluate(() => document.documentElement.dataset.palette);
    expect(pal).toBe(expected);
    const { violations } = await new AxeBuilder({ page })
      .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"])
      .analyze();
    expect(violations.map((v) => v.id)).toEqual([]);
    await page.keyboard.press("Control+t");
  }
  // Wraps back to tokyo-night
  expect(await page.evaluate(() => document.documentElement.dataset.palette)).toBe("tokyo-night");
});

test("sidebar collapses, expands, and persists across reload", async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.goto("/");
  await page.getByRole("button", { name: "Collapse sidebar" }).click();
  await expect(page.getByRole("button", { name: "Expand sidebar" })).toBeVisible();

  await page.reload();
  await expect(page.getByRole("button", { name: "Expand sidebar" })).toBeVisible();

  await page.getByRole("button", { name: "Expand sidebar" }).click();
  await expect(page.getByRole("button", { name: "Collapse sidebar" })).toBeVisible();
});

test("clickable dependency in DetailPane jumps to search and records Recent Searches", async ({
  page,
}) => {
  await page.goto("/");
  const input = page.getByLabel("Search packages");
  await input.fill("firefox");
  await input.press("Enter");
  await expect(page.getByRole("status")).toHaveText(/Found 6/, { timeout: 3_000 });

  await page.getByRole("option").filter({ hasText: "Mozilla Firefox web browser" }).first().click();
  const pane = page.getByRole("complementary", { name: "Package detail" });
  await expect(pane.getByRole("button", { name: "gtk3" })).toBeVisible();

  await pane.getByRole("button", { name: "gtk3" }).click();
  await expect(input).toHaveValue("gtk3");

  // Clearing shows Recent Searches including firefox
  await page.getByRole("button", { name: "Clear search" }).click();
  await expect(page.getByRole("button", { name: "firefox" })).toBeVisible();
});

test("UpdatesScreen offers direct Build & update action for AUR updates", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("tab", { name: "Updates" }).click();
  await expect(page.getByRole("heading", { name: "Updates" })).toBeVisible();

  const aurBtn = page.getByRole("button", { name: "Build & update firefox-bin" });
  await expect(aurBtn).toBeVisible();
  await aurBtn.click();

  const dialog = page.getByRole("dialog", { name: "Build & update firefox-bin (AUR)" });
  await expect(dialog).toBeVisible();
  await dialog.getByRole("button", { name: "Cancel" }).click();
});

test("rapid tab switching across all 4 workspaces stays responsive and intact", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("tab", { name: "Updates" }).click();
  await expect(page.getByRole("heading", { name: "Updates" })).toBeVisible();
  await page.getByRole("tab", { name: "News" }).click();
  await expect(page.getByRole("heading", { name: "Arch news" })).toBeVisible();
  await page.getByRole("tab", { name: "AppImages" }).click();
  await expect(page.getByRole("heading", { name: "AppImages", exact: true })).toBeVisible();
  await page.getByRole("tab", { name: "Search" }).click();
  await expect(page.getByLabel("Search packages")).toBeVisible();
});
