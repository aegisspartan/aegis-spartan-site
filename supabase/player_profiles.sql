-- Run this once in the Supabase SQL Editor for the AEGIS SPARTAN project.
-- It preserves the existing player_sessions table and its owner RLS policies.

CREATE TABLE IF NOT EXISTS public.player_profiles (
  user_id uuid PRIMARY KEY DEFAULT auth.uid() REFERENCES auth.users (id) ON DELETE CASCADE,
  discord_username text NOT NULL
    CHECK (char_length(btrim(discord_username)) BETWEEN 2 AND 32),
  games text[] NOT NULL DEFAULT ARRAY['ROS ORIGIN']::text[],
  avatar_path text,
  current_rank text NOT NULL DEFAULT 'Bronze',
  previous_rank text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.player_profiles
  ADD COLUMN IF NOT EXISTS avatar_path text,
  ADD COLUMN IF NOT EXISTS current_rank text NOT NULL DEFAULT 'Bronze',
  ADD COLUMN IF NOT EXISTS previous_rank text;

-- Replace the previous single-game constraint and migrate the old generic
-- selection to ROS ORIGIN so existing profiles remain valid.
ALTER TABLE public.player_profiles
  DROP CONSTRAINT IF EXISTS player_profiles_games_check;
UPDATE public.player_profiles
  SET games = array_replace(games, 'RULES OF SURVIVAL', 'ROS ORIGIN')
  WHERE games @> ARRAY['RULES OF SURVIVAL']::text[];
ALTER TABLE public.player_profiles
  ALTER COLUMN games SET DEFAULT ARRAY['ROS ORIGIN']::text[];
ALTER TABLE public.player_profiles
  ADD CONSTRAINT player_profiles_games_check CHECK (
    cardinality(games) > 0
    AND games <@ ARRAY['ROS ORIGIN', 'ROS REBORN', 'ROS INFINITY']::text[]
  );
ALTER TABLE public.player_profiles
  DROP CONSTRAINT IF EXISTS player_profiles_current_rank_check;
ALTER TABLE public.player_profiles
  ADD CONSTRAINT player_profiles_current_rank_check
  CHECK (current_rank IN ('Bronze', 'Silver', 'Gold', 'Platinum', 'Diamond', 'Grandmaster'));
ALTER TABLE public.player_profiles
  DROP CONSTRAINT IF EXISTS player_profiles_previous_rank_check;
ALTER TABLE public.player_profiles
  ADD CONSTRAINT player_profiles_previous_rank_check
  CHECK (previous_rank IS NULL OR previous_rank IN ('Bronze', 'Silver', 'Gold', 'Platinum', 'Diamond', 'Grandmaster'));
ALTER TABLE public.player_profiles
  DROP CONSTRAINT IF EXISTS player_profiles_avatar_path_check;
ALTER TABLE public.player_profiles
  ADD CONSTRAINT player_profiles_avatar_path_check
  CHECK (avatar_path IS NULL OR split_part(avatar_path, '/', 1) = user_id::text);

ALTER TABLE public.player_profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS player_profiles_owner_read ON public.player_profiles;
CREATE POLICY player_profiles_owner_read
  ON public.player_profiles FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS player_profiles_owner_insert ON public.player_profiles;
CREATE POLICY player_profiles_owner_insert
  ON public.player_profiles FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS player_profiles_owner_update ON public.player_profiles;
CREATE POLICY player_profiles_owner_update
  ON public.player_profiles FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.player_profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT (user_id, discord_username, games, avatar_path) ON public.player_profiles TO authenticated;
GRANT INSERT (discord_username, games, avatar_path) ON public.player_profiles TO authenticated;
GRANT UPDATE (discord_username, games, avatar_path) ON public.player_profiles TO authenticated;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('player-avatars', 'player-avatars', true, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
SET public = EXCLUDED.public,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS player_avatars_owner_upload ON storage.objects;
CREATE POLICY player_avatars_owner_upload
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'player-avatars'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  );

CREATE OR REPLACE FUNCTION public.set_player_profile_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
  NEW.updated_at := statement_timestamp();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.set_player_profile_updated_at() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS player_profiles_set_updated_at ON public.player_profiles;
CREATE TRIGGER player_profiles_set_updated_at
  BEFORE UPDATE ON public.player_profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_player_profile_updated_at();

-- Session rows remain private to their owner; the public ranking endpoint below
-- returns aggregate time only. Restrict writes to starting and ending sessions.
ALTER TABLE public.player_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.player_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT (id, player_id, started_at, ended_at) ON public.player_sessions TO authenticated;
GRANT INSERT (player_id) ON public.player_sessions TO authenticated;
GRANT UPDATE (ended_at) ON public.player_sessions TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_player_session_timestamps()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF auth.uid() IS NULL OR NEW.player_id IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'A player may only start their own session.';
    END IF;
    NEW.started_at := statement_timestamp();
    NEW.ended_at := NULL;
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL OR OLD.player_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'A player may only update their own session.';
  END IF;
  IF NEW.player_id IS DISTINCT FROM OLD.player_id
     OR NEW.started_at IS DISTINCT FROM OLD.started_at THEN
    RAISE EXCEPTION 'Session owner and start time cannot be changed.';
  END IF;
  IF OLD.ended_at IS NOT NULL AND NEW.ended_at IS DISTINCT FROM OLD.ended_at THEN
    RAISE EXCEPTION 'An ended session cannot be changed.';
  END IF;
  IF OLD.ended_at IS NULL AND NEW.ended_at IS NOT NULL THEN
    NEW.ended_at := LEAST(NEW.ended_at, statement_timestamp());
    IF NEW.ended_at < OLD.started_at THEN
      RAISE EXCEPTION 'Session end time cannot be before its start time.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_player_session_timestamps() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS player_sessions_guard_timestamps ON public.player_sessions;
CREATE TRIGGER player_sessions_guard_timestamps
  BEFORE INSERT OR UPDATE ON public.player_sessions
  FOR EACH ROW EXECUTE FUNCTION public.guard_player_session_timestamps();

-- Internal ranking data includes the account UUID only so the owner-only RPC
-- can select the caller's row. This internal function is not executable by API roles.
-- Drop the old RPCs first because PostgreSQL cannot change a function's
-- returned columns with CREATE OR REPLACE.
DROP FUNCTION IF EXISTS public.get_player_leaderboard();
DROP FUNCTION IF EXISTS public.get_my_player_profile();
DROP FUNCTION IF EXISTS public._player_profile_rankings();

CREATE FUNCTION public._player_profile_rankings()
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
  WITH session_totals AS (
    SELECT
      ps.player_id,
      floor(sum(greatest(
        0::numeric,
        extract(epoch FROM (
          least(coalesce(ps.ended_at, statement_timestamp()), statement_timestamp())
          - ps.started_at
        ))
      )))::bigint AS total_seconds
    FROM public.player_sessions AS ps
    GROUP BY ps.player_id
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

REVOKE ALL ON FUNCTION public._player_profile_rankings() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_player_leaderboard()
RETURNS TABLE (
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
  SELECT
    ranking.discord_username,
    ranking.games,
    ranking.avatar_path,
    ranking.current_rank,
    ranking.previous_rank,
    ranking.total_hours,
    ranking.points,
    ranking.achievements,
    ranking.leaderboard_position
  FROM public._player_profile_rankings() AS ranking
  ORDER BY ranking.leaderboard_position, ranking.discord_username;
$$;

CREATE OR REPLACE FUNCTION public.get_my_player_profile()
RETURNS TABLE (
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
  SELECT
    ranking.discord_username,
    ranking.games,
    ranking.avatar_path,
    ranking.current_rank,
    ranking.previous_rank,
    ranking.total_hours,
    ranking.points,
    ranking.achievements,
    ranking.leaderboard_position
  FROM public._player_profile_rankings() AS ranking
  WHERE ranking.user_id = auth.uid();
$$;

REVOKE ALL ON FUNCTION public.get_player_leaderboard() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_player_leaderboard() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_my_player_profile() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_player_profile() TO authenticated;

NOTIFY pgrst, 'reload schema';
