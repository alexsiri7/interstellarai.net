// Turns a feedback submission into the title and body of a public GitHub
// issue. Everything the player sends is untrusted and is read by people and by
// agents, so it must render as inert text: no mentions, images, links, HTML or
// closing keywords may take effect.

export interface FeedbackBody {
  repo: string;
  type: "bug" | "feature" | "other";
  message: string;
  screenshot?: string;
  context?: {
    appVersion?: string;
    device?: string;
    os?: string;
  };
}

const MAX_TITLE_CHARS = 80;
const MAX_CONTEXT_CHARS = 100;

const ZERO_WIDTH_JOINER = "‍";
const CLOSING_KEYWORD =
  /\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b:?\s*(?=(?:[\w.-]+\/[\w.-]+)?#\d|https?:\/\/)/gi;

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

function plainTitleText(line: string): string {
  const plain = line
    .replace(/<[^>]*>/g, "")
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/[`*_~<>[\]\\]/g, "");
  return singleLine(
    withoutClosingKeywords(plain).replace(/@/g, `@${ZERO_WIDTH_JOINER}`),
  );
}

function title(type: FeedbackBody["type"], message: string): string {
  const prefix =
    type === "bug" ? "Bug: " : type === "feature" ? "Feature: " : "";
  const text = plainTitleText(message.split("\n")[0]) || "Feedback";
  return truncate(`${prefix}${text}`, MAX_TITLE_CHARS);
}

function contextLine(label: string, value: string | undefined): string[] {
  const text = truncate(singleLine(value ?? ""), MAX_CONTEXT_CHARS);
  return text ? [`**${label}:** ${codeSpan(text)}`] : [];
}

export function buildIssue(
  feedback: FeedbackBody,
  screenshotUrl: string | null,
): { title: string; body: string } {
  const message = feedback.message.trim();
  const parts = [codeBlock(message)];
  if (screenshotUrl) {
    parts.push("", "### Screenshot", `![screenshot](${screenshotUrl})`);
  }
  if (feedback.context) {
    const ctx = [
      ...contextLine("App version", feedback.context.appVersion),
      ...contextLine("OS", feedback.context.os),
      ...contextLine("Device", feedback.context.device),
    ];
    if (ctx.length) parts.push("", "---", "### Context", ...ctx);
  }
  return { title: title(feedback.type, message), body: parts.join("\n") };
}
