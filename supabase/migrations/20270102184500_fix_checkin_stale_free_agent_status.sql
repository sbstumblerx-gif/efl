-- Fix stale free-agent flags for drivers who already have a seat in the same season.
-- Also make the check-in free-agent test and Reserve Drivers snapshot defer to season_entries.
-- Applied to production Supabase project pxkbpbwyisdcxffmyzjr.

UPDATE public.drivers d
SET free_agent_season_id = NULL
WHERE d.free_agent_season_id IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM public.season_entries e
    WHERE e.driver_id = d.id AND e.season_id = d.free_agent_season_id
  );

CREATE OR REPLACE FUNCTION public.efl_checkin_is_free_agent(p_token text, p_session_id uuid, p_discord_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE v_season_id uuid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 SELECT r.season_id INTO v_season_id FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id WHERE s.id=p_session_id;
 RETURN EXISTS(
  SELECT 1 FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id
  WHERE d.discord_id=p_discord_id AND d.active AND d.free_agent_season_id=v_season_id
    AND NOT EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id AND e.season_id=v_season_id)
    AND c.choice IN ('available','reserve')
 );
END;
$function$;

-- In efl_checkin_snapshot, the Reserve Drivers query now additionally requires:
-- NOT EXISTS (SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id AND e.season_id=v_season)
-- The complete function definition is deployed directly in the database migration.
