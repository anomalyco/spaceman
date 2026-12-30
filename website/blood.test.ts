// The Blood Spaceman beta page at /spaceman/blood/: a standalone, direct-link page in public/blood/.
// Its numbers must match numbers.js, and it must never link to (or fall back from) a beta that isn't
// published. Run after `bun run build`, like site.test.ts.
import { afterEach, expect, test } from "bun:test";
import { existsSync, readFileSync, statSync } from "node:fs";
import { Glob } from "bun";
import { lookup, pairs, parseBetaManifest, share } from "./public/blood/numbers.js";
import worker from "./src/worker.ts";

const dir = new URL("./public/blood/", import.meta.url).pathname;
const dist = new URL("./dist/", import.meta.url).pathname;
const read = (path: string) => readFileSync(new URL(path, import.meta.url), "utf8");
const html = read("./public/blood/index.html");
const FILES = ["index.html", "numbers.js", "vials.js", "favicon.svg", "og.png"];

const BETA_JSON = "https://anoma.ly/release/spaceman/desktop/beta.json";
const SHA = "ab".repeat(32);
const manifest = {
  schema: 1,
  app: "spaceman",
  artifact: "desktop",
  channel: "beta",
  release: { version: "0.4.0-beta.1", targets: { "macos-arm64": { url: "/x/Spaceman.zip", size: 6_924_249, sha256: SHA } } },
};

type Env = Parameters<typeof worker.fetch>[1];
const env = {
  ASSETS: {
    fetch: (request: Request) => {
      const { pathname } = new URL(request.url);
      if (pathname === "/blood/") return Promise.resolve(new Response(html, { headers: { "Content-Type": "text/html; charset=utf-8" } }));
      if (pathname.endsWith(".js")) return Promise.resolve(new Response("export {}", { headers: { "Content-Type": "text/javascript" } }));
      return Promise.resolve(new Response("Not found", { status: 404 }));
    },
  },
} as Env;
const visit = (path: string, init?: RequestInit) => worker.fetch(new Request(`https://anoma.ly${path}`, init), env);

const realFetch = globalThis.fetch;
afterEach(() => {
  globalThis.fetch = realFetch;
});

// Stands in for the release service and records every URL the Worker asks it for.
function releaseService(answer: () => Response): string[] {
  const asked: string[] = [];
  globalThis.fetch = (async (input: string | URL | Request) => {
    asked.push(input instanceof Request ? input.url : String(input));
    return answer();
  }) as unknown as typeof fetch;
  return asked;
}
const published = (body: unknown = manifest) => releaseService(() => Response.json(body));
const unpublished = () => releaseService(() => Response.json({ error: "not found" }, { status: 404 }));

const FAILURES: Array<[string, () => Response]> = [
  ["500", () => new Response("oops", { status: 500 })],
  ["network error", () => { throw new TypeError("network"); }],
  ["bad JSON", () => new Response("<html>")],
  ["null", () => Response.json(null)],
  ["wrong app", () => Response.json({ ...manifest, app: "hex" })],
  ["wrong artifact", () => Response.json({ ...manifest, artifact: "cli" })],
  ["wrong channel", () => Response.json({ ...manifest, channel: "stable" })],
  ["no Apple silicon target", () => Response.json({ ...manifest, release: { version: "0.4.0-beta.1", targets: {} } })],
];

const decode = (text: string) =>
  text.replace(/&nbsp;/g, " ").replace(/&times;/g, "×").replace(/&amp;/g, "&").replace(/\s+/g, " ").trim();

test("/spaceman/blood redirects 301 to its trailing-slash address, keeping the query", async () => {
  const response = await visit("/spaceman/blood?x=1");
  expect(response.status).toBe(301);
  expect(response.headers.get("Location")).toBe("https://anoma.ly/spaceman/blood/?x=1");
});

test("/spaceman/beta redirects 302 to /spaceman/blood/, keeping the query", async () => {
  for (const [path, location] of [
    ["/spaceman/beta", "https://anoma.ly/spaceman/blood/"],
    ["/spaceman/beta/", "https://anoma.ly/spaceman/blood/"],
    ["/spaceman/beta?x=1", "https://anoma.ly/spaceman/blood/?x=1"],
    ["/spaceman/beta/?x=1", "https://anoma.ly/spaceman/blood/?x=1"],
  ]) {
    const response = await visit(path);
    expect([path, response.status, response.headers.get("Location")]).toEqual([path, 302, location]);
  }
});

test("/spaceman/blood/ serves the page with its canonical and social tags", async () => {
  const response = await visit("/spaceman/blood/");
  expect(response.status).toBe(200);
  expect(response.headers.get("Cache-Control")).toBe("public, max-age=0, must-revalidate");
  expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(response.headers.get("X-Robots-Tag")).toBeNull();
  const body = await response.text();
  for (const snippet of [
    "<title>Blood Spaceman · Beta</title>",
    '<link rel="canonical" href="https://anoma.ly/spaceman/blood/">',
    '<link rel="icon" href="favicon.svg" type="image/svg+xml">',
    '<meta property="og:title" content="Blood Spaceman · Beta">',
    '<meta property="og:site_name" content="Spaceman">',
    '<meta property="og:url" content="https://anoma.ly/spaceman/blood/">',
    '<meta property="og:image" content="https://anoma.ly/spaceman/blood/og.png">',
    '<meta property="og:image:width" content="1200">',
    '<meta property="og:image:height" content="630">',
    '<meta name="twitter:card" content="summary_large_image">',
    '<meta name="twitter:image" content="https://anoma.ly/spaceman/blood/og.png">',
  ]) expect(body).toContain(snippet);

  const preview = await worker.fetch(new Request("https://dev.anoma.ly/spaceman/blood/"), env);
  expect(preview.headers.get("X-Robots-Tag")).toBe("noindex, nofollow");
});

test("the page's unhashed scripts are checked on every visit", async () => {
  for (const file of ["numbers.js", "vials.js"]) {
    const response = await visit(`/spaceman/blood/${file}`);
    expect([file, response.status, response.headers.get("Cache-Control")]).toEqual([file, 200, "public, max-age=0, must-revalidate"]);
  }
});

test("beta downloads answer 404 before the first beta, never a stable or dev build", async () => {
  for (const path of ["/spaceman/download/beta/macos-arm64", "/spaceman/download/beta/macos-arm64.sha256"]) {
    const asked = unpublished();
    const response = await visit(path);
    expect([path, response.status, response.headers.get("Location")]).toEqual([path, 404, null]);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(await response.text()).toBe("No beta build of Spaceman has been published yet.\n");
    expect(asked).toEqual([BETA_JSON]);
  }
});

test("beta downloads redirect to the published build and serve its checksum", async () => {
  const asked = published();
  const zip = await visit("/spaceman/download/beta/macos-arm64");
  expect(zip.status).toBe(302);
  expect(zip.headers.get("Location")).toBe("https://anoma.ly/release/spaceman/desktop/beta/macos-arm64");
  expect(zip.headers.get("Cache-Control")).toBe("no-store");
  const sha = await visit("/spaceman/download/beta/macos-arm64.sha256");
  expect(sha.status).toBe(200);
  expect(await sha.text()).toBe(`${SHA}  Spaceman.zip\n`);
  expect(asked).toEqual([BETA_JSON, BETA_JSON]);

  published({ ...manifest, release: { version: "0.4.0-beta.1", targets: { "macos-arm64": { size: 1 } } } });
  expect((await visit("/spaceman/download/beta/macos-arm64.sha256")).status).toBe(404);
});

test("beta downloads answer 502 when the release service fails or names another build", async () => {
  for (const [name, answer] of FAILURES) {
    for (const path of ["/spaceman/download/beta/macos-arm64", "/spaceman/download/beta/macos-arm64.sha256"]) {
      const asked = releaseService(answer);
      const response = await visit(path);
      expect([name, path, response.status, response.headers.get("Cache-Control")]).toEqual([name, path, 502, "no-store"]);
      expect(asked).toEqual([BETA_JSON]);
    }
  }
});

test("beta downloads reject other methods and targets, and answer HEAD without a body", async () => {
  const asked = published();
  const post = await visit("/spaceman/download/beta/macos-arm64", { method: "POST" });
  expect(post.status).toBe(405);
  expect(post.headers.get("Allow")).toBe("GET, HEAD");
  for (const target of ["beta/windows-x64", "beta/", "beta/dev/macos-arm64", "dev/beta/macos-arm64"]) {
    expect([target, (await visit(`/spaceman/download/${target}`)).status]).toEqual([target, 404]);
  }
  expect(asked).toEqual([]);

  const head = await visit("/spaceman/download/beta/macos-arm64.sha256", { method: "HEAD" });
  expect(head.status).toBe(200);
  expect(await head.text()).toBe("");
  unpublished();
  const missing = await visit("/spaceman/download/beta/macos-arm64", { method: "HEAD" });
  expect(missing.status).toBe(404);
  expect(await missing.text()).toBe("");
});

test("beta.json reports the published beta", async () => {
  const asked = published();
  const response = await visit("/spaceman/blood/beta.json");
  expect(response.status).toBe(200);
  expect(response.headers.get("Content-Type")).toBe("application/json; charset=utf-8");
  expect(response.headers.get("Cache-Control")).toBe("no-store");
  expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(await response.json()).toEqual({ available: true, version: "0.4.0-beta.1", size: 6_924_249, sha256: SHA });
  expect(asked).toEqual([BETA_JSON]);

  const head = await visit("/spaceman/blood/beta.json", { method: "HEAD" });
  expect(head.status).toBe(200);
  expect(await head.text()).toBe("");
  expect((await visit("/spaceman/blood/beta.json", { method: "POST" })).status).toBe(405);
});

test("beta.json answers 200 and unavailable for anything but a valid beta", async () => {
  const { app: _, ...anonymous } = manifest;
  const cases: Array<[string, () => Response]> = [
    ["404", () => new Response("{}", { status: 404 })],
    ...FAILURES,
    ["no app", () => Response.json(anonymous)],
    ["unsafe version", () => Response.json({ ...manifest, release: { ...manifest.release, version: "<b>1</b>" } })],
    ["no version", () => Response.json({ ...manifest, release: { targets: manifest.release.targets } })],
  ];
  for (const [name, answer] of cases) {
    releaseService(answer);
    const response = await visit("/spaceman/blood/beta.json");
    expect([name, response.status, await response.json()]).toEqual([name, 200, { available: false }]);
  }
});

test("the page only trusts a complete beta status", () => {
  expect(parseBetaManifest({ available: true, version: "0.4.0-beta.1", size: 7_100_000, sha256: SHA })).toEqual({ version: "0.4.0-beta.1", sizeMb: 7.1, sha256: SHA });
  // without a usable size it shows the measured one
  expect(parseBetaManifest({ available: true, version: "0.4.0-beta.1" })).toEqual({ version: "0.4.0-beta.1", sizeMb: pairs.zip.blood, sha256: null });
  for (const bad of [null, undefined, {}, { available: false }, { available: "true", version: "1" }, { available: true }, { available: true, version: "a b" }]) {
    expect(parseBetaManifest(bad)).toBeNull();
  }
});

test("every data-n value in the page matches numbers.js", () => {
  const cells = [...html.matchAll(/<([a-z0-9]+)\b[^>]*\bdata-n="([^"]+)"[^>]*>([\s\S]*?)<\/\1>/gi)];
  expect(cells).toHaveLength(html.match(/\bdata-n="/g)!.length);
  expect(cells.length).toBeGreaterThan(40);
  for (const [, , key, inner] of cells) expect([key, decode(inner)]).toEqual([key, lookup(key)?.replace(/\s+/g, " ") as string]);
  // every pair is on the page in full
  for (const key of Object.keys(pairs)) for (const field of ["rust", "blood", "x"]) expect(html).toContain(`data-n="${key}.${field}"`);
});

test("the ratios match the exact byte and millisecond measurements", () => {
  const exact = {
    bundle: [50_276_524, 12_759_629],
    binary: [44_765_584, 7_009_808],
    zip: [21_573_392, 7_343_707],
    cli: [3_169_792, 3_303_664],
  };
  for (const [key, [rust, blood]] of Object.entries(exact)) expect([key, lookup(`${key}.x`)]).toEqual([key, `${(rust / blood).toFixed(1)}×`]);
  expect(["libs", "deps", "build"].map((key) => lookup(`${key}.x`))).toEqual(["1.6×", "84.8×", "4.0×"]);
});

test("the table bars and CSS vials show Blood's share of the Rust number", () => {
  const rows = [...html.matchAll(/<tr style="--share: ([^"]+)">[\s\S]*?data-n="(\w+)\./g)].map(([, value, key]) => [key, value]);
  expect(rows).toEqual(["bundle", "binary", "zip", "cli", "libs", "deps", "build"].map((key) => [key, share(key)]));
  for (const [key, value] of rows) expect(value).toBe(`${((pairs[key as keyof typeof pairs].blood / pairs[key as keyof typeof pairs].rust) * 100).toFixed(1)}%`);

  const vials = [...html.matchAll(/class="fill after" style="--h: ([\d.]+%)[^"]*"[\s\S]*?data-n="(\w+)\.blood"/g)].map(([, value, key]) => [key, value]);
  const order = JSON.parse(read("./public/blood/vials.js").match(/^const ORDER = (\[.*\])$/m)![1]) as string[];
  expect(vials).toEqual(order.map((key) => [key, share(key)]));
});

test("the meta descriptions quote the same numbers", () => {
  const description = (name: string) => html.match(new RegExp(`<meta (?:name|property)="${name}" content="([^"]+)"`))![1];
  for (const key of ["bundle", "binary", "zip", "build"]) {
    expect(description("description")).toContain(lookup(`${key}.blood`)!.replace(/\s/g, " "));
    expect(description("og:description")).toContain(lookup(`${key}.x`)!);
  }
});

test("the static page has no link to an unpublished beta", () => {
  const hrefs = [...html.matchAll(/\bhref="([^"]*)"/g)].map((match) => match[1]);
  expect(hrefs.length).toBeGreaterThan(5);
  expect(hrefs.filter((href) => /\/download\/beta|\/release\/spaceman\/desktop\/beta/.test(href))).toEqual([]);
  // anything about the live beta starts hidden, and gets its link from numbers.js
  const live = html.match(/<[^>]*\bdata-beta="live"[^>]*>/g)!;
  expect(live.length).toBeGreaterThan(5);
  for (const tag of live) expect([tag, /\shidden>$/.test(tag), /\bhref=/.test(tag)]).toEqual([tag, true, false]);
});

test("the page's copy has no em or en dashes", () => {
  for (const file of ["index.html", "numbers.js", "favicon.svg"]) {
    expect([file, /[\u2013\u2014]|&[mn]dash;|&#(?:821[12]|x201[34]);/i.test(readFileSync(dir + file, "utf8"))]).toEqual([file, false]);
  }
});

test("the beta stays a direct-link page, out of the sitemap and agent files", () => {
  for (const file of ["sitemap.xml", "llms.txt", "llms-full.txt"]) expect([file, read(`./public/${file}`).includes("/spaceman/blood")]).toEqual([file, false]);
});

test("public/blood ships only the page's files, under 350 KB", () => {
  const shipped = [...new Glob("**/*").scanSync({ cwd: dir, dot: true })].sort();
  expect(shipped).toEqual([...FILES].sort());
  expect(shipped.reduce((total, file) => total + statSync(dir + file).size, 0)).toBeLessThan(350 * 1024);
});

test("og.png is a 1200x630 PNG", () => {
  const png = readFileSync(`${dir}og.png`);
  expect(png.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a");
  expect([png.readUInt32BE(16), png.readUInt32BE(20)]).toEqual([1200, 630]);
});

test("the build copies every page file to dist/blood", () => {
  if (!existsSync(dist)) return;
  expect(FILES.filter((file) => !existsSync(`${dist}blood/${file}`))).toEqual([]);
});
