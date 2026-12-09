// BrandMark — pakmap's logogram: isometric package cube + search lens
// in emerald (#22c55e) and Arch sky (#38bdf8). Deliberately geometric +
// thick so it reads at 20px in the header AND at 512px as the window icon.
// The inline SVG (UI) and the generated PNG icon set
// (gui/src-tauri/icons/*, rendered from pakmap-logo.svg) share the geometry.
export function BrandMark({ size = 20 }: { size?: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 64 64"
      aria-hidden="true"
      focusable="false"
    >
      <defs>
        <linearGradient id="pm-bg" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#0f172a" />
          <stop offset="100%" stopColor="#070b14" />
        </linearGradient>
        <linearGradient id="pm-top" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor="#4ade80" />
          <stop offset="100%" stopColor="#22c55e" />
        </linearGradient>
        <linearGradient id="pm-right" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="#38bdf8" />
          <stop offset="100%" stopColor="#0284c7" />
        </linearGradient>
      </defs>
      <rect x="1" y="1" width="62" height="62" rx="15" fill="url(#pm-bg)" />
      <rect
        x="1.75"
        y="1.75"
        width="60.5"
        height="60.5"
        rx="14.25"
        fill="none"
        stroke="#1e293b"
        strokeWidth="1.5"
      />
      <path d="M30 11.5 L46.5 21 L30 30.5 L13.5 21 Z" fill="url(#pm-top)" />
      <path d="M13.5 21 L30 30.5 L30 49 L13.5 39.5 Z" fill="#16a34a" />
      <path d="M30 30.5 L46.5 21 L46.5 39.5 L30 49 Z" fill="url(#pm-right)" />
      <path
        d="M23.5 17.2 L36.5 24.8"
        stroke="#080d17"
        strokeOpacity="0.32"
        strokeWidth="2"
        strokeLinecap="round"
      />
      <path
        d="M13.5 21 L30 30.5 L46.5 21 M30 30.5 L30 49"
        fill="none"
        stroke="#080d17"
        strokeWidth="1.6"
        strokeLinejoin="round"
      />
      <circle cx="43.5" cy="43.5" r="10.8" fill="#080d17" />
      <circle
        cx="43.5"
        cy="43.5"
        r="7.4"
        fill="#0b1324"
        stroke="#38bdf8"
        strokeWidth="3.2"
      />
      <circle cx="41.2" cy="41.2" r="2.1" fill="#22c55e" />
      <path
        d="M49.2 49.2 L54 54"
        stroke="#38bdf8"
        strokeWidth="3.8"
        strokeLinecap="round"
      />
    </svg>
  );
}
