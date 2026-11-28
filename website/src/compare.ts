// The comparison pages: /spaceman/vs-aerospace, /spaceman/vs-yabai and /spaceman/vs-amethyst.
// Spaceman's side is checked against README.md and docs/; the other manager's side against its own
// public pages, which each page links under the table, read on CHECKED. Keep to what those pages
// say, and update the date with the facts. scripts/prerender.mjs writes the pages at build.
import { DOWNLOAD_URL, INSTALL, SITE_URL } from "./release.ts";

export const CHECKED = "November 28, 2026";
const CHECKED_ISO = "2026-11-28";

// Pages and their assets are served under /spaceman/ (worker.ts).
const BASE = "/spaceman/";
const REPO = "https://github.com/anomalyco/spaceman";

export type Question = { question: string; answer: string };

export type Comparison = {
  id: string;
  // The other manager's name.
  name: string;
  slug: string;
  title: string;
  description: string;
  lede: string;
  // Label, Spaceman, the other manager. Cells may carry inline HTML.
  rows: [label: string, spaceman: string, other: string][];
  // Only in Spaceman, said without claiming the other manager lacks it.
  also: string;
  // When the other manager may be the better choice.
  fits: string[];
  // How to turn the other manager off before opening Spaceman: a command, or a step in words.
  off: { command: string } | { step: string };
  questions: Question[];
  sources: [label: string, url: string][];
};

const HOMEBREW_ANSWER =
  "No. Download it from anoma.ly/spaceman or run the curl command on this page. <code>brew install spaceman</code> installs a different app with the same name, Jaysce's Spaceman, which shows your Spaces in the menu bar and installs to the same <code>/Applications/Spaceman.app</code>.";

const SPACEMAN_REQUIREMENTS = "Mac with Apple silicon, macOS 14 or later";
const SPACEMAN_SIGNED = "Developer ID-signed and notarized by Anomaly, and updates itself in the app";
const SPACEMAN_LAYOUT = "Nested weighted splits. Drag a window onto another to swap or nest it, drag an edge to resize";
const SPACEMAN_TABS = "A tab switch keeps the window's tile, size and place in the layout. Ghostty is the main target";
const SPACEMAN_HUD = "A small Workspace HUD on each display, as numbers and app icons or as live layout previews. It never takes focus";

export const AEROSPACE: Comparison = {
  id: "aerospace",
  name: "AeroSpace",
  slug: "vs-aerospace",
  title: "Spaceman vs AeroSpace: a native Rust tiling window manager for macOS",
  description:
    "Spaceman and AeroSpace are both free, open-source tiling window managers for macOS that keep SIP on. Spaceman is written in Rust, keeps native tabs in one tile, shows a Workspace HUD, and is signed and notarized.",
  lede: "Both tile your windows into their own keyboard workspaces without touching System Integrity Protection. Spaceman is written in Rust, keeps a Ghostty window in one tile as you switch its tabs, and shows where you are with a Workspace HUD.",
  rows: [
    ["Written in", "Rust", "Swift"],
    ["Native tabs", SPACEMAN_TABS, 'Native tabs are treated as separate windows (<a href="https://github.com/nikitabobko/AeroSpace/issues/68">issue #68</a>, open). Its README lists tab support as work before 1.0'],
    ["Workspaces", "Ten numbered (<code>⌥1</code>–<code>⌥0</code>) plus named A–Z. Hidden windows park just off screen", "Its own workspaces in place of macOS Spaces. Hidden windows sit off screen in a bottom corner"],
    ["Where you are", SPACEMAN_HUD, "The active workspace's name in the menu bar icon"],
    ["Layout", SPACEMAN_LAYOUT, "An i3-style tree with tiles and accordion layouts"],
    ["Quit and crash", "Saves each window's frame before hiding it, and puts every window back on pause, quit or update", "Puts every window back on screen when it quits or detects it's about to crash"],
    ["Configuration", "<code>config.toml</code> rules, or the Settings window", "<code>aerospace.toml</code>, with binding modes and callbacks"],
    ["Signing", SPACEMAN_SIGNED, "Not notarized. Its Homebrew cask removes the quarantine attribute so it opens"],
    ["Install", "Download from anoma.ly. Not on Homebrew", "<code>brew install --cask nikitabobko/tap/aerospace</code>"],
    ["Requirements", SPACEMAN_REQUIREMENTS, "macOS 13 or later"],
    ["Status", "Experimental public preview", "Public beta, with breaking changes expected until 1.0"],
    ["Source", "Open source (MIT)", "Open source (MIT)"],
  ],
  also:
    "Spaceman keeps each workspace's nested layout, tile order and weights across its own restarts, and remembers each app's workspace by bundle ID so windows go back to their workspaces after a reboot. <code>spaceman doctor</code> summarizes a local journal of arrangements and anomalies, and a setup tour shows where your open windows will go before anything moves.",
  fits: [
    "You're on macOS 13. Spaceman needs macOS 14 and a Mac with Apple silicon.",
    "You want i3's model in full: binding modes, accordion layouts and commands you chain in config.",
    "You script your setup with callbacks such as <code>on-window-detected</code> and <code>exec-on-workspace-change</code>.",
    "You'd rather use a project with a longer record and a large community. AeroSpace has about 24,000 stars on GitHub.",
  ],
  off: { command: "aerospace enable off" },
  questions: [
    {
      question: "Is Spaceman a free alternative to AeroSpace?",
      answer:
        "Yes. Spaceman is free and open source under the MIT license, signed with Anomaly's Developer ID and notarized by Apple. Like AeroSpace, it runs its own workspaces and needs no SIP change.",
    },
    {
      question: "Do Ghostty tabs work in Spaceman?",
      answer:
        "Yes. When you switch native tabs, macOS swaps the window underneath. Spaceman keeps the tile, its size and its place in the layout instead of adding a new one. Native tabs in Finder, Safari and Terminal keep their tile too when the switch is unambiguous.",
    },
    {
      question: "Can I run Spaceman and AeroSpace at the same time?",
      answer:
        "No. Two window managers move the same windows against each other. Run <code>aerospace enable off</code> before you open Spaceman, and quit Spaceman before you turn AeroSpace back on.",
    },
    { question: "Is Spaceman on Homebrew?", answer: HOMEBREW_ANSWER },
  ],
  sources: [
    ["README", "https://github.com/nikitabobko/AeroSpace"],
    ["Guide", "https://nikitabobko.github.io/AeroSpace/guide"],
    ["Native tabs issue", "https://github.com/nikitabobko/AeroSpace/issues/68"],
    ["Homebrew cask", "https://github.com/nikitabobko/homebrew-tap/blob/main/Casks/aerospace.rb"],
  ],
};

export const YABAI: Comparison = {
  id: "yabai",
  name: "yabai",
  slug: "vs-yabai",
  title: "Spaceman vs yabai: a macOS tiling window manager with SIP on",
  description:
    "Spaceman and yabai both tile windows on macOS. Spaceman gives every feature with System Integrity Protection on, ships as a signed, notarized app with built-in shortcuts, and is written in Rust.",
  lede: "Both tile your windows on macOS. yabai's tiling works with System Integrity Protection on, but spaces, scratchpads, sticky windows and more need it partly disabled. Spaceman needs no SIP change for anything it does, workspaces included.",
  rows: [
    ["SIP", "Stays on, for every feature", "Tiling works with SIP on. Moving, creating and destroying spaces, scratchpads, sticky windows, window layers, transparency and animations need it partly disabled"],
    ["Workspaces", "Its own ten numbered workspaces plus named A–Z, switched at once with no slide", "macOS Spaces"],
    ["Shortcuts", "Built in, on Option, and editable in Settings", "None built in. Bind commands with skhd or another hotkey tool"],
    ["Layout", SPACEMAN_LAYOUT, "Binary space partitioning, stack or float, per space"],
    ["Native tabs", SPACEMAN_TABS, "Its README says native tabs in apps such as Terminal and Finder don't behave correctly, and suggests floating them"],
    ["Written in", "Rust", "C"],
    ["Install", "A signed, notarized app from anoma.ly. Not on Homebrew", "<code>brew install asmvik/formulae/yabai</code> or an install script, then <code>yabai --start-service</code>"],
    ["Updates", "In the app, after putting every window back", "Upgrade, then update the sudoers hash for the scripting addition if you use it"],
    ["Configuration", "<code>config.toml</code> rules, or the Settings window", "<code>yabairc</code>, a script of yabai commands"],
    ["Requirements", SPACEMAN_REQUIREMENTS, "Apple silicon on macOS 12 or later, Intel on macOS 11 or later, with “Displays have separate Spaces” on"],
    ["Source", "Open source (MIT)", "Open source (MIT)"],
  ],
  also:
    "Spaceman keeps each workspace's nested layout across its own restarts and remembers each app's workspace by bundle ID through a reboot. It parks hidden windows only after saving their frames, so pause, quit and updates always put them back, and <code>spaceman doctor</code> summarizes what happened on your Mac without sending anything anywhere.",
  fits: [
    "You're on an Intel Mac or macOS 12 or 13. Spaceman needs Apple silicon and macOS 14.",
    "You want window transparency, shadows off, window layers or picture-in-picture for any window, and you're fine partly disabling SIP for them.",
    "You'd rather create, destroy and reorder real macOS Spaces than use a separate workspace system.",
    "You script everything from the shell, with signals that run commands when windows and spaces change.",
  ],
  off: { command: "yabai --stop-service" },
  questions: [
    {
      question: "Does Spaceman need SIP disabled?",
      answer:
        "No. Spaceman uses the macOS Accessibility permission and nothing else. Every feature, workspaces included, works with System Integrity Protection on, and Spaceman never asks you to change it.",
    },
    {
      question: "How does Spaceman switch workspaces without macOS Spaces?",
      answer:
        "It keeps its own workspaces on one Space per display. Switching moves the old workspace's windows just off screen and brings the new one's back, so there is no slide animation. It saves each window's frame first, so pausing or quitting puts every window back.",
    },
    {
      question: "Does Spaceman need skhd?",
      answer:
        "No. Shortcuts are built in: <code>⌥1</code>–<code>⌥0</code> switch workspaces, <code>⌥H</code> <code>J</code> <code>K</code> <code>L</code> move focus, and you can change them in Settings. The <code>spaceman ctl</code> command line covers the same actions for scripts.",
    },
    { question: "Is Spaceman on Homebrew?", answer: HOMEBREW_ANSWER },
  ],
  sources: [
    ["README", "https://github.com/asmvik/yabai"],
    ["Disabling SIP", "https://github.com/asmvik/yabai/wiki/Disabling-System-Integrity-Protection"],
    ["Installing", "https://github.com/asmvik/yabai/wiki/Installing-yabai-(latest-release)"],
    ["Documentation", "https://github.com/asmvik/yabai/blob/master/doc/yabai.asciidoc"],
  ],
};

export const AMETHYST: Comparison = {
  id: "amethyst",
  name: "Amethyst",
  slug: "vs-amethyst",
  title: "Spaceman vs Amethyst: nested layouts and persistent workspaces for macOS",
  description:
    "Spaceman and Amethyst are both free, open-source tiling window managers for macOS. Spaceman builds nested split layouts you shape by hand, keeps its own workspaces across restarts, and shows a Workspace HUD.",
  lede: "Both tile your windows automatically with nothing more than the Accessibility permission. Amethyst arranges windows with layouts you cycle through, on macOS Spaces. Spaceman keeps a nested split layout you shape yourself, in its own workspaces that come back after a restart.",
  rows: [
    ["Layout", "One nested split tree per workspace. Move, nest, drag or resize any split, and it stays that way", "Layouts you cycle through: Tall, Wide, columns, BSP, Fullscreen and more, plus custom JavaScript layouts (beta)"],
    ["Workspaces", "Its own ten numbered workspaces plus named A–Z, each assigned to a display", "macOS Spaces. Its README suggests turning off “Automatically rearrange Spaces based on most recent use”"],
    ["Where you are", SPACEMAN_HUD, "Shows the current layout's name on demand"],
    ["Shortcuts", "Option with the number row and <code>H</code> <code>J</code> <code>K</code> <code>L</code>", "xmonad-style, on <code>⌥⇧</code> and <code>⌃⌥⇧</code>"],
    ["Diagnostics", "<code>spaceman doctor</code> summarizes a local arrangement journal", "A troubleshooting guide in its docs"],
    ["Written in", "Rust", "Swift"],
    ["Install", "Download from anoma.ly. Not on Homebrew", "<code>brew install --cask amethyst</code>, or its GitHub releases"],
    ["Requirements", SPACEMAN_REQUIREMENTS, "macOS 10.15 or later"],
    ["Source", "Open source (MIT)", "Open source (MIT)"],
  ],
  also:
    "Spaceman keeps each workspace's nested layout, tile order and weights across its own restarts, and remembers each app's workspace by bundle ID so windows go back to their workspaces after a reboot. Switching native tabs, in Ghostty for one, keeps the window's tile and place. It saves each window's frame before hiding it, so pause, quit and updates always put it back, and it's signed with Anomaly's Developer ID, notarized, and updates itself.",
  fits: [
    "You're on an Intel Mac or a macOS older than 14. Spaceman needs Apple silicon and macOS 14.",
    "You'd rather pick a layout than build one: Amethyst places every window by its layout, and you cycle layouts with a key.",
    "You want to write your own layout algorithm in JavaScript.",
    "You want to keep working with macOS Spaces and Mission Control as they are.",
  ],
  off: { step: "quit Amethyst from its menu bar icon" },
  questions: [
    {
      question: "Is Spaceman a free alternative to Amethyst?",
      answer:
        "Yes. Spaceman is free and open source under the MIT license, and like Amethyst it needs only the Accessibility permission, with System Integrity Protection left on.",
    },
    {
      question: "Does Spaceman remember my layout after a restart?",
      answer:
        "Yes. Each workspace's nested layout, tile order and weights are saved as they change and come back when Spaceman restarts or updates. After a reboot, Spaceman remembers each app's workspace by bundle ID and puts its windows back there.",
    },
    {
      question: "Can Spaceman cycle layouts like Amethyst?",
      answer:
        "Not in the same way. Spaceman keeps one layout per workspace that you shape: <code>⌥/</code> flips the split, <code>⌥⇧H</code> <code>J</code> <code>K</code> <code>L</code> move and nest tiles, and <code>⌥⇧F</code> fills the screen with the focused window.",
    },
    { question: "Is Spaceman on Homebrew?", answer: HOMEBREW_ANSWER },
  ],
  sources: [
    ["README", "https://github.com/ianyh/Amethyst"],
    ["Custom layouts", "https://github.com/ianyh/Amethyst/blob/development/docs/custom-layouts.md"],
    ["Troubleshooting", "https://github.com/ianyh/Amethyst/blob/development/docs/troubleshooting.md"],
  ],
};

export const COMPARISONS = [AEROSPACE, YABAI, AMETHYST];

export const comparisonUrl = (comparison: Comparison) => `${SITE_URL}${comparison.slug}`;

function escapeHtml(value: string): string {
  return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

const plain = (html: string) =>
  html
    .replace(/<[^>]+>/g, "")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&");

// The FAQPage carries the visible questions word for word (site.test.ts).
function faqPage(url: string, list: Question[]) {
  return {
    "@type": "FAQPage",
    "@id": `${url}#faq`,
    mainEntity: list.map((entry) => ({
      "@type": "Question",
      name: entry.question,
      acceptedAnswer: { "@type": "Answer", text: plain(entry.answer) },
    })),
  };
}

const STYLE = `
:root { color-scheme: dark; font-family: "InterVariable", ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; font-feature-settings: "cv02", "cv03", "cv04", "cv11"; background: #0a0b0d; color: #f3f4f6; --line: rgba(255, 255, 255, 0.07); --muted: #9a9ca3; --dim: #6b6e76; }
* { box-sizing: border-box; }
body { margin: 0; min-width: 320px; font-size: 15px; line-height: 1.6; -webkit-font-smoothing: antialiased; }
a { color: inherit; text-decoration: underline; text-decoration-color: rgba(255, 255, 255, 0.2); text-underline-offset: 3px; transition: color 150ms ease, text-decoration-color 150ms ease; }
a:hover { color: #fff; text-decoration-color: currentColor; }
a:focus-visible, summary:focus-visible { outline: 2px solid rgba(255, 255, 255, 0.6); outline-offset: 3px; border-radius: 4px; }
code { font: 13px/1.5 "SFMono-Regular", "SF Mono", ui-monospace, Menlo, monospace; color: #d4d6db; }
.page { max-width: 880px; margin: 0 auto; padding: 0 20px; }
header { display: flex; align-items: center; justify-content: space-between; height: 68px; }
.brand { display: inline-flex; align-items: center; gap: 10px; font-size: 15px; font-weight: 600; letter-spacing: -0.015em; color: #f5f5f7; text-decoration: none; }
.brand img { width: 28px; height: 28px; border-radius: 23%; box-shadow: 0 2px 8px rgba(0, 0, 0, 0.45), 0 0 0 1px rgba(255, 255, 255, 0.12); }
.nav { display: flex; align-items: center; gap: 22px; font-size: 13px; color: #c4c6cc; }
.nav a { text-decoration: none; }
.pill { display: inline-flex; align-items: center; height: 32px; padding: 0 14px; border-radius: 999px; background: rgba(255, 255, 255, 0.1); box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.1); font-weight: 500; color: #f3f4f6; }
.pill:hover { background: rgba(255, 255, 255, 0.16); }
.hero { padding: 72px 0 8px; }
.eyebrow { margin: 0 0 14px; font-size: 13px; font-weight: 500; color: var(--dim); letter-spacing: 0.01em; }
h1 { margin: 0; font-size: clamp(38px, 6vw, 60px); line-height: 1; font-weight: 600; letter-spacing: -0.04em; text-wrap: balance; }
h1 .vs { color: #55575e; font-weight: 500; }
.lede { margin: 20px 0 0; max-width: 36em; font-size: 18px; line-height: 1.5; color: #c4c6cc; text-wrap: pretty; }
.actions { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; margin-top: 32px; }
.button { display: inline-flex; align-items: center; justify-content: center; gap: 8px; height: 44px; padding: 0 22px; border-radius: 999px; font-size: 15px; font-weight: 500; letter-spacing: -0.01em; text-decoration: none; white-space: nowrap; transition: background-color 150ms ease, transform 150ms ease; }
.button:active { transform: scale(0.98); }
.button--primary { background: #f3f4f6; color: #0d0e11; box-shadow: 0 1px 1px rgba(0, 0, 0, 0.35), 0 10px 24px -10px rgba(255, 255, 255, 0.25); }
.button--primary:hover { background: #fff; color: #0d0e11; }
.button--secondary { background: rgba(255, 255, 255, 0.1); color: #f3f4f6; box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.12); }
.button--secondary:hover { background: rgba(255, 255, 255, 0.16); }
.button svg { width: 14px; height: 14px; }
.small { margin: 12px 0 0; font-size: 13px; color: var(--muted); }
h2 { margin: 72px 0 0; font-size: 22px; line-height: 1.2; font-weight: 600; letter-spacing: -0.02em; }
.text { margin: 14px 0 0; max-width: 40em; color: #b4b6bc; text-wrap: pretty; }
.note { margin: 16px 0 0; max-width: 46em; font-size: 13px; color: var(--dim); text-wrap: pretty; }
.compare { width: 100%; margin: 24px 0 0; border-collapse: separate; border-spacing: 0; table-layout: fixed; }
.compare col.label { width: 9.5rem; }
.compare th, .compare td { padding: 14px 18px 14px 0; border-top: 1px solid var(--line); font-size: 15px; line-height: 1.5; text-align: left; vertical-align: top; text-wrap: pretty; }
.compare tbody tr:last-child > * { border-bottom: 1px solid var(--line); }
.compare td:last-child, .compare thead th:last-child { padding-left: 18px; padding-right: 0; }
.compare thead th { padding-top: 12px; padding-bottom: 12px; border-top: 0; font-size: 13px; font-weight: 500; color: var(--muted); }
.compare tbody th { font-weight: 500; color: #f3f4f6; }
.compare td { color: var(--muted); }
.compare .ours { padding-left: 18px; background: rgba(255, 255, 255, 0.035); color: #e4e6ea; }
.compare thead .ours { border-radius: 12px 12px 0 0; color: #f3f4f6; }
.compare__brand { display: inline-flex; align-items: center; gap: 8px; font-weight: 600; }
.compare__brand img { width: 18px; height: 18px; border-radius: 23%; box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.12); }
.compare code { overflow-wrap: anywhere; }
.points { margin: 18px 0 0; padding: 0; list-style: none; border-bottom: 1px solid var(--line); }
.points li { position: relative; padding: 13px 0 13px 22px; border-top: 1px solid var(--line); color: #b4b6bc; text-wrap: pretty; }
.points li::before { content: ""; position: absolute; top: 25px; left: 2px; width: 8px; height: 1px; background: #55575e; }
.install { margin: 20px 0 0; overflow: hidden; border-radius: 16px; background: rgba(0, 0, 0, 0.4); box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.08); }
.install pre { margin: 0; overflow-x: auto; padding: 16px 20px; }
.install code { white-space: pre; line-height: 1.7; }
.install .dim { color: var(--dim); }
.warning { display: flex; gap: 12px; margin: 16px 0 0; max-width: 46em; padding: 14px 16px; border-radius: 14px; background: rgba(233, 185, 63, 0.06); box-shadow: inset 0 0 0 1px rgba(233, 185, 63, 0.18); color: #c4c6cc; font-size: 14px; text-wrap: pretty; }
.warning strong { color: #f3f4f6; font-weight: 600; }
.faq { margin: 18px 0 0; border-bottom: 1px solid var(--line); }
.faq details { border-top: 1px solid var(--line); }
.faq summary { display: flex; align-items: center; justify-content: space-between; gap: 16px; padding: 15px 0; cursor: pointer; list-style: none; font-weight: 500; color: #f3f4f6; }
.faq summary::-webkit-details-marker { display: none; }
.faq summary::after { content: "+"; flex: none; color: var(--dim); font-size: 18px; font-weight: 400; line-height: 1; transition: transform 150ms ease; }
.faq details[open] summary::after { transform: rotate(45deg); }
.faq details p { margin: 0 0 16px; max-width: 40em; color: #b4b6bc; text-wrap: pretty; }
.more { margin: 72px 0 0; font-size: 14px; color: var(--muted); }
.more a { text-decoration: none; }
.more span { color: #3d3f45; }
footer { display: flex; flex-wrap: wrap; justify-content: space-between; gap: 12px 24px; margin-top: 40px; padding: 28px 0 56px; border-top: 1px solid var(--line); font-size: 13px; color: var(--dim); }
footer nav { display: flex; flex-wrap: wrap; gap: 8px 22px; }
footer a { text-decoration: none; }
@media (max-width: 640px) {
  .hero { padding-top: 48px; }
  .nav .hide { display: none; }
  .compare, .compare tbody, .compare tr, .compare th, .compare td { display: block; width: auto; }
  .compare colgroup, .compare thead { display: none; }
  .compare { border-bottom: 1px solid var(--line); }
  .compare tr { padding: 14px 0; border-top: 1px solid var(--line); }
  .compare tbody th, .compare td { padding: 0; border: 0; }
  .compare tbody tr:last-child > * { border-bottom: 0; }
  .compare tbody th { margin: 0 0 6px; }
  .compare td { display: grid; grid-template-columns: 6.5rem minmax(0, 1fr); gap: 12px; padding: 3px 0; }
  .compare .ours, .compare td:last-child { padding: 3px 0; background: none; }
  .compare td::before { content: attr(data-label); font-size: 13px; line-height: 1.75; color: var(--dim); }
  .compare .ours::before { color: #c4c6cc; }
}
@media (prefers-reduced-motion: reduce) { * { transition: none !important; } }
`;

const DOWNLOAD_GLYPH =
  '<svg viewBox="0 0 14 14" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 1.75v7.5M3.75 6.25 7 9.5l3.25-3.25M2.25 12.25h9.5"/></svg>';

export function renderComparison(comparison: Comparison): string {
  const name = escapeHtml(comparison.name);
  const url = comparisonUrl(comparison);
  const rows = comparison.rows
    .map(
      ([label, ours, other]) =>
        `<tr><th scope="row">${escapeHtml(label)}</th><td class="ours" data-label="Spaceman"><span>${ours}</span></td><td data-label="${name}"><span>${other}</span></td></tr>`,
    )
    .join("\n");
  const fits = comparison.fits.map((fit) => `<li>${fit}</li>`).join("\n");
  const sources = comparison.sources.map(([label, href]) => `<a href="${href}">${escapeHtml(label)}</a>`).join(", ");
  const faq = comparison.questions
    .map((entry) => `<details>\n<summary>${escapeHtml(entry.question)}</summary>\n<p>${entry.answer}</p>\n</details>`)
    .join("\n");
  const others = COMPARISONS.filter((other) => other !== comparison)
    .map((other) => `<a href="${BASE}${other.slug}">Spaceman vs ${escapeHtml(other.name)}</a>`)
    .join(" <span>·</span> ");
  const jsonLd = JSON.stringify({
    "@context": "https://schema.org",
    "@graph": [
      { "@type": "WebPage", "@id": url, url, name: comparison.title, description: comparison.description, about: { "@id": `${SITE_URL}#app` }, dateModified: CHECKED_ISO },
      {
        "@type": "SoftwareApplication",
        "@id": `${SITE_URL}#app`,
        name: "Spaceman",
        url: SITE_URL,
        applicationCategory: "UtilitiesApplication",
        operatingSystem: "macOS 14 or later (Apple silicon)",
        downloadUrl: DOWNLOAD_URL,
        isAccessibleForFree: true,
        license: `${REPO}/blob/dev/LICENSE`,
        offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
        sameAs: [REPO],
      },
      faqPage(url, comparison.questions),
      {
        "@type": "BreadcrumbList",
        itemListElement: [
          { "@type": "ListItem", position: 1, name: "Spaceman", item: SITE_URL },
          { "@type": "ListItem", position: 2, name: `Spaceman vs ${comparison.name}`, item: url },
        ],
      },
    ],
  }).replaceAll("</", "<\\/");
  const title = escapeHtml(comparison.title);
  const description = escapeHtml(comparison.description);
  const install = escapeHtml(INSTALL);
  const off =
    "command" in comparison.off
      ? `<span class="dim"># turn ${name} off</span>\n${escapeHtml(comparison.off.command)}`
      : `<span class="dim"># first, ${escapeHtml(comparison.off.step)}</span>`;

  return `<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
    <title>${title}</title>
    <meta name="description" content="${description}" />
    <meta name="color-scheme" content="dark" />
    <meta name="theme-color" content="#0a0b0d" />
    <link rel="canonical" href="${url}" />
    <link rel="icon" href="${BASE}favicon.ico" sizes="32x32" />
    <link rel="icon" href="${BASE}icon-192.png" sizes="192x192" type="image/png" />
    <link rel="apple-touch-icon" href="${BASE}apple-touch-icon.png" />
    <link rel="manifest" href="${BASE}site.webmanifest" />
    <link rel="alternate" type="text/plain" href="${BASE}llms.txt" title="llms.txt" />
    <meta property="og:type" content="website" />
    <meta property="og:site_name" content="Spaceman" />
    <meta property="og:locale" content="en_US" />
    <meta property="og:url" content="${url}" />
    <meta property="og:title" content="Spaceman vs ${name}" />
    <meta property="og:description" content="${description}" />
    <meta property="og:image" content="${SITE_URL}og-image.png" />
    <meta property="og:image:type" content="image/png" />
    <meta property="og:image:width" content="1200" />
    <meta property="og:image:height" content="630" />
    <meta property="og:image:alt" content="Spaceman, for your windows: windows tiled side by side with Spaceman's workspace bar." />
    <meta name="twitter:card" content="summary_large_image" />
    <meta name="twitter:creator" content="@kitlangton" />
    <meta name="twitter:title" content="Spaceman vs ${name}" />
    <meta name="twitter:description" content="${description}" />
    <meta name="twitter:image" content="${SITE_URL}og-image.png" />
    <script type="application/ld+json">${jsonLd}</script>
    <style>${STYLE}</style>
  </head>
  <body>
    <div class="page">
      <header>
        <a class="brand" href="${BASE}"><img src="${BASE}icon-192.png" alt="" width="28" height="28" />Spaceman</a>
        <nav class="nav" aria-label="Site">
          <a class="hide" href="${REPO}">GitHub</a>
          <a class="pill" href="${BASE}#download">Download</a>
        </nav>
      </header>
      <main>
        <div class="hero">
          <p class="eyebrow">Compare</p>
          <h1>Spaceman <span class="vs">vs</span> ${name}</h1>
          <p class="lede">${comparison.lede}</p>
          <div class="actions">
            <a class="button button--primary" href="${DOWNLOAD_URL}">${DOWNLOAD_GLYPH}Download for macOS</a>
            <a class="button button--secondary" href="${REPO}">Source on GitHub</a>
          </div>
          <p class="small">Free · Apple silicon · macOS 14 or later</p>
        </div>

        <h2>Side by side</h2>
        <table class="compare">
          <colgroup><col class="label" /><col /><col /></colgroup>
          <thead><tr><th scope="col"><span hidden>Feature</span></th><th scope="col" class="ours"><span class="compare__brand"><img src="${BASE}mark.svg" alt="" width="18" height="18" />Spaceman</span></th><th scope="col">${name}</th></tr></thead>
          <tbody>
${rows}
          </tbody>
        </table>
        <p class="note">${name}'s column comes from its own pages, read on ${CHECKED}: ${sources}. Check them for current features.</p>

        <h2>Also in Spaceman</h2>
        <p class="text">${comparison.also}</p>

        <h2>When ${name} may fit better</h2>
        <ul class="points">
${fits}
        </ul>

        <h2 id="install">Install Spaceman</h2>
        <p class="text">Turn ${name} off first, so two managers don't move the same windows, then install from Terminal or <a href="${DOWNLOAD_URL}">download the zip</a>.</p>
        <div class="install"><pre><code>${off}
${install}</code></pre></div>
        <p class="warning"><span><strong>Spaceman isn't on Homebrew.</strong> <code>brew install spaceman</code> installs a different app, Jaysce's Spaceman, which shows your Spaces in the menu bar. Anomaly's Spaceman comes only from anoma.ly/spaceman and its bundle ID is <code>anomaly.spaceman</code>.</span></p>

        <h2 id="faq">Questions</h2>
        <div class="faq">
${faq}
        </div>

        <p class="more"><a href="${BASE}">Spaceman for macOS</a> <span>·</span> ${others}</p>
      </main>
      <footer>
        <span>©2026 <a href="https://anoma.ly">Anomaly</a></span>
        <nav aria-label="Documentation">
          <a href="${REPO}">GitHub</a>
          <a href="${BASE}llms-full.txt">Documentation</a>
          <a href="${BASE}llms.txt">llms.txt</a>
        </nav>
      </footer>
    </div>
  </body>
</html>
`;
}
