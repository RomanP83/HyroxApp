import { describe, it, expect } from "vitest";
import {
  TRACKER_SESSIONS,
  generatePlan,
  initialAthleteState,
  renderTrackerSession,
  pickPooledSession,
  sessionPool,
  trackerStations,
  wallBallEmomReps,
  type AthleteProfile,
  type AthleteState,
  type GeneratedPlan,
  type PooledType,
} from "../index";
import { DEMO_LIBRARY } from "@/lib/demoLibrary";

const profile = (over: Partial<AthleteProfile> = {}): AthleteProfile =>
  ({
    id: "p",
    division: "open",
    experience_level: "elite",
    five_k_seconds: 1150,
    station_estimates: {},
    training_days_per_week: 6,
    equipment_access: "full_gym",
    ...over,
  }) as AthleteProfile;

const plan = (p: AthleteProfile): GeneratedPlan =>
  generatePlan({ profile: p, state: initialAthleteState(p), library: DEMO_LIBRARY, weeksToRace: 12 });

const sessionsOf = (pl: GeneratedPlan) =>
  pl.phases.flatMap((ph) => ph.weeks.map((w) => ({ ph: ph.phase_type, w }))).flatMap(({ ph, w }) =>
    w.sessions.map((s) => ({ phase: ph, week: w.week_number, s })),
  );

describe("the tracker sessions", () => {
  it("has unique vr_ slugs, a reason and content", () => {
    const slugs = TRACKER_SESSIONS.map((w) => w.slug);
    expect(new Set(slugs).size).toBe(slugs.length);
    for (const w of TRACKER_SESSIONS) {
      expect(w.slug, w.slug).toMatch(/^vr_/);
      expect(w.why.length, w.slug).toBeGreaterThan(30);
      expect(w.lines.length, w.slug).toBeGreaterThan(0);
      expect(w.phases.length, w.slug).toBeGreaterThan(0);
    }
  });

  it("names the stations a session really trains", () => {
    const of = (slug: string) => trackerStations(TRACKER_SESSIONS.find((w) => w.slug === slug)!);
    expect(of("vr_pull_bbj")).toEqual(["sled_pull", "burpee_broad_jump"]);
    // The five-minute EMOM on a station day is an add-on, not its focus.
    expect(of("vr_sv_heavy_sled")).toContain("sled_push");
    expect(of("vr_sv_heavy_sled")).not.toContain("wall_balls");
    expect(of("vr_threshold_10min")).toEqual([]);
  });

  it("renders a rounds header only when there are rounds", () => {
    const cutdown = TRACKER_SESSIONS.find((w) => w.slug === "vr_cutdown")!;
    expect(renderTrackerSession(cutdown)).toEqual(cutdown.lines);
    const pull = TRACKER_SESSIONS.find((w) => w.slug === "vr_pull_bbj")!;
    expect(renderTrackerSession(pull)[0].exercise).toBe("6 rounds");
  });
});

describe("their loads", () => {
  it("names the rulebook's sled weights, sled included", () => {
    const text = JSON.stringify(TRACKER_SESSIONS);
    expect(text).not.toMatch(/"(125|175|78|128) kg"/);
    const line = (slug: string, start: string) =>
      TRACKER_SESSIONS.find((w) => w.slug === slug)!.lines.find((l) => l.exercise.startsWith(start))!.load_by_division;
    expect(line("vr_first_half", "Sled push")).toEqual({ open: "152 kg", pro: "202 kg" });
    expect(line("vr_first_half", "Sled pull")).toEqual({ open: "103 kg", pro: "153 kg" });
    // Heavy means 20-30 % over that, not over a number of its own.
    for (const [start, race] of [["Sled push", { open: 152, pro: 202 }], ["Sled pull", { open: 103, pro: 153 }]] as const) {
      const heavy = line("vr_sv_heavy_sled", start)!;
      for (const div of ["open", "pro"] as const) {
        const [lo, hi] = heavy[div].match(/\d+/g)!.map(Number);
        expect(lo / race[div], `${start} ${div}`).toBeGreaterThan(1.17);
        expect(hi / race[div], `${start} ${div}`).toBeLessThan(1.33);
      }
    }
  });
});

describe("picking from the one library", () => {
  const equal = Object.fromEntries(
    ["ski_erg", "sled_push", "sled_pull", "burpee_broad_jump", "row", "farmers_carry", "sandbag_lunges", "wall_balls"].map((s) => [s, 3]),
  );
  const state = (over: object = {}) =>
    ({ ...initialAthleteState(profile()), station_tiers: equal, ...over }) as unknown as AthleteState;
  const pick = (type: PooledType, weekInPhase: number, over: Partial<Parameters<typeof pickPooledSession>[0]> = {}) =>
    pickPooledSession({
      type,
      profile: profile(),
      state: state(),
      phase: "build",
      position: { weekInPhase, phaseWeeks: 6 },
      stationCosts: {},
      ...over,
    })!;

  it("puts both sources into every pool the core sessions draw from", () => {
    for (const type of ["compromised_run", "station_work", "run_intervals"] as const) {
      for (const phase of ["base", "build", "peak"] as const) {
        const sources = new Set(sessionPool(type, profile(), phase).map((s) => s.source));
        expect(sources, `${type}/${phase}`).toEqual(new Set(["tracker", "catalogue"]));
      }
    }
  });

  it("uses every session once before one comes back", () => {
    for (const type of ["compromised_run", "station_work", "run_intervals"] as const) {
      const size = sessionPool(type, profile(), "build").length;
      const slugs = Array.from({ length: size }, (_, i) => pick(type, i + 1).session.slug);
      expect(new Set(slugs).size, type).toBe(size);
    }
  });

  it("never gives a week the same session twice, with or without a gap", () => {
    for (const st of [state(), state({ station_tiers: { ...equal, sled_push: 1 } })]) {
      for (let week = 1; week <= 6; week++) {
        const two = [0, 1].map((occurrence) =>
          pick("compromised_run", week, { state: st, stationCosts: { sled_push: 40 }, occurrence }).session.slug,
        );
        expect(new Set(two).size, two.join()).toBe(2);
      }
    }
  });

  it("does not bring a session back the week after, whatever stands out", () => {
    const stations = Object.keys(equal);
    for (const weak of [null, ...stations]) {
      for (const mode of ["race", "transition"] as const) {
        const p = profile({ experience_level: "advanced", doubles_per_week: 2 });
        const st = state({ station_tiers: { ...equal, ...(weak ? { [weak]: 1 } : {}) } });
        const pl = generatePlan({ profile: p, state: st, library: DEMO_LIBRARY, weeksToRace: 16, mode });
        let before: string[] = [];
        for (const w of pl.phases.flatMap((ph) => ph.weeks)) {
          const now = w.sessions
            .filter((s) => ["compromised_run", "station_work", "run_intervals"].includes(s.session_type))
            .map((s) => s.blocks.find((b) => b.block_type === "main")!.slug ?? "");
          const at = `${weak} ${mode} week ${w.week_number}: ${now.join()}`;
          expect(new Set(now).size, at).toBe(now.length);
          expect(now.filter((x) => before.includes(x)), at).toEqual([]);
          before = now;
        }
      }
    }
  });

  it("opens the peak with the tracker's race sections, in order", () => {
    const slugs = [1, 2, 3, 4].map((week) => pick("compromised_run", week, { phase: "peak" }).session.slug);
    expect(slugs).toEqual(["vr_second_half", "vr_ski_bbj_80", "vr_compromised_8x1k", "vr_chipper"]);
  });

  it("reads no weakness into equal tiers, and goes after a real gap", () => {
    for (let week = 1; week <= 6; week++) expect(pick("station_work", week).targeted).toBe(false);
    const weak = state({ station_tiers: { ...equal, sled_pull: 1 } });
    const sled = Array.from({ length: 6 }, (_, i) =>
      pick("station_work", i + 1, { state: weak, stationCosts: { sled_pull: 60 } }),
    );
    const hits = (picks: typeof sled) => picks.filter((p) => p.stations.includes("sled_pull")).length;
    const evenly = Array.from({ length: 6 }, (_, i) => pick("station_work", i + 1));
    expect(sled.some((p) => p.targeted)).toBe(true);
    expect(hits(sled)).toBeGreaterThanOrEqual(hits(evenly));
  });

  it("keeps a situational session out unless a weakness names it", () => {
    const slugs = (weaknesses?: string[]) =>
      sessionPool("compromised_run", profile({ weaknesses }), "build").map((s) => s.session.slug);
    expect(slugs()).not.toContain("vr_calf_friendly");
    expect(slugs(["Wade"])).toContain("vr_calf_friendly");
  });

  it("never gives an erg session to a home athlete", () => {
    for (const type of ["compromised_run", "station_work", "run_intervals"] as const) {
      for (const phase of ["base", "build", "peak", "taper"] as const) {
        for (const s of sessionPool(type, profile({ equipment_access: "home_minimal" }), phase)) {
          expect(s.session.needs_erg, s.session.slug).toBeFalsy();
        }
      }
    }
  });
});

describe("planning from the one library", () => {
  it("leaves the levels below to their own catalogue", () => {
    for (const level of ["beginner", "intermediate"] as const) {
      expect(JSON.stringify(plan(profile({ experience_level: level, doubles_per_week: 2 }))), level).not.toContain('"vr_');
    }
  });

  it("mixes both sources into a cycle, from advanced up", () => {
    for (const level of ["advanced", "elite", "world_class"] as const) {
      const p = profile({ experience_level: level });
      const pl = generatePlan({ profile: p, state: initialAthleteState(p), library: DEMO_LIBRARY, weeksToRace: 16 });
      for (const type of ["compromised_run", "station_work", "run_intervals"]) {
        const slugs = sessionsOf(pl)
          .filter(({ s }) => s.session_type === type)
          .map(({ s }) => s.blocks.find((b) => b.block_type === "main")?.slug ?? "");
        expect(slugs.some((x) => x.startsWith("vr_")), `${level}/${type}`).toBe(true);
        expect(slugs.some((x) => /^(cr|sw|ri)_/.test(x)), `${level}/${type}`).toBe(true);
      }
    }
  });

  it("holds a game day in every base week, inside the cap of two hard days", () => {
    for (const w of plan(profile()).phases.find((p) => p.phase_type === "base")!.weeks) {
      expect(w.sessions.some((s) => s.session_type === "compromised_run"), `week ${w.week_number}`).toBe(true);
      const hard = w.sessions.filter((s) =>
        ["run_intervals", "compromised_run", "full_sim", "benchmark"].includes(s.session_type),
      );
      expect(hard.length).toBeLessThanOrEqual(2);
    }
  });

  it("gives a peak week one game day and a quality run", () => {
    for (const level of ["advanced", "elite"] as const) {
      for (const weeksToRace of [12, 16, 20]) {
        const p = profile({ experience_level: level, strength_per_week: 2, doubles_per_week: 2 });
        const pl = generatePlan({ profile: p, state: initialAthleteState(p), library: DEMO_LIBRARY, weeksToRace });
        const weeks = pl.phases.find((ph) => ph.phase_type === "peak")!.weeks;
        const games: string[] = [];
        for (const w of weeks) {
          const at = `${level} ${weeksToRace}w, week ${w.week_number}`;
          const of = (...t: string[]) => w.sessions.filter((s) => t.includes(s.session_type));
          expect(of("compromised_run", "full_sim").length, at).toBe(1);
          // A benchmark is that week's second hard day.
          if (!w.is_deload && !w.is_benchmark_week) expect(of("run_intervals").length, at).toBe(1);
          games.push(of("compromised_run", "full_sim")[0].blocks.find((b) => b.block_type === "main")!.slug!);
        }
        expect(new Set(games).size, games.join()).toBe(games.length);
        expect(games[0]).toBe("vr_second_half");
      }
    }
  });

  it("tells every station-day EMOM its reps, climbing from 15 to 21", () => {
    const p = profile({ experience_level: "advanced" });
    const pl = generatePlan({ profile: p, state: initialAthleteState(p), library: DEMO_LIBRARY, weeksToRace: 20 });
    const reps: number[] = [];
    for (const w of pl.phases.flatMap((ph) => ph.weeks)) {
      for (const b of w.sessions.flatMap((s) => s.blocks)) {
        const emom = (b.content as { exercise: string }[]).some((l) => /^wall balls EMOM, 5 min/i.test(l.exercise));
        const n = b.load_adjustments.wall_ball_emom_reps;
        expect(n != null, b.slug).toBe(emom);
        if (n == null) continue;
        if (w.is_deload) expect(n).toBe(15);
        else reps.push(n);
      }
    }
    expect(reps.length).toBeGreaterThan(4);
    expect(reps).toEqual([...reps].sort((a, b) => a - b));
    expect(Math.min(...reps)).toBe(15);
    expect(Math.max(...reps)).toBe(21);
    // A rebuilt plan that opens in the peak does not fall back to 15.
    const w = TRACKER_SESSIONS.find((x) => x.slug === "vr_sv_race_ski_push_pull")!;
    expect(wallBallEmomReps(w, "peak", { weekInPhase: 1, phaseWeeks: 3 })).toBe(19);
  });

  it("brings no game day into a transition block", () => {
    // The block borrows the base phase; that phase's weekly game day
    // must not come with it — recovery has no compromised running at all.
    const p = profile({ strength_per_week: 2, doubles_per_week: 2 });
    const block = generatePlan({
      profile: p,
      state: initialAthleteState(p),
      library: DEMO_LIBRARY,
      weeksToRace: 20,
      mode: "transition",
      startDate: "2027-02-01",
    });
    const all = sessionsOf(block);
    expect(all.filter(({ s }) => ["compromised_run", "full_sim", "benchmark"].includes(s.session_type))).toEqual([]);
    // Nor the wall-ball EMOM on an easy run; the station days do share.
    expect(JSON.stringify(all)).not.toContain("vr_easy_wb_emom");
    expect(JSON.stringify(all)).toContain("vr_sv_");
  });

  it("pairs legs and upper body in the same week when two strength days are set", () => {
    const pl = plan(profile({ strength_per_week: 2, preferred_strength_days: [1, 3] }));
    let weeksWithTwo = 0;
    for (const { phase, w } of pl.phases.flatMap((ph) => ph.weeks.map((w) => ({ phase: ph.phase_type, w })))) {
      const str = w.sessions.filter((s) => s.session_type === "strength" && s.day_slot === "am").sort((a, b) => a.day_hint - b.day_hint);
      if (phase === "taper") {
        expect(str.length).toBe(1);
        continue;
      }
      if (str.length < 2) continue;
      weeksWithTwo++;
      expect(str.map((s) => s.day_hint)).toEqual([1, 3]);
      const names = str.map((s) => s.blocks.find((b) => b.block_type === "main")?.load_adjustments.variant_name);
      expect(names[1]).toBe("Upper Push-Pull");
      expect(names[0]).not.toBe("Upper Push-Pull");
      // One day carries the jumps, the other the grip work.
      const finishers = str.map((s) => s.blocks.find((b) => b.block_type === "finisher")?.block_id);
      expect(new Set(finishers).size).toBe(2);
    }
    expect(weeksWithTwo).toBeGreaterThan(5);
  });

  it("puts the game day on the pinned weekday", () => {
    const pl = plan(profile({ preferred_game_day: 6, preferred_long_run_day: 7 }));
    for (const w of pl.phases.flatMap((ph) => ph.weeks)) {
      const sim = w.sessions.find((s) => s.session_type === "full_sim");
      const firstGame = sim ?? w.sessions.filter((s) => s.session_type === "compromised_run").sort((a, b) => a.sort_order - b.sort_order)[0];
      if (!firstGame) continue;
      const onSaturday = w.sessions.filter((s) => s.day_hint === 6 && s.day_slot === "am").map((s) => s.session_type);
      expect(onSaturday, `week ${w.week_number}`).toContain(sim ? "full_sim" : "compromised_run");
    }
  });

  it("splits a week's two easy runs", () => {
    for (const experience_level of ["advanced", "elite"] as const) {
      const byWeek = new Map<number, string[]>();
      for (const { week, s } of sessionsOf(plan(profile({ experience_level, doubles_per_week: 2 })))) {
        if (s.session_type !== "run_easy") continue;
        const name = s.blocks.map((b) => b.load_adjustments.variant_name).find(Boolean) ?? "";
        byWeek.set(week, [...(byWeek.get(week) ?? []), name]);
      }
      const twice = [...byWeek.values()].filter((x) => x.length >= 2);
      expect(twice.length, experience_level).toBeGreaterThan(0);
      for (const x of twice) expect(new Set(x.slice(0, 2)).size, x.join()).toBe(2);
    }
  });

  it("is deterministic", () => {
    const p = profile();
    expect(plan(p)).toEqual(plan(p));
  });
});
