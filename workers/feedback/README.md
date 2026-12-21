# feedback worker

Cloudflare Worker that accepts feedback submissions from mobile apps and files
them as GitHub issues on the allowlisted repos, optionally with a screenshot.

## Why

Mobile apps cannot safely hold a GitHub PAT (it's extractable from the signed
APK). This worker holds the PAT server-side; clients only know the worker URL.

## API

```
POST https://<worker>.workers.dev/
Content-Type: application/json

{
  "repo": "alexsiri7/un-reminder",      // must be in allowlist
  "type": "bug" | "feature" | "other",
  "message": "...",                      // required, ≤10k chars
  "screenshot": "<base64 or data URL>",  // optional, ≤2MB decoded
  "context": {
    "appVersion": "1.2.3",
    "os": "Android 16",
    "device": "Pixel 8 Pro"
  }
}
```

The message is filed inside a fenced code block and the context fields as code
spans (each capped at 100 characters), so mentions, images, links, HTML and
closing keywords in player text never take effect. The title is the message's
first line with mentions neutralised and Markdown, HTML and closing keywords
stripped, at most 80 characters. See `src/issue.ts`; `npm test` covers it.

Response on success: `201 { success: true, issueUrl, issueNumber }`.
Errors: `400` invalid body or missing client address (`CF-Connecting-IP`),
`403` repo not allowlisted, `405` any method but `POST` (including `OPTIONS`),
`415` content type other than `application/json`, `429` with `Retry-After`
when a daily cap is reached, `502` GitHub API failure, `503` worker missing
secret.

## Limits

Each allowlisted repo admits at most 50 submissions per UTC day, and at most 10
per client network (an IPv4 address, or an IPv6 /64). The counts live in the
`FeedbackQuota` Durable Object, one instance per repo; the constants are in
`src/quota.ts`. A refused request gets `429` with `Retry-After` set to the
seconds until the next UTC midnight.

The worker sends no CORS headers: its clients are native apps.

## Allowlist

Edit `ALLOWED_REPOS` in `src/index.ts` to add a new repo. Redeploy.

## Deploy

CI: push to `main` with changes under `workers/feedback/**` triggers the
`Deploy feedback worker` workflow. Repo secrets required:

- `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` (already set)
- `FEEDBACK_TOKEN` — fine-grained PAT with Issues:write on every
  repo in the allowlist

Manual: `cd workers/feedback && npx wrangler deploy` (after
`wrangler secret put FEEDBACK_TOKEN`).
