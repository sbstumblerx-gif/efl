-- Ensure pending principal appointments are synchronized to Discord before
-- the invited member has linked their Discord identity to the EFL website.
CREATE OR REPLACE FUNCTION market_private.queue_principal_invite_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    PERFORM market_private.enqueue_discord_role_sync(OLD.discord_id);
    RETURN OLD;
  END IF;
  PERFORM market_private.enqueue_discord_role_sync(NEW.discord_id);
  IF TG_OP='UPDATE' AND OLD.discord_id IS DISTINCT FROM NEW.discord_id THEN
    PERFORM market_private.enqueue_discord_role_sync(OLD.discord_id);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS efl_principal_invite_role_sync ON public.team_principal_invites;
CREATE TRIGGER efl_principal_invite_role_sync
AFTER INSERT OR UPDATE OR DELETE ON public.team_principal_invites
FOR EACH ROW EXECUTE FUNCTION market_private.queue_principal_invite_role_sync();

CREATE OR REPLACE FUNCTION public.claim_efl_role_sync(p_token text)
RETURNS TABLE(id bigint,discord_id text,desired_role_ids text[])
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
    UNION ALL
    SELECT CASE WHEN EXISTS(SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND d.active AND se.seat_type='reserve') THEN '1578854238581293186'::text END
    UNION ALL
    SELECT CASE WHEN EXISTS(SELECT 1 FROM public.drivers d WHERE d.discord_id=c.discord_id AND d.active AND d.free_agent_season_id IN(SELECT id FROM public.seasons WHERE NOT archived) AND NOT EXISTS(SELECT 1 FROM public.season_entries se JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE se.driver_id=d.id)) THEN '1578854311448809633'::text END
    UNION ALL
    SELECT CASE WHEN EXISTS(SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id WHERE i.provider='discord' AND i.provider_id=c.discord_id) OR EXISTS(SELECT 1 FROM public.team_principal_invites ti WHERE ti.discord_id=c.discord_id) THEN '1578854082062454834'::text END
    UNION ALL
    SELECT t.discord_role_id FROM public.teams t WHERE t.discord_role_id IS NOT NULL AND (
     EXISTS(SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND se.team_id=t.id AND d.active)
     OR EXISTS(SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id WHERE i.provider='discord' AND i.provider_id=c.discord_id AND tp.team_id=t.id)
     OR EXISTS(SELECT 1 FROM public.team_principal_invites ti WHERE ti.discord_id=c.discord_id AND ti.team_id=t.id)
    )
   ) roles WHERE role_id IS NOT NULL
  ) AS role_ids FROM claimed c
 )
 SELECT d.id,d.discord_id,d.role_ids FROM desired d;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_efl_role_sync(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_efl_role_sync(text) TO anon,authenticated,service_role;