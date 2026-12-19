// The reporter of `npm test`: the counts of the conformance files, every
// failure (the first ones in full, the rest by name) and the totals. Node's
// dot reporter would hide the counts, its spec reporter drown them.

import type { TestEvent } from "node:test/reporters";

const fullFailures = 20;
const maxMessage = 4000;

export default async function* reporter(source: AsyncIterable<TestEvent>): AsyncGenerator<string> {
  let failures = 0;
  for await (const event of source) {
    switch (event.type) {
      case "test:fail": {
        const { name, details, file } = event.data;
        // a suite fails with its subtests, which are reported themselves
        if ((details as { type?: string }).type === "suite") break;
        failures++;
        if (failures > fullFailures) {
          yield `✖ ${name}\n`;
          break;
        }
        const error = details.error as Error & { cause?: unknown };
        const cause = error.cause instanceof Error ? error.cause : error;
        let message = cause.stack ?? String(cause);
        if (message.length > maxMessage) message = `${message.slice(0, maxMessage)}\n… (${message.length} characters)`;
        yield `✖ ${name}${file === undefined ? "" : ` (${file})`}\n${message.replace(/^/gm, "    ")}\n`;
        break;
      }
      case "test:diagnostic":
        yield `${event.data.message}\n`;
        break;
      case "test:stdout":
      case "test:stderr":
        yield event.data.message;
        break;
    }
  }
}
