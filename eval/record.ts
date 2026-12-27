// Records one WAV per eval item into eval/private/recordings/<id>.wav.
// Usage: MIC="Built-in Microphone" bun run eval/record.ts Q01 Q02
import { existsSync, mkdirSync } from "node:fs";

const mic = process.env.MIC ?? "default";
const dir = `${import.meta.dir}/private/recordings`;
mkdirSync(dir, { recursive: true });

const items: Array<{ id: string; say: string }> = await Bun.file(`${import.meta.dir}/quality.json`).json();
const only = process.argv.slice(2);
const todo = items.filter((i: { id: string }) =>
  only.length ? only.includes(i.id) : !existsSync(`${dir}/${i.id}.wav`),
);

console.log(`${todo.length} to record on "${mic}". Enter starts, Enter stops, s skips, q quits.\n`);

for (const [n, item] of todo.entries()) {
  console.log(`── ${item.id} (${n + 1} of ${todo.length})\n   ${item.say}\n`);
  const go = prompt("[Enter] record") ?? "";
  if (go === "q") break;
  if (go === "s") continue;

  const ff = Bun.spawn(
    ["ffmpeg", "-hide_banner", "-loglevel", "error", "-n", "-f", "avfoundation", "-i", `:${mic}`,
     "-ac", "1", "-ar", "16000", `${dir}/${item.id}.wav`],
    { stdin: "pipe" },
  );
  prompt("● recording… [Enter] stop");
  ff.stdin.write("q");
  ff.stdin.end();
  if (await ff.exited !== 0) throw new Error("Recording failed. Check MIC and whether the file already exists.");
  console.log(`   saved ${item.id}.wav\n`);
}
