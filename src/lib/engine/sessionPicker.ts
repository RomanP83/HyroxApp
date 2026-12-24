// ============================================================================
// One library: which session a slot gets, out of everything the app has.
//
// For the performance levels the levelled catalogues (compromisedSessions,
// stationSessions, intervalSessions, runVariants) and the tracker's sessions
// (trackerSessions) are ONE pool per session type and phase. The levels below
// keep to their own catalogue.
//
// Two rules choose from a pool:
//   - Nothing stands out: walk the pool in its own order, one step a week, so
//     nothing comes back before everything has been used once. A second session
//     of the same type in a week takes the one half a pool further on.
//   - A real gap (a station behind the others, a measured split, a weakness the
//     athlete named): the sessions that train it go first, least used first.
//     Which station a week goes after is apportioned by what each one costs —
//     the same schedule the catalogues use (stationFocus.ts).
//
// Deterministic: same profile, state and week, same session.
// ============================================================================

import { trainedStations, standoutStation, type CatalogueSession } from "./catalogue";
import { COMPROMISED_SESSIONS } from "./compromisedSessions";
import { INTERVAL_SESSIONS } from "./intervalSessions";
import { RUN_VARIANTS, ergOffloadVariant, pickVariant, type SessionVariant, type VariantPick } from "./runVariants";
import { STATION_SESSIONS } from "./stationSessions";
import { weightedStationOrder } from "./stationFocus";
import { TRACKER_SESSIONS, trackerStations, type TrackerSession } from "./trackerSessions";
import { PERFORMANCE_LEVELS } from "./constants";
import type { AthleteProfile, AthleteState, ExperienceLevel, PhaseType, Station } from "./types";

export type PooledType = "compromised_run" | "station_work" | "run_intervals";

const CATALOGUES: Record<PooledType, CatalogueSession[]> = {
  compromised_run: COMPROMISED_SESSIONS,
  station_work: STATION_SESSIONS,
  run_intervals: INTERVAL_SESSIONS,
};

export type PooledSession =
  | { source: "tracker"; session: TrackerSession; stations: Station[] }
  | { source: "catalogue"; session: CatalogueSession; stations: Station[] };

export type SessionPick = PooledSession & {
  /** Chosen for a gap that stands out, not by its turn. */
  targeted: boolean;
};

export interface PhasePosition {
  weekInPhase: number;
  phaseWeeks: number;
  isDeload?: boolean;
  /** A transition block borrows the base phase; it is not a race cycle. */
  transition?: boolean;
}

export const isPerformanceLevel = (level: ExperienceLevel): boolean => PERFORMANCE_LEVELS.includes(level);

const wordsOf = (profile: AthleteProfile) => (profile.weaknesses ?? []).map((w) => w.toLowerCase());
const hasErg = (profile: AthleteProfile) => profile.equipment_access !== "home_minimal";
const names = (s: SessionVariant, words: string[]) =>
  (s.keywords ?? []).some((k) => words.some((w) => w.includes(k)));

/**
 * How many repeats a session that trains the gap is worth over a fresh one that
 * does not: twice in a phase, not a third time — and never two weeks running.
 */
const GAP_WEIGHT = 1.5;

/** Tracker and catalogue sessions for a slot, in the order they are walked. */
export function sessionPool(type: PooledType, profile: AthleteProfile, phase: PhaseType): PooledSession[] {
  const words = wordsOf(profile);
  const tracker: PooledSession[] = TRACKER_SESSIONS.filter(
    (s) =>
      s.session_type === type &&
      s.phases.includes(phase) &&
      (!s.needs_erg || hasErg(profile)) &&
      (!s.situational || names(s, words)),
  ).map((session) => ({ source: "tracker", session, stations: trackerStations(session) }));
  const catalogue: PooledSession[] = CATALOGUES[type]
    .filter((s) => s.level === profile.experience_level && s.phase === phase && (!s.needs_erg || hasErg(profile)))
    .map((session) => ({ source: "catalogue", session, stations: trainedStations(session) }));

  // Peak game days are the race itself in parts, in the order the tracker
  // builds them up; the catalogue's follow once those are through.
  if (type === "compromised_run" && phase === "peak") return [...tracker, ...catalogue];
  // Everywhere else they take turns.
  const out: PooledSession[] = [];
  for (let i = 0; i < Math.max(tracker.length, catalogue.length); i++) {
    if (tracker[i]) out.push(tracker[i]);
    if (catalogue[i]) out.push(catalogue[i]);
  }
  return out;
}

export function pickPooledSession(opts: {
  type: PooledType;
  profile: AthleteProfile;
  state: AthleteState;
  phase: PhaseType;
  position: PhasePosition;
  /** Seconds each station costs this athlete (raceModel.stationCosts). */
  stationCosts: Partial<Record<Station, number>>;
  /** How many of this type came before it in the week. */
  occurrence?: number;
}): SessionPick | null {
  const { type, profile, state, phase, position, stationCosts, occurrence = 0 } = opts;
  const pool = sessionPool(type, profile, phase);
  if (!pool.length) return null;

  // Race week is fixed from the race backwards, so its session is the same
  // however long the taper is. The taper sharpens; it chases no weakness.
  if (phase === "taper") {
    const fromRace = Math.max(0, position.phaseWeeks - position.weekInPhase);
    return { ...pool[turn(fromRace, occurrence, pool.length)], targeted: false };
  }

  const words = wordsOf(profile);
  const named = (s: PooledSession) =>
    s.stations.some((st) => words.some((w) => w.includes(st.replace(/_/g, " ")))) ||
    (s.source === "tracker" && names(s.session, words));
  const measured = Object.keys(state.measured_station_seconds ?? {}).length > 0;
  const uneven = standoutStation(state.station_tiers) != null || measured;
  const served = [...new Set(pool.flatMap((s) => s.stations))];
  const schedule = uneven && served.length ? weightedStationOrder(served, stationCosts, position.phaseWeeks) : [];

  // What a week goes after: a weakness in the athlete's own words every second
  // week, the scheduled station otherwise.
  const wanted = (week: number): ((s: PooledSession) => boolean) | null => {
    if (week % 2 === 1 && pool.some(named)) return named;
    const focus = schedule.length ? schedule[(week - 1) % schedule.length] : null;
    return focus ? (s) => s.stations.includes(focus) : null;
  };
  if (!pool.some(named) && !schedule.length) {
    return { ...pool[turn(position.weekInPhase - 1, occurrence, pool.length)], targeted: false };
  }

  // Replayed from the start of the phase, so "least used" needs no stored
  // history and a rebuilt plan comes out the same. Every week is replayed with
  // the seats its type usually has, not the ones this week happens to have:
  // otherwise a week with one game day would count the past differently from a
  // week with two, and repeat what the week before just did.
  const seats = type === "compromised_run" ? 2 : 1;
  const used = pool.map(() => 0);
  let lastWeek = new Set<number>();
  for (let week = 1; ; week++) {
    const goal = wanted(week);
    const last = week >= position.weekInPhase;
    const thisWeek = new Set<number>();
    for (let n = 0; n < Math.max(2, occurrence + 1); n++) {
      let best = 0;
      let bestScore = Infinity;
      pool.forEach((s, i) => {
        const score = (goal?.(s) ? 0 : GAP_WEIGHT) + used[i] + (thisWeek.has(i) ? 1000 : lastWeek.has(i) ? 100 : 0);
        // A seat beyond the usual comes from the far end, clear of next week's.
        if (score < bestScore || (n >= seats && score === bestScore)) [best, bestScore] = [i, score];
      });
      // An unusual second seat counts as recent, not as used: most weeks do not
      // have it, and the rotation must not skip what it would have taken.
      if (n < seats) used[best] += 1;
      thisWeek.add(best);
      if (last && n === occurrence) return { ...pool[best], targeted: Boolean(goal?.(pool[best])) };
    }
    lastWeek = thisWeek;
  }
}

/** The pool index for a week, a second session in it half a pool further on. */
function turn(week: number, occurrence: number, size: number): number {
  return (week + occurrence * Math.max(1, Math.floor(size / 2))) % size;
}

const LONG_RUNS: Record<PhaseType, string[]> = {
  base: ["lr_flat_steady", "lr_rolling_hills"],
  build: ["lr_progression", "lr_rolling_hills", "lr_flat_steady"],
  peak: ["vr_long_wallballs", "lr_progression", "vr_long_race_finish", "lr_flat_steady"],
  taper: ["lr_flat_steady"],
};

const variantBySlug = (slug: string): SessionVariant =>
  [...RUN_VARIANTS, ...TRACKER_SESSIONS].find((v) => v.slug === slug)!;

/** The long run of the week. A deload keeps it flat, whatever its turn. */
export function pickLongRun(profile: AthleteProfile, phase: PhaseType, position: PhasePosition): VariantPick {
  if (position.isDeload) return { variant: variantBySlug("lr_flat_steady"), targeted: false, pool: 1 };
  return pickVariant(LONG_RUNS[phase].map(variantBySlug), {
    sessionType: "long_run",
    phase,
    weekNumber: position.weekInPhase,
    equipment: profile.equipment_access,
    weaknesses: profile.weaknesses ?? undefined,
  })!;
}

/**
 * The easy runs of the week, not the same one twice. The second
 * session of a double day goes to the erg or bike first (it is the volume that
 * would otherwise be paid for in the shins); one easy run a week carries the
 * wall-ball EMOM — in a race cycle only, not while recovering from one.
 */
export function pickEasyRun(
  profile: AthleteProfile,
  phase: PhaseType,
  position: PhasePosition,
  slot: { day_slot: "am" | "pm" },
  occurrence: number,
  count: number,
): VariantPick {
  const pick = (v: SessionVariant): VariantPick => ({ variant: v, targeted: false, pool: 1 });
  const emom = phase !== "taper" && !position.transition && !position.isDeload;
  // With one easy run a week it takes every second one.
  if (emom && (count > 1 ? occurrence === 1 : position.weekInPhase % 2 === 0)) {
    return pick(variantBySlug("vr_easy_wb_emom"));
  }
  const offload = ergOffloadVariant();
  if (offload && slot.day_slot === "pm" && occurrence === 0 && hasErg(profile) && phase !== "taper") return pick(offload);
  const plain = ["er_soft_surface", "er_shakeout_strides"].map(variantBySlug);
  return pick(plain[(position.weekInPhase + occurrence) % plain.length]);
}
