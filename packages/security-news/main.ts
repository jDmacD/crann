// Entry point: security-news <config.json>
// The config holds no secrets: the token files are read during the run.
import { loadConfig, runOnce } from "./news.ts";

const path = process.argv[2] ?? process.env.SECURITY_NEWS_CONFIG;
if (!path) {
  console.error("usage: security-news <config.json>");
  process.exit(2);
}

const ok = await runOnce(loadConfig(path), {
  fetch,
  async run(argv, timeoutMs) {
    const proc = Bun.spawn(argv, { stdout: "pipe", stderr: "pipe", stdin: "ignore" });
    const timer = setTimeout(() => proc.kill(), timeoutMs);
    const [stdout, stderr, code] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
      proc.exited,
    ]);
    clearTimeout(timer);
    if (code !== 0) throw new Error(`${argv[0]} exited ${code}: ${stderr.trim().slice(-300)}`);
    return stdout;
  },
  now: () => new Date(),
  log: (msg) => console.error(`security-news: ${msg}`),
});

process.exit(ok ? 0 : 1);
