# LinkedIn sourcing pipeline (starter scaffold)

Self-hosted pipeline that pulls unlisted LinkedIn hiring posts, classifies and drafts outreach
with Claude, dedups into local Postgres, and lets you review/edit drafts in a dashboard. You
send the LinkedIn DMs by hand, at your own pace, decoupled from the runs.

```
Schedule (n8n)
  -> Apify harvestapi search (keyword + date filter)
  -> keyword gate
  -> Claude classify + draft (one bounded node)
  -> Postgres upsert (dedup)   <- NocoDB reads/edits this same DB
```

## Stack
- Postgres 16: single shared store.
- n8n: orchestrator (schedule, retries, history). The only non-deterministic step (Claude) is one node.
- NocoDB: dashboard. Binds to the same Postgres; master-detail grid with inline edit.

## Files
- `docker-compose.yml` - the three services on one network.
- `.env.example` - all external variables. Copy to `.env` and fill in.
- `db/init/001_schema.sql` - schema + least-privilege `linkedin_bot` role. Applied on first Postgres start.
- `n8n/linkedin_sourcing_workflow.json` - importable workflow.
- `prompts/classifier_system_prompt.md` - the authoritative Claude prompt (full version).

## Setup
1. `cp .env.example .env` and fill in `APIFY_TOKEN`, `ANTHROPIC_API_KEY`, passwords. Change the two default passwords.
2. In `db/init/001_schema.sql`, set the `linkedin_bot` password to match `PIPELINE_DB_PASSWORD`.
3. `docker compose up -d`
4. Open n8n at `http://localhost:5678`. Create the account.
   - Import `n8n/linkedin_sourcing_workflow.json`.
   - Create a **Postgres credential** named `LSP Postgres` (host `postgres`, port `5432`, db `postgres`,
     user `PIPELINE_DB_USER`, password `PIPELINE_DB_PASSWORD`). Open the two Postgres nodes and select it.
   - Put your DM + custom-message templates in `prompts/classifier_system_prompt.md` (the TEMPLATES block),
     then paste the whole file into the **Claude classify** node's `system` field, replacing the condensed
     default. Templates only take effect once you do this.
   - Activate the workflow. It runs daily at 07:00 (edit the Schedule node to taste).
5. Open NocoDB at `http://localhost:8080`. Create the account, then
   "Create Base" -> "Connect to external data source" -> Postgres
   (host `postgres`, port `5432`, db `postgres`, the owner user, or a read/write role).
   You'll get editable grids for `posts` and `messages`.

## Tuning (external variables, in `.env`)
- `POST_MAX_AGE_DAYS` - posting window. Default `3`. Only posts newer than this are fetched.
- `SEARCH_KEYWORDS` - comma-separated hiring phrases / role tokens the Apify search uses.
- `MAX_RESULTS` - cap per run (controls spend).
- `PRIORITY_REGIONS` - boosted, never excluded. Default `US,UK,CA,SG,AE,SA,NL`.
- `ANTHROPIC_MODEL` - swap for a cheaper model (Haiku-class) if volume gets high.

### Cheap test runs
The actor bills per result returned. To keep test runs to cents:
- Set `MAX_RESULTS=5` (caps items fetched and billed), one entry in `SEARCH_KEYWORDS`, and `POST_MAX_AGE_DAYS=1`.
- Cheaper still: before spending anything on Apify, disable the `Apify search` node and feed 2-3 sample
  posts into `Normalize + gate` by hand (pin data on that node) to test the Claude -> Postgres -> dashboard
  path for free. Turn the Apify node back on once the rest works.

## How the pieces behave
- **Dedup**: a post is unique on `dedup_key` (the activity URN when present, else a SHA-256 of
  author+role+company+date). Re-runs `ON CONFLICT DO NOTHING`, so they never touch posts you've
  already reviewed or sent. Your manual progress is safe across runs.
- **Posts with no profile URL**: ranked normally. `poster_profile_url` is just null; open `post_url`
  and grab the poster from the post itself.
- **DMs are decoupled**: a run can drop 250+ posts into the queue. Work them at your pace (sort by
  `match_score DESC`, filter `region_priority = true` to triage). Flip `posts.status` new ->
  reviewed -> sent as you go, and `messages.status` draft -> approved -> sent. Nothing auto-sends.
- **Regional model**: all regions searched; the classifier boosts priority-region posters in
  `match_score` and sets `region_priority`, but never drops a strong non-priority match.

## Verify before trusting it (honest caveats)
- **harvestapi field names**: the Apify input (`postedLimitDate`, `keywords`, `sortBy`, `maxItems`)
  and output fields (`content`, `author.linkedinUrl`, `urn`, `postedAt`) in the Code nodes are
  best-effort. Open the actor's input/output schema on Apify and adjust the two Code nodes if needed.
  Do one small run and inspect the raw items first.
- **Freshness**: no actor guarantees sub-hour indexing lag on the cookieless path. Run with
  `POST_MAX_AGE_DAYS=1` against a known-fresh post once to measure real lag.
- **Account safety**: this keeps your LinkedIn account out of the blast radius (data comes from a
  third-party scraper, outreach is manual). Do not wire any auto-DM / auto-connect tool into this.
- **Claude model string**: `ANTHROPIC_MODEL` defaults to `claude-sonnet-5-6`; set it to whatever
  current model you're using on your API account.

## Later
- Add thirdwatch/apt_marble as fallback actors if harvestapi coverage disappoints (no server-side
  date filter, so you'd post-filter and eat some stale rows).
- Add X/Twitter and Hacker News "Who is hiring" as extra sources feeding the same `posts` table.
- Move the dashboard to a thin Streamlit app if the NocoDB grid feels cramped for editing long drafts.

## Costs

**The one thing to internalize before you bump `MAX_RESULTS`:** billing is **per post returned**, and `maxPosts` is **per search query**. You have 5 keywords, so:

> cost/run ≈ `MAX_RESULTS` × 5 keywords × $0.002

| `MAX_RESULTS` | Posts/run | Cost/run | If run daily |
|---|---|---|---|
| 2 (now) | ~10 | $0.02 | ~$0.60/mo |
| 10 | ~50 | $0.10 | ~$3/mo |
| 50 | ~250 | $0.50 | ~$15/mo |
| 250 (your original default) | ~1,250 | **$2.50** | **~$75/mo** |
