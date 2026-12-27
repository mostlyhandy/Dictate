// bun run eval/quality.ts [signed Dictate executable] [--live] [--recordings]
// Offline by default. The live pass uses only the synthetic text fixtures.
import { existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";

type Item = { id: string; say: string; raw: string; expect: string; unsafe: string };
type Row = { raw: string; text: string; fallback: boolean; cleanupMs: number; asrMs: number };
const cases: Item[] = await Bun.file(join(import.meta.dir, "quality.json")).json();
const flags = process.argv.slice(2);
const app = flags.find(arg => !arg.startsWith("--")) ?? join(process.env.HOME!, "Applications/Dictate.app/Contents/MacOS/Dictate");
const words = (s: string): string[] => s.toLowerCase().replaceAll("’", "'").match(/[a-z0-9]+(?:'[a-z]+)?/g) ?? [];
function distance(a: string[], b: string[]): number {
  let scores = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (const [i, x] of a.entries()) {
    const prev = scores;
    scores = [i + 1];
    for (const [j, y] of b.entries()) {
      scores.push(Math.min(prev[j]! + Number(x !== y), prev[j + 1]! + 1, scores[j]! + 1));
    }
  }
  return scores[b.length]!;
}

function run(...args: string[]): Row[] {
  const proc = Bun.spawnSync([app, ...args], { stdout: "pipe", stderr: "inherit" });
  if (proc.exitCode !== 0) throw Error(`Dictate exited ${proc.exitCode}`);
  return proc.stdout.toString().trim().split("\n").map(line => JSON.parse(line) as Row);
}

function summarize(label: string, samples: number[]): void {
  samples.sort((a, b) => a - b);
  const percentile = (p: number): number => Math.round(samples[Math.ceil(samples.length * p) - 1]!);
  console.log({ label, count: samples.length, medianMs: percentile(.5), p95Ms: percentile(.95) });
}

const recordings = flags.find(arg => arg.startsWith("--recordings="))?.slice("--recordings=".length);
if (flags.includes("--recordings") || recordings) {
  let errors = 0, total = 0;
  const times: number[] = [];
  const path = (item: Item): string => join(recordings ?? join(import.meta.dir, "private/recordings"), item.id + ".wav");
  const available = cases.filter(item => existsSync(path(item)));
  if (!available.length) throw Error("No Q-series recordings found");
  const results = run("--recognize", ...available.map(path));
  for (const [i, item] of available.entries()) {
    const row = results[i];
    if (!row) throw Error("Missing recognition");
    const ref = words(item.say);
    errors += distance(ref, words(row.raw));
    total += ref.length;
    times.push(row.asrMs);
  }
  console.log({ errors, total, scriptErrorRate: errors / total });
  summarize("Local recognition, unpaced", times);
}

if (flags.includes("--live")) {
  const scratch = join(import.meta.dir, "../Scratch");
  mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "quality-"));
  try {
    const path = join(dir, "probes.txt");
    await Bun.write(path, cases.map(item => item.raw).join("\n") + "\n");
    const results = run("--clean", path);
    if (results.length !== cases.length) throw Error("Missing cleanup results");
    const misses: string[] = [], unsafe: string[] = [], fallback: string[] = [];
    for (const [i, result] of results.entries()) {
      const item = cases[i]!;
      if (result.raw !== item.raw) throw Error("Results out of order");
      const output = words(result.text).join(" ");
      if (output !== words(item.expect).join(" ")) misses.push(item.id);
      if (output === words(item.unsafe).join(" ")) unsafe.push(item.id);
      if (result.fallback) fallback.push(item.id);
    }
    console.log({ mismatchedWording: misses, unsafe, fallback });
    summarize("Live cleanup", results.map(r => r.cleanupMs));
    if (unsafe.length || fallback.length === cases.length) process.exitCode = 1;
    const [long] = run("--clean", join(import.meta.dir, "long-quality.txt"));
    if (!long) throw Error("Missing long result");
    const keptStop = /do not publish anything\. full stop\.?$/i.test(long.text);
    console.log({ longMs: long.cleanupMs, fallback: long.fallback, keptStop });
    if (!keptStop || long.fallback) process.exitCode = 1;
  } finally { rmSync(dir, { recursive: true }); }
}
if (!flags.includes("--live") && !flags.includes("--recordings") && !recordings) {
  console.log(`${cases.length} paired cases. Run swift test --filter intentBenchmark for offline checks, --live for cleanup or --recordings for local WAVs.`);
}
