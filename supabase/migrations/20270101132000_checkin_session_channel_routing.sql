DROP FUNCTION IF EXISTS public.efl_checkin_create_due(text,text);
CREATE FUNCTION public.efl_checkin_create_due(p_token text,p_channel_id text)
RETURNS TABLE(session_id uuid,race_id uuid,race_name text,track text,round_number integer,starts_at timestamptz,flag_emoji text,channel_id text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private AS $function$
#variable_conflict use_column
DECLARE v_now timestamptz:=now();
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 RETURN QUERY
 WITH due AS (
  SELECT r.* FROM public.races r
  WHERE r.starts_at>v_now AND r.starts_at-interval '7 days'<=v_now
   AND r.starts_at-interval '7 days'>v_now-interval '2 hours'
   AND NOT EXISTS(SELECT 1 FROM public.race_checkin_sessions s WHERE s.race_id=r.id)
  ORDER BY r.starts_at
 ), inserted AS (
  INSERT INTO public.race_checkin_sessions(race_id,channel_id,opens_at)
  SELECT d.id,p_channel_id,d.starts_at-interval '7 days' FROM due d
  ON CONFLICT ON CONSTRAINT race_checkin_sessions_race_id_key DO NOTHING
  RETURNING race_checkin_sessions.id,race_checkin_sessions.race_id,race_checkin_sessions.channel_id
 )
 SELECT i.id,d.id,d.name,d.track,d.round_number,d.starts_at,d.flag_emoji,i.channel_id
 FROM inserted i JOIN due d ON d.id=i.race_id
 UNION ALL
 SELECT s.id,r.id,r.name,r.track,r.round_number,r.starts_at,r.flag_emoji,s.channel_id
 FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id
 WHERE s.message_id IS NULL AND s.opens_at<=v_now AND s.opens_at>v_now-interval '2 hours' AND r.starts_at>v_now;
END;$function$;
GRANT EXECUTE ON FUNCTION public.efl_checkin_create_due(text,text) TO anon,authenticated;