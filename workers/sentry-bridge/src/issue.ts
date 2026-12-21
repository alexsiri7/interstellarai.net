// Turns a Sentry issue into the title and body of a public GitHub issue.
// Sentry signs the webhook, but the event text in it (title, culprit, error
// value, frame) comes from whoever sends an event to the project's public DSN.
// That text is read by people and by agents, so it must render as inert text:
// no mentions, images, links, HTML or closing keywords may take effect, and
// email and IPv4 addresses are redacted.
//
// The lead line, the "**Sentry link:**" and "**Sentry issue ID:**" lines and
// the "[Sentry] " title prefix are what findExistingIssue and ops/cron
// (trust.sh bridge_source, issue-pickup-cron.sh dedupe_sentry) recognise
// bridge issues by. The link must stay above the error text, so a forged value
// cannot supply the first sentry.io/issues/<id> in the body.

export interface SentryIssue {
  id?: string | number;
  title?: string;
  permalink?: string;
  culprit?: string;
  project?: { slug?: string };
  metadata?: { value?: string; filename?: string; function?: string };
}

const MAX_TITLE_CHARS = 150;
const MAX_FIELD_CHARS = 200;

const ZERO_WIDTH_JOINER = "‍";
const CLOSING_KEYWORD =
  /\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b:?\s*(?=(?:[\w.-]+\/[\w.-]+)?#\d|https?:\/\/)/gi;
const EMAIL = /[\w.%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g;
const IPV4 =
  /\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b/g;

function redactPii(s: string): string {
  return s.replace(EMAIL, "[email]").replace(IPV4, "[ip]");
}

function longestBacktickRun(s: string): number {
  return Math.max(0, ...(s.match(/`+/g) ?? []).map((run) => run.length));
}

function truncate(s: string, max: number): string {
  return Array.from(s).slice(0, max).join("");
}

function singleLine(s: string): string {
  return s.replace(/\s+/g, " ").trim();
}

// A fence longer than any backtick run in the text cannot be closed by it.
function codeBlock(text: string): string {
  const fence = "`".repeat(Math.max(3, longestBacktickRun(text) + 1));
  return `${fence}text\n${text}\n${fence}`;
}

function codeSpan(text: string): string {
  const ticks = "`".repeat(longestBacktickRun(text) + 1);
  const pad = text.startsWith("`") || text.endsWith("`") ? " " : "";
  return `${ticks}${pad}${text}${pad}${ticks}`;
}

// Removing one keyword can bring an earlier one up against the reference, as
// in "Fixes Fixes #1", so strip until nothing changes.
function withoutClosingKeywords(s: string): string {
  let previous;
  do {
    previous = s;
    s = s.replace(CLOSING_KEYWORD, "");
  } while (s !== previous);
  return s;
}

// Redaction runs after the markup is stripped, so its brackets survive, and
// before the mention joiner, which would split an email address.
function plainTitleText(line: string): string {
  const plain = line
    .replace(/<[^>]*>/g, "")
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/[`*_~<>[\]\\]/g, "");
  return singleLine(
    withoutClosingKeywords(redactPii(plain)).replace(/@/g, `@${ZERO_WIDTH_JOINER}`),
  );
}

function field(s: string): string {
  return truncate(singleLine(redactPii(s)), MAX_FIELD_CHARS);
}

export function issueTitle(issue: SentryIssue | undefined): string {
  const text = plainTitleText(issue?.title ?? "") || "Sentry error";
  return truncate(`[Sentry] ${text}`, MAX_TITLE_CHARS);
}

export function buildIssueBody(issue: SentryIssue | undefined): string {
  const lines: string[] = [];
  lines.push(`Automatically created from Sentry — do not edit the title (used for dedup).`);
  lines.push("");
  if (issue?.permalink) lines.push(`**Sentry link:** ${issue.permalink}`);
  if (issue?.id !== undefined) lines.push(`**Sentry issue ID:** ${issue.id}`);
  if (issue?.project?.slug) lines.push(`**Project:** ${issue.project.slug}`);
  const culprit = field(issue?.culprit ?? "");
  if (culprit) lines.push(`**Culprit:** ${codeSpan(culprit)}`);
  const meta = issue?.metadata;
  if (meta?.value) {
    lines.push("");
    lines.push("### Error");
    lines.push(codeBlock(redactPii(meta.value)));
  }
  const where = field([meta?.function, meta?.filename].filter(Boolean).join(" @ "));
  if (where) {
    lines.push("");
    lines.push(`**First frame:** ${codeSpan(where)}`);
  }
  return lines.join("\n");
}
