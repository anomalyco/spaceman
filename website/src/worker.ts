// Serves Spaceman's static site (dist/) under /spaceman on anoma.ly. The route also matches
// paths like /spacemanx, which aren't ours. /spaceman redirects to /spaceman/ so the page's
// relative asset URLs resolve under it. `bun run build` bundles this file and its imports into
// website/worker.ts, the one file Deploy uploads beside dist/. Every host but anoma.ly (dev.anoma.ly and any preview) answers
// X-Robots-Tag: noindex, nofollow, and the pages' canonicals name anoma.ly, so a preview is never the
// indexed copy.
import { parseTargetString, renderBounceHtml, resolveBounceRoute } from "./deepLinks.ts"

const BASE = "/spaceman"
const RELEASE_SERVICE = "https://anoma.ly/release"
const PRODUCTION_HOST = "anoma.ly"

type Env = { ASSETS: { fetch(request: Request): Promise<Response> } }

// The path inside dist/ for a path under BASE, or undefined when it isn't ours.
function stripBase(pathname: string): string | undefined {
  if (pathname === BASE || pathname === `${BASE}/`) return "/"
  if (pathname.startsWith(`${BASE}/`)) return pathname.slice(BASE.length)
  return undefined
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    return noindexPreview(request, await respond(request, env))
  },
}

// A preview host answers the same pages, so it must never be indexed. This is the header a crawler
// may read before it reads the page.
function noindexPreview(request: Request, response: Response): Response {
  if (new URL(request.url).hostname === PRODUCTION_HOST) return response
  const headers = new Headers(response.headers)
  headers.set("X-Robots-Tag", "noindex, nofollow")
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers })
}

async function respond(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url)
  // /spaceman/blood/ is the Blood beta's page, whose relative URLs need the slash too
  if (url.pathname === BASE || url.pathname === `${BASE}/blood`) {
    url.pathname += "/"
    return Response.redirect(url.toString(), 301)
  }
  if (url.pathname === `${BASE}/beta` || url.pathname === `${BASE}/beta/`) {
    url.pathname = `${BASE}/blood/`
    return Response.redirect(url.toString(), 302)
  }
  const path = stripBase(url.pathname)
  if (path === undefined) return new Response("Not found", { status: 404 })
  if (path.startsWith("/download/")) return download(request, path.slice("/download/".length))
  if (path === "/blood/beta.json") return betaStatus(request)
  const bounce = resolveBounceRoute(path, url.searchParams)
  if (bounce) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } })
    }
    const isOk = bounce.kind === "ok"
    const target = isOk ? bounce.target : parseTargetString("settings")!
    const html = renderBounceHtml(target, { allowQueryOverride: false, invalidNote: !isOk })
    const headers = new Headers({
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": isOk ? "public, max-age=0, must-revalidate" : "no-store",
    })
    secure(headers)
    return new Response(request.method === "HEAD" ? null : html, { status: isOk ? 200 : 400, headers })
  }
  const assetUrl = new URL(url)
  assetUrl.pathname = path
  const response = await env.ASSETS.fetch(new Request(assetUrl, request))
  const headers = new Headers(response.headers)
  // asset redirects (trailing slashes, /index.html) point at paths without the prefix
  const location = headers.get("Location")
  if (location?.startsWith("/")) headers.set("Location", BASE + location)
  // Vite's hashed bundles never change
  if (path.startsWith("/assets/")) headers.set("Cache-Control", "public, max-age=31536000, immutable")
  // the pages (comparison pages have no extension) and unhashed files are checked on every visit, so a
  // deploy shows at once
  else if (path === "/" || path.endsWith(".html") || (path.startsWith("/blood/") && path.endsWith(".js")) || /\.(txt|md|xml|webmanifest)$/.test(path) || response.headers.get("Content-Type")?.startsWith("text/html")) headers.set("Cache-Control", "public, max-age=0, must-revalidate")
  // the film's media, icons and the og:image keep their names across deploys: a day, then check
  else headers.set("Cache-Control", "public, max-age=86400, stale-while-revalidate=604800")
  headers.set("Strict-Transport-Security", "max-age=31536000")
  headers.set("X-Content-Type-Options", "nosniff")
  headers.set("Referrer-Policy", "strict-origin-when-cross-origin")
  if (path.endsWith(".md")) headers.set("Content-Type", "text/markdown; charset=utf-8")
  if (/\.(mp4|webm|mp3)$/.test(path)) return ranged(request, response, headers)
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers })
}

// Static assets ignore Range, but Safari and AVFoundation need byte ranges to play video (as in
// Hex's site worker).
async function ranged(request: Request, response: Response, headers: Headers): Promise<Response> {
  headers.set("Accept-Ranges", "bytes")
  const match = /^bytes=(\d*)-(\d*)$/.exec(request.headers.get("Range") ?? "")
  if (response.status !== 200 || !match || (!match[1] && !match[2])) {
    return new Response(request.method === "HEAD" ? null : response.body, { status: response.status, statusText: response.statusText, headers })
  }
  const body = await response.arrayBuffer()
  const size = body.byteLength
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]))
  const end = match[1] && match[2] ? Math.min(Number(match[2]), size - 1) : size - 1
  if (start > end) {
    headers.set("Content-Range", `bytes */${size}`)
    return new Response(null, { status: 416, headers })
  }
  headers.set("Content-Range", `bytes ${start}-${end}/${size}`)
  headers.set("Content-Length", String(end - start + 1))
  return new Response(request.method === "HEAD" ? null : body.slice(start, end + 1), { status: 206, headers })
}

type ReleaseManifest = {
  release?: { targets?: Record<string, { sha256?: string; url?: string }> }
}

function secure(headers: Headers) {
  headers.set("Strict-Transport-Security", "max-age=31536000")
  headers.set("X-Content-Type-Options", "nosniff")
  headers.set("Referrer-Policy", "strict-origin-when-cross-origin")
}

// Redirects /spaceman/download/macos-arm64 to the Anomaly release service's stable alias (or dev
// until a stable release is published), and serves its live SHA-256 at .../macos-arm64.sha256.
async function download(request: Request, rest: string): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } })
  }
  if (rest === "beta/macos-arm64" || rest === "beta/macos-arm64.sha256") return downloadBeta(request, rest.endsWith(".sha256"))
  const dev = rest.startsWith("dev/")
  const target = dev ? rest.slice("dev/".length) : rest
  const isSha = target === "macos-arm64.sha256"
  if (target !== "macos-arm64" && !isSha) return new Response("Not found", { status: 404 })

  let channel: "stable" | "dev" = "dev"
  let manifest: ReleaseManifest | undefined
  if (!dev) {
    try {
      const res = await fetch(`${RELEASE_SERVICE}/spaceman/desktop/stable.json`, {
        headers: { "User-Agent": "spaceman-site" },
        cache: "no-store",
      })
      if (res.ok) {
        channel = "stable"
        if (isSha) manifest = (await res.json()) as ReleaseManifest
      }
    } catch {
      // Fall through to dev or error visibly below.
    }
  }

  if (isSha) {
    if (!manifest) {
      const res = await fetch(`${RELEASE_SERVICE}/spaceman/desktop/${channel}.json`, {
        headers: { "User-Agent": "spaceman-site" },
        cache: "no-store",
      })
      if (!res.ok) return new Response("Release checksum unavailable", { status: 502 })
      manifest = (await res.json()) as ReleaseManifest
    }
    const sha = manifest.release?.targets?.["macos-arm64"]?.sha256
    if (!sha) return new Response("Checksum not found", { status: 404 })
    const headers = new Headers({
      "Content-Type": "text/plain; charset=utf-8",
      "Cache-Control": "no-store",
    })
    secure(headers)
    return new Response(request.method === "HEAD" ? null : `${sha}  Spaceman.zip\n`, {
      status: 200,
      headers,
    })
  }

  const headers = new Headers({
    Location: `${RELEASE_SERVICE}/spaceman/desktop/${channel}/macos-arm64`,
    "Cache-Control": "no-store",
  })
  secure(headers)
  return new Response(null, { status: 302, headers })
}

type BetaManifest = ReleaseManifest & {
  app?: string
  artifact?: string
  channel?: string
  release?: { version?: string; targets?: Record<string, { sha256?: string; size?: number }> }
}

const BETA_IDENTITY = { app: "spaceman", artifact: "desktop", channel: "beta" } as const

// The published beta manifest, or the status to answer without one: 404 before the first beta, 502
// when the release service fails or its answer isn't a Spaceman beta for Apple silicon.
async function betaManifest(): Promise<BetaManifest | 404 | 502> {
  try {
    const response = await fetch(`${RELEASE_SERVICE}/spaceman/desktop/beta.json`, {
      headers: { "User-Agent": "spaceman-site" },
      cache: "no-store",
    })
    if (response.status === 404) return 404
    if (!response.ok) return 502
    const manifest = (await response.json()) as BetaManifest | null
    if (!manifest?.release?.targets?.["macos-arm64"]) return 502
    for (const [key, value] of Object.entries(BETA_IDENTITY)) {
      const actual = manifest[key as keyof typeof BETA_IDENTITY]
      if (actual !== undefined && actual !== value) return 502
    }
    return manifest
  } catch {
    return 502
  }
}

function uncached(request: Request, status: number, body: string, contentType = "text/plain; charset=utf-8"): Response {
  const headers = new Headers({ "Content-Type": contentType, "Cache-Control": "no-store" })
  secure(headers)
  return new Response(request.method === "HEAD" ? null : body, { status, headers })
}

// /spaceman/download/beta/macos-arm64 and its .sha256. Only ever the beta channel: someone who asked
// for the beta must not get a stable or dev build instead.
async function downloadBeta(request: Request, isSha: boolean): Promise<Response> {
  const manifest = await betaManifest()
  if (manifest === 404) return uncached(request, 404, "No beta build of Spaceman has been published yet.\n")
  if (manifest === 502) return uncached(request, 502, "Beta release unavailable\n")
  if (isSha) {
    const sha = manifest.release?.targets?.["macos-arm64"]?.sha256
    return sha ? uncached(request, 200, `${sha}  Spaceman.zip\n`) : uncached(request, 404, "Checksum not found\n")
  }
  const headers = new Headers({
    Location: `${RELEASE_SERVICE}/spaceman/desktop/beta/macos-arm64`,
    "Cache-Control": "no-store",
  })
  secure(headers)
  return new Response(null, { status: 302, headers })
}

// What /spaceman/blood/ asks to learn whether a beta is out. Always 200 and same-origin, so the page
// logs no console error before the first beta or while the release service is down.
async function betaStatus(request: Request): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") {
    return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } })
  }
  const manifest = await betaManifest()
  let status: object = { available: false }
  if (typeof manifest === "object" && manifest.app && manifest.artifact && manifest.channel) {
    const version = manifest.release?.version
    const target = manifest.release?.targets?.["macos-arm64"]
    if (typeof version === "string" && /^[0-9A-Za-z.-]{1,128}$/.test(version)) {
      status = { available: true, version, size: target?.size, sha256: target?.sha256 }
    }
  }
  return uncached(request, 200, JSON.stringify(status), "application/json; charset=utf-8")
}
