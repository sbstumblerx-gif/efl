ALTER TABLE public.team_signup_applications
  ADD COLUMN IF NOT EXISTS notification_team_id uuid REFERENCES public.teams(id);

CREATE OR REPLACE FUNCTION public.list_efl_pending_signup_reviews(p_token text)
RETURNS TABLE(application_id uuid, applicant_discord_id text, team_id uuid)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config WHERE singleton AND token=p_token) THEN
    RAISE EXCEPTION 'Invalid bot token';
  END IF;
  RETURN QUERY
  SELECT a.id,a.applicant_discord_id,coalesce(a.notification_team_id,a.first_team_id)
  FROM public.team_signup_applications a
  WHERE a.status='pending'
  ORDER BY a.created_at;
END;
$$;
REVOKE ALL ON FUNCTION public.list_efl_pending_signup_reviews(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.list_efl_pending_signup_reviews(text) TO anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.submit_efl_signup_application(
  p_token text, p_applicant_discord_id text, p_applicant_name text,
  p_roles text[], p_driver_name text, p_numbers integer[], p_nationality text,
  p_first_team_id uuid, p_second_team_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,market_private,auth
AS $$
DECLARE
  v_season_id uuid;
  v_application_id uuid;
  v_recipients text[];
  v_review_team_id uuid;
  v_driver_role boolean := ('Driver'=ANY(coalesce(p_roles,'{}')) OR 'Reserve driver'=ANY(coalesce(p_roles,'{}')));
BEGIN
  IF NOT EXISTS (SELECT 1 FROM market_private.discord_bot_config WHERE singleton AND token=p_token) THEN RAISE EXCEPTION 'Invalid bot token'; END IF;
  IF p_applicant_discord_id !~ '^[0-9]{17,20}$' THEN RAISE EXCEPTION 'Invalid Discord ID'; END IF;
  IF cardinality(p_roles) NOT BETWEEN 1 AND 2
     OR NOT (p_roles <@ ARRAY['Driver','Reserve driver','Team principal']::text[])
     OR ('Driver'=ANY(p_roles) AND 'Reserve driver'=ANY(p_roles)) THEN RAISE EXCEPTION 'Invalid application roles'; END IF;
  IF p_first_team_id IS NULL OR p_second_team_id=p_first_team_id THEN RAISE EXCEPTION 'Invalid team preferences'; END IF;
  IF v_driver_role AND (p_driver_name IS NULL OR trim(p_driver_name)='' OR cardinality(p_numbers)<>3
     OR (SELECT count(DISTINCT n) FROM unnest(p_numbers) n)<>3
     OR EXISTS(SELECT 1 FROM unnest(p_numbers) n WHERE n<1 OR n>99)) THEN RAISE EXCEPTION 'Invalid driver details'; END IF;
  SELECT id INTO v_season_id FROM public.seasons WHERE NOT archived ORDER BY created_at DESC LIMIT 1;
  IF v_season_id IS NULL THEN RAISE EXCEPTION 'No active season'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.teams WHERE id=p_first_team_id)
     OR (p_second_team_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.teams WHERE id=p_second_team_id)) THEN RAISE EXCEPTION 'Team not found'; END IF;
  IF EXISTS(SELECT 1 FROM public.team_signup_applications WHERE applicant_discord_id=p_applicant_discord_id AND status='pending') THEN
    RAISE EXCEPTION 'An application is already pending for this Discord account';
  END IF;
  INSERT INTO public.team_signup_applications(
    season_id,applicant_discord_id,applicant_name,roles,driver_name,number_preferences,nationality,first_team_id,second_team_id
  ) VALUES (
    v_season_id,p_applicant_discord_id,left(p_applicant_name,100),p_roles,
    CASE WHEN v_driver_role THEN left(trim(p_driver_name),50) END,
    CASE WHEN v_driver_role THEN p_numbers ELSE '{}'::integer[] END,
    CASE WHEN v_driver_role THEN nullif(left(trim(coalesce(p_nationality,'')),50),'') END,
    p_first_team_id,p_second_team_id
  ) RETURNING id INTO v_application_id;

  IF 'Team principal'=ANY(p_roles) AND NOT v_driver_role THEN
    SELECT array_agg(DISTINCT i.provider_id), p_first_team_id
      INTO v_recipients,v_review_team_id
    FROM public.team_principals tp JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord';
  ELSE
    SELECT array_agg(DISTINCT i.provider_id), p_first_team_id
      INTO v_recipients,v_review_team_id
    FROM public.team_principals tp JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord'
    WHERE tp.team_id=p_first_team_id;
    IF coalesce(cardinality(v_recipients),0)=0 AND p_second_team_id IS NOT NULL THEN
      SELECT array_agg(DISTINCT i.provider_id), p_second_team_id
        INTO v_recipients,v_review_team_id
      FROM public.team_principals tp JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord'
      WHERE tp.team_id=p_second_team_id;
    END IF;
  END IF;
  UPDATE public.team_signup_applications SET notification_team_id=v_review_team_id WHERE id=v_application_id;
  RETURN jsonb_build_object('application_id',v_application_id,'recipient_discord_ids',coalesce(v_recipients,'{}'::text[]),'review_team_id',v_review_team_id);
END;
$$;
REVOKE ALL ON FUNCTION public.submit_efl_signup_application(text,text,text,text[],text,integer[],text,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_efl_signup_application(text,text,text,text[],text,integer[],text,uuid,uuid) TO anon,authenticated,service_role;
