-- Bidirectional EFL Discord role synchronization.
-- Discord role IDs are the source identifiers for manual server-side changes;
-- database state is the canonical target for web-originated changes.

ALTER TABLE public.season_entries
  ADD COLUMN IF NOT EXISTS seat_type text NOT NULL DEFAULT 'race';
ALTER TABLE public.season_entries
  DROP CONSTRAINT IF EXISTS season_entries_seat_type_check;
ALTER TABLE public.season_entries
  ADD CONSTRAINT season_entries_seat_type_check CHECK (seat_type IN ('race','reserve'));

ALTER TABLE public.team_principals DROP CONSTRAINT IF EXISTS team_principals_user_id_key;
ALTER TABLE public.team_principal_invites ALTER COLUMN created_by DROP NOT NULL;
ALTER TABLE public.team_principal_invites DROP CONSTRAINT IF EXISTS team_principal_invites_discord_id_key;

CREATE TABLE IF NOT EXISTS market_private.discord_role_sync_outbox (
  id bigserial PRIMARY KEY,
  discord_id text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  claimed_at timestamptz,
  delivered_at timestamptz,
  last_error text
);
CREATE INDEX IF NOT EXISTS discord_role_sync_pending_idx
  ON market_private.discord_role_sync_outbox(created_at) WHERE delivered_at IS NULL;
ALTER TABLE market_private.discord_role_sync_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON market_private.discord_role_sync_outbox FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION market_private.enqueue_discord_role_sync(p_discord_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
BEGIN
  IF p_discord_id IS NOT NULL AND p_discord_id ~ '^[0-9]{17,20}$' THEN
    INSERT INTO market_private.discord_role_sync_outbox(discord_id) VALUES (p_discord_id);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION market_private.queue_driver_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
DECLARE v_discord_id text;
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
DROP TRIGGER IF EXISTS efl_driver_role_sync ON public.drivers;
CREATE TRIGGER efl_driver_role_sync
AFTER INSERT OR UPDATE OF discord_id, active, free_agent_season_id OR DELETE ON public.drivers
FOR EACH ROW EXECUTE FUNCTION market_private.queue_driver_role_sync();

CREATE OR REPLACE FUNCTION market_private.queue_season_entry_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
DECLARE v_discord_id text;
BEGIN
  IF TG_OP='DELETE' THEN
    SELECT discord_id INTO v_discord_id FROM public.drivers WHERE id=OLD.driver_id;
    PERFORM market_private.enqueue_discord_role_sync(v_discord_id);
    RETURN OLD;
  END IF;
  SELECT discord_id INTO v_discord_id FROM public.drivers WHERE id=NEW.driver_id;
  PERFORM market_private.enqueue_discord_role_sync(v_discord_id);
  IF TG_OP='UPDATE' AND OLD.driver_id IS DISTINCT FROM NEW.driver_id THEN
    SELECT discord_id INTO v_discord_id FROM public.drivers WHERE id=OLD.driver_id;
    PERFORM market_private.enqueue_discord_role_sync(v_discord_id);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS efl_season_entry_role_sync ON public.season_entries;
CREATE TRIGGER efl_season_entry_role_sync
AFTER INSERT OR UPDATE OR DELETE ON public.season_entries
FOR EACH ROW EXECUTE FUNCTION market_private.queue_season_entry_role_sync();

CREATE OR REPLACE FUNCTION market_private.queue_principal_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
DECLARE v_user_id uuid; v_discord_id text;
BEGIN
  IF TG_OP='DELETE' THEN v_user_id:=OLD.user_id; ELSE v_user_id:=NEW.user_id; END IF;
  SELECT provider_id INTO v_discord_id FROM auth.identities
  WHERE user_id=v_user_id AND provider='discord' LIMIT 1;
  PERFORM market_private.enqueue_discord_role_sync(v_discord_id);
  IF TG_OP='UPDATE' AND OLD.user_id IS DISTINCT FROM NEW.user_id THEN
    SELECT provider_id INTO v_discord_id FROM auth.identities
    WHERE user_id=OLD.user_id AND provider='discord' LIMIT 1;
    PERFORM market_private.enqueue_discord_role_sync(v_discord_id);
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS efl_principal_role_sync ON public.team_principals;
CREATE TRIGGER efl_principal_role_sync
AFTER INSERT OR UPDATE OR DELETE ON public.team_principals
FOR EACH ROW EXECUTE FUNCTION market_private.queue_principal_role_sync();

CREATE OR REPLACE FUNCTION market_private.queue_team_role_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
DECLARE v_discord_id text;
BEGIN
  IF TG_OP='DELETE' THEN
    FOR v_discord_id IN
      SELECT d.discord_id FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id WHERE se.team_id=OLD.id
      UNION
      SELECT i.provider_id FROM auth.identities i JOIN public.team_principals p ON p.user_id=i.user_id WHERE i.provider='discord' AND p.team_id=OLD.id
    LOOP PERFORM market_private.enqueue_discord_role_sync(v_discord_id); END LOOP;
    RETURN OLD;
  END IF;
  IF TG_OP='UPDATE' AND OLD.discord_role_id IS DISTINCT FROM NEW.discord_role_id THEN
    FOR v_discord_id IN
      SELECT d.discord_id FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id WHERE se.team_id=NEW.id
      UNION
      SELECT i.provider_id FROM auth.identities i JOIN public.team_principals p ON p.user_id=i.user_id WHERE i.provider='discord' AND p.team_id=NEW.id
    LOOP PERFORM market_private.enqueue_discord_role_sync(v_discord_id); END LOOP;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS efl_team_role_sync ON public.teams;
CREATE TRIGGER efl_team_role_sync AFTER UPDATE OF discord_role_id OR DELETE ON public.teams
FOR EACH ROW EXECUTE FUNCTION market_private.queue_team_role_sync();

CREATE OR REPLACE FUNCTION public.claim_efl_role_sync(p_token text)
RETURNS TABLE(id bigint, discord_id text, desired_role_ids text[])
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, market_private
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN
    RAISE EXCEPTION 'Invalid bot token';
  END IF;
  RETURN QUERY
  WITH picked AS (
    SELECT o.id FROM market_private.discord_role_sync_outbox o
    WHERE o.delivered_at IS NULL AND (o.claimed_at IS NULL OR o.claimed_at < now()-interval '2 minutes')
    ORDER BY o.created_at FOR UPDATE SKIP LOCKED LIMIT 50
  ), claimed AS (
    UPDATE market_private.discord_role_sync_outbox o SET claimed_at=now()
    FROM picked p WHERE o.id=p.id RETURNING o.id,o.discord_id
  ), desired AS (
    SELECT c.id,c.discord_id,ARRAY(
      SELECT DISTINCT role_id FROM (
        SELECT CASE WHEN EXISTS (
          SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id
          JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived
          WHERE d.discord_id=c.discord_id AND d.active AND se.seat_type='race'
        ) THEN '1578854181500878889'::text END AS role_id
        UNION ALL
        SELECT CASE WHEN EXISTS (
          SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id
          JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived
          WHERE d.discord_id=c.discord_id AND d.active AND se.seat_type='reserve'
        ) THEN '1578854238581293186'::text END
        UNION ALL
        SELECT CASE WHEN EXISTS (
          SELECT 1 FROM public.drivers d WHERE d.discord_id=c.discord_id AND d.active
          AND d.free_agent_season_id IN (SELECT id FROM public.seasons WHERE NOT archived)
          AND NOT EXISTS (SELECT 1 FROM public.season_entries se JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE se.driver_id=d.id)
        ) THEN '1578854311448809633'::text END
        UNION ALL
        SELECT CASE WHEN EXISTS (
          SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id
          WHERE i.provider='discord' AND i.provider_id=c.discord_id
        ) THEN '1578854082062454834'::text END
        UNION ALL
        SELECT t.discord_role_id FROM public.teams t WHERE t.discord_role_id IS NOT NULL AND (
          EXISTS (SELECT 1 FROM public.drivers d JOIN public.season_entries se ON se.driver_id=d.id JOIN public.seasons s ON s.id=se.season_id AND NOT s.archived WHERE d.discord_id=c.discord_id AND se.team_id=t.id AND d.active)
          OR EXISTS (SELECT 1 FROM auth.identities i JOIN public.team_principals tp ON tp.user_id=i.user_id WHERE i.provider='discord' AND i.provider_id=c.discord_id AND tp.team_id=t.id)
        )
      ) roles WHERE role_id IS NOT NULL
    ) AS role_ids FROM claimed c
  )
  SELECT d.id,d.discord_id,d.role_ids FROM desired d;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_efl_role_sync(p_token text,p_ids bigint[],p_error text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
  UPDATE market_private.discord_role_sync_outbox SET claimed_at=NULL,
    delivered_at=CASE WHEN p_error IS NULL THEN now() ELSE NULL END,last_error=left(p_error,1000)
  WHERE id=ANY(p_ids);
END;
$$;

CREATE OR REPLACE FUNCTION public.request_efl_role_sync(p_token text,p_discord_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
  PERFORM market_private.enqueue_discord_role_sync(p_discord_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.apply_efl_discord_roles(p_token text,p_discord_id text,p_display_name text,p_avatar_url text,p_role_ids text[])
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private
AS $$
DECLARE
  v_season_id uuid; v_driver_id uuid; v_user_id uuid; v_team_id uuid; v_team_count integer;
  v_drivers boolean := '1578854181500878889'=ANY(coalesce(p_role_ids,'{}'));
  v_reserve boolean := '1578854238581293186'=ANY(coalesce(p_role_ids,'{}'));
  v_free boolean := '1578854311448809633'=ANY(coalesce(p_role_ids,'{}'));
  v_principal boolean := '1578854082062454834'=ANY(coalesce(p_role_ids,'{}'));
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
  IF p_discord_id IS NULL OR p_discord_id !~ '^[0-9]{17,20}$' THEN RAISE EXCEPTION 'Invalid Discord ID'; END IF;
  IF v_drivers AND v_reserve THEN RETURN 'conflict_driver_and_reserve'; END IF;
  IF (v_drivers OR v_reserve) AND v_free THEN RETURN 'conflict_free_agent_and_driver'; END IF;
  SELECT id INTO v_season_id FROM public.seasons WHERE NOT archived ORDER BY created_at DESC LIMIT 1;
  IF v_season_id IS NULL THEN RETURN 'no_active_season'; END IF;
  SELECT count(*),min(id::text)::uuid INTO v_team_count,v_team_id FROM public.teams WHERE discord_role_id=ANY(coalesce(p_role_ids,'{}'));
  IF v_team_count>1 AND NOT v_principal THEN RETURN 'conflict_multiple_teams'; END IF;
  IF v_team_count>1 AND (v_drivers OR v_reserve) THEN RETURN 'conflict_multiple_teams'; END IF;
  SELECT id INTO v_driver_id FROM public.drivers WHERE discord_id=p_discord_id LIMIT 1;
  IF v_driver_id IS NULL AND NOT v_free AND (v_drivers OR v_reserve) AND v_team_id IS NULL THEN RETURN 'missing_team_role'; END IF;
  IF v_driver_id IS NULL AND (v_free OR v_drivers OR v_reserve) THEN
    INSERT INTO public.drivers(name,discord_id,avatar_url,number,nationality,active,free_agent_season_id)
    VALUES(coalesce(nullif(trim(p_display_name),''),'Discord user'),p_discord_id,p_avatar_url,NULL,NULL,true,CASE WHEN v_free THEN v_season_id ELSE NULL END)
    RETURNING id INTO v_driver_id;
  END IF;
  IF v_driver_id IS NOT NULL THEN
    IF v_free OR (NOT v_drivers AND NOT v_reserve) THEN
      DELETE FROM public.season_entries WHERE driver_id=v_driver_id AND season_id=v_season_id;
      UPDATE public.drivers SET free_agent_season_id=v_season_id WHERE id=v_driver_id;
    ELSIF v_drivers OR v_reserve THEN
      IF v_team_id IS NULL THEN
        DELETE FROM public.season_entries WHERE driver_id=v_driver_id AND season_id=v_season_id;
        UPDATE public.drivers SET free_agent_season_id=v_season_id WHERE id=v_driver_id;
      ELSE
        INSERT INTO public.season_entries(season_id,driver_id,team_id,seat_type)
        VALUES(v_season_id,v_driver_id,v_team_id,CASE WHEN v_reserve THEN 'reserve' ELSE 'race' END)
        ON CONFLICT(season_id,driver_id) DO UPDATE SET team_id=EXCLUDED.team_id,seat_type=EXCLUDED.seat_type;
        UPDATE public.drivers SET free_agent_season_id=NULL WHERE id=v_driver_id;
      END IF;
    END IF;
  END IF;
  SELECT i.user_id INTO v_user_id FROM auth.identities i WHERE i.provider='discord' AND i.provider_id=p_discord_id LIMIT 1;
  IF v_user_id IS NOT NULL THEN
    IF v_principal AND v_team_count>0 THEN
      INSERT INTO public.team_principals(team_id,user_id)
      SELECT t.id,v_user_id FROM public.teams t WHERE t.discord_role_id=ANY(coalesce(p_role_ids,'{}'))
      ON CONFLICT(team_id) DO UPDATE SET user_id=EXCLUDED.user_id;
      DELETE FROM public.team_principal_invites WHERE discord_id=p_discord_id;
    ELSIF NOT v_principal THEN
      DELETE FROM public.team_principals WHERE user_id=v_user_id;
      DELETE FROM public.team_principal_invites WHERE discord_id=p_discord_id;
    ELSIF v_principal AND v_team_count=0 AND EXISTS(SELECT 1 FROM public.team_principals WHERE user_id=v_user_id) THEN
      PERFORM market_private.enqueue_discord_role_sync(p_discord_id);
    END IF;
  ELSIF v_principal AND v_team_count>0 THEN
    INSERT INTO public.team_principal_invites(team_id,discord_id,created_by)
    SELECT t.id,p_discord_id,NULL FROM public.teams t WHERE t.discord_role_id=ANY(coalesce(p_role_ids,'{}'))
    ON CONFLICT(team_id) DO UPDATE SET discord_id=EXCLUDED.discord_id;
  END IF;
  RETURN 'applied';
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_principal_appointment()
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public
AS $$
DECLARE actor uuid:=auth.uid(); discord_member_id text; claimed_count integer;
BEGIN
  IF actor IS NULL THEN RETURN false; END IF;
  SELECT provider_id INTO discord_member_id FROM auth.identities WHERE user_id=actor AND provider='discord' LIMIT 1;
  IF discord_member_id IS NULL THEN RETURN false; END IF;
  INSERT INTO public.team_principals(team_id,user_id)
  SELECT team_id,actor FROM public.team_principal_invites WHERE discord_id=discord_member_id
  ON CONFLICT(team_id) DO UPDATE SET user_id=EXCLUDED.user_id;
  GET DIAGNOSTICS claimed_count=ROW_COUNT;
  DELETE FROM public.team_principal_invites WHERE discord_id=discord_member_id;
  RETURN claimed_count>0;
END;
$$;

REVOKE ALL ON FUNCTION public.claim_efl_role_sync(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.complete_efl_role_sync(text,bigint[],text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.request_efl_role_sync(text,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.apply_efl_discord_roles(text,text,text,text,text[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_principal_appointment() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.claim_efl_role_sync(text) TO anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.complete_efl_role_sync(text,bigint[],text) TO anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.request_efl_role_sync(text,text) TO anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.apply_efl_discord_roles(text,text,text,text,text[]) TO anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.claim_principal_appointment() TO authenticated;

INSERT INTO market_private.discord_role_sync_outbox(discord_id)
SELECT DISTINCT discord_id FROM public.drivers WHERE discord_id IS NOT NULL
UNION
SELECT DISTINCT i.provider_id FROM auth.identities i JOIN public.team_principals p ON p.user_id=i.user_id
WHERE i.provider='discord' AND i.provider_id IS NOT NULL;
