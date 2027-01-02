-- Keep race-driver and reserve-driver capacity independent for every team.
-- A team may have two race drivers plus one reserve driver in the same season.
CREATE OR REPLACE FUNCTION public.review_efl_signup_application(
  p_token text, p_application_id uuid, p_actor_discord_id text, p_action text, p_team_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private,auth
AS $$
DECLARE
  a public.team_signup_applications%ROWTYPE;
  v_actor_user_id uuid;
  v_driver_id uuid;
  v_number integer;
  v_seat_type text;
  v_is_principal boolean;
  v_is_driver boolean;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config WHERE singleton AND token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
  IF p_action NOT IN ('accept','decline') THEN RAISE EXCEPTION 'Invalid review action'; END IF;
  SELECT * INTO a FROM public.team_signup_applications WHERE id=p_application_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Application not found'; END IF;
  IF a.status <> 'pending' THEN RETURN jsonb_build_object('status','already_reviewed'); END IF;
  IF p_team_id <> a.first_team_id AND (a.second_team_id IS NULL OR p_team_id <> a.second_team_id) THEN RETURN jsonb_build_object('status','not_authorized'); END IF;
  SELECT user_id INTO v_actor_user_id FROM auth.identities WHERE provider='discord' AND provider_id=p_actor_discord_id LIMIT 1;
  IF v_actor_user_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.team_principals tp
    WHERE tp.user_id=v_actor_user_id
      AND (('Team principal'=ANY(a.roles) AND NOT ('Driver'=ANY(a.roles) OR 'Reserve driver'=ANY(a.roles))) OR tp.team_id IN (a.first_team_id,a.second_team_id))
  ) THEN RETURN jsonb_build_object('status','not_authorized'); END IF;
  IF p_action='decline' THEN
    UPDATE public.team_signup_applications SET status='declined',decision_team_id=p_team_id,reviewed_by_discord_id=p_actor_discord_id,reviewed_at=now() WHERE id=a.id;
    RETURN jsonb_build_object('status','declined');
  END IF;

  -- Serialize approvals for this team so simultaneous clicks cannot overfill either seat type.
  PERFORM 1 FROM public.teams WHERE id=p_team_id FOR UPDATE;
  v_is_driver := 'Driver'=ANY(a.roles) OR 'Reserve driver'=ANY(a.roles);
  v_is_principal := 'Team principal'=ANY(a.roles);
  IF v_is_principal AND EXISTS(SELECT 1 FROM public.team_principals WHERE team_id=p_team_id) THEN
    RETURN jsonb_build_object('status','principal_seat_filled');
  END IF;
  IF v_is_driver THEN
    v_seat_type := CASE WHEN 'Reserve driver'=ANY(a.roles) THEN 'reserve' ELSE 'race' END;
    SELECT id INTO v_driver_id FROM public.drivers WHERE discord_id=a.applicant_discord_id LIMIT 1;
    IF v_driver_id IS NOT NULL AND EXISTS(SELECT 1 FROM public.season_entries WHERE season_id=a.season_id AND driver_id=v_driver_id) THEN
      RETURN jsonb_build_object('status','driver_already_has_seat');
    END IF;
    IF v_seat_type='race' AND (
      SELECT count(*) FROM public.season_entries
      WHERE season_id=a.season_id AND team_id=p_team_id AND coalesce(seat_type,'race') <> 'reserve'
    ) >= 2 THEN
      RETURN jsonb_build_object('status','seat_full');
    END IF;
    IF v_seat_type='reserve' AND (
      SELECT count(*) FROM public.season_entries
      WHERE season_id=a.season_id AND team_id=p_team_id AND seat_type='reserve'
    ) >= 1 THEN
      RETURN jsonb_build_object('status','reserve_seat_full');
    END IF;
    IF v_driver_id IS NULL THEN
      SELECT n INTO v_number FROM unnest(a.number_preferences) WITH ORDINALITY AS x(n,ord)
      WHERE NOT EXISTS(SELECT 1 FROM public.drivers d WHERE d.number=x.n)
      ORDER BY ord LIMIT 1;
      IF v_number IS NULL THEN RETURN jsonb_build_object('status','number_unavailable'); END IF;
      INSERT INTO public.drivers(name,number,nationality,discord_id,active)
      VALUES(a.driver_name,v_number,a.nationality,a.applicant_discord_id,true)
      RETURNING id INTO v_driver_id;
    END IF;
    INSERT INTO public.season_entries(season_id,driver_id,team_id,seat_type)
    VALUES(a.season_id,v_driver_id,p_team_id,v_seat_type);
    UPDATE public.drivers SET free_agent_season_id=NULL,active=true WHERE id=v_driver_id;
  END IF;

  IF v_is_principal THEN
    SELECT user_id INTO v_actor_user_id FROM auth.identities WHERE provider='discord' AND provider_id=a.applicant_discord_id LIMIT 1;
    IF v_actor_user_id IS NOT NULL THEN
      INSERT INTO public.team_principals(team_id,user_id) VALUES(p_team_id,v_actor_user_id);
    ELSE
      INSERT INTO public.team_principal_invites(team_id,discord_id,created_by)
      VALUES(p_team_id,a.applicant_discord_id,NULL)
      ON CONFLICT(team_id) DO UPDATE SET discord_id=EXCLUDED.discord_id;
    END IF;
  END IF;
  UPDATE public.team_signup_applications
  SET status='accepted',decision_team_id=p_team_id,driver_id=v_driver_id,
      reviewed_by_discord_id=p_actor_discord_id,reviewed_at=now()
  WHERE id=a.id;
  RETURN jsonb_build_object('status','accepted','driver_id',v_driver_id);
END;
$$;

REVOKE ALL ON FUNCTION public.review_efl_signup_application(text,uuid,text,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.review_efl_signup_application(text,uuid,text,text,uuid) TO anon,authenticated,service_role;
