import type { Config } from "tailwindcss";

// ============================================================================
// Night — the app's dark design (docs/design.md). Slate panels on a ground
// that falls from slate to near black, white for the work and for everything
// you can press, and signal colours that each mean one thing:
//
//   white  the work, and the fill of everything you can press
//   red    hard work, targets and gaps still open, errors
//   blue   running and load — and, as an interaction colour, links and focus
//   green  done, and targets already met — nothing else
//   orange HYROX station work, and the engine's attention notes
//
// The token NAMES are the app's own (floor, lane, chalk …) so components keep
// their meaning. `lane` stays opaque: it is also the ink on white fills.
// Every text colour clears 4.5:1 on lane and on rack.
// ============================================================================
const config: Config = {
  content: ["./src/**/*.{ts,tsx}"],
  theme: {
    extend: {
      colors: {
        // ── Surfaces ───────────────────────────────────────────────────────
        /** The ground, at the foot of the page. globals.css lights its top. */
        floor: "#101518",
        /** Panel slate — cards, sheets, and the ink on a white fill. */
        lane: "#1e262b",
        /** Raised panel — panels nested inside a panel, hovers, set rows. */
        rack: "#283238",
        /** Sunk — inputs, and the empty part of a track or ring. */
        well: "#12181b",

        // ── Ink ────────────────────────────────────────────────────────────
        chalk: "#ffffff", // primary text, pressable fills
        bone: "#c6ced3", // secondary text, labels
        ash: "#a3aeb5", // meta lines, dimmed days
        smoke: "#919da4", // the quietest text

        // ── Signals ────────────────────────────────────────────────────────
        /** Red: hard work, targets, open gaps. */
        flame: "#ff6b5e",
        /** Orange: HYROX station work, and an engine note to read. */
        amber: "#ffa04a",
        /** Green: done, and targets already met. */
        go: "#1fe08f",
        /** Error and over the line — the same red as a target still open. */
        stop: "#ff6b5e",
        /** Blue: running and load, links, the focus ring. */
        run: "#4db1ff",
        /** Done wash: the ground of a set that has been ticked. */
        wash: "#1a3a33",

        /** Rules, usable as a fill too (sheet handle, gauge ends). */
        edge: "#333f46",
        "edge-strong": "#66747d",
      },
      borderColor: {
        DEFAULT: "#333f46",
      },
      fontFamily: {
        sans: ["var(--font-ui)", "Barlow", "Segoe UI", "system-ui", "sans-serif"],
        // Titles and every number: the same face, bold, tabular.
        display: ["var(--font-ui)", "Barlow", "Segoe UI", "system-ui", "sans-serif"],
        mono: ["var(--font-ui)", "Barlow", "Segoe UI", "system-ui", "sans-serif"],
      },
      fontSize: {
        micro: ["0.75rem", { lineHeight: "1.05rem", letterSpacing: "0.04em" }], // 12
        meta: ["0.8125rem", { lineHeight: "1.2rem" }], // 13 — label
        base: ["0.9375rem", { lineHeight: "1.45rem" }], // 15 — body small
        lead: ["1rem", { lineHeight: "1.5rem" }], // 16 — body
        h3: ["1.0625rem", { lineHeight: "1.4rem" }], // 17 — title
        h2: ["1.375rem", { lineHeight: "1.65rem", letterSpacing: "-0.01em" }], // 22 — headline
        h1: ["clamp(1.75rem, 6vw, 2.25rem)", { lineHeight: "1.1", letterSpacing: "-0.015em" }], // display
        clock: ["clamp(2.5rem, 11vw, 3.5rem)", { lineHeight: "1", letterSpacing: "-0.02em" }], // number n1
      },
      borderRadius: {
        control: "12px", // inputs, chips, nav items (buttons are pills)
        panel: "16px", // panels, folds
        stage: "24px", // sheets, the tab bar
      },
      boxShadow: {
        // The one lift: what is happening today.
        lift: "inset 0 1px 0 rgba(255,255,255,.10), 0 18px 40px -18px rgba(0,0,0,.75)",
        sheet: "0 -20px 60px -20px rgba(0,0,0,.8)",
      },
      keyframes: {
        "fade-up": {
          "0%": { opacity: "0", transform: "translateY(6px)" },
          "100%": { opacity: "1", transform: "translateY(0)" },
        },
        "pop-in": {
          "0%": { opacity: "0", transform: "scale(0.96)" },
          "100%": { opacity: "1", transform: "scale(1)" },
        },
        shimmer: {
          "0%": { backgroundPosition: "-400px 0" },
          "100%": { backgroundPosition: "400px 0" },
        },
      },
      animation: {
        "fade-up": "fade-up 0.22s cubic-bezier(0.23, 1, 0.32, 1) both",
        "pop-in": "pop-in 0.18s cubic-bezier(0.23, 1, 0.32, 1) both",
        shimmer: "shimmer 1.4s linear infinite",
      },
    },
  },
  plugins: [],
};

export default config;
