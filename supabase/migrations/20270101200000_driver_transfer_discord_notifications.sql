-- Queue one Discord announcement for every active-season seat transition.
ALTER TABLE market_private.discord_notification_outbox
  ALTER COLUMN team_id DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS old_team_id uuid REFERENCES public.teams(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS new_team_id uuid REFERENCES public.teams(id) ON DELETE SET NULL;

DROP TRIGGER IF EXISTS efl_offer_notification ON public.driver_seat_offers;
DROP TRIGGER IF EXISTS efl_dismissal_notification ON public.driver_dismissal_requests;

CREATE OR REPLACE FUNCTION market_private.enqueue_season_entry_notification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, market_private
AS $function$
DECLARE
  v_event text;
  v_season_id uuid;
  v_driver_id uuid;
  v_old_team_id uuid;
  v_new_team_id uuid;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_event := 'signed';
    v_season_id := NEW.season_id;
    v_driver_id := NEW.driver_id;
    v_new_team_id := NEW.team_id;
  ELSIF TG_OP = 'DELETE' THEN
    v_event := 'fired';
    v_season_id := OLD.season_id;
    v_driver_id := OLD.driver_id;
    v_old_team_id := OLD.team_id;
  ELSE
    IF OLD.team_id IS NOT DISTINCT FROM NEW.team_id THEN
      RETURN NEW;
    END IF;
    v_event := 'transferred';
    v_season_id := NEW.season_id;
    v_driver_id := NEW.driver_id;
    v_old_team_id := OLD.team_id;
    v_new_team_id := NEW.team_id;
  END IF;

  IF EXISTS (SELECT 1 FROM public.seasons s WHERE s.id = v_season_id AND NOT s.archived) THEN
    INSERT INTO market_private.discord_notification_outbox
      (event_type, season_id, team_id, driver_id, old_team_id, new_team_id)
    VALUES
      (v_event, v_season_id, coalesce(v_new_team_id, v_old_team_id), v_driver_id, v_old_team_id, v_new_team_id);
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS efl_season_entry_notification ON public.season_entries;
CREATE TRIGGER efl_season_entry_notification
AFTER INSERT OR UPDATE OF team_id OR DELETE ON public.season_entries
FOR EACH ROW EXECUTE FUNCTION market_private.enqueue_season_entry_notification();

DROP FUNCTION IF EXISTS public.claim_efl_discord_notifications(text);
CREATE FUNCTION public.claim_efl_discord_notifications(p_token text)
RETURNS TABLE(
  id bigint,
  event_type text,
  driver_name text,
  driver_discord_id text,
  old_team_name text,
  old_team_emoji text,
  old_team_role_id text,
  new_team_name text,
  new_team_emoji text,
  new_team_role_id text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, market_private
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM market_private.discord_bot_config c
    WHERE c.singleton AND c.token = p_token
  ) THEN
    RAISE EXCEPTION 'Invalid bot token';
  END IF;

  RETURN QUERY
  WITH picked AS (
    SELECT o.id
    FROM market_private.discord_notification_outbox o
    WHERE o.delivered_at IS NULL
      AND (o.claimed_at IS NULL OR o.claimed_at < now() - interval '2 minutes')
    ORDER BY o.created_at
    FOR UPDATE SKIP LOCKED
    LIMIT 20
  ), claimed AS (
    UPDATE market_private.discord_notification_outbox o
    SET claimed_at = now(), attempts = attempts + 1
    FROM picked p
    WHERE o.id = p.id
    RETURNING o.id, o.event_type, o.driver_id, o.old_team_id, o.new_team_id
  )
  SELECT
    c.id,
    c.event_type,
    d.name,
    d.discord_id,
    old_team.name,
    old_team.emoji,
    old_team.discord_role_id,
    new_team.name,
    new_team.emoji,
    new_team.discord_role_id
  FROM claimed c
  JOIN public.drivers d ON d.id = c.driver_id
  LEFT JOIN public.teams old_team ON old_team.id = c.old_team_id
  LEFT JOIN public.teams new_team ON new_team.id = c.new_team_id
  ORDER BY c.id;
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_efl_discord_notifications(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_efl_discord_notifications(text) TO service_role;
