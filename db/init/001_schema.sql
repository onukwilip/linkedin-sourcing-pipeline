-- LinkedIn sourcing pipeline schema
-- Runs once on first Postgres start (mounted into /docker-entrypoint-initdb.d).
-- Two tables: posts (one row per unique hiring post) and messages (two drafts per post).

CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- for digest() / sha256

-- ---------------------------------------------------------------------------
-- posts: every retrieved hiring post, deduped on dedup_key
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS posts (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

  -- identity / outreach
  post_urn            text,                       -- urn:li:activity:<id> when present (reference only, not unique)
  post_url            text,                       -- canonical post URL; click through here if no profile URL
  poster_profile_url  text,                       -- may be NULL; still ranked normally, you grab the poster from the post

  -- raw + parsed
  author_name         text,
  author_headline     text,
  company             text,
  role_title          text,
  content             text,                       -- raw post text
  post_date           date,
  posted_at           timestamptz,                -- full post timestamp; drives the incremental watermark

  -- classifier output
  remote_type         text,                       -- fully_remote | remote_mentioned | hybrid_remote_ok | onsite | restricted
  remote_rank         smallint,                   -- 1 fully remote, 2 experience-match remote, 3 mentions remote
  location            text,
  poster_region       text,                       -- US | UK | CA | SG | AE | SA | NL | other
  region_priority     boolean DEFAULT false,      -- true if poster_region in the priority set
  visa_signal         text,                       -- none | sponsorship_offered | visa_restricted
  cloud_focus         text,                       -- gcp | aws | multi | azure_only | unclear
  match_score         numeric,                    -- 0-100, dashboard sorts on this DESC
  classifier_notes    text,

  -- workflow
  status              text NOT NULL DEFAULT 'new'  -- new | reviewed | sent | skipped
                      CHECK (status IN ('new','reviewed','sent','skipped')),
  source              text,                        -- actor / source id
  retrieved_at        timestamptz DEFAULT now(),
  created_at          timestamptz DEFAULT now(),

  -- dedup: prefer the URN, else a composite hash. One key, one conflict target.
  dedup_key           bytea GENERATED ALWAYS AS (
                        digest(
                          coalesce(
                            nullif(post_urn, ''),
                            lower(coalesce(author_name,'')) || '|' ||
                            lower(coalesce(role_title,''))  || '|' ||
                            lower(coalesce(company,''))     || '|' ||
                            coalesce((post_date - DATE '2000-01-01')::text,'')
                          ),
                          'sha256'
                        )
                      ) STORED,

  -- near-duplicate / edited-repost detection (not a unique constraint)
  content_fingerprint bytea GENERATED ALWAYS AS (
                        digest(lower(coalesce(content,'')), 'sha256')
                      ) STORED
);

CREATE UNIQUE INDEX IF NOT EXISTS posts_dedup_key_uidx ON posts (dedup_key);
CREATE INDEX IF NOT EXISTS posts_status_idx       ON posts (status);
CREATE INDEX IF NOT EXISTS posts_score_idx        ON posts (match_score DESC);
CREATE INDEX IF NOT EXISTS posts_region_prio_idx  ON posts (region_priority);
CREATE INDEX IF NOT EXISTS posts_fingerprint_idx  ON posts (content_fingerprint);
CREATE INDEX IF NOT EXISTS posts_posted_at_idx    ON posts (posted_at DESC);

-- ---------------------------------------------------------------------------
-- messages: the two editable drafts per post
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS messages (
  id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  post_id            bigint NOT NULL REFERENCES posts(id) ON DELETE CASCADE,
  connection_message text,                         -- short connect note (keep <= ~300 chars)
  custom_message     text,                         -- full outreach draft
  status             text NOT NULL DEFAULT 'draft' -- draft | approved | sent | skipped
                     CHECK (status IN ('draft','approved','sent','skipped')),
  edited_at          timestamptz,
  created_at         timestamptz DEFAULT now(),
  updated_at         timestamptz DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS messages_post_uidx ON messages (post_id);  -- one draft row per post
CREATE INDEX IF NOT EXISTS messages_status_idx       ON messages (status);

-- keep updated_at honest
CREATE OR REPLACE FUNCTION touch_updated_at() RETURNS trigger AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS messages_touch ON messages;
CREATE TRIGGER messages_touch BEFORE UPDATE ON messages
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

-- ---------------------------------------------------------------------------
-- least-privilege role for the pipeline / MCP server (optional but recommended)
-- The superuser from compose owns the tables; this role only reads + writes rows.
-- Set its password to match PIPELINE_DB_PASSWORD in your .env if you use it.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'linkedin_bot') THEN
    CREATE ROLE linkedin_bot LOGIN PASSWORD '12345';
  END IF;
END $$;

GRANT CONNECT ON DATABASE postgres TO linkedin_bot;  -- adjust db name if you change POSTGRES_DB
GRANT USAGE ON SCHEMA public TO linkedin_bot;
GRANT SELECT, INSERT, UPDATE ON posts, messages TO linkedin_bot;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO linkedin_bot;
ALTER ROLE linkedin_bot SET statement_timeout = '15s';
-- deliberately NOT granted: DELETE, TRUNCATE, DDL. Keep the blast radius small.
