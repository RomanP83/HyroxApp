// ============================================================================
// Fill layer (Implementation Plan §5, Schritt 3)
// Each slot pulls workout_blocks by (session_type, equipment_variant, station
// rotation) and renders loads from the LIVE athlete_state.station_tiers /
// pace_zones — so the same week renders differently once the athlete changes.
// ============================================================================

import type {
  AthleteProfile,
  AthleteState,
  EquipmentVariant,
  PaceZones,
  PhaseType,
  RenderedBlock,
  SessionType,
  Station,
  WorkoutBlock,
} from "./types";
import { STATIONS } from "./types";
import { COMPROMISED_OPENING, compromisedOpeningPace, isRunSession, plannedDistanceKm, runSpec } from "./running";
import { ergOffloadVariant, pickRunVariant, type VariantPick } from "./runVariants";
import { pickStationVariant } from "./stationVariants";

const ERG_LADDER_SLUG = "sv_erg_ladder_wallballs";
import { pickStrengthFinisher, pickStrengthVariant } from "./strengthVariants";
import { pickCompromisedSession, renderCompromised } from "./compromisedSessions";
import { TRACKER_SESSIONS, renderTrackerSession, wallBallEmomReps, type TrackerSession } from "./trackerSessions";
import {
  isPerformanceLevel,
  pickEasyRun,
  pickLongRun,
  pickPooledSession,
  type PhasePosition,
  type SessionPick,
} from "./sessionPicker";
import { VACATION_BLOCKS } from "./vacation";
import { pickStationSession, renderStation } from "./stationSessions";
import { stationCosts } from "./raceModel";
import { runMetresOf, type CatalogueQuery } from "./catalogue";
import { pickIntervalSession, renderInterval } from "./intervalSessions";
import type { SessionSlot } from "./micro";

function variantFor(profile: AthleteProfile): EquipmentVariant {
  return profile.equipment_access === "home_minimal" ? "home" : "gym";
}

/**
 * Single source of truth for the weekly station rotation (A9). Used by plan
 * generation, the adaptive runner, and the demo — keep them from drifting.
 */
export function stationForWeek(weekNumber: number): Station {
  return STATIONS[(weekNumber - 1) % STATIONS.length];
}

/**
 * What the catalogue needs to weight its own pool: the seconds each station is
 * costing this athlete, and where the week sits in its phase.
 */
function catalogueWeighting(
  profile: AthleteProfile,
  state: AthleteState,
  phasePosition?: { weekInPhase: number; phaseWeeks: number },
): Partial<CatalogueQuery> {
  if (!phasePosition) return {};
  const costs: Partial<Record<Station, number>> = {};
  for (const c of stationCosts({
    division: profile.division,
    tiers: state.station_tiers,
    measured: state.measured_station_seconds,
  })) {
    costs[c.station] = c.cost_seconds;
  }
  return { stationCosts: costs, ...phasePosition };
}

/**
 * What the shared pool gives a slot: a session, a run variant, or null where
 * the slot is decided below — other levels, strength, benchmarks.
 */
function pooledFor(
  slot: { session_type: SessionType; day_slot?: SessionSlot["day_slot"] },
  profile: AthleteProfile,
  state: AthleteState,
  weekNumber: number,
  phase: PhaseType,
  phasePosition: PhasePosition | undefined,
  occurrence: number,
  count: number,
): SessionPick | VariantPick | null {
  if (!isPerformanceLevel(profile.experience_level)) return null;
  // A session built outside a plan has no phase around it.
  const position = phasePosition ?? { weekInPhase: weekNumber, phaseWeeks: weekNumber };
  switch (slot.session_type) {
    case "compromised_run":
    case "station_work":
    case "run_intervals":
      return pickPooledSession({
        type: slot.session_type,
        profile,
        state,
        phase,
        position,
        stationCosts: catalogueWeighting(profile, state, position).stationCosts ?? {},
        occurrence,
      });
    case "long_run":
      return pickLongRun(profile, phase, position);
    case "run_easy":
      return pickEasyRun(profile, phase, position, { day_slot: slot.day_slot ?? "am" }, occurrence, count);
    case "full_sim": {
      const variant = TRACKER_SESSIONS.find((s) => s.session_type === "full_sim" && s.phases.includes(phase));
      return variant ? { variant, targeted: false, pool: 1 } : null;
    }
    default:
      return null;
  }
}

/** The tracker session behind a pick, if that is what it is. */
function trackerSessionOf(pick: SessionPick | VariantPick | null): TrackerSession | null {
  if (!pick) return null;
  const slug = "variant" in pick ? pick.variant.slug : pick.source === "tracker" ? pick.session.slug : null;
  return TRACKER_SESSIONS.find((s) => s.slug === slug) ?? null;
}

/** The erg ladder into a hundred wall balls, when wall balls are the weak station. */
function weakWallBallLadder(
  slot: { session_type: SessionType },
  profile: AthleteProfile,
  state: AthleteState,
  library: WorkoutBlock[],
  weekNumber: number,
  phase: PhaseType,
) {
  if (slot.session_type !== "station_work") return null;
  const pick = pickStationVariant({
    sessionType: "station_work",
    phase,
    weekNumber,
    equipment: profile.equipment_access,
    stationTiers: state.station_tiers,
    weaknesses: profile.weaknesses ?? undefined,
  });
  if (!pick?.targeted || pick.variant.slug !== ERG_LADDER_SLUG) return null;
  const block = library.find((b) => (b.slug ?? b.id) === ERG_LADDER_SLUG);
  return block ? { block, variant: pick.variant } : null;
}

/** Which pace zone a session type runs at — one table, in running.ts. */
function paceForSession(state: AthleteState, type: SessionType): number | undefined {
  const spec = runSpec(type);
  return spec ? state.pace_zones[spec.pace_zone] : undefined;
}

/**
 * The running metres a slot's catalogue session prescribes, or null when the
 * slot has no fixed distance.
 *
 * Compromised runs and intervals are written as metres — "5 × 1500 m", "4
 * rounds of 400 m" — and those metres do not move when the slot's duration
 * does. The long run and the easy run carry no distance at all: they run for a
 * time, and duration ÷ pace is the right way to read them.
 *
 * That split is what makes a weekly volume target honest. The catalogue's
 * metres are fixed; only the flexible runs can absorb a target, and something
 * has to know which is which BEFORE the durations are scaled. It can: the
 * catalogue pick depends on level, phase and week, never on duration.
 */
export function fixedRunMetres(
  slot: { session_type: SessionType; planned_duration_min?: number; day_slot?: SessionSlot["day_slot"] },
  profile: AthleteProfile,
  state: AthleteState,
  weekNumber: number,
  phase?: PhaseType,
  phasePosition?: PhasePosition,
  occurrence = 0,
  count = 1,
): number | null {
  if (!phase) return null;
  const query = {
    level: profile.experience_level,
    phase,
    weekNumber,
    equipment: profile.equipment_access,
    stationTiers: state.station_tiers,
    weaknesses: profile.weaknesses ?? undefined,
    ...catalogueWeighting(profile, state, phasePosition),
  };
  // Zero metres is not "fixed at zero": a session written in minutes ("25 min
  // at LT2") prescribes no distance at all, so it reads as duration ÷ pace and
  // stays scalable like a long run. Treating it as fixed froze its duration AND
  // counted it as no running whatsoever.
  const metres = (n: number) => (n > 0 ? n : null);
  if (slot.session_type === "compromised_run" || slot.session_type === "run_intervals") {
    const pooled = pooledFor(slot, profile, state, weekNumber, phase, phasePosition, occurrence, count);
    if (pooled && "session" in pooled) {
      if (pooled.source === "catalogue") return metres(runMetresOf(pooled.session));
      // A tracker session mixes metres and minutes. Its content does not move
      // with the slot either, so its share of the week is read off the planned
      // duration and held there.
      return slot.planned_duration_min
        ? metres(plannedDistanceKm(slot.session_type, slot.planned_duration_min, state.pace_zones) * 1000)
        : null;
    }
  }
  if (slot.session_type === "compromised_run") {
    const chosen = pickCompromisedSession(query);
    return chosen ? metres(runMetresOf(chosen.session)) : null;
  }
  if (slot.session_type === "run_intervals") {
    const chosen = pickIntervalSession(query);
    return chosen ? metres(runMetresOf(chosen.session)) : null;
  }
  // Station work carries no running metres by design, and the long/easy runs
  // carry no metres at all — both answer "nothing fixed here".
  return null;
}

/**
 * The pace a catalogue session is actually run at, and the zone it belongs to.
 *
 * A session type carries one zone, and the interval catalogue spans three: a
 * 25-minute block at LT2 and a set of 400s at 3 k pace both used to display the
 * interval pace, which was wrong for two thirds of the catalogue. Where a
 * session names its own zone, that wins; "mixed" means no single number
 * describes it, and the card is better off showing none than showing one that
 * is wrong.
 */
function paceForCatalogueSession(
  state: AthleteState,
  session: { pace_zone?: keyof PaceZones | "mixed" },
  fallback: number | undefined,
): { pace_sec_km?: number; pace_zone?: keyof PaceZones } {
  if (session.pace_zone === "mixed") return {};
  if (session.pace_zone) {
    return { pace_sec_km: state.pace_zones[session.pace_zone], pace_zone: session.pace_zone };
  }
  return fallback != null ? { pace_sec_km: fallback } : {};
}

interface PickOpts {
  library: WorkoutBlock[];
  sessionType: SessionType;
  blockType: WorkoutBlock["block_type"];
  variant: EquipmentVariant;
  station?: Station | null;
  targetTier?: number;
}

/** Pick the best-matching block: variant + session type, tier proximity, station. */
function pickBlock(opts: PickOpts): WorkoutBlock | undefined {
  const { library, sessionType, blockType, variant, station, targetTier } = opts;
  let candidates = library.filter(
    (b) => b.block_type === blockType && b.session_types.includes(sessionType),
  );
  // Long runs and recovery runs share the library's run blocks; the "long" tag
  // is what separates a 80-minute Zone-2 block from a 6 km shake-out. Typing
  // them apart would mean a new enum value in the seed, which a single-
  // transaction setup.sql cannot do (see migration 0016).
  if (sessionType === "long_run") {
    const runBlocks = library.filter(
      (b) => b.block_type === blockType && b.session_types.includes("run_easy"),
    );
    const long = runBlocks.filter((b) => b.tags.includes("long"));
    candidates = long.length ? long : runBlocks;
  } else if (sessionType === "run_easy") {
    const short = candidates.filter((b) => !b.tags.includes("long"));
    if (short.length) candidates = short;
  }
  // Variant: exact match, else allow gym as universal fallback.
  const variantMatch = candidates.filter((b) => b.equipment_variant === variant);
  if (variantMatch.length) candidates = variantMatch;
  else candidates = candidates.filter((b) => b.equipment_variant === "gym");

  if (station) {
    const stationMatch = candidates.filter((b) => b.station === station);
    if (stationMatch.length) candidates = stationMatch;
  }
  if (!candidates.length) return undefined;

  if (targetTier != null) {
    candidates = [...candidates].sort(
      (a, b) =>
        Math.abs(a.difficulty_tier - targetTier) - Math.abs(b.difficulty_tier - targetTier),
    );
  }
  return candidates[0];
}

function render(
  block: WorkoutBlock,
  profile: AthleteProfile,
  sortOrder: number,
  extras: RenderedBlock["load_adjustments"],
): RenderedBlock {
  return {
    block_id: block.id,
    slug: block.slug,
    block_type: block.block_type,
    station: block.station,
    content: block.content,
    sort_order: sortOrder,
    load_adjustments: extras,
  };
}

/**
 * Fill one session slot with warm-up + main (+ mobility) blocks.
 * weekNumber drives station rotation so different stations surface week to week.
 */
export function fillSession(
  slot: SessionSlot,
  profile: AthleteProfile,
  state: AthleteState,
  library: WorkoutBlock[],
  weekNumber: number,
  /** Which phase the week belongs to — decides which variants are eligible. */
  phase?: PhaseType,
  /**
   * Where this week sits in its phase. The catalogue weights the stations it
   * can actually serve across the phase's weeks, so it needs to know which of
   * them this is. Absent for callers building a session without a plan around
   * it — they fall back to the weekly rotation, as before.
   */
  phasePosition?: PhasePosition,
  /** 0 for the first session of this type in the week, 1 for the second … */
  occurrence = 0,
  /** How many sessions of this type the week holds. */
  count = 1,
): RenderedBlock[] {
  const variant = variantFor(profile);
  const blocks: RenderedBlock[] = [];
  let order = 0;

  if (slot.session_type === "rest") return blocks;
  // On holiday the quality run and the bodyweight day have their own,
  // gym-free content; easy and long runs render as they always do.
  if (slot.vacation && (slot.session_type === "run_intervals" || slot.session_type === "mobility")) {
    const v = VACATION_BLOCKS[slot.session_type];
    blocks.push({
      block_id: v.slug,
      slug: v.slug,
      block_type: "main",
      station: null,
      content: v.content.map((c) => ({ ...c })),
      sort_order: 0,
      load_adjustments: { division: profile.division, variant_name: v.name, variant_why: v.why },
    });
    return blocks;
  }
  // A race day has no prescription to render: the event is the session, and
  // its warm-up belongs to the athlete's own routine, not to the library.
  if (slot.session_type === "race_day") return blocks;
  if (slot.session_type === "mobility") {
    const mob = pickBlock({ library, sessionType: "mobility", blockType: "mobility", variant });
    if (mob) blocks.push(render(mob, profile, order++, { division: profile.division }));
    return blocks;
  }

  // Station rotation: the primary station this week for station_work.
  const rotatedStation = stationForWeek(weekNumber);
  const isStationWork = slot.session_type === "station_work";
  const station = isStationWork ? rotatedStation : undefined;
  const targetTier = station ? state.station_tiers[station] ?? 2 : undefined;
  const pace = paceForSession(state, slot.session_type);

  // The performance levels choose from the whole library: the levelled
  // catalogues and the tracker's sessions in one pool (sessionPicker.ts).
  // Weak wall balls keep their one exception, the erg ladder.
  const pooled =
    phase && !(occurrence === 0 && weakWallBallLadder(slot, profile, state, library, weekNumber, phase))
      ? pooledFor(slot, profile, state, weekNumber, phase, phasePosition, occurrence, count)
      : null;
  const trackerSession = trackerSessionOf(pooled);
  if (phase && pooled && trackerSession) {
    const w = trackerSession;
    const opening =
      pace != null && (slot.session_type === "compromised_run" || slot.session_type === "full_sim")
        ? {
            opening_pace_sec_km: compromisedOpeningPace(pace),
            opening_distance_m: COMPROMISED_OPENING.buffer_distance_m,
            stabilise_distance_m: COMPROMISED_OPENING.stabilise_distance_m,
          }
        : undefined;
    // A tracker session is the whole prescription, warm-up included.
    blocks.push({
      block_id: w.slug,
      slug: w.slug,
      block_type: "main",
      station: w.station ?? null,
      content: renderTrackerSession(w),
      sort_order: order++,
      load_adjustments: {
        division: profile.division,
        ...(pace != null ? { pace_sec_km: pace } : {}),
        ...opening,
        variant_name: w.name,
        variant_why: w.why,
        variant_targeted: pooled.targeted,
        wall_ball_emom_reps: wallBallEmomReps(w, phase, phasePosition),
      },
    });
    if (["station_work", "compromised_run"].includes(slot.session_type)) {
      const mob = pickBlock({ library, sessionType: slot.session_type, blockType: "mobility", variant });
      if (mob) blocks.push(render(mob, profile, order++, { division: profile.division }));
    }
    return blocks;
  }
  const catalogued = pooled && "session" in pooled && pooled.source === "catalogue" ? pooled : null;

  // Warm-up (skip for pure mobility, already handled).
  const wu = pickBlock({ library, sessionType: slot.session_type, blockType: "warmup", variant });
  if (wu) blocks.push(render(wu, profile, order++, { division: profile.division }));

  // Main block. For a run session the variant layer decides the shape of the
  // week (rotation, with every second week aimed at a weakness); the library
  // block it names is used when it is there, otherwise the generic pick stands.
  // Compromised running is prescribed per LEVEL as well as per phase: what a
  // sub-2:00 athlete and a sub-60 athlete do out of a sled is not the same
  // session at a different pace. Those sixty sessions are authored in the
  // engine (compromisedSessions.ts) and seeded into the library under a
  // pinned id, so the block can be named here without looking anything up.
  if (phase && slot.session_type === "compromised_run") {
    const chosen = catalogued ?? pickCompromisedSession({
      level: profile.experience_level,
      phase,
      weekNumber,
      equipment: profile.equipment_access,
      stationTiers: state.station_tiers,
      weaknesses: profile.weaknesses ?? undefined,
      ...catalogueWeighting(profile, state, phasePosition),
    });
    if (chosen) {
      blocks.push({
        // The pinned library id, not the slug: this ends up in
        // session_blocks.block_id, which is a uuid with a foreign key.
        block_id: chosen.session.block_id,
        slug: chosen.session.slug,
        block_type: "main",
        station: chosen.session.station ?? null,
        content: renderCompromised(chosen.session),
        sort_order: order++,
        load_adjustments: {
          division: profile.division,
          // The metres this session actually writes down — see the interval
          // branch: the weekly readout counts the prescription, not a duration.
          ...(runMetresOf(chosen.session) > 0
            ? { run_metres: runMetresOf(chosen.session) }
            : {}),
          ...(pace != null
            ? {
                pace_sec_km: pace,
                opening_pace_sec_km: compromisedOpeningPace(pace),
                opening_distance_m: COMPROMISED_OPENING.buffer_distance_m,
                stabilise_distance_m: COMPROMISED_OPENING.stabilise_distance_m,
              }
            : {}),
          variant_name: chosen.session.name,
          variant_why: chosen.session.why,
          variant_targeted: chosen.targeted,
        },
      });
      return blocks;
    }
  }

  // Station work is levelled the same way, and for the same reason: a beginner
  // learning to keep the hips low behind the sled and a sub-60 athlete pushing
  // 50 m in under 1:15 are not doing one session at two weights. Isolated
  // station work also buys strength endurance without the orthopaedic bill of
  // another run, which is why it survives weeks where a hard run would not.
  // One exception, kept from the station variants: the erg ladder into a
  // hundred wall balls. When the variant picker aims a build week at a weak
  // wall-ball station, that session wins over the levelled catalogue.
  if (phase && isStationWork) {
    // Once a week: a second station day is something else.
    const ladder =
      occurrence === 0 ? weakWallBallLadder(slot, profile, state, library, weekNumber, phase) : null;
    if (ladder) {
      blocks.push(
        render(ladder.block, profile, order++, {
          division: profile.division,
          station_tier: state.station_tiers.wall_balls ?? targetTier,
          variant_name: ladder.variant.name,
          variant_why: ladder.variant.why,
          variant_targeted: true,
        }),
      );
      return blocks;
    }
  }

  if (phase && isStationWork) {
    const chosen = catalogued ?? pickStationSession({
      level: profile.experience_level,
      phase,
      weekNumber,
      equipment: profile.equipment_access,
      stationTiers: state.station_tiers,
      weaknesses: profile.weaknesses ?? undefined,
      ...catalogueWeighting(profile, state, phasePosition),
    });
    if (chosen) {
      const focus = chosen.session.station ?? station;
      blocks.push({
        block_id: chosen.session.block_id,
        slug: chosen.session.slug,
        block_type: "main",
        station: chosen.session.station ?? null,
        content: renderStation(chosen.session),
        sort_order: order++,
        load_adjustments: {
          division: profile.division,
          // The tier of the station this session actually hammers, not of the
          // one the weekly rotation happened to name.
          station_tier: focus ? state.station_tiers[focus] ?? targetTier : targetTier,
          variant_name: chosen.session.name,
          variant_why: chosen.session.why,
          variant_targeted: chosen.targeted,
        },
      });
      return blocks;
    }
  }

  // Threshold and VO2max intervals are the one running session that carries no
  // station work at all: a sled before the reps caps the speed and blurs the
  // target. Levelled the same way as the other catalogues, and for the same
  // reason — three six-minute efforts and eight kilometre reps off thirty
  // seconds are not one session at two paces.
  if (phase && slot.session_type === "run_intervals") {
    const chosen = catalogued ?? pickIntervalSession({
      level: profile.experience_level,
      phase,
      weekNumber,
      equipment: profile.equipment_access,
      stationTiers: state.station_tiers,
      weaknesses: profile.weaknesses ?? undefined,
      ...catalogueWeighting(profile, state, phasePosition),
    });
    if (chosen) {
      blocks.push({
        block_id: chosen.session.block_id,
        slug: chosen.session.slug,
        block_type: "main",
        station: "run",
        content: renderInterval(chosen.session),
        sort_order: order++,
        load_adjustments: {
          division: profile.division,
          // The metres this session actually writes down, so the weekly readout
          // counts the prescription rather than re-deriving it from a duration.
          ...(runMetresOf(chosen.session) > 0
            ? { run_metres: runMetresOf(chosen.session) }
            : {}),
          ...paceForCatalogueSession(state, chosen.session, pace),
          variant_name: chosen.session.name,
          variant_why: chosen.session.why,
          variant_targeted: chosen.targeted,
        },
      });
      return blocks;
    }
  }

  let picked: VariantPick | null = null;
  let main: WorkoutBlock | undefined;
  if (
    phase &&
    (isRunSession(slot.session_type) ||
      slot.session_type === "station_work" ||
      slot.session_type === "strength")
  ) {
    const query = {
      sessionType: slot.session_type,
      phase,
      weekNumber,
      equipment: profile.equipment_access,
      stationTiers: state.station_tiers,
      weaknesses: profile.weaknesses ?? undefined,
      ...catalogueWeighting(profile, state, phasePosition),
    };
    // Ergometer offloading, made real rather than mentioned. The PM session of
    // a double day is the week's extra aerobic volume — exactly the kilometres
    // that would otherwise be paid for in Achilles and shin loading — so it is
    // the one that moves onto the erg or bike. It is also the only easy run in
    // the week whose slot the athlete did not choose, which makes it the
    // honest place to put the offload instead of overruling a chosen run.
    const ergOffload =
      slot.session_type === "run_easy" &&
      slot.day_slot === "pm" &&
      profile.equipment_access !== "home_minimal";

    const offload = ergOffload ? ergOffloadVariant() : null;
    picked = pooled && "variant" in pooled
      ? pooled
      : offload
        ? { variant: offload, targeted: false, pool: 1 }
        : isRunSession(slot.session_type)
          ? pickRunVariant(query)
          : slot.session_type === "strength"
            ? pickStrengthVariant(query, occurrence, count)
            : pickStationVariant(query);
    // The demo library carries the slug as its id; the database has both.
    main = picked
      ? library.find((b) => (b.slug ?? b.id) === picked!.variant.slug)
      : undefined;
    if (!main) picked = null;
  }
  main ??= pickBlock({
    library,
    sessionType: slot.session_type,
    blockType: "main",
    variant,
    station,
    targetTier,
  });
  if (main) {
    // A6: strength sessions carry the live calibration multiplier so the UI
    // can render the adjusted loads the engine promised.
    const strengthMod =
      slot.session_type === "strength" && state.strength_modifier !== 1
        ? state.strength_modifier
        : undefined;
    // Coming out of a station the first 400 m carry a buffer on the flat split,
    // and the first 200 m are for breathing — not for making up time.
    const compromised =
      pace != null && (slot.session_type === "compromised_run" || slot.session_type === "full_sim")
        ? {
            opening_pace_sec_km: compromisedOpeningPace(pace),
            opening_distance_m: COMPROMISED_OPENING.buffer_distance_m,
            stabilise_distance_m: COMPROMISED_OPENING.stabilise_distance_m,
          }
        : undefined;
    blocks.push(
      render(main, profile, order++, {
        division: profile.division,
        station_tier: targetTier,
        pace_sec_km: pace,
        strength_modifier: strengthMod,
        ...compromised,
        variant_name: picked?.variant.name,
        variant_why: picked?.variant.why,
        variant_fallback: picked?.variant.fallback,
        variant_targeted: picked?.targeted,
        note: station ? `${station} focus @ tier ${targetTier}` : undefined,
      }),
    );
  }

  // A strength day carries a finisher — this is where plyometrics and grip
  // work live, because both only do their job in a rested state. Nothing
  // attached finishers before, which is why the library's grip block was never
  // once prescribed.
  if (phase && slot.session_type === "strength") {
    const finisher = pickStrengthFinisher(weekNumber, phase, occurrence, count);
    const block = library.find((b) => (b.slug ?? b.id) === finisher.slug);
    if (block) {
      blocks.push(
        render(block, profile, order++, {
          division: profile.division,
          variant_name: finisher.name,
          variant_why: finisher.why,
        }),
      );
    }
  }

  // A short mobility cap on hard, non-run days for recovery hygiene.
  if (["strength", "station_work", "compromised_run"].includes(slot.session_type)) {
    const mob = pickBlock({
      library,
      sessionType: slot.session_type,
      blockType: "mobility",
      variant,
    });
    if (mob) blocks.push(render(mob, profile, order++, { division: profile.division }));
  }

  return blocks;
}
