// Feedback worker — receives feedback submissions from mobile apps and
// creates a GitHub issue with an optional annotated screenshot.
//
// Why this exists: mobile apps cannot hold a GitHub PAT safely (it would be
// extractable from the signed APK). This worker holds the PAT server-side
// and exposes a narrow API: create an issue on one of the allowlisted repos,
// optionally with a screenshot attachment, and nothing else.
//
// Allowlist is baked in — clients cannot submit to arbitrary repos. Abuse is
// bounded by daily per-repo and per-network caps (see quota.ts), not by a
// client secret.

import { DurableObject } from "cloudflare:workers";
import { labelsFor, validateFeedback } from "./feedback";
import { buildIssue } from "./issue";
import {
  admit,
  clientNetwork,
  secondsUntilNextUtcDay,
  utcDay,
  type QuotaState,
} from "./quota";
import { isJson } from "./request";
import { decodeScreenshot, type ScreenshotResult } from "./screenshot";

interface Env {
  FEEDBACK_TOKEN: string;
  FEEDBACK_QUOTA: DurableObjectNamespace<FeedbackQuota>;
}

function json(
  body: unknown,
  status = 200,
  headers: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...headers },
  });
}

// One instance per repo holds that repo's admission counts for the day.
export class FeedbackQuota extends DurableObject {
  async admit(network: string): Promise<{ admitted: boolean; retryAfter: number }> {
    const now = new Date();
    const stored = await this.ctx.storage.get<QuotaState>("quota");
    const { admitted, state } = admit(stored, utcDay(now), network);
    const retryAfter = secondsUntilNextUtcDay(now);
    if (admitted) {
      await this.ctx.storage.put("quota", state);
      await this.ctx.storage.setAlarm(now.getTime() + retryAfter * 1000);
    }
    return { admitted, retryAfter };
  }

  // Network addresses are personal data: drop the day's counts once it ends.
  async alarm(): Promise<void> {
    const stored = await this.ctx.storage.get<QuotaState>("quota");
    if (stored && stored.day !== utcDay(new Date())) await this.ctx.storage.deleteAll();
  }
}

async function getRepoId(token: string, repo: string): Promise<string> {
  const res = await fetch(`https://api.github.com/repos/${repo}`, {
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/vnd.github+json",
      "User-Agent": "feedback-worker",
    },
  });
  if (!res.ok) throw new Error(`repo lookup failed: ${res.status}`);
  const data = (await res.json()) as { id: number };
  return String(data.id);
}

async function uploadScreenshot(
  token: string,
  repo: string,
  dataUrl: string,
): Promise<ScreenshotResult> {
  const decoded = decodeScreenshot(dataUrl);
  if ("skipped" in decoded) return decoded;

  const blob = new Blob([decoded.bytes], { type: "image/png" });
  const form = new FormData();
  form.append("file", blob, `feedback-${Date.now()}.png`);
  form.append("repository_id", await getRepoId(token, repo));

  const res = await fetch(
    `https://uploads.github.com/repos/${repo}/issues/uploads`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        Accept: "application/json",
        "User-Agent": "feedback-worker",
      },
      body: form,
    },
  );
  if (!res.ok)
    return { skipped: "upload-failed", detail: `upload returned ${res.status}` };
  const data = (await res.json()) as {
    href?: string;
    asset?: { href?: string };
  };
  const url = data.href || data.asset?.href;
  return url
    ? { url }
    : { skipped: "upload-failed", detail: "upload response has no href" };
}

// A screenshot that cannot be attached never stops the issue from being filed.
async function attachScreenshot(
  token: string,
  repo: string,
  dataUrl: string,
): Promise<ScreenshotResult> {
  const result = await uploadScreenshot(token, repo, dataUrl).catch(
    (error: unknown): ScreenshotResult => ({
      skipped: "upload-failed",
      detail: String(error),
    }),
  );
  if ("skipped" in result)
    console.warn(`screenshot skipped for ${repo}: ${result.skipped} (${result.detail})`);
  return result;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    if (req.method !== "POST")
      return json({ error: "method not allowed" }, 405);
    if (!isJson(req.headers.get("Content-Type")))
      return json({ error: "content type must be application/json" }, 415);
    const ip = req.headers.get("CF-Connecting-IP");
    if (!ip) return json({ error: "missing client address" }, 400);

    let submission: unknown;
    try {
      submission = await req.json();
    } catch {
      return json({ error: "invalid JSON" }, 400);
    }

    const validation = validateFeedback(submission);
    if ("error" in validation)
      return json({ error: validation.error }, validation.status);
    const feedback = validation.ok;

    const token = env.FEEDBACK_TOKEN;
    if (!token) return json({ error: "worker not configured" }, 503);

    const quota = env.FEEDBACK_QUOTA.get(env.FEEDBACK_QUOTA.idFromName(feedback.repo));
    const { admitted, retryAfter } = await quota.admit(clientNetwork(ip));
    if (!admitted)
      return json({ error: "rate limit exceeded" }, 429, {
        "Retry-After": String(retryAfter),
      });

    const screenshot = feedback.screenshot
      ? await attachScreenshot(token, feedback.repo, feedback.screenshot)
      : null;
    const screenshotUrl = screenshot && "url" in screenshot ? screenshot.url : null;

    const { title, body } = buildIssue(feedback, screenshotUrl);
    const labels = labelsFor(feedback.type);

    const issueRes = await fetch(
      `https://api.github.com/repos/${feedback.repo}/issues`,
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          Accept: "application/vnd.github+json",
          "Content-Type": "application/json",
          "User-Agent": "feedback-worker",
          "X-GitHub-Api-Version": "2022-11-28",
        },
        body: JSON.stringify({ title, body, labels }),
      },
    );

    if (!issueRes.ok) return json({ error: "failed to create issue" }, 502);

    const issue = (await issueRes.json()) as {
      html_url: string;
      number: number;
    };
    return json(
      {
        success: true,
        issueUrl: issue.html_url,
        issueNumber: issue.number,
        ...(screenshot && {
          screenshot: "url" in screenshot ? "attached" : screenshot.skipped,
        }),
      },
      201,
    );
  },
};
