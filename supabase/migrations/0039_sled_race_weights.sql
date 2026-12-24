-- ============================================================================
-- 0039 — Sled weights as in the rulebook, sled included.
--
-- Some library sessions and the Verona collection carried 125/175 kg (push) and
-- 78/128 kg (pull) as race weight. The rulebook says 152/202 and 103/153. The
-- "20-30 % over race weight" loads were derived from the wrong base.
--
-- Only the listed library rows and the stored Verona sessions change; heavier
-- or lighter sleds that are meant that way (cr_a1_double_sled,
-- sw_b2_emom_stations) stay. Running it twice changes nothing.
-- ============================================================================
update workout_blocks b
set content = fixed.content
from (
  select id,
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      content::text,
      '"125 kg( total)?"', '"152 kg\1"', 'g'),
      '"175 kg( total)?"', '"202 kg\1"', 'g'),
      '"78 kg( total)?"', '"103 kg\1"', 'g'),
      '"128 kg( total)?"', '"153 kg\1"', 'g'),
      '"150-160 kg"', '"180-200 kg"', 'g'),
      '"210-225 kg"', '"240-265 kg"', 'g'),
      '"95-100 kg"', '"125-135 kg"', 'g'),
      '"155-165 kg"', '"185-200 kg"', 'g')::jsonb as content
  from workout_blocks
  where slug in (
    'cr_run_sled', 'cr_sled_brick', 'st_sled_push', 'st_sled_pull',
    'sv_push_pull_circuit', 'sv_engine_gauntlet', 'sv_station_intervals_3x3', 'sv_neural_priming'
  ) or (slug like 'vr\_%' and 'inline' = any(tags))
) fixed
where b.id = fixed.id and b.content is distinct from fixed.content;
