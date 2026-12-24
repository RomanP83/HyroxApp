"use client";

// ============================================================================
// A number inside a ring: the share of something, read before the number is.
//
// The arc draws itself in once, after mount, and starts at the top. The value
// is always there as text; the ring is decoration to a screen reader.
// ============================================================================
import { useEffect, useState } from "react";

interface Props {
  /** How much of the ring is filled, 0 to 1. Null draws the empty track. */
  share: number | null;
  color: string;
  value: string;
  /** Set small behind the value: "/6", "d". */
  unit?: string;
  /** A tick on the track, 0 to 1 — where a limit sits. */
  mark?: number;
}

const R = 43;
const LENGTH = 2 * Math.PI * R;

export function Ring({ share, color, value, unit, mark }: Props) {
  const filled = share == null ? 0 : Math.min(1, Math.max(0, share));
  const [drawn, setDrawn] = useState(0);
  useEffect(() => {
    const frame = requestAnimationFrame(() => setDrawn(filled));
    return () => cancelAnimationFrame(frame);
  }, [filled]);

  return (
    <span className="relative block aspect-square w-full">
      <svg viewBox="0 0 100 100" className="h-full w-full -rotate-90" aria-hidden="true">
        <circle cx={50} cy={50} r={R} fill="none" strokeWidth={6} className="ring-track" />
        {filled > 0 && (
          <circle
            cx={50}
            cy={50}
            r={R}
            fill="none"
            strokeWidth={6}
            stroke={color}
            strokeDasharray={LENGTH}
            strokeDashoffset={LENGTH * (1 - drawn)}
            className="ring-arc"
          />
        )}
        {mark != null && (
          <line
            x1={50 + R - 4.5}
            x2={50 + R + 4.5}
            y1={50}
            y2={50}
            stroke="#ffffff"
            strokeWidth={1.75}
            transform={`rotate(${mark * 360} 50 50)`}
          />
        )}
      </svg>
      <span className="absolute inset-0 flex items-center justify-center">
        <span className="font-mono text-[clamp(1.375rem,6.4vw,1.875rem)] font-bold leading-none tracking-tight text-chalk">
          {value}
          {unit && <span className="ml-0.5 text-[0.55em] font-bold text-ash">{unit}</span>}
        </span>
      </span>
    </span>
  );
}
