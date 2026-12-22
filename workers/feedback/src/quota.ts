// Daily admission caps for feedback submissions. Every admitted request can
// file a public issue and spends screening credit on it, so the total per repo
// and per client network is bounded per UTC day. A secret compiled into the
// apps would be extractable and is not a gate; these caps are. The counts are
// keyed by client network, so FeedbackQuota's alarm deletes them once their
// UTC day ends.

export const DAILY_LIMIT_PER_REPO = 50;
export const DAILY_LIMIT_PER_NETWORK = 10;

export interface QuotaState {
  day: string;
  total: number;
  byNetwork: Record<string, number>;
}

export function utcDay(now: Date): string {
  return now.toISOString().slice(0, 10);
}

export function secondsUntilNextUtcDay(now: Date): number {
  const next = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() + 1);
  return Math.max(1, Math.ceil((next - now.getTime()) / 1000));
}

// Ported from un-reminder's worker (src/middleware/rateLimit.ts): one IPv6
// subscriber holds a whole /64, so addresses inside it count as one network.
export function clientNetwork(ip: string): string {
  const mapped = ip.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/i);
  if (mapped) return mapped[1];
  if (!ip.includes(":")) return ip;
  return `${ipv6Groups(ip).slice(0, 4).join(":")}::/64`;
}

function ipv6Groups(ip: string): string[] {
  const [head, tail] = ip.toLowerCase().split("::");
  const parse = (part: string | undefined) =>
    part ? part.split(":").map((g) => g.replace(/^0+(?=.)/, "")) : [];
  const left = parse(head);
  if (tail === undefined) return left;
  const right = parse(tail);
  return [...left, ...Array(8 - left.length - right.length).fill("0"), ...right];
}

export function admit(
  state: QuotaState | undefined,
  day: string,
  network: string,
): { admitted: boolean; state: QuotaState } {
  const current = state?.day === day ? state : { day, total: 0, byNetwork: {} };
  const used = current.byNetwork[network] ?? 0;
  if (current.total >= DAILY_LIMIT_PER_REPO || used >= DAILY_LIMIT_PER_NETWORK)
    return { admitted: false, state: current };
  return {
    admitted: true,
    state: {
      day,
      total: current.total + 1,
      byNetwork: { ...current.byNetwork, [network]: used + 1 },
    },
  };
}
