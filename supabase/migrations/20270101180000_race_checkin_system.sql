-- EFL race check-in foundation: season-scoped active drivers, persistent sessions and votes.
ALTER TABLE public.drivers
  ADD COLUMN IF NOT EXISTS active boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS free_agent_season_id uuid REFERENCES public.seasons(id) ON DELETE SET NULL;

-- Keep the selected season for free agents without assigning them a team.
CREATE OR REPLACE FUNCTION public.save_driver_with_entry(
  p_driver_id uuid, p_name text, p_number integer, p_number_emoji text,
  p_discord_id text, p_nationality text, p_season_id uuid, p_team_id uuid,
  p_avatar_url text DEFAULT NULL, p_active boolean DEFAULT true
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = public
AS $function$
DECLARE v_driver_id uuid;
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin'::public.app_role) THEN RAISE EXCEPTION 'admin role required'; END IF;
  IF nullif(btrim(p_name), '') IS NULL THEN RAISE EXCEPTION 'Driver name is required'; END IF;
  IF p_number IS NOT NULL AND (p_number < 0 OR p_number > 999) THEN RAISE EXCEPTION 'Driver number must be between 0 and 999'; END IF;
  IF p_team_id IS NOT NULL AND p_season_id IS NULL THEN RAISE EXCEPTION 'A team assignment requires a season'; END IF;
  INSERT INTO public.drivers (id,name,number,number_emoji,discord_id,nationality,avatar_url,active,free_agent_season_id)
  VALUES (coalesce(p_driver_id,gen_random_uuid()),btrim(p_name),p_number,nullif(btrim(p_number_emoji),''),nullif(btrim(p_discord_id),''),nullif(btrim(p_nationality),''),nullif(btrim(p_avatar_url),''),coalesce(p_active,true),CASE WHEN p_team_id IS NULL THEN p_season_id ELSE NULL END)
  ON CONFLICT (id) DO UPDATE SET name=excluded.name,number=excluded.number,number_emoji=excluded.number_emoji,discord_id=excluded.discord_id,nationality=excluded.nationality,avatar_url=excluded.avatar_url,active=excluded.active,free_agent_season_id=excluded.free_agent_season_id,updated_at=now()
  RETURNING id INTO v_driver_id;
  IF p_team_id IS NOT NULL THEN
    INSERT INTO public.season_entries(season_id,driver_id,team_id) VALUES(p_season_id,v_driver_id,p_team_id)
    ON CONFLICT(season_id,driver_id) DO UPDATE SET team_id=excluded.team_id,updated_at=now();
  ELSIF p_season_id IS NOT NULL THEN
    DELETE FROM public.season_entries WHERE season_id=p_season_id AND driver_id=v_driver_id;
  END IF;
  RETURN v_driver_id;
END;
$function$;

DROP FUNCTION IF EXISTS public.save_driver_with_entry(uuid,text,integer,text,text,text,uuid,uuid,text);

UPDATE public.drivers d
SET free_agent_season_id = (SELECT s.id FROM public.seasons s WHERE NOT s.archived ORDER BY s.created_at DESC LIMIT 1)
WHERE d.free_agent_season_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id)
  AND EXISTS (SELECT 1 FROM public.seasons s WHERE NOT s.archived);

CREATE TABLE IF NOT EXISTS public.race_checkin_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  race_id uuid NOT NULL UNIQUE REFERENCES public.races(id) ON DELETE CASCADE,
  channel_id text NOT NULL,
  message_id text,
  opens_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  last_reminder_message_id text,
  last_reminder_stage smallint NOT NULL DEFAULT -1,
  reminder_claimed_at timestamptz
);
CREATE TABLE IF NOT EXISTS public.race_checkins (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.race_checkin_sessions(id) ON DELETE CASCADE,
  driver_id uuid NOT NULL REFERENCES public.drivers(id) ON DELETE CASCADE,
  choice text NOT NULL CHECK (choice IN ('available','unavailable','reserve','unsure')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(session_id,driver_id)
);
CREATE INDEX IF NOT EXISTS race_checkins_session_idx ON public.race_checkins(session_id);
ALTER TABLE public.race_checkin_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.race_checkins ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.efl_checkin_open_sessions(p_token text)
RETURNS TABLE(session_id uuid,race_id uuid,race_name text,track text,round_number integer,starts_at timestamptz,flag_emoji text,channel_id text,message_id text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 RETURN QUERY
 SELECT s.id,r.id,r.name,r.track,r.round_number,r.starts_at,r.flag_emoji,s.channel_id,s.message_id
 FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id
 WHERE r.starts_at>now()
 ORDER BY r.starts_at;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_create_due(p_token text,p_channel_id text)
RETURNS TABLE(session_id uuid,race_id uuid,race_name text,track text,round_number integer,starts_at timestamptz,flag_emoji text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
#variable_conflict use_column
DECLARE v_now timestamptz := now();
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 RETURN QUERY
 WITH due AS (
  SELECT r.* FROM public.races r
  WHERE r.starts_at>v_now
    AND r.starts_at-interval '7 days'<=v_now
    AND r.starts_at-interval '7 days'>v_now-interval '2 hours'
    AND NOT EXISTS(SELECT 1 FROM public.race_checkin_sessions s WHERE s.race_id=r.id)
  ORDER BY r.starts_at
 ), inserted AS (
  INSERT INTO public.race_checkin_sessions(race_id,channel_id,opens_at)
  SELECT d.id,p_channel_id,d.starts_at-interval '7 days' FROM due d
  ON CONFLICT ON CONSTRAINT race_checkin_sessions_race_id_key DO NOTHING
  RETURNING race_checkin_sessions.id,race_checkin_sessions.race_id
 )
 SELECT i.id,d.id,d.name,d.track,d.round_number,d.starts_at,d.flag_emoji
 FROM inserted i JOIN due d ON d.id=i.race_id
 UNION ALL
 SELECT s.id,r.id,r.name,r.track,r.round_number,r.starts_at,r.flag_emoji
 FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id
 WHERE s.message_id IS NULL AND s.opens_at<=v_now
   AND s.opens_at>v_now-interval '2 hours' AND r.starts_at>v_now;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_set_vote(p_token text,p_session_id uuid,p_discord_id text,p_choice text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE v_driver_id uuid; v_race_id uuid; v_season_id uuid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 IF p_choice NOT IN ('available','unavailable','reserve','unsure') THEN RAISE EXCEPTION 'Invalid check-in choice'; END IF;
 SELECT r.id,r.season_id INTO v_race_id,v_season_id FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id WHERE s.id=p_session_id AND r.starts_at>now();
 IF v_race_id IS NULL THEN RAISE EXCEPTION 'Check-in is not available'; END IF;
 SELECT d.id INTO v_driver_id FROM public.drivers d
 WHERE d.discord_id=p_discord_id AND d.active
   AND (EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=d.id AND e.season_id=v_season_id)
     OR d.free_agent_season_id=v_season_id)
 LIMIT 1;
 IF v_driver_id IS NULL THEN RAISE EXCEPTION 'No active driver profile is linked to your Discord account for this season'; END IF;
 IF p_choice='reserve' AND EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=v_driver_id AND e.season_id=v_season_id) THEN
   RAISE EXCEPTION 'Regular team drivers cannot check in as reserve';
 END IF;
 INSERT INTO public.race_checkins(session_id,driver_id,choice) VALUES(p_session_id,v_driver_id,p_choice)
 ON CONFLICT(session_id,driver_id) DO UPDATE SET choice=excluded.choice,updated_at=now();
 RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_snapshot(p_token text,p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE v_season uuid; v_data jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 SELECT season_id INTO v_season FROM public.races r JOIN public.race_checkin_sessions s ON s.race_id=r.id WHERE s.id=p_session_id;
 SELECT jsonb_build_object(
  'teams',coalesce((SELECT jsonb_agg(jsonb_build_object('id',t.id,'name',t.name,'emoji',t.emoji,'drivers',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'discord_id',d.discord_id) ORDER BY d.number NULLS LAST,d.name) FROM public.drivers d JOIN public.season_entries e ON e.driver_id=d.id AND e.season_id=v_season JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE e.team_id=t.id AND c.choice='available' AND d.active),'[]'::jsonb)) ORDER BY t.name) FROM public.teams t WHERE EXISTS(SELECT 1 FROM public.season_entries e WHERE e.team_id=t.id AND e.season_id=v_season)),'[]'::jsonb),
  'reserve',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'number',d.number,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice IN ('available','reserve') AND d.active AND d.free_agent_season_id=v_season),'[]'::jsonb),
  'unsure',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unsure'),'[]'::jsonb),
  'unavailable',coalesce((SELECT jsonb_agg(jsonb_build_object('name',d.name,'discord_id',d.discord_id) ORDER BY d.name) FROM public.drivers d JOIN public.race_checkins c ON c.driver_id=d.id AND c.session_id=p_session_id WHERE c.choice='unavailable'),'[]'::jsonb),
  'total_checked_in',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice IN ('available','reserve','unsure') AND d.active),
  'total_not_racing',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unavailable' AND d.active),
  'tentative',(SELECT count(*) FROM public.race_checkins c JOIN public.drivers d ON d.id=c.driver_id WHERE c.session_id=p_session_id AND c.choice='unsure' AND d.active)
 ) INTO v_data;
 RETURN v_data;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_claim_reminders(p_token text)
RETURNS TABLE(session_id uuid,race_id uuid,race_name text,starts_at timestamptz,stage smallint,discord_ids text[],old_message_id text,channel_id text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
DECLARE v_now timestamptz:=now();
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 RETURN QUERY
 WITH due AS (
  SELECT s.id AS sid,r.id AS rid,r.name AS rname,r.starts_at,s.channel_id,s.last_reminder_message_id,
   CASE WHEN v_now>=r.starts_at-interval '15 minutes' THEN 9
    WHEN v_now>=r.starts_at-interval '1 hour' THEN 8
    WHEN v_now>=r.starts_at-interval '6 hours' THEN 7
    WHEN v_now>=r.starts_at-interval '1 day' THEN 6
    WHEN v_now>=r.starts_at-interval '2 days' THEN 5
    WHEN v_now>=r.starts_at-interval '3 days' THEN 4
    WHEN v_now>=r.starts_at-interval '4 days' THEN 3
    WHEN v_now>=r.starts_at-interval '5 days' THEN 2
    WHEN v_now>=r.starts_at-interval '6 days' THEN 1
    WHEN v_now>=r.starts_at-interval '7 days' THEN 0 END AS st
  FROM public.race_checkin_sessions s JOIN public.races r ON r.id=s.race_id
  WHERE r.starts_at>v_now AND (s.reminder_claimed_at IS NULL OR s.reminder_claimed_at<v_now-interval '2 minutes')
 ), claimed AS (
  UPDATE public.race_checkin_sessions s SET reminder_claimed_at=v_now,last_reminder_stage=d.st
  FROM due d WHERE s.id=d.sid AND d.st IS NOT NULL AND d.st>s.last_reminder_stage
  RETURNING s.id,s.channel_id,s.last_reminder_message_id,s.last_reminder_stage
 )
 SELECT c.id,d.rid,d.rname,d.starts_at,c.last_reminder_stage,
  ARRAY(SELECT dr.discord_id FROM public.drivers dr
   WHERE dr.active AND dr.discord_id IS NOT NULL AND (EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=dr.id AND e.season_id=(SELECT season_id FROM public.races WHERE id=d.rid)) OR dr.free_agent_season_id=(SELECT season_id FROM public.races WHERE id=d.rid))
   AND NOT EXISTS(SELECT 1 FROM public.race_checkins ci WHERE ci.session_id=c.id AND ci.driver_id=dr.id)
   ORDER BY dr.name),
  c.last_reminder_message_id,c.channel_id
 FROM claimed c JOIN due d ON d.sid=c.id
 WHERE EXISTS(SELECT 1 FROM public.drivers dr WHERE dr.active AND dr.discord_id IS NOT NULL AND (EXISTS(SELECT 1 FROM public.season_entries e WHERE e.driver_id=dr.id AND e.season_id=(SELECT season_id FROM public.races WHERE id=d.rid)) OR dr.free_agent_season_id=(SELECT season_id FROM public.races WHERE id=d.rid)) AND NOT EXISTS(SELECT 1 FROM public.race_checkins ci WHERE ci.session_id=c.id AND ci.driver_id=dr.id));
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_complete_reminder(p_token text,p_session_id uuid,p_message_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 UPDATE public.race_checkin_sessions SET last_reminder_message_id=p_message_id,reminder_claimed_at=NULL,updated_at=now() WHERE id=p_session_id;
 RETURN FOUND;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_release_reminder(p_token text,p_session_id uuid)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 UPDATE public.race_checkin_sessions SET last_reminder_stage=last_reminder_stage-1,reminder_claimed_at=NULL WHERE id=p_session_id;
 RETURN FOUND;
END;
$function$;

CREATE OR REPLACE FUNCTION public.efl_checkin_set_message(p_token text,p_session_id uuid,p_message_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $function$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 UPDATE public.race_checkin_sessions SET message_id=p_message_id,updated_at=now() WHERE id=p_session_id;
 RETURN FOUND;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.efl_checkin_open_sessions(text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_create_due(text,text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_set_vote(text,uuid,text,text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_snapshot(text,uuid) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_claim_reminders(text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_complete_reminder(text,uuid,text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_set_message(text,uuid,text) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.efl_checkin_release_reminder(text,uuid) TO anon,authenticated;
