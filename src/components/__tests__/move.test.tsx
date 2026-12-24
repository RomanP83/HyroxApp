import { PALETTE } from "@/lib/format";
import { describe, it, expect } from "vitest";
import { renderToStaticMarkup } from "react-dom/server";
import type { GeneratedSession } from "@/lib/engine";
import { SessionCard } from "../SessionCard";

const session: GeneratedSession = {
  day_hint: 2,
  day_slot: "am",
  session_type: "run_intervals",
  title: "Threshold / VO₂max Intervals",
  planned_duration_min: 55,
  intensity_rpe_target: 8,
  sort_order: 0,
  blocks: [],
};

const render = (props: Parameters<typeof SessionCard>[0]) =>
  renderToStaticMarkup(<SessionCard {...props} />);

describe("the session card", () => {
  it("marks what the day demands, in colour and in words", () => {
    const html = render({ session, onLog: () => undefined });
    expect(html).toContain("Hard");
    expect(html).toContain(PALETTE.flame); // the effort rail
    const aerobic = render({
      session: { ...session, session_type: "long_run", title: "Long Run" },
      onLog: () => undefined,
    });
    expect(aerobic).toContain("Aerobic");
    expect(aerobic).toContain(PALETTE.run);
  });

  it("spends the accent on one card only — the session you are standing in", () => {
    // Six filled buttons in a week is six focal points, which is none.
    expect(render({ session, onLog: () => undefined, focal: true })).toContain("btn-primary");
    expect(render({ session, onLog: () => undefined })).not.toContain("btn-primary");
  });

  it("keeps the move control out of the collapsed row", () => {
    // It lives inside the opened card: a "Move" under every collapsed session
    // is furniture in a list you scan for today. e2e/demo.spec.ts drives the
    // opened state in a browser.
    const html = render({ session, onLog: () => undefined, onMove: () => undefined });
    expect(html).not.toContain("Move this session to another day of the week");
  });

  it("never offers to move a rest day", () => {
    const html = render({
      session: { ...session, session_type: "rest", title: "Rest" },
      onMove: () => undefined,
    });
    expect(html).not.toContain("Move this session to another day of the week");
  });
});

describe("the variant note on non-run sessions", () => {
  it("shows a strength variant's name, reason and its Verona origin", () => {
    const html = renderToStaticMarkup(
      <SessionCard
        defaultOpen
        session={{
          ...session,
          session_type: "strength",
          title: "Strength",
          blocks: [
            {
              block_id: "vr_strength_b",
              slug: "vr_strength_b",
              block_type: "main",
              station: null,
              content: [{ exercise: "Pull: lat pulldown" }],
              sort_order: 0,
              load_adjustments: {
                division: "open",
                variant_name: "Strength B · Upper Body Pull & Push",
                variant_why: "Pulling and grip strength for the SkiErg and the sled pull.",
                collection_original: "Strength B · Oberkörper / Zug & Druck",
              },
            },
          ],
        }}
        onLog={() => undefined}
      />,
    );
    expect(html).toContain('data-testid="variant-note"');
    expect(html).toContain("Strength B · Upper Body Pull &amp; Push:");
    expect(html).toContain("Verona plan: Strength B · Oberkörper / Zug &amp; Druck");
  });
});
