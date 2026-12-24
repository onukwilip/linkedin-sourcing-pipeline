-- 002: rejected_posts — LLM-disqualified posts, kept in a separate table for manual
-- review (the classifier is probabilistic, so this is where false-negatives surface).
-- Additive migration: safe to run on an existing DB; also runs after 001 on a fresh start.

CREATE TABLE IF NOT EXISTS rejected_posts (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

  -- identity / outreach (same shape as posts, so a false-negative can be promoted by hand)
  post_urn            text,
  post_url            text,
  poster_profile_url  text,

  -- raw + parsed
  author_name         text,
  author_headline     text,
  company             text,
  role_title          text,
  content             text,
  post_date           date,
  posted_at           timestamptz,                -- full post timestamp; drives the incremental watermark

  -- classifier output (why it was dropped + its scoring)
  remote_type         text,
  remote_rank         smallint,
  location            text,
  poster_region       text,
  region_priority     boolean DEFAULT false,
  visa_signal         text,
  cloud_focus         text,
  azure_only          boolean,
  match_score         numeric,
  reject_reason       text,                       -- the LLM's stated reason
  classifier_notes    text,                       -- the LLM's notes

  -- review workflow
  status              text NOT NULL DEFAULT 'rejected'
                      CHECK (status IN ('rejected','reviewed','promoted','ignored')),
  source              text,
  retrieved_at        timestamptz DEFAULT now(),
  created_at          timestamptz DEFAULT now(),

  -- same dedup key expression as posts (immutable date term)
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
                      ) STORED
);

CREATE UNIQUE INDEX IF NOT EXISTS rejected_dedup_key_uidx ON rejected_posts (dedup_key);
CREATE INDEX IF NOT EXISTS rejected_status_idx    ON rejected_posts (status);
CREATE INDEX IF NOT EXISTS rejected_score_idx     ON rejected_posts (match_score DESC);
CREATE INDEX IF NOT EXISTS rejected_post_urn_idx  ON rejected_posts (post_urn);
CREATE INDEX IF NOT EXISTS rejected_posted_at_idx ON rejected_posts (posted_at DESC);

-- the pre-Claude dedup lookup matches on post_urn in both tables; index it there too
CREATE INDEX IF NOT EXISTS posts_post_urn_idx ON posts (post_urn);

-- let the pipeline role read/write rejects (still no DELETE/DDL)
GRANT SELECT, INSERT, UPDATE ON rejected_posts TO linkedin_bot;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO linkedin_bot;
