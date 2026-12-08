// Pure action resolution shared between DetailPane buttons and the `i` quick
// action hotkey in App.tsx. Kept in lib/ so DetailPane.tsx only exports
// React components (react-refresh/only-export-components).
import type { ConfirmSpec } from "../components/ConfirmDialog";
import type { OpRequest, PackageDto } from "../types";

export function primaryPackageAction(
  merged: PackageDto,
): { req: OpRequest; spec: ConfirmSpec } | null {
  const isRepo = merged.repo !== "aur" && merged.repo !== "flatpak";
  const isAur = merged.repo === "aur";
  const isFlatpak = merged.repo === "flatpak";

  if (isRepo && !merged.installed) {
    return {
      req: { kind: "install_repo", args: { name: merged.name } },
      spec: {
        title: `Install ${merged.name}`,
        body: [
          `Installs ${merged.name} ${merged.version} (pkexec pacman -S --needed --noconfirm).`,
          "The polkit dialog is the confirmation; the transaction runs non-interactively.",
        ],
        confirmLabel: "Install",
      },
    };
  }
  if (isAur && !merged.installed) {
    return {
      req: { kind: "install_aur", args: { name: merged.name } },
      spec: {
        title: `Build & install ${merged.name} (AUR)`,
        body: [
          `Clones ${merged.name}'s PKGBUILD from the AUR, builds with makepkg as your user, then installs: pkexec pacman -U --noconfirm.`,
          "PKGBUILDs run arbitrary shell code during build — review it on aur.archlinux.org before installing. Cancel applies between phases (clone → build → install) only.",
        ],
        danger: true,
        confirmLabel: "Build & install",
      },
    };
  }
  if (isFlatpak) {
    return merged.installed
      ? {
          req: { kind: "remove_flatpak", args: { app_id: merged.name } },
          spec: {
            title: `Remove ${merged.name}`,
            body: [`flatpak remove --user --noninteractive ${merged.name}.`],
            danger: true,
            confirmLabel: "Remove",
          },
        }
      : {
          req: { kind: "install_flatpak", args: { app_id: merged.name } },
          spec: {
            title: `Install ${merged.name}`,
            body: [`flatpak install --user --noninteractive ${merged.name}.`],
            confirmLabel: "Install",
          },
        };
  }
  if (merged.installed) {
    return {
      req: { kind: "remove", args: { name: merged.name } },
      spec: {
        title: `Remove ${merged.name}`,
        body: [
          `Removes ${merged.name} and packages that depend on nothing else it pulled in (pkexec pacman -Rs --noconfirm).`,
          merged.reason === "dependency"
            ? "This was installed as a dependency — removing may cascade."
            : "Removable dependencies go too; your settings files are kept.",
        ],
        danger: true,
        confirmLabel: "Remove",
      },
    };
  }
  return null;
}
