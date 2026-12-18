-- Run after community_highlights.sql to allow TikTok and Facebook video links.
-- Existing YouTube links and image submissions remain valid.

ALTER TABLE public.community_highlights
  DROP CONSTRAINT IF EXISTS community_highlights_media_check;

ALTER TABLE public.community_highlights
  ADD CONSTRAINT community_highlights_media_check CHECK (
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
  );

NOTIFY pgrst, 'reload schema';
