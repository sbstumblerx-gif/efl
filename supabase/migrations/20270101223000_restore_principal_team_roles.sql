-- If a principal retains their Principals role but removes the team role
-- manually, queue the canonical appointment role so the bot restores it.
CREATE OR REPLACE FUNCTION public.apply_efl_discord_roles(
 p_token text,p_discord_id text,p_display_name text,p_avatar_url text,p_role_ids text[]
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,market_private
AS $$
DECLARE
 v_season_id uuid; v_driver_id uuid; v_user_id uuid; v_team_id uuid; v_team_count integer;
 v_drivers boolean:='1578854181500878889'=ANY(coalesce(p_role_ids,'{}'));
 v_reserve boolean:='1578854238581293186'=ANY(coalesce(p_role_ids,'{}'));
 v_free boolean:='1578854311448809633'=ANY(coalesce(p_role_ids,'{}'));
 v_principal boolean:='1578854082062454834'=ANY(coalesce(p_role_ids,'{}'));
BEGIN
 IF NOT EXISTS(SELECT 1 FROM market_private.discord_bot_config c WHERE c.singleton AND c.token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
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
 ELSIF v_principal AND v_team_count=0 AND EXISTS(SELECT 1 FROM public.team_principal_invites WHERE discord_id=p_discord_id) THEN
  PERFORM market_private.enqueue_discord_role_sync(p_discord_id);
 END IF;
 RETURN 'applied';
END;
$$;