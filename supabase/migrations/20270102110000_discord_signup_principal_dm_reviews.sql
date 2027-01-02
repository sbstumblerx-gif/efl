-- Persistent EFL signup applications and atomic principal review.
CREATE TABLE IF NOT EXISTS public.team_signup_applications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  season_id uuid NOT NULL REFERENCES public.seasons(id),
  applicant_discord_id text NOT NULL CHECK (applicant_discord_id ~ '^[0-9]{17,20}$'),
  applicant_name text NOT NULL,
  roles text[] NOT NULL CHECK (cardinality(roles) BETWEEN 1 AND 2),
  driver_name text,
  number_preferences integer[] NOT NULL DEFAULT '{}',
  nationality text,
  first_team_id uuid NOT NULL REFERENCES public.teams(id),
  second_team_id uuid REFERENCES public.teams(id),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','declined')),
  decision_team_id uuid REFERENCES public.teams(id),
  driver_id uuid REFERENCES public.drivers(id),
  reviewed_by_discord_id text,
  reviewed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (second_team_id IS NULL OR second_team_id <> first_team_id),
  CHECK (('Driver' = ANY(roles) OR 'Reserve driver' = ANY(roles)) = (driver_name IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS team_signup_one_pending_per_applicant
  ON public.team_signup_applications(applicant_discord_id) WHERE status='pending';
CREATE INDEX IF NOT EXISTS team_signup_applications_created_idx
  ON public.team_signup_applications(created_at DESC);
ALTER TABLE public.team_signup_applications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.team_signup_applications FROM PUBLIC, anon, authenticated;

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
    FROM public.team_principals tp
    JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord';
  ELSE
    SELECT array_agg(DISTINCT i.provider_id), p_first_team_id
      INTO v_recipients,v_review_team_id
    FROM public.team_principals tp
    JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord'
    WHERE tp.team_id=p_first_team_id;
    IF coalesce(cardinality(v_recipients),0)=0 AND p_second_team_id IS NOT NULL THEN
      SELECT array_agg(DISTINCT i.provider_id), p_second_team_id
        INTO v_recipients,v_review_team_id
      FROM public.team_principals tp
      JOIN auth.identities i ON i.user_id=tp.user_id AND i.provider='discord'
      WHERE tp.team_id=p_second_team_id;
    END IF;
  END IF;
  RETURN jsonb_build_object('application_id',v_application_id,'recipient_discord_ids',coalesce(v_recipients,'{}'::text[]),'review_team_id',v_review_team_id);
END;
$$;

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
    IF v_seat_type='race' AND (SELECT count(*) FROM public.season_entries WHERE season_id=a.season_id AND team_id=p_team_id AND seat_type='race')>=2 THEN
      RETURN jsonb_build_object('status','seat_full');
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

REVOKE ALL ON FUNCTION public.submit_efl_signup_application(text,text,text,text[],text,integer[],text,uuid,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.review_efl_signup_application(text,uuid,text,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_efl_signup_application(text,text,text,text[],text,integer[],text,uuid,uuid) TO anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.review_efl_signup_application(text,uuid,text,text,uuid) TO anon,authenticated,service_role;
