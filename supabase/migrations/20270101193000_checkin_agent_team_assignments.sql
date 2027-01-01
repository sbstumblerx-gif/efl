CREATE TABLE IF NOT EXISTS public.race_checkin_agent_assignments (
  session_id uuid NOT NULL REFERENCES public.race_checkin_sessions(id) ON DELETE CASCADE,
  driver_id uuid NOT NULL REFERENCES public.drivers(id) ON DELETE CASCADE,
  team_id uuid NOT NULL REFERENCES public.teams(id) ON DELETE CASCADE,
  assigned_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(session_id, driver_id)
);
CREATE INDEX IF NOT EXISTS race_checkin_agent_assignments_team_idx
  ON public.race_checkin_agent_assignments(session_id, team_id);
ALTER TABLE public.race_checkin_agent_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.race_checkin_agent_assignments FROM anon, authenticated, public;

CREATE OR REPLACE FUNCTION public.efl_checkin_assign_agent(
  p_token text, p_session_id uuid, p_discord_id text, p_requested_team_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE
  v_driver_id uuid;
  v_season_id uuid;
  v_assigned_team uuid;
  v_team_name text;
  v_requested_name text;
BEGIN
  IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN
    RAISE EXCEPTION 'Invalid bot token';
  END IF;
  SELECT r.season_id INTO v_season_id
  FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id
  WHERE s.id=p_session_id AND r.starts_at>now();
  IF v_season_id IS NULL THEN RAISE EXCEPTION 'Check-in is not available'; END IF;

  SELECT d.id INTO v_driver_id
  FROM public.drivers d
  JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id
  WHERE d.discord_id=p_discord_id AND d.active AND d.free_agent_season_id=v_season_id
    AND c.choice IN ('available','reserve')
  LIMIT 1;
  IF v_driver_id IS NULL THEN
    RAISE EXCEPTION 'Only a checked-in free agent can choose a team';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(p_session_id::text));
  IF NOT EXISTS (
    SELECT 1 FROM public.season_entries e
    WHERE e.season_id=v_season_id AND e.team_id=p_requested_team_id
  ) THEN RAISE EXCEPTION 'That team is not available for this season'; END IF;

  SELECT name INTO v_requested_name FROM public.teams WHERE id=p_requested_team_id;

  -- Releasing the current choice first allows an agent to switch teams.
  DELETE FROM public.race_checkin_agent_assignments
  WHERE session_id=p_session_id AND driver_id=v_driver_id;

  IF (
    SELECT count(*) FROM public.race_checkins c
    JOIN public.drivers d ON d.id=c.driver_id
    JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season_id
    WHERE c.session_id=p_session_id AND c.choice='available' AND d.active
      AND e.team_id=p_requested_team_id
  ) + (
    SELECT count(*) FROM public.race_checkin_agent_assignments a
    WHERE a.session_id=p_session_id AND a.team_id=p_requested_team_id
  ) < 2 THEN
    v_assigned_team := p_requested_team_id;
  ELSE
    SELECT t.id INTO v_assigned_team
    FROM public.teams t
    WHERE EXISTS(SELECT 1 FROM public.season_entries e WHERE e.team_id=t.id AND e.season_id=v_season_id)
      AND (
        SELECT count(*) FROM public.race_checkins c
        JOIN public.drivers d ON d.id=c.driver_id
        JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season_id
        WHERE c.session_id=p_session_id AND c.choice='available' AND d.active AND e.team_id=t.id
      ) + (
        SELECT count(*) FROM public.race_checkin_agent_assignments a
        WHERE a.session_id=p_session_id AND a.team_id=t.id
      ) < 2
    ORDER BY random()
    LIMIT 1;
  END IF;

  IF v_assigned_team IS NULL THEN
    RETURN jsonb_build_object('assigned',false,'team_id',null,'team_name',null,'requested_team_name',v_requested_name);
  END IF;

  INSERT INTO public.race_checkin_agent_assignments(session_id,driver_id,team_id)
  VALUES(p_session_id,v_driver_id,v_assigned_team);

  SELECT name INTO v_team_name FROM public.teams WHERE id=v_assigned_team;
  RETURN jsonb_build_object(
    'assigned',true,
    'team_id',v_assigned_team,
    'team_name',v_team_name,
    'requested_team_name',v_requested_name,
    'was_redirected',v_assigned_team<>p_requested_team_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_snapshot(p_token text,p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE v_season uuid; v_data jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 SELECT r.season_id INTO v_season FROM public.races r JOIN public.race_checkin_sessions s ON s.race_id=r.id WHERE s.id=p_session_id;
 SELECT jsonb_build_object(
  'teams',coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'id',t.id,'name',t.name,'emoji',t.emoji,
      'drivers',coalesce((
        SELECT jsonb_agg(x.driver ORDER BY x.is_replacement,x.driver->>'name')
        FROM (
          SELECT jsonb_build_object('name',d.name,'number',d.number,'discord_id',d.discord_id,'replacement',false) AS driver,false AS is_replacement
          FROM public.drivers d
          JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season AND e.team_id=t.id
          JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id AND c.choice='available'
          WHERE d.active
          UNION ALL
          SELECT jsonb_build_object('name',d.name,'number',d.number,'discord_id',d.discord_id,'replacement',true) AS driver,true AS is_replacement
          FROM public.race_checkin_agent_assignments a
          JOIN public.drivers d ON d.id=a.driver_id AND d.active
          WHERE a.session_id=p_session_id AND a.team_id=t.id
        ) x
      ),'[]'::jsonb)
    ) ORDER BY t.name)
    FROM public.teams t
    WHERE EXISTS(SELECT 1 FROM public.season_entries e WHERE e.team_id=t.id AND e.season_id=v_season)
  ),'[]'::jsonb),
  'reserve',coalesce((
    SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'discord_id',d.discord_id) ORDER BY d.name)
    FROM public.drivers d
    JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id
    WHERE c.choice IN ('available','reserve') AND d.active AND d.free_agent_season_id=v_season
      AND NOT EXISTS(SELECT 1 FROM public.race_checkin_agent_assignments a WHERE a.session_id=p_session_id AND a.driver_id=d.id)
  ),'[]'::jsonb),
  'unsure',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unsure' AND d.active),'[]'::jsonb),
  'unavailable',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unavailable' AND d.active),'[]'::jsonb),
  'total_checked_in',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice IN ('available','reserve','unsure') AND d.active),
  'total_not_racing',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unavailable' AND d.active),
  'tentative',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unsure' AND d.active)
 ) INTO v_data;
 RETURN v_data;
END;
$function$;

REVOKE ALL ON FUNCTION public.efl_checkin_assign_agent(text,uuid,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.efl_checkin_assign_agent(text,uuid,text,uuid) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.efl_checkin_set_vote(p_token text,p_session_id uuid,p_discord_id text,p_choice text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private AS $function$
DECLARE
 v_driver_id uuid; v_race_id uuid; v_season_id uuid; v_team_id uuid;
 v_agent_id uuid; v_fallback_team uuid; v_team_load integer;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 IF p_choice NOT IN ('available','unavailable','reserve','unsure') THEN RAISE EXCEPTION 'Invalid check-in choice'; END IF;
 SELECT r.id,r.season_id INTO v_race_id,v_season_id FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id WHERE s.id=p_session_id AND r.starts_at>now();
 IF v_race_id IS NULL THEN RAISE EXCEPTION 'Check-in is not available'; END IF;
 SELECT d.id INTO v_driver_id FROM public.drivers d WHERE d.discord_id=p_discord_id AND d.active
  AND (EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id AND e.season_id=v_season_id) OR d.free_agent_season_id=v_season_id) LIMIT 1;
 IF v_driver_id IS NULL THEN RAISE EXCEPTION 'No active driver profile is linked to your Discord account for this season'; END IF;
 IF p_choice='reserve' AND EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=v_driver_id AND e.season_id=v_season_id) THEN RAISE EXCEPTION 'Regular team drivers cannot check in as reserve'; END IF;
 PERFORM pg_advisory_xact_lock(hashtext(p_session_id::text));
 INSERT INTO public.race_checkins(session_id,driver_id,choice) VALUES(p_session_id,v_driver_id,p_choice)
 ON CONFLICT(session_id,driver_id) DO UPDATE SET choice=excluded.choice,updated_at=now();

 IF p_choice NOT IN ('available','reserve') THEN
  DELETE FROM public.race_checkin_agent_assignments WHERE session_id=p_session_id AND driver_id=v_driver_id;
 END IF;

 -- When a regular driver confirms availability, keep the team at two racers.
 -- Any replacement pushed out is moved to another team with room, or back to reserve.
 IF p_choice='available' THEN
  SELECT e.team_id INTO v_team_id FROM public.season_entries e WHERE e.driver_id=v_driver_id AND e.season_id=v_season_id LIMIT 1;
  IF v_team_id IS NOT NULL THEN
   LOOP
    SELECT
      (SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id
       JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season_id
       WHERE c.session_id=p_session_id AND c.choice='available' AND d.active AND e.team_id=v_team_id)
      + (SELECT count(*) FROM public.race_checkin_agent_assignments a WHERE a.session_id=p_session_id AND a.team_id=v_team_id)
    INTO v_team_load;
    EXIT WHEN v_team_load<=2;
    SELECT a.driver_id INTO v_agent_id FROM public.race_checkin_agent_assignments a
      WHERE a.session_id=p_session_id AND a.team_id=v_team_id ORDER BY a.assigned_at DESC LIMIT 1;
    EXIT WHEN v_agent_id IS NULL;
    DELETE FROM public.race_checkin_agent_assignments WHERE session_id=p_session_id AND driver_id=v_agent_id;
    SELECT t.id INTO v_fallback_team FROM public.teams t
    WHERE EXISTS(SELECT 1 FROM public.season_entries e WHERE e.team_id=t.id AND e.season_id=v_season_id)
      AND (
       SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id
       JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season_id
       WHERE c.session_id=p_session_id AND c.choice='available' AND d.active AND e.team_id=t.id
      ) + (
       SELECT count(*) FROM public.race_checkin_agent_assignments a WHERE a.session_id=p_session_id AND a.team_id=t.id
      ) < 2
    ORDER BY random() LIMIT 1;
    IF v_fallback_team IS NOT NULL THEN
     INSERT INTO public.race_checkin_agent_assignments(session_id,driver_id,team_id)
     VALUES(p_session_id,v_agent_id,v_fallback_team);
    END IF;
    v_agent_id:=NULL; v_fallback_team:=NULL;
   END LOOP;
  END IF;
 END IF;
 RETURN true;
END;$function$;
