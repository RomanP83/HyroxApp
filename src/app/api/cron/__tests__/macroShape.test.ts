// The nightly job's side of the handover: which plans it replaces.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const db: Record<string, unknown> = {};
let calendar: { date: string; type: string; priority: "A"; is_anchor: boolean }[] = [];
const { buildRaceBlock, buildTransitionBlock } = vi.hoisted(() => ({
  buildRaceBlock: vi.fn(async (_o: { startsOn: string; raceDate: string }) => ({ planId: "race", weeksToRace: 11 })),
  buildTransitionBlock: vi.fn(async (_o: { startsOn: string }) => ({ planId: "tr", weeks: 20 })),
}));

function query(result: unknown) {
  const q: Record<string, unknown> = {};
  for (const m of ["select", "eq", "in", "order", "limit", "update", "insert", "gte"]) q[m] = () => q;
  const settled = async () => ({ data: result, error: null });
  q.single = settled;
  q.maybeSingle = settled;
  q.then = (ok: (v: unknown) => unknown, no: (e: unknown) => unknown) => settled().then(ok, no);
  return q;
}
vi.mock("@/lib/supabase/server", () => ({ supabaseAdmin: () => ({ from: (t: string) => query(db[t] ?? null) }) }));
vi.mock("@/lib/engineConfig", async () => {
  const { DEFAULT_TUNING } = await import("@/lib/engine");
  return { loadTuning: async () => DEFAULT_TUNING };
});
vi.mock("@/lib/vacations", () => ({ loadVacations: async () => [] }));
vi.mock("@/lib/garminLoad", () => ({ garminLoadContext: async () => ({ unplanned: [] }) }));
vi.mock("@/lib/seasonCalendar", async (orig) => ({
  ...(await orig<typeof import("@/lib/seasonCalendar")>()),
  loadSeasonRaces: async () => calendar,
}));
vi.mock("@/lib/raceBlock", () => ({ buildRaceBlock }));
vi.mock("@/lib/transitionBlock", () => ({ buildTransitionBlock }));

import { POST } from "../macro/route";

const race = (date: string) => ({ date, type: "Hyrox Open", priority: "A" as const, is_anchor: true });
async function night(at: string, plan: Record<string, unknown>) {
  vi.setSystemTime(new Date(`${at}T03:00:00Z`));
  db.plans = [{ id: "p", profile_id: "a", status: "active", total_weeks: 20, generated_at: `${at}T01:00:00Z`, ...plan }];
  const res = await POST(new Request("http://x/api/cron/macro", { method: "POST" }));
  expect(res.status).toBe(200);
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.stubEnv("CRON_SECRET", "");
  buildRaceBlock.mockClear();
  buildTransitionBlock.mockClear();
  db.athlete_state = {
    acute_load_7d: 0, chronic_load_28d: 0, acwr: 1, station_tiers: {}, strength_modifier: 1,
    pace_zones: { easy_sec_km: 300, race_sec_km: 240, tempo_sec_km: 246, interval_sec_km: 224 },
  };
  db.session_logs = [];
  db.athlete_profiles = { id: "a" };
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllEnvs();
});

describe("nightly block shape", () => {
  const transition = { kind: "transition", starts_on: "2027-02-01", race_date: "2027-06-21" };

  it("does not end the recovery the night a race is entered", async () => {
    calendar = [race("2027-04-24")];
    await night("2027-02-03", transition);
    expect(buildRaceBlock).not.toHaveBeenCalled();
  });

  it("starts the race cycle on the handover Monday", async () => {
    calendar = [race("2027-04-24")];
    await night("2027-02-08", transition);
    expect(buildRaceBlock).toHaveBeenCalledOnce();
    expect(buildRaceBlock.mock.calls[0][0]).toMatchObject({ startsOn: "2027-02-08", raceDate: "2027-04-24" });
  });

  it("turns a race cycle for a race a year out into a transition block — only if the calendar keeps the race", async () => {
    const far = { kind: "race", starts_on: "2027-02-01", race_date: "2028-01-29" };
    calendar = [];
    await night("2027-02-03", far);
    expect(buildTransitionBlock).not.toHaveBeenCalled();
    calendar = [race("2028-01-29")];
    await night("2027-02-03", far);
    expect(buildTransitionBlock).toHaveBeenCalledOnce();
  });
});
