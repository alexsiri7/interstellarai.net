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

Response on success: `201 { success: true, issueUrl, issueNumber, screenshot }`.
`screenshot` is present only when the request carried one. A screenshot that
cannot be attached does not stop the issue from being filed; the field says what
happened to it:

- `"attached"`: it is in the issue.
- `"empty"`: the data URL held no image data.
- `"too-large"`: it is over 2MB decoded.
- `"upload-failed"`: it is not valid base64, or GitHub did not accept it.

Errors: `400` invalid body or missing client address (`CF-Connecting-IP`),
`403` repo not allowlisted, `405` any method but `POST` (including `OPTIONS`),
`415` content type other than `application/json`, `429` with `Retry-After`
when a daily cap is reached, `502` GitHub API failure, `503` worker missing
secret.

## Limits

Each allowlisted repo admits at most 50 submissions per UTC day, and at most 10
per client network (an IPv4 address, or an IPv6 /64). The counts live in the
`FeedbackQuota` Durable Object, one instance per repo; the constants are in
`src/quota.ts`. The stored counts, including the network addresses, are
deleted by a Durable Object alarm at the next UTC midnight. A refused request gets `429` with `Retry-After` set to the
seconds until the next UTC midnight.

The worker sends no CORS headers: its clients are native apps.

## Data handling

- **Published:** the message, the screenshot if one uploads, and the App
  version, OS and Device fields go into a public issue on the target repo. The
  client IP is never written to the issue.
- **Stored:** only the per-day counts in `FeedbackQuota` (see Limits). The
  worker keeps no copy of messages or screenshots.
- **Logged:** one warning per screenshot left off its issue, with the target
  repo, the reason and an error detail; never the message, the image or the
  client IP. `npx wrangler tail` shows it live.
- **Player-facing policies:**
  [Cosmic Match](https://alexsiri7.github.io/cosmic-match/privacy.html),
  [Un-Reminder](https://alexsiri7.github.io/un-reminder/privacy.html), and
  `/privacy` on interstellarai.net.

Erasure request:

1. `gh issue delete <number> -R <repo> --yes` (needs admin on the repo).
2. If the issue had a `### Screenshot`, its image URL
   (`github.com/user-attachments/...` or `user-images.githubusercontent.com/...`)
   stays reachable after the issue is gone; GitHub has no API to delete it.
   Send that URL to [GitHub Support](https://support.github.com/contact) and
   ask for it to be removed.

## Allowlist

Edit `ALLOWED_REPOS` in `src/feedback.ts` to add a new repo. Redeploy.

## Deploy

CI: push to `main` with changes under `workers/feedback/**` triggers the
`Deploy feedback worker` workflow. Repo secrets required:

- `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` (already set)
- `FEEDBACK_TOKEN` — fine-grained PAT with Issues:write on every
  repo in the allowlist

Manual: `cd workers/feedback && npx wrangler deploy` (after
`wrangler secret put FEEDBACK_TOKEN`).
