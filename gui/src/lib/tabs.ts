// Navigation tab definitions shared between the Tabs bar, keyboard shortcuts,
// and the command palette. Kept out of Tabs.tsx so React Fast Refresh only
// inspects components in the TSX module.
export type TabId = "search" | "updates" | "news" | "appimages";

export const TABS: ReadonlyArray<{ id: TabId; label: string; key: string }> = [
  { id: "search", label: "Search", key: "1" },
  { id: "updates", label: "Updates", key: "2" },
  { id: "news", label: "News", key: "3" },
  { id: "appimages", label: "AppImages", key: "4" },
];
