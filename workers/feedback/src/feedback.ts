// The rules a feedback submission must meet to be filed, and how it is labelled.

import type { FeedbackBody } from "./issue";

const ALLOWED_REPOS = new Set<string>([
  "alexsiri7/un-reminder",
  "alexsiri7/cosmic-match",
]);

const LABEL_MAP: Record<FeedbackBody["type"], string> = {
  bug: "bug",
  feature: "enhancement",
  other: "feedback",
};

const MAX_MESSAGE_CHARS = 10_000;

export type Validation = { ok: FeedbackBody } | { error: string; status: number };

export function validateFeedback(body: unknown): Validation {
  const feedback = body as FeedbackBody;
  if (!ALLOWED_REPOS.has(feedback.repo))
    return { error: "repo not allowed", status: 403 };
  if (!feedback.type || !(feedback.type in LABEL_MAP))
    return { error: "invalid type", status: 400 };
  if (!feedback.message?.trim())
    return { error: "message required", status: 400 };
  if (feedback.message.length > MAX_MESSAGE_CHARS)
    return { error: "message too long", status: 400 };
  return { ok: feedback };
}

export function labelsFor(type: FeedbackBody["type"]): string[] {
  return [LABEL_MAP[type]];
}
