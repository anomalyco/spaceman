// Every published number lives here. index.html repeats these values as plain text for search
// engines and readers without scripts; blood.test.ts fails when the two disagree.

// Spaceman 0.3.11 (Rust, signed) against the signed Blood release build. macOS Apple silicon, decimal
// MB. Lower is better; the CLI binary is roughly even (about 0.13 MB larger in Blood, 1.0×).
export const baseline = "0.3.11"

export const pairs = {
  bundle: { blood: 12.8, rust: 50.3, unit: "MB", digits: 1, win: "smaller" },
  binary: { blood: 7.0, rust: 44.8, unit: "MB", digits: 1, win: "smaller" },
  // Kept to 2 decimals so the displayed 7.3 / 21.6 MB pair yields the exact-byte 2.9× ratio (not 3.0×).
  zip: { blood: 7.34, rust: 21.57, unit: "MB", digits: 1, win: "smaller" },
  cli: { blood: 3.30, rust: 3.17, unit: "MB", digits: 2, win: "even" },
  libs: { blood: 15, rust: 24, unit: "", digits: 0, win: "fewer" },
  deps: { blood: 6, rust: 509, unit: "", digits: 0, win: "fewer" },
  build: { blood: 15.7, rust: 63.1, unit: "s", digits: 1, win: "faster" },
}

// The unstripped Rust dev build measured on 2026-12-29 (0.0.0-dev-448), for context in the footnotes.
export const dev = { bundle: 71.2, binary: 65.6, zip: 29.1, libs: 29, deps: 171, build: 22.4 }

export const checks = {
  tests: "2,447",
  cli: "200 / 200",
  "cli-exact": "197",
  replay: "120 / 120",
  ffi: "1 of 10",
  lint: "0 findings",
}

const NB = "\u00a0"
const plain = (value, digits) => value.toFixed(digits)
const withUnit = (p, value) => plain(value, p.digits) + (p.unit ? NB + p.unit : "")

// bundle.blood is 12.8 MB, bundle.x is 3.9×, dev.bundle is 71.2 MB, checks.tests is 2,447
export function lookup(path) {
  if (path === "baseline") return baseline
  const [key, field] = path.split(".")
  if (key === "checks") return checks[field] ?? null
  if (key === "dev") return field in dev ? withUnit(pairs[field], dev[field]) : null
  const p = pairs[key]
  if (!p) return null
  if (field === "x") return plain(p.rust / p.blood, 1) + "×"
  return field === "blood" || field === "rust" ? withUnit(p, p[field]) : null
}

// Blood's share of the Rust number, for the table bars and the CSS vials
export const share = (key) => plain((pairs[key].blood / pairs[key].rust) * 100, 1) + "%"

export function bindNumbers(root = document) {
  for (const el of root.querySelectorAll("[data-n]")) {
    const text = lookup(el.dataset.n)
    if (text !== null && el.textContent !== text) el.textContent = text
  }
  for (const row of root.querySelectorAll("#ledger tr[style]")) {
    const key = row.querySelector("[data-n]")?.dataset.n.split(".")[0]
    if (key in pairs) row.style.setProperty("--share", share(key))
  }
}

const DOWNLOAD = "/spaceman/download/beta/macos-arm64"
export const links = { zip: DOWNLOAD, sha256: `${DOWNLOAD}.sha256` }
export const install = `curl -fL https://anoma.ly${DOWNLOAD} -o /tmp/Spaceman.zip && ditto -x -k /tmp/Spaceman.zip /Applications && open /Applications/Spaceman.app`

// Reads /spaceman/blood/beta.json. Null means no beta is published (or the answer is not usable).
export function parseBetaManifest(status) {
  if (status?.available !== true) return null
  const { version, size, sha256 } = status
  if (typeof version !== "string" || !/^[0-9A-Za-z.-]{1,128}$/.test(version)) return null
  return {
    version,
    sizeMb: typeof size === "number" && size > 0 ? size / 1e6 : pairs.zip.blood,
    sha256: typeof sha256 === "string" && sha256 ? sha256 : null,
  }
}

async function isIntelMac() {
  try {
    const hints = await navigator.userAgentData?.getHighEntropyValues?.(["architecture"])
    return hints?.platform === "macOS" && hints.architecture === "x86"
  } catch {
    return false // client hints are optional
  }
}

function showBeta(root, beta) {
  const each = (selector, change) => root.querySelectorAll(selector).forEach(change)
  each("[data-release-tag]", (el) => { el.textContent = beta.version })
  each("[data-dl-primary]", (el) => { el.setAttribute("href", links.zip) })
  each("[data-dl-label]", (el) => { el.textContent = "Download for macOS" })
  each("[data-dl-size]", (el) => { el.textContent = plain(beta.sizeMb, 1) + NB + "MB" })
  each("[data-dl-meta]", (el) => { el.textContent = "macOS 15+ · Apple silicon · ZIP" })
  each("[data-beta-install]", (el) => { el.textContent = install })
  each("[data-beta-link]", (el) => { el.setAttribute("href", links[el.dataset.betaLink]) })
  each("[data-beta]", (el) => { el.toggleAttribute("hidden", el.dataset.beta === "pending") })
  if (!beta.sha256) each("[data-beta-sha]", (el) => { el.toggleAttribute("hidden", true) })
}

function bindCopy(root) {
  for (const button of root.querySelectorAll("[data-copy-cmd]")) {
    button.addEventListener("click", async () => {
      const code = button.closest(".cmd")?.querySelector("code")?.textContent?.trim()
      if (!code || !navigator.clipboard) return
      try {
        await navigator.clipboard.writeText(code)
        button.textContent = "Copied"
        setTimeout(() => { button.textContent = "Copy" }, 1500)
      } catch {
        // clipboard access was refused; the command is still selectable
      }
    })
  }
}

// The page ships in its build-from-source state and switches to downloads once a beta is live.
export async function bindDownloads(root = document) {
  bindCopy(root)
  let beta = null
  try {
    const response = await fetch("./beta.json", { cache: "no-store" })
    if (response.ok) beta = parseBetaManifest(await response.json())
  } catch {
    // offline or not JSON: stay in the build-from-source state
  }
  if (!beta) return
  showBeta(root, beta)
  if (await isIntelMac()) {
    for (const el of root.querySelectorAll("[data-dl-meta]")) el.textContent = "macOS 15+ · Apple silicon required"
  }
}
