-- Prevent drivers with a current season seat from being treated as free agents.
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

CREATE OR REPLACE FUNCTION public.efl_checkin_snapshot(p_token text, p_session_id uuid)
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
      SELECT jsonb_build_object('name',d.name,'number',d.number,'number_emoji',d.number_emoji,'discord_id',d.discord_id,'replacement',false) driver,false is_replacement
      FROM public.drivers d
      JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season AND e.team_id=t.id
      JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id AND c.choice='available'
      WHERE d.active
      UNION ALL
      SELECT jsonb_build_object('name',d.name,'number',d.number,'number_emoji',d.number_emoji,'discord_id',d.discord_id,'replacement',true) driver,true is_replacement
      FROM public.race_checkin_agent_assignments a JOIN public.drivers d ON d.id=a.driver_id AND d.active
      WHERE a.session_id=p_session_id AND a.team_id=t.id
     ) x
    ),'[]'::jsonb)
   ) ORDER BY t.name)
   FROM public.teams t
   WHERE EXISTS(SELECT 1 FROM public.season_entries e WHERE e.team_id=t.id AND e.season_id=v_season)
  ),'[]'::jsonb),
  'reserve',coalesce((
   SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'number_emoji',d.number_emoji,'discord_id',d.discord_id) ORDER BY d.name)
   FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id
   WHERE c.choice IN ('available','reserve') AND d.active AND d.free_agent_season_id=v_season
    AND NOT EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id AND e.season_id=v_season)
    AND NOT EXISTS(SELECT 1 FROM public.race_checkin_agent_assignments a WHERE a.session_id=p_session_id AND a.driver_id=d.id)
  ),'[]'::jsonb),
  'unsure',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'number_emoji',d.number_emoji,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unsure' AND d.active),'[]'::jsonb),
  'unavailable',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'number_emoji',d.number_emoji,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unavailable' AND d.active),'[]'::jsonb),
  'total_checked_in',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice IN ('available','reserve','unsure') AND d.active),
  'total_not_racing',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unavailable' AND d.active),
  'tentative',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unsure' AND d.active)
 ) INTO v_data;
 RETURN v_data;
END;
$function$;

REVOKE ALL ON FUNCTION public.efl_checkin_is_free_agent(text,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.efl_checkin_is_free_agent(text,uuid,text) TO anon,authenticated;
REVOKE ALL ON FUNCTION public.efl_checkin_snapshot(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.efl_checkin_snapshot(text,uuid) TO anon,authenticated;
NOTIFY pgrst,'reload schema';
