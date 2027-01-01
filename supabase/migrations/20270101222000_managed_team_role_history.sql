-- Preserve all EFL team role IDs ever configured so old roles can be removed
-- after a team role is changed or cleared in the web admin.
CREATE TABLE IF NOT EXISTS market_private.discord_managed_role_ids (
  role_id text PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE market_private.discord_managed_role_ids ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON market_private.discord_managed_role_ids FROM PUBLIC,anon,authenticated;
INSERT INTO market_private.discord_managed_role_ids(role_id)
VALUES('1578854238581293186'),('1578854181500878889'),('1578854311448809633'),('1578854082062454834')
ON CONFLICT DO NOTHING;
INSERT INTO market_private.discord_managed_role_ids(role_id)
SELECT discord_role_id FROM public.teams WHERE discord_role_id IS NOT NULL ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION market_private.queue_team_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $$
DECLARE v_discord_id text;
BEGIN
 IF TG_OP='DELETE' THEN
  IF OLD.discord_role_id IS NOT NULL THEN INSERT INTO market_private.discord_managed_role_ids(role_id) VALUES(OLD.discord_role_id) ON CONFLICT DO NOTHING; END IF;
  FOR v_discord_id IN
   SELECT d.discord_id FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id WHERE se.team_id=OLD.id
   UNION SELECT i.provider_id FROM auth.identities i JOIN public.team_principals p ON p.user_id=i.user_id WHERE i.provider='discord' AND p.team_id=OLD.id
   UNION SELECT ti.discord_id FROM public.team_principal_invites ti WHERE ti.team_id=OLD.id
  LOOP PERFORM market_private.enqueue_discord_role_sync(v_discord_id); END LOOP;
  RETURN OLD;
 END IF;
 IF NEW.discord_role_id IS NOT NULL THEN INSERT INTO market_private.discord_managed_role_ids(role_id) VALUES(NEW.discord_role_id) ON CONFLICT DO NOTHING; END IF;
 IF TG_OP='UPDATE' AND OLD.discord_role_id IS DISTINCT FROM NEW.discord_role_id THEN
  IF OLD.discord_role_id IS NOT NULL THEN INSERT INTO market_private.discord_managed_role_ids(role_id) VALUES(OLD.discord_role_id) ON CONFLICT DO NOTHING; END IF;
  FOR v_discord_id IN
   SELECT d.discord_id FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id WHERE se.team_id=NEW.id
   UNION SELECT i.provider_id FROM auth.identities i JOIN public.team_principals p ON p.user_id=i.user_id WHERE i.provider='discord' AND p.team_id=NEW.id
   UNION SELECT ti.discord_id FROM public.team_principal_invites ti WHERE ti.team_id=NEW.id
  LOOP PERFORM market_private.enqueue_discord_role_sync(v_discord_id); END LOOP;
 END IF;
 RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS efl_team_role_sync ON public.teams;
CREATE TRIGGER efl_team_role_sync AFTER INSERT OR UPDATE OF discord_role_id OR DELETE ON public.teams
FOR EACH ROW EXECUTE FUNCTION market_private.queue_team_role_sync();

DROP FUNCTION IF EXISTS public.claim_efl_role_sync(text);
CREATE FUNCTION public.claim_efl_role_sync(p_token text)
RETURNS TABLE(id bigint,discord_id text,desired_role_ids text[],managed_role_ids text[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
 RETURN QUERY
 WITH picked AS (
  SELECT o.id FROM market_private.discord_role_sync_outbox o
  WHERE o.delivered_at IS NULL AND (o.claimed_at IS NULL OR o.claimed_at<now()-interval '2 minutes')
  ORDER BY o.created_at FOR UPDATE SKIP LOCKED LIMIT 50
 ), claimed AS (
  UPDATE market_private.discord_role_sync_outbox o SET claimed_at=now()
  FROM picked p WHERE o.id=p.id RETURNING o.id,o.discord_id
 ), desired AS (
  SELECT c.id,c.discord_id,ARRAY(
   SELECT DISTINCT role_id FROM (
    SELECT CASE WHEN EXISTS(SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND d.active AND se.seat_type='race') THEN '1578854181500878889'::text END AS role_id
    UNION ALL SELECT CASE WHEN EXISTS(SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND d.active AND se.seat_type='reserve') THEN '1578854238581293186'::text END
    UNION ALL SELECT CASE WHEN EXISTS(SELECT 1 FROM public.drivers d WHERE d.discord_id=c.discord_id AND d.active AND d.free_agent_season_id IN(SELECT id FROM public.seasons WHERE NOT archived) AND NOT EXISTS(SELECT 1 FROM public.season_entries se JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE se.driver_id=d.id)) THEN '1578854311448809633'::text END
    UNION ALL SELECT CASE WHEN EXISTS(SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id WHERE i.provider='discord' AND i.provider_id=c.discord_id) OR EXISTS(SELECT 1 FROM public.team_principal_invites ti WHERE ti.discord_id=c.discord_id) THEN '1578854082062454834'::text END
    UNION ALL SELECT t.discord_role_id FROM public.teams t WHERE t.discord_role_id IS NOT NULL AND (
     EXISTS(SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND se.team_id=t.id AND d.active)
     OR EXISTS(SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id WHERE i.provider='discord' AND i.provider_id=c.discord_id AND tp.team_id=t.id)
     OR EXISTS(SELECT 1 FROM public.team_principal_invites ti WHERE ti.discord_id=c.discord_id AND ti.team_id=t.id)
    )
   ) roles WHERE role_id IS NOT NULL
  ) AS role_ids FROM claimed c
 )
 SELECT d.id,d.discord_id,d.role_ids,
  ARRAY(SELECT role_id FROM market_private.discord_managed_role_ids)
 FROM desired d;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_efl_role_sync(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_efl_role_sync(text) TO anon,authenticated,service_role;

-- Allow the same Discord member to be principal of more than one team.
CREATE OR REPLACE FUNCTION public.admin_appoint_principal(p_team_id uuid,p_discord_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $$
DECLARE actor uuid:=auth.uid(); linked_user uuid; team_name text;
BEGIN
 IF actor IS NULL OR NOT public.has_role(actor,'admin') THEN RAISE EXCEPTION 'Administrator access required'; END IF;
 IF p_discord_id IS NULL OR p_discord_id !~ '^[0-9]{17,20}$' THEN RAISE EXCEPTION 'Invalid Discord member ID'; END IF;
 SELECT name INTO team_name FROM public.teams WHERE id=p_team_id;
 IF team_name IS NULL THEN RAISE EXCEPTION 'Team not found'; END IF;
 SELECT i.user_id INTO linked_user FROM auth.identities i WHERE i.provider='discord' AND i.provider_id=p_discord_id LIMIT 1;
 UPDATE public.driver_seat_offers SET status='cancelled' WHERE team_id=p_team_id AND status='pending';
 UPDATE public.driver_dismissal_requests SET status='cancelled' WHERE team_id=p_team_id AND status='pending';
 DELETE FROM public.team_principal_invites WHERE team_id=p_team_id;
 DELETE FROM public.team_principals WHERE team_id=p_team_id;
 IF linked_user IS NOT NULL THEN
  INSERT INTO public.team_principals(team_id,user_id) VALUES(p_team_id,linked_user);
  PERFORM market_private.send_message(actor,linked_user,left('Principal appointment: '||team_name,120),
   'You are now the team principal of '||team_name||'. Open your principal page to manage drivers and offers.');
 ELSE
  INSERT INTO public.team_principal_invites(team_id,discord_id,created_by) VALUES(p_team_id,p_discord_id,actor)
  ON CONFLICT(team_id) DO UPDATE SET discord_id=EXCLUDED.discord_id,created_by=EXCLUDED.created_by;
 END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_appoint_principal(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_appoint_principal(uuid,text) TO authenticated;