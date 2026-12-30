import { SITE } from "@/lib/site";

type LogoProps = {
  showWordmark?: boolean;
  iconClassName?: string;
  href?: string;
};

export function Logo({
  showWordmark = true,
  iconClassName = "h-7 w-7",
  href = "#top",
}: LogoProps) {
  const mark = (
    <svg
      viewBox="0 0 64 64"
      aria-hidden="true"
      className={`${iconClassName} shrink-0`}
    >
      <defs>
        <linearGradient id="lp-bg" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#131b2e" />
          <stop offset="55%" stopColor="#0b101d" />
          <stop offset="100%" stopColor="#070a13" />
        </linearGradient>
        <linearGradient id="lp-rim" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#3b4f78" stopOpacity="0.9" />
          <stop offset="100%" stopColor="#151e33" stopOpacity="0.9" />
        </linearGradient>
        <linearGradient id="lp-top" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#6ee7b7" />
          <stop offset="100%" stopColor="#10b981" />
        </linearGradient>
        <linearGradient id="lp-left" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#7dd3fc" />
          <stop offset="100%" stopColor="#2563eb" />
        </linearGradient>
        <linearGradient id="lp-right" x1="0" y1="0" x2="0.4" y2="1">
          <stop offset="0%" stopColor="#c4b5fd" />
          <stop offset="100%" stopColor="#7c3aed" />
        </linearGradient>
        <linearGradient id="lp-spark" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#ffffff" />
          <stop offset="100%" stopColor="#bbf7d0" />
        </linearGradient>
      </defs>
      <rect x="2" y="2" width="60" height="60" rx="15" fill="url(#lp-bg)" />
      <rect
        x="2.75"
        y="2.75"
        width="58.5"
        height="58.5"
        rx="14.25"
        fill="none"
        stroke="url(#lp-rim)"
        strokeWidth="1.5"
      />
      <circle
        cx="32"
        cy="32"
        r="22.5"
        fill="none"
        stroke="#334569"
        strokeOpacity="0.42"
        strokeWidth="1"
        strokeDasharray="3 3"
      />
      <path d="M32 10.5 L49.5 20.5 L42.4 24.6 L32 18.6 L21.6 24.6 L14.5 20.5 Z" fill="url(#lp-top)" />
      <path d="M13.5 22.3 L20.8 26.5 L20.8 39.2 L31 45.1 L31 53.3 L13.5 43.2 Z" fill="url(#lp-left)" />
      <path d="M50.5 22.3 L50.5 43.2 L33 53.3 L33 45.1 L43.2 39.2 L43.2 26.5 Z" fill="url(#lp-right)" />
      <path d="M32 23.2 L39.8 38.8 L34.8 36.2 L32 39.2 L29.2 36.2 L24.2 38.8 Z" fill="url(#lp-spark)" />
      <circle cx="32" cy="14.6" r="2.1" fill="#0b101d" />
    </svg>
  );

  if (!showWordmark) {
    return mark;
  }

  return (
    <a
      href={href}
      className="flex items-center gap-2 text-sm font-medium text-foreground transition-colors duration-200 hover:text-accent"
    >
      {mark}
      {SITE.name}
    </a>
  );
}
