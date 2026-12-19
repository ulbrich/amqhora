# Amqhora Brand Guidelines

## 1. Brand Essence
Amqhora is an open source storage library built as a "digital amphora"—pairing the timeless permanence of classical storage vessels with a fast, embedded SQLite engine under the hood. Its visual identity bridges smooth, modern vector precision on the left with crisp, scanned pixel art on the right, divided by a glowing cyan scan line.
**Three adjectives:** Preserving, Transformative, Compact.

## 2. Logo and Wordmark
The Amqhora identity ships in three primary formats for different services:
* **Rectangle Format (`amqhora_logo_rectangle.png`):** Horizontal lockup featuring the split vector-to-pixel digital amphora, `Amqhora` wordmark, `OPEN SOURCE STORAGE LIBRARY` subtitle, and `SQLITE UNDER THE HOOD` tagline. Use for documentation headers, README banners, and website navigation.
* **Square Format:** Lockup featuring the split vector-to-pixel digital amphora on a pure white background (`semantic.color.light.background`). Use for app icons, GitHub avatars, and favicons. Also available with transparent background.
* **Circle Format:** Enclosed service badge for package registries, Discord/Slack avatars, and stickers. Don't use on homepage. Also available with transparent background.

**Clear space:** Maintain a minimum clear space equal to the cap-height of the `A` in `Amqhora` on all sides.
**Minimum size:**
* Rectangle lockup: `160px` wide (digital) / `40mm` (print).
* Square icon / Circle badge: `24px × 24px` (favicon) / `12mm` (print).

**What not to do:**
* Do not add feathers or external database mascots (the three stacked glowing cylinders inside the amphora represent SQLite under the hood).
* Do not place gray guide lines, crop marks, or bounding boxes around the exported artwork.
* Do not stretch, skew, rotate, or recolor the cyan scan line to warm tones.

## 3. Colour
All colors map directly to `amqhora.tokens.json`.

### Light Mode (`semantic.color.light.*`)
| Token | Hex | Role | Contrast vs. `background` |
| --- | --- | --- | --- |
| `semantic.color.light.background` | `#FFFFFF` | Primary page canvas | — |
| `semantic.color.light.surface` | `#F8FAFC` | Cards, table headers | 1.05:1 |
| `semantic.color.light.surface-accent` | `#E6F8FC` | Callouts, inline code | 1.09:1 |
| `semantic.color.light.text` | `#0B2545` | Headings and primary copy | **15.4:1 (AAA)** |
| `semantic.color.light.text-muted` | `#475569` | Secondary copy, captions | **7.6:1 (AAA)** |
| `semantic.color.light.accent` | `#005F8C` | Links, interactive focus | **6.96:1 (AA)** |
| `semantic.color.light.danger` | `#DC2626` | Errors, destructive actions | **4.8:1 (AA)** |
| `semantic.color.light.warning` | `#B45309` | Warnings, cautions | **5.0:1 (AA)** |
| `semantic.color.light.success` | `#15803D` | Success states | **5.0:1 (AA)** |

### Dark Mode (`semantic.color.dark.*`)
| Token | Hex | Role | Contrast vs. `background` |
| --- | --- | --- | --- |
| `semantic.color.dark.background` | `#051224` | Primary dark canvas | — |
| `semantic.color.dark.surface` | `#0B2545` | Cards, panels | 1.22:1 |
| `semantic.color.dark.surface-accent` | `#133B68` | Callouts, inline code | 1.66:1 |
| `semantic.color.dark.text` | `#FFFFFF` | Headings and primary copy | **18.8:1 (AAA)** |
| `semantic.color.dark.text-muted` | `#90E0EF` | Secondary copy | **12.6:1 (AAA)** |
| `semantic.color.dark.accent` | `#00E5FF` | Links, scanline accents | **12.2:1 (AAA)** |
| `semantic.color.dark.danger` | `#F87171` | Errors, destructive actions | **6.8:1 (AA)** |
| `semantic.color.dark.warning` | `#FFB703` | Warnings, cautions | **10.8:1 (AAA)** |
| `semantic.color.dark.success` | `#4ADE80` | Success states | **10.8:1 (AAA)** |

## 4. Typography
* **Headings (`semantic.font.heading`):** `Montserrat` (`base.font.family.montserrat`), weights `700`–`800`.
* **Body (`semantic.font.body`):** `Inter` (`base.font.family.inter`), weights `400`–`600`.
* **Code (`semantic.font.code`):** `Fira Code` (`base.font.family.fira-code`), weight `400`.

| Scale Token | Size | Line Height Token | Usage |
| --- | --- | --- | --- |
| `base.font.size.4xl` | `3.5rem` (56px) | `base.font.lineHeight.tight` (1.15) | Desktop hero headline |
| `base.font.size.3xl` | `2.75rem` (44px) | `base.font.lineHeight.tight` (1.15) | Mobile hero / page H1 |
| `base.font.size.2xl` | `2rem` (32px) | `base.font.lineHeight.snug` (1.35) | Section headings (H2) |
| `base.font.size.xl` | `1.5rem` (24px) | `base.font.lineHeight.snug` (1.35) | Subheadings (H3) |
| `base.font.size.lg` | `1.25rem` (20px) | `base.font.lineHeight.normal` (1.6) | Lead copy, card titles |
| `base.font.size.md` | `1rem` (16px) | `base.font.lineHeight.normal` (1.6) | Body text |
| `base.font.size.sm` | `0.875rem` (14px) | `base.font.lineHeight.normal` (1.6) | Tables, secondary UI |
| `base.font.size.xs` | `0.75rem` (12px) | `base.font.lineHeight.snug` (1.35) | Badges, metadata |

## 5. Spacing, Grid and Layout
* **Spacing Scale:** Built on a 4px grid (`base.space.1` = `0.25rem` up to `base.space.24` = `6rem`).
* **Breakpoints:** Mobile `< 640px` (4 columns), Tablet `640px–1024px` (8 columns), Desktop `> 1024px` (12 columns).
* **Max Width:** `1200px` centered container with `base.space.8` (`2rem`) horizontal gutters.

## 6. Shape and Depth
* **Radii:** `base.radius.none` (`0px`) for pixel-art accents, `base.radius.sm` (`4px`) for inline code/badges, `base.radius.md` (`8px`) for buttons and cards, `base.radius.lg` (`16px`) for hero panels, `base.radius.full` (`9999px`) for circular service badges.
* **Shadows:** `base.shadow.sm` for subtle controls, `base.shadow.md` for cards, and `base.shadow.glow-cyan` strictly for focus rings and scanline highlights.

## 7. Components
* **Buttons:** Primary uses `semantic.color.light.text` background with `semantic.color.light.text-on-accent` text (inverted to `cyan-400` in dark mode). Hover darkens/brightens slightly within `base.duration.fast`. Focus applies `base.shadow.glow-cyan`. Disabled lowers opacity to `0.45` with `cursor: not-allowed`.
* **Links:** Styled in `semantic.color.light.accent` (`semantic.color.dark.accent` in dark mode) with an underline on hover.
* **Navigation:** Sticky header on `background` with a `1px` bottom `border`.
* **Hero:** Two-column layout with copy and CTA on the left, and the split vector-to-pixel amphora on the right.
* **Cards:** `surface` fill, `1px solid border`, `base.radius.md`, `base.space.6` padding.
* **Code Blocks:** `navy-900` background, `cyan-200` / `white` syntax contrast, `semantic.font.code`.
* **Tables:** Crisp `1px` row dividers using `border`, `surface` header background.
* **Callouts:** `surface-accent` background with a `4px` left border in `accent`.
* **Footer:** Muted links on `surface` with top `border`.

## 8. Imagery, Illustration and Icons
* Combine clean vector linework with crisp pixel art (`shape-rendering: crispEdges`).
* Use deep navy outlines (`#0B2545`), electric cyan highlights (`#00B4D8` / `#00E5FF`), and minimal warm amber node dots (`#FFB703`).
* Keep illustrations on crisp white (`#FFFFFF`) or midnight navy (`#051224`)—no paper grain or organic textures.

## 9. Motion
* **Durations:** `base.duration.instant` (`100ms`), `base.duration.fast` (`180ms`), `base.duration.normal` (`300ms`), `base.duration.scan` (`2400ms`).
* **Easing:** `base.easing.standard` (`cubic-bezier(0.2, 0, 0, 1)`) for UI transitions; `base.easing.linear` for the scanline sweep.
* **What moves:** Button hovers, focus rings, drawer transitions, and an optional subtle vertical scanline shimmer.
* **What never moves:** Body text, code blocks, and primary navigation items never animate on scroll. Respect `prefers-reduced-motion: reduce`.

## 10. Voice and Tone
Clear, technical, confident, and grounded.
| Do | Don't |
| --- | --- |
| "Store structured data locally with SQLite under the hood." | "Revolutionize your synergy with next-gen AI cloud magic!" |
| "Zero-config embedded storage in a single file." | "Probably works for most databases." |

**Sample headlines:**
* *Your data, preserved in a digital amphora.*
* *Fast local storage. SQLite under the hood.*
* *Vector precision meets single-file durability.*

## 11. Accessibility Rules
* All body and UI text must meet **WCAG 2.1 AA** (4.5:1 minimum; primary pairings exceed AAA 7:1).
* Never rely on color alone to communicate status—pair `danger`, `warning`, and `success` with clear labels or icons.
* Preserve visible focus outlines using `base.shadow.glow-cyan`.
* Honor `prefers-color-scheme` and `prefers-reduced-motion`.

## 12. Example: Homepage Hero & Feature Section
```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Amqhora — Open Source Storage Library</title>
  <style>
    :root {
      --bg: #FFFFFF;
      --surface: #F8FAFC;
      --text: #0B2545;
      --text-muted: #475569;
      --accent: #005F8C;
      --accent-bright: #00B4D8;
      --border: #E2E8F0;
      --on-accent: #FFFFFF;
      --font-heading: 'Montserrat', 'Inter', sans-serif;
      --font-body: 'Inter', sans-serif;
      --radius-md: 8px;
      --space-4: 1rem;
      --space-6: 1.5rem;
      --space-8: 2rem;
      --space-16: 4rem;
      --shadow-glow: 0 0 16px 0 rgba(0, 229, 255, 0.45);
      --duration-fast: 180ms;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #051224;
        --surface: #0B2545;
        --text: #FFFFFF;
        --text-muted: #90E0EF;
        --accent: #00E5FF;
        --border: #1D4E89;
        --on-accent: #051224;
      }
    }
    body {
      margin: 0;
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-body);
      line-height: 1.6;
    }
    .container {
      max-width: 1200px;
      margin: 0 auto;
      padding: var(--space-16) var(--space-8);
    }
    .hero {
      display: grid;
      grid-template-columns: 1.2fr 0.8fr;
      gap: var(--space-8);
      align-items: center;
    }
    h1, h2 {
      font-family: var(--font-heading);
      margin-top: 0;
    }
    h1 { font-size: 3.5rem; line-height: 1.15; font-weight: 800; }
    .lead { color: var(--text-muted); font-size: 1.25rem; }
    .btn {
      display: inline-block;
      margin-top: var(--space-4);
      padding: 0.75rem 1.5rem;
      background: var(--accent);
      color: var(--on-accent);
      border-radius: var(--radius-md);
      text-decoration: none;
      font-weight: 700;
      transition: opacity var(--duration-fast) ease, box-shadow var(--duration-fast) ease;
    }
    .btn:focus-visible { outline: none; box-shadow: var(--shadow-glow); }
    .features {
      display: grid;
      grid-template-columns: repeat(3, 1fr);
      gap: var(--space-6);
      margin-top: var(--space-16);
    }
    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--radius-md);
      padding: var(--space-6);
    }
  </style>
</head>
<body>
  <main class="container">
    <section class="hero">
      <div>
        <h1>Amqhora</h1>
        <p class="lead">An open source storage library built as a digital amphora—with SQLite under the hood.</p>
        <a class="btn" href="#features">Get Started</a>
      </div>
      <div>
        <img src="amqhora_logo_rectangle_lowres.jpg" alt="Amqhora logo" style="max-width:100%;height:auto;" />
      </div>
    </section>
    <section id="features" class="features">
      <article class="card">
        <h2>Single-File Durability</h2>
        <p>Backed by SQLite for zero-config, portable, ACID-compliant local storage.</p>
      </article>
      <article class="card">
        <h2>Lightweight API</h2>
        <p>Simple primitives designed for fast reads, writes, and predictable behavior.</p>
      </article>
      <article class="card">
        <h2>Open Source</h2>
        <p>Inspect, extend, and embed Amqhora freely across your services.</p>
      </article>
    </section>
  </main>
</body>
</html>
```
