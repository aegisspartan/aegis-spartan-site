-- Community announcement and tournament publishing.
-- Before running: replace the placeholder in the DO block with the email for
-- the existing Supabase Auth account that should manage community posts.

CREATE TABLE IF NOT EXISTS public.community_admins (
  user_id uuid PRIMARY KEY REFERENCES auth.users (id) ON DELETE CASCADE,
  granted_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.community_admins ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.community_admins FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.is_community_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.community_admins AS admin
    WHERE admin.user_id = auth.uid()
  );
$$;

REVOKE ALL ON FUNCTION public.is_community_admin() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_community_admin() TO authenticated;

CREATE TABLE IF NOT EXISTS public.community_posts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category text NOT NULL
    CHECK (category IN ('announcement', 'event', 'tournament')),
  title text NOT NULL
    CHECK (char_length(btrim(title)) BETWEEN 1 AND 120),
  body text NOT NULL
    CHECK (char_length(btrim(body)) BETWEEN 1 AND 5000),
  event_at timestamptz,
  created_by uuid NOT NULL DEFAULT auth.uid()
    REFERENCES auth.users (id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.community_posts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS community_posts_public_read ON public.community_posts;
CREATE POLICY community_posts_public_read
  ON public.community_posts FOR SELECT TO anon, authenticated
  USING (true);

DROP POLICY IF EXISTS community_posts_admin_insert ON public.community_posts;
CREATE POLICY community_posts_admin_insert
  ON public.community_posts FOR INSERT TO authenticated
  WITH CHECK (
    public.is_community_admin()
    AND created_by = (SELECT auth.uid())
  );

DROP POLICY IF EXISTS community_posts_admin_update ON public.community_posts;
CREATE POLICY community_posts_admin_update
  ON public.community_posts FOR UPDATE TO authenticated
  USING (public.is_community_admin())
  WITH CHECK (public.is_community_admin());

DROP POLICY IF EXISTS community_posts_admin_delete ON public.community_posts;
CREATE POLICY community_posts_admin_delete
  ON public.community_posts FOR DELETE TO authenticated
  USING (public.is_community_admin());

REVOKE ALL ON TABLE public.community_posts FROM PUBLIC, anon, authenticated;
GRANT SELECT (id, category, title, body, event_at, created_at, updated_at)
  ON public.community_posts TO anon, authenticated;
GRANT INSERT (category, title, body, event_at)
  ON public.community_posts TO authenticated;
GRANT UPDATE (category, title, body, event_at)
  ON public.community_posts TO authenticated;
GRANT DELETE ON TABLE public.community_posts TO authenticated;

CREATE OR REPLACE FUNCTION public.set_community_post_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
  NEW.updated_at := statement_timestamp();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.set_community_post_updated_at() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS community_posts_set_updated_at ON public.community_posts;
CREATE TRIGGER community_posts_set_updated_at
  BEFORE UPDATE ON public.community_posts
  FOR EACH ROW EXECUTE FUNCTION public.set_community_post_updated_at();

DO $$
DECLARE
  admin_email text := lower(btrim('yexelenzia@gmail.com'));
  admin_user_id uuid;
BEGIN
  SELECT id
  INTO admin_user_id
  FROM auth.users
  WHERE lower(email) = admin_email
  LIMIT 1;

  IF admin_user_id IS NULL THEN
    RAISE EXCEPTION 'No Supabase Auth user found for the supplied email. Create/sign in to the website account first, then run this script again.';
  END IF;

  INSERT INTO public.community_admins (user_id)
  VALUES (admin_user_id)
  ON CONFLICT (user_id) DO NOTHING;
END;
$$;

NOTIFY pgrst, 'reload schema';
