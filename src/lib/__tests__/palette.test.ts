import { describe, it, expect } from "vitest";
import config from "../../../tailwind.config";
import { PALETTE } from "../format";

const colors = config.theme!.extend!.colors as Record<string, string>;

const luminance = (hex: string) => {
  const [r, g, b] = [1, 3, 5]
    .map((i) => parseInt(hex.slice(i, i + 2), 16) / 255)
    .map((c) => (c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (a: string, b: string) => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
};

describe("the palette", () => {
  it("is the same in Tailwind and in TypeScript", () => {
    for (const name of ["lane", "flame", "amber", "go", "stop", "run", "bone", "ash", "smoke"] as const)
      expect(PALETTE[name], name).toBe(colors[name]);
    expect(PALETTE.ink).toBe(colors.chalk);
    expect(PALETTE.rule).toBe(colors.edge);
  });

  it("keeps every text colour readable on every surface", () => {
    for (const text of ["chalk", "bone", "ash", "smoke", "flame", "amber", "go", "run"])
      for (const surface of ["floor", "lane", "rack", "well"])
        expect(contrast(colors[text], colors[surface]), `${text} on ${surface}`).toBeGreaterThanOrEqual(4.5);
  });

  it("keeps the dark ink readable on the bright fills", () => {
    for (const fill of ["chalk", "go", "amber", "flame", "run"])
      expect(contrast(colors.lane, colors[fill]), `lane on ${fill}`).toBeGreaterThanOrEqual(4.5);
  });
});
