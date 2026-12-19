// Walks up chains of parent links (versions above versions) for many starting
// points at once, in near-linear time in all. Untrusted files may hold
// cycles; every walk here ends where a walk with a fuel bound would end, so
// results do not depend on the shortcut. Keys are IDs in hex.

interface SkipSeen {
  /** Where the walk leaves the skipped nodes (null: at the top of the chain). */
  exit: string | null;
  inCycle: boolean;
  cycle: number;
  index: number;
  dist: number;
}

/**
 * Finds where a walk ends that goes up while the node is one to skip, for at
 * most `fuel` steps:
 *
 *     while (p !== null && skip(p) && fuel > 0) { p = parent(p); fuel--; }
 *
 * for every start, each node visited once over all starts. `fuel` must be at
 * least the number of nodes `skip` holds for, so only a cycle of skipped
 * nodes runs out of it.
 */
export class SkipWalk {
  readonly #parent: (id: string) => string | null;
  readonly #skip: (id: string) => boolean;
  readonly #fuel: number;
  readonly #seen = new Map<string, SkipSeen>();
  readonly #cycles: string[][] = [];

  constructor(parent: (id: string) => string | null, skip: (id: string) => boolean, fuel: number) {
    this.#parent = parent;
    this.#skip = skip;
    this.#fuel = fuel;
  }

  end(start: string | null): string | null {
    if (start === null || !this.#skip(start) || this.#fuel <= 0) return start;
    if (!this.#seen.has(start)) this.#explore(start);
    const seen = this.#seen.get(start)!;
    if (!seen.inCycle) return seen.exit;
    // fuel steps from start: dist of them reach the cycle
    const c = this.#cycles[seen.cycle]!;
    return c[(seen.index + this.#fuel - Math.min(seen.dist, this.#fuel)) % c.length]!;
  }

  #explore(s: string): void {
    const path: string[] = [];
    const onPath = new Map<string, number>();
    let x: string | null = s;
    let known: string | null = null; // the walk reached a node an earlier walk saw
    let loop = -1; // the walk came back to this index of its own path
    while (x !== null && this.#skip(x)) {
      if (this.#seen.has(x)) {
        known = x;
        break;
      }
      const i = onPath.get(x);
      if (i !== undefined) {
        loop = i;
        break;
      }
      onPath.set(x, path.length);
      path.push(x);
      x = this.#parent(x);
    }
    const n = path.length;
    if (known !== null) {
      const k = this.#seen.get(known)!;
      path.forEach((id, i) => this.#seen.set(id, k.inCycle ? { ...k, dist: k.dist + (n - i) } : { ...k }));
    } else if (loop >= 0) {
      const cycle = this.#cycles.length;
      this.#cycles.push(path.slice(loop));
      path.forEach((id, i) =>
        this.#seen.set(
          id,
          i >= loop
            ? { exit: null, inCycle: true, cycle, index: i - loop, dist: 0 }
            : { exit: null, inCycle: true, cycle, index: 0, dist: loop - i },
        ),
      );
    } else {
      // it left the skipped nodes at x
      for (const id of path) this.#seen.set(id, { exit: x, inCycle: false, cycle: 0, index: 0, dist: 0 });
    }
  }
}

/**
 * Marks up to `steps` nodes above a start for many starts: a walk stops where
 * an earlier one passed with at least as many steps left, so each node is
 * passed only when that count grows.
 */
export class Budgets {
  readonly #left = new Map<string, number>();

  /** Calls keep with the first `steps` nodes of the walk first, up(first), … (fewer if it ends). */
  walk(first: string | null, steps: number, up: (id: string) => string | null, keep: (id: string) => void): void {
    for (let x = first; x !== null && steps > 0; x = up(x)) {
      if ((this.#left.get(x) ?? 0) >= steps) return;
      this.#left.set(x, steps);
      keep(x);
      steps--;
    }
  }
}
