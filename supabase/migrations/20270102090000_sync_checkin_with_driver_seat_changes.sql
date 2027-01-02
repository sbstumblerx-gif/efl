-- Keep check-in replacement assignments aligned with the driver's current season seat.
-- The live snapshot reads the driver's current season_entries row, so deleting the
-- temporary replacement assignment lets a newly hired driver appear under their
-- actual team, or in Reserve Drivers if they became an available free agent.

CREATE OR REPLACE FUNCTION market_private.clear_checkin_agent_assignment_on_seat_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, market_private
AS $$
DECLARE
  v_driver_id uuid;
  v_season_id uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_driver_id := OLD.driver_id;
    v_season_id := OLD.season_id;
  ELSE
    v_driver_id := NEW.driver_id;
    v_season_id := NEW.season_id;
  END IF;

  DELETE FROM public.race_checkin_agent_assignments a
  USING public.race_checkin_sessions s
  JOIN public.races r ON r.id = s.race_id
  WHERE a.session_id = s.id
    AND a.driver_id = v_driver_id
    AND r.season_id = v_season_id;

  IF TG_OP = 'UPDATE' AND
     (OLD.driver_id IS DISTINCT FROM NEW.driver_id OR OLD.season_id IS DISTINCT FROM NEW.season_id) THEN
    DELETE FROM public.race_checkin_agent_assignments a
    USING public.race_checkin_sessions s
    JOIN public.races r ON r.id = s.race_id
    WHERE a.session_id = s.id
      AND a.driver_id = OLD.driver_id
      AND r.season_id = OLD.season_id;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS efl_clear_checkin_agent_assignment_on_seat_change
  ON public.season_entries;

CREATE TRIGGER efl_clear_checkin_agent_assignment_on_seat_change
AFTER INSERT OR UPDATE OR DELETE ON public.season_entries
FOR EACH ROW
EXECUTE FUNCTION market_private.clear_checkin_agent_assignment_on_seat_change();

REVOKE ALL ON FUNCTION market_private.clear_checkin_agent_assignment_on_seat_change() FROM PUBLIC, anon, authenticated;
