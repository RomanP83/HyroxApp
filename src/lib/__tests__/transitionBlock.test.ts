// The rebuild path end to end: what the old plan says, what the new one starts at.
import { beforeEach, describe, expect, it, vi } from "vitest";

const { persistPlan } = vi.hoisted(() => ({
  persistPlan: vi.fn(async (_db: unknown, _meta: { startsOn: string }, _plan: unknown) => "new"),
}));
vi.mock("@/lib/persistPlan", async () => {
  const { DEMO_LIBRARY } = await import("@/lib/demoLibrary");
  return { loadLibrary: async () => DEMO_LIBRARY, persistPlan };
});
vi.mock("@/lib/dayOverrides", () => ({ loadDayOverrides: async () => [] }));
vi.mock("@/lib/vacations", () => ({ loadVacations: async () => [] }));

import type { SupabaseClient } from "@supabase/supabase-js";
import { initialAthleteState, TRANSITION_MODULES, type AthleteProfile, type GeneratedPlan } from "@/lib/engine";
import { rebasePlan } from "../rebasePlan";
import { buildTransitionBlock } from "../transitionBlock";

const profile = {
  id: "a",
  division: "open",
  experience_level: "advanced",
  station_estimates: {},
  training_days_per_week: 6,
  equipment_access: "full_gym",
  workout_collection: "verona",
} as unknown as AthleteProfile;
const state = initialAthleteState(profile);

const M = TRANSITION_MODULES;
const db: Record<string, unknown> = {
  plan_weeks: [M.reset, M.reintroduction, M.reload, M.offseason].map((m, i) => ({
    week_number: i + 1,
    weekly_goal: `${m.name}. ${m.focus}`,
  })),
  athlete_profiles: profile,
  athlete_state: { ...state, profile_id: "a" },
};
const client = {
  from: (table: string) => {
    const q: Record<string, unknown> = {};
    for (const m of ["select", "eq", "order", "limit", "insert"]) q[m] = () => q;
    const settled = async () => ({ data: db[table] ?? null, error: null });
    q.single = settled;
    q.maybeSingle = settled;
    q.then = (ok: (v: unknown) => unknown, no: (e: unknown) => unknown) => settled().then(ok, no);
    return q;
  },
} as unknown as SupabaseClient;

const plan = (kind: string) => ({ id: "old", profile_id: "a", kind, starts_on: "2027-02-01", race_date: "2027-06-21" });

describe("rebuilding a transition block", () => {
  beforeEach(() => persistPlan.mockClear());

  it.each([
    ["2027-02-03", "2027-02-01", "reset"],
    ["2027-02-08", "2027-02-08", "reintroduction"],
    ["2027-02-17", "2027-02-15", "reload"],
    ["2027-02-22", "2027-02-22", "offseason"],
  ])("on %s it starts at %s with %s", async (today, startsOn, module) => {
    db.plans = plan("transition");
    const block = await buildTransitionBlock({ supabase: client, profile, state, startsOn, today });
    expect(block.first_module).toBe(module);
    const written = persistPlan.mock.calls[0][2] as GeneratedPlan;
    expect(written.phases[0].weeks[0].weekly_goal).toMatch(new RegExp(`^${M[module as keyof typeof M].name}`));
  });

  it("starts at the reset after a race", async () => {
    db.plans = plan("race");
    const block = await buildTransitionBlock({
      supabase: client, profile, state, startsOn: "2027-02-01", today: "2027-01-31",
    });
    expect(block.first_module).toBe("reset");
  });

  it("does not pull a waiting block into the race week when a setting changes", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2027-01-31T12:00:00Z"));
    db.plans = plan("transition");
    await rebasePlan(client, "old", "week shape changed");
    vi.useRealTimers();
    expect(persistPlan.mock.calls[0][1].startsOn).toBe("2027-02-01");
    expect((persistPlan.mock.calls[0][2] as GeneratedPlan).phases[0].weeks[0].weekly_goal).toMatch(/^Reset/);
  });
});
