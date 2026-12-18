-- Run after player_profiles.sql and community_announcements.sql.
-- Members may submit screenshots and YouTube, TikTok, or Facebook links; only approved highlights are public.

CREATE TABLE IF NOT EXISTS public.community_highlights (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL DEFAULT auth.uid()
    REFERENCES auth.users (id) ON DELETE CASCADE,
  title text NOT NULL
    CHECK (char_length(btrim(title)) BETWEEN 1 AND 100),
  caption text NOT NULL DEFAULT ''
    CHECK (char_length(caption) <= 500),
  media_type text NOT NULL
    CHECK (media_type IN ('image', 'video')),
  media_path text,
  video_url text,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'approved', 'rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  CONSTRAINT community_highlights_media_check CHECK (
    (
      media_type = 'image'
      AND media_path IS NOT NULL
      AND media_path ~ ('^' || owner_id::text || '/[0-9a-f-]{36}\.(jpg|png|webp)$')
      AND video_url IS NULL
    )
    OR
    (
      media_type = 'video'
      AND media_path IS NULL
      AND video_url IS NOT NULL
      AND (
        video_url ~ '^https://(www\.|m\.)?(youtube\.com/(watch\?v=[A-Za-z0-9_-]{11}|shorts/[A-Za-z0-9_-]{11})|youtu\.be/[A-Za-z0-9_-]{11})([?&].*)?$'
        OR video_url ~ '^https://(www\.)?tiktok\.com/@[A-Za-z0-9._]+/video/[0-9]+/?([?].*)?$'
        OR video_url ~ '^https://(vm|vt)\.tiktok\.com/[A-Za-z0-9_-]+/?([?].*)?$'
        OR video_url ~ '^https://(www\.|m\.)?facebook\.com/(watch/?[?]v=[0-9]+|reels?/[A-Za-z0-9._-]+|videos/[0-9]+|[^/?#]+/videos/[0-9]+|[^/?#]+/videos/[^/?#]+/[0-9]+|share/[vr]/[A-Za-z0-9._-]+)/?([?&].*)?$'
        OR video_url ~ '^https://fb\.watch/[A-Za-z0-9_-]+/?([?].*)?$'
      )
    )
  )
);

CREATE INDEX IF NOT EXISTS community_highlights_status_created_at
  ON public.community_highlights (status, created_at DESC);
CREATE INDEX IF NOT EXISTS community_highlights_owner_created_at
  ON public.community_highlights (owner_id, created_at DESC);

ALTER TABLE public.community_highlights ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.community_highlights FROM PUBLIC, anon, authenticated;

GRANT SELECT (id, title, caption, media_type, media_path, video_url, status, created_at)
  ON public.community_highlights TO anon, authenticated;
GRANT INSERT (title, caption, media_type, media_path, video_url)
  ON public.community_highlights TO authenticated;
GRANT UPDATE (status) ON public.community_highlights TO authenticated;
GRANT DELETE ON TABLE public.community_highlights TO authenticated;

DROP POLICY IF EXISTS community_highlights_public_read
  ON public.community_highlights;
CREATE POLICY community_highlights_public_read
  ON public.community_highlights FOR SELECT TO anon
  USING (status = 'approved');

DROP POLICY IF EXISTS community_highlights_member_read
  ON public.community_highlights;
CREATE POLICY community_highlights_member_read
  ON public.community_highlights FOR SELECT TO authenticated
  USING (
    status = 'approved'
    OR owner_id = (SELECT auth.uid())
    OR public.is_community_admin()
  );

DROP POLICY IF EXISTS community_highlights_member_insert
  ON public.community_highlights;
CREATE POLICY community_highlights_member_insert
  ON public.community_highlights FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = (SELECT auth.uid())
    AND status = 'pending'
    AND EXISTS (
      SELECT 1
      FROM public.player_profiles AS profile
      WHERE profile.user_id = (SELECT auth.uid())
    )
  );

DROP POLICY IF EXISTS community_highlights_admin_update
  ON public.community_highlights;
CREATE POLICY community_highlights_admin_update
  ON public.community_highlights FOR UPDATE TO authenticated
  USING (public.is_community_admin())
  WITH CHECK (public.is_community_admin());

DROP POLICY IF EXISTS community_highlights_owner_or_admin_delete
  ON public.community_highlights;
CREATE POLICY community_highlights_owner_or_admin_delete
  ON public.community_highlights FOR DELETE TO authenticated
  USING (
    owner_id = (SELECT auth.uid())
    OR public.is_community_admin()
  );

CREATE OR REPLACE FUNCTION public.get_my_community_highlights()
RETURNS TABLE (
  id uuid,
  title text,
  caption text,
  media_type text,
  media_path text,
  video_url text,
  status text,
  created_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT
    highlight.id,
    highlight.title,
    highlight.caption,
    highlight.media_type,
    highlight.media_path,
    highlight.video_url,
    highlight.status,
    highlight.created_at
  FROM public.community_highlights AS highlight
  WHERE highlight.owner_id = auth.uid()
  ORDER BY highlight.created_at DESC;
$$;

REVOKE ALL ON FUNCTION public.get_my_community_highlights()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_community_highlights()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.set_community_highlight_reviewed_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    NEW.reviewed_at := statement_timestamp();
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.set_community_highlight_reviewed_at()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS community_highlights_set_reviewed_at
  ON public.community_highlights;
CREATE TRIGGER community_highlights_set_reviewed_at
  BEFORE UPDATE OF status ON public.community_highlights
  FOR EACH ROW EXECUTE FUNCTION public.set_community_highlight_reviewed_at();

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'community-highlights',
  'community-highlights',
  false,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE
SET public = EXCLUDED.public,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS community_highlights_member_upload
  ON storage.objects;
CREATE POLICY community_highlights_member_upload
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'community-highlights'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
    AND EXISTS (
      SELECT 1
      FROM public.player_profiles AS profile
      WHERE profile.user_id = (SELECT auth.uid())
    )
  );

DROP POLICY IF EXISTS community_highlights_member_media_read
  ON storage.objects;
CREATE POLICY community_highlights_member_media_read
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'community-highlights'
    AND (
      (storage.foldername(name))[1] = (SELECT auth.uid())::text
      OR public.is_community_admin()
      OR EXISTS (
        SELECT 1
        FROM public.community_highlights AS highlight
        WHERE highlight.media_path = name
          AND highlight.status = 'approved'
      )
    )
  );

DROP POLICY IF EXISTS community_highlights_public_media_read
  ON storage.objects;
CREATE POLICY community_highlights_public_media_read
  ON storage.objects FOR SELECT TO anon
  USING (
    bucket_id = 'community-highlights'
    AND EXISTS (
      SELECT 1
      FROM public.community_highlights AS highlight
      WHERE highlight.media_path = name
        AND highlight.status = 'approved'
    )
  );

DROP POLICY IF EXISTS community_highlights_owner_or_admin_media_delete
  ON storage.objects;
CREATE POLICY community_highlights_owner_or_admin_media_delete
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'community-highlights'
    AND (
      (storage.foldername(name))[1] = (SELECT auth.uid())::text
      OR public.is_community_admin()
    )
  );

NOTIFY pgrst, 'reload schema';
