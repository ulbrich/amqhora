# Security

Amqhora seals content and names, signs versions and opens files that come
from other people. A flaw in any of these is a security problem. Please
report it privately, not in a public issue.

## Reporting a vulnerability

Write to Jan Ulbrich at <jan@ulbrich.net> with:

- what is affected: the format itself, an implementation (Dart, Elixir, Go,
  Kotlin, Rust or TypeScript), the `amqhora` command line or the `amqhorad`
  server, and the commit you tested;
- what an attacker can do, and what they need for it;
- the steps or a container file that show it.

You will get an answer once the report is read. Please give time for a fix
before you publish. The fix, the release and a public note come together,
with credit to you unless you prefer otherwise.

## Supported versions

Amqhora has not been released yet. Fixes go to the `main` branch only.

## What counts

- **Sealing:** content, names, comments or authors that can be read, or
  changed without notice, without the key; nonces that repeat; a data key
  that can be recovered from a container without a password or key that
  wraps it.
- **Signatures:** a signature reported as valid for content, metadata or a
  key it does not cover.
- **Untrusted files:** a container, ZIP file, SQLite Archive or folder that
  makes a reader run code, write outside the target folder, use unbounded
  memory or time, or accept a file that the rules for untrusted files
  (R8–R10, R12) or the limits (R13) of
  [SPECIFICATION.md](SPECIFICATION.md#54-untrusted-files) refuse.
- **The command line:** writing to a place the user did not name, or
  following links it should not.
- **The specification:** a rule whose correct implementation is insecure.

## What does not count

These are known limits, described in [SPECIFICATION.md](SPECIFICATION.md),
sections [9](SPECIFICATION.md#9-security-considerations) and
[10](SPECIFICATION.md#10-privacy-considerations):

- Field encryption hides values, not structure: the tree's shape, sizes,
  times, media types and unsealed names stay readable (section 2.11).
- The protection flags (`is_deletable`, `is_writable`) are advisory: anyone
  with a SQLite tool can change them (section 2.6).
- Whose public key a signature carries is settled outside the file
  (section 2.10).
- Old versions, deleted nodes and free pages travel with a shared file
  until a clean copy is exported (R11).
- Someone who can read the memory of a running process, its core dumps or
  its swap may find keys there. Rust wipes its copies of keys. TypeScript
  overwrites its own copies when a container is locked or closed, but not
  those inside Node's cryptography. Go, Kotlin, Dart and Elixir cannot
  promise to wipe keys, because their runtimes may copy memory.
