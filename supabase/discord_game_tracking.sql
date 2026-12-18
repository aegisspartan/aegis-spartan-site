-- Run after player_profiles.sql. Discord activity is optional and is recorded
-- only for players who link their account and select ROS ORIGIN.

ALTER TABLE public.player_profiles
  ADD COLUMN IF NOT EXISTS discord_user_id text;

CREATE UNIQUE INDEX IF NOT EXISTS player_profiles_discord_user_id_key
  ON public.player_profiles (discord_user_id)
  WHERE discord_user_id IS NOT NULL;

GRANT SELECT (discord_user_id)
  ON public.player_profiles TO authenticated;
REVOKE INSERT (current_rank, previous_rank), UPDATE (current_rank, previous_rank)
  ON public.player_profiles FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.discord_link_codes (
  code text PRIMARY KEY
    CHECK (code ~ '^[0-9a-f]{48}$'),
  discord_user_id text NOT NULL
    CHECK (discord_user_id ~ '^[0-9]{17,20}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  used_at timestamptz
);

ALTER TABLE public.discord_link_codes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.discord_link_codes FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.discord_link_codes TO service_role;

CREATE TABLE IF NOT EXISTS public.discord_game_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  player_id uuid NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  discord_user_id text NOT NULL
    CHECK (discord_user_id ~ '^[0-9]{17,20}$'),
  game text NOT NULL CHECK (game = 'ROS ORIGIN'),
  started_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  ended_at timestamptz,
  CHECK (ended_at IS NULL OR ended_at >= started_at)
);

ALTER TABLE public.discord_game_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.discord_game_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE
  ON TABLE public.discord_game_sessions TO service_role;

CREATE UNIQUE INDEX IF NOT EXISTS discord_game_sessions_one_open_per_player
  ON public.discord_game_sessions (player_id)
  WHERE ended_at IS NULL;

CREATE INDEX IF NOT EXISTS discord_game_sessions_player_started_at
  ON public.discord_game_sessions (player_id, started_at);

CREATE OR REPLACE FUNCTION public.link_my_discord_account(p_code text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  linked_discord_user_id text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'You must be signed in to link Discord.';
  END IF;

  IF p_code IS NULL OR p_code !~ '^[0-9a-f]{48}$' THEN
    RAISE EXCEPTION 'That link code is invalid or expired.';
  END IF;

  SELECT code_row.discord_user_id
  INTO linked_discord_user_id
  FROM public.discord_link_codes AS code_row
  WHERE code_row.code = p_code
    AND code_row.used_at IS NULL
    AND code_row.expires_at > statement_timestamp()
  FOR UPDATE;

  IF linked_discord_user_id IS NULL THEN
    RAISE EXCEPTION 'That link code is invalid or expired.';
  END IF;

  UPDATE public.player_profiles
  SET discord_user_id = linked_discord_user_id
  WHERE user_id = auth.uid()
    AND (discord_user_id IS NULL OR discord_user_id = linked_discord_user_id);

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Create a player profile first, or unlink the current Discord account.';
  END IF;

  UPDATE public.discord_link_codes
  SET used_at = statement_timestamp()
  WHERE code = p_code;

  RETURN true;
EXCEPTION
  WHEN unique_violation THEN
    RAISE EXCEPTION 'That Discord account is already linked to another player profile.';
END;
$$;

REVOKE ALL ON FUNCTION public.link_my_discord_account(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.link_my_discord_account(text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.unlink_my_discord_account()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'You must be signed in to unlink Discord.';
  END IF;

  UPDATE public.discord_game_sessions
  SET ended_at = GREATEST(started_at, statement_timestamp())
  WHERE player_id = auth.uid()
    AND ended_at IS NULL;

  UPDATE public.player_profiles
  SET discord_user_id = NULL
  WHERE user_id = auth.uid();

  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.unlink_my_discord_account()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.unlink_my_discord_account()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.start_discord_game_session(
  p_discord_user_id text,
  p_game text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  linked_player_id uuid;
BEGIN
  IF p_discord_user_id IS NULL
     OR p_discord_user_id !~ '^[0-9]{17,20}$'
     OR p_game IS DISTINCT FROM 'ROS ORIGIN' THEN
    RETURN false;
  END IF;

  SELECT profile.user_id
  INTO linked_player_id
  FROM public.player_profiles AS profile
  WHERE profile.discord_user_id = p_discord_user_id
    AND profile.games @> ARRAY[p_game]::text[];

  IF linked_player_id IS NULL THEN
    RETURN false;
  END IF;

  INSERT INTO public.discord_game_sessions (
    player_id,
    discord_user_id,
    game
  )
  VALUES (
    linked_player_id,
    p_discord_user_id,
    p_game
  )
  ON CONFLICT (player_id) WHERE ended_at IS NULL DO NOTHING;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.start_discord_game_session(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.start_discord_game_session(text, text)
  TO service_role;

CREATE OR REPLACE FUNCTION public.end_discord_game_session(
  p_discord_user_id text,
  p_game text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF p_discord_user_id IS NULL
     OR p_discord_user_id !~ '^[0-9]{17,20}$'
     OR p_game IS DISTINCT FROM 'ROS ORIGIN' THEN
    RETURN false;
  END IF;

  UPDATE public.discord_game_sessions
  SET ended_at = GREATEST(started_at, statement_timestamp())
  WHERE discord_user_id = p_discord_user_id
    AND game = p_game
    AND ended_at IS NULL;

  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.end_discord_game_session(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.end_discord_game_session(text, text)
  TO service_role;

CREATE OR REPLACE FUNCTION public.reset_discord_game_sessions()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  closed_count integer;
BEGIN
  UPDATE public.discord_game_sessions
  SET ended_at = GREATEST(started_at, statement_timestamp())
  WHERE ended_at IS NULL;

  GET DIAGNOSTICS closed_count = ROW_COUNT;
  RETURN closed_count;
END;
$$;

REVOKE ALL ON FUNCTION public.reset_discord_game_sessions()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reset_discord_game_sessions()
  TO service_role;

CREATE OR REPLACE FUNCTION public.get_active_discord_game_users()
RETURNS TABLE (discord_user_id text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT DISTINCT session.discord_user_id
  FROM public.discord_game_sessions AS session
  WHERE session.ended_at IS NULL;
$$;

REVOKE ALL ON FUNCTION public.get_active_discord_game_users()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_active_discord_game_users()
  TO service_role;

CREATE OR REPLACE FUNCTION public.close_unselected_discord_game_sessions()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF NOT (NEW.games @> ARRAY['ROS ORIGIN']::text[]) THEN
    UPDATE public.discord_game_sessions
    SET ended_at = GREATEST(started_at, statement_timestamp())
    WHERE player_id = NEW.user_id
      AND game = 'ROS ORIGIN'
      AND ended_at IS NULL;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.close_unselected_discord_game_sessions()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS player_profiles_close_unselected_discord_session
  ON public.player_profiles;
CREATE TRIGGER player_profiles_close_unselected_discord_session
  AFTER UPDATE OF games ON public.player_profiles
  FOR EACH ROW EXECUTE FUNCTION public.close_unselected_discord_game_sessions();

CREATE OR REPLACE FUNCTION public._player_profile_rankings()
RETURNS TABLE (
  user_id uuid,
  discord_username text,
  games text[],
  avatar_path text,
  current_rank text,
  previous_rank text,
  total_hours bigint,
  points integer,
  achievements text[],
  leaderboard_position bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  WITH session_intervals AS (
    SELECT
      session.player_id,
      session.started_at,
      least(coalesce(session.ended_at, statement_timestamp()), statement_timestamp()) AS ended_at
    FROM public.player_sessions AS session
    UNION ALL
    SELECT
      session.player_id,
      session.started_at,
      least(coalesce(session.ended_at, statement_timestamp()), statement_timestamp()) AS ended_at
    FROM public.discord_game_sessions AS session
  ),
  valid_intervals AS (
    SELECT player_id, started_at, ended_at
    FROM session_intervals
    WHERE started_at < ended_at
  ),
  ordered_intervals AS (
    SELECT
      player_id,
      started_at,
      ended_at,
      coalesce(
        max(ended_at) OVER (
          PARTITION BY player_id
          ORDER BY started_at, ended_at
          ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ),
        '-infinity'::timestamptz
      ) AS previous_end
    FROM valid_intervals
  ),
  grouped_intervals AS (
    SELECT
      player_id,
      started_at,
      ended_at,
      sum(CASE WHEN started_at > previous_end THEN 1 ELSE 0 END) OVER (
        PARTITION BY player_id
        ORDER BY started_at, ended_at
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      ) AS interval_group
    FROM ordered_intervals
  ),
  merged_intervals AS (
    SELECT
      player_id,
      interval_group,
      min(started_at) AS started_at,
      max(ended_at) AS ended_at
    FROM grouped_intervals
    GROUP BY player_id, interval_group
  ),
  session_totals AS (
    SELECT
      player_id,
      floor(sum(extract(epoch FROM (ended_at - started_at))))::bigint AS total_seconds
    FROM merged_intervals
    GROUP BY player_id
  ),
  scores AS (
    SELECT
      profile.user_id,
      profile.discord_username,
      profile.games,
      profile.avatar_path,
      CASE
        WHEN floor(coalesce(session.total_seconds, 0)::numeric / 3600) >= 50 THEN 'Elite'
        WHEN floor(coalesce(session.total_seconds, 0)::numeric / 3600) >= 25 THEN 'Vanguard'
        WHEN floor(coalesce(session.total_seconds, 0)::numeric / 3600) >= 10 THEN 'Spartan'
        ELSE 'Recruit'
      END AS current_rank,
      profile.previous_rank,
      floor(coalesce(session.total_seconds, 0)::numeric / 3600)::bigint AS total_hours,
      floor(coalesce(session.total_seconds, 0)::numeric / 3600)::integer AS points,
      coalesce(session.total_seconds, 0)::bigint AS total_seconds
    FROM public.player_profiles AS profile
    LEFT JOIN session_totals AS session ON session.player_id = profile.user_id
  ),
  ranked AS (
    SELECT
      scores.*,
      array_remove(ARRAY[
        CASE WHEN scores.total_hours >= 1 THEN 'First Hour' END,
        CASE WHEN scores.total_hours >= 10 THEN '10 Hours' END,
        CASE WHEN scores.total_hours >= 50 THEN '50 Hours' END,
        CASE WHEN scores.total_hours >= 100 THEN '100 Hours' END
      ]::text[], NULL::text) AS achievements,
      dense_rank() OVER (ORDER BY scores.points DESC, scores.total_seconds DESC) AS leaderboard_position
    FROM scores
  )
  SELECT
    ranked.user_id,
    ranked.discord_username,
    ranked.games,
    ranked.avatar_path,
    ranked.current_rank,
    ranked.previous_rank,
    ranked.total_hours,
    ranked.points,
    ranked.achievements,
    ranked.leaderboard_position
  FROM ranked;
$$;

NOTIFY pgrst, 'reload schema';
