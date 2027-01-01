CREATE OR REPLACE FUNCTION public.efl_checkin_is_free_agent(p_token text,p_session_id uuid,p_discord_id text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private AS $function$
DECLARE v_season_id uuid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 SELECT r.season_id INTO v_season_id FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id WHERE s.id=p_session_id;
 RETURN EXISTS(
  SELECT 1 FROM public.drivers d
  JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id
  WHERE d.discord_id=p_discord_id AND d.active AND d.free_agent_season_id=v_season_id
    AND c.choice IN ('available','reserve')
 );
END;$function$;
REVOKE ALL ON FUNCTION public.efl_checkin_is_free_agent(text,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.efl_checkin_is_free_agent(text,uuid,text) TO anon,authenticated;