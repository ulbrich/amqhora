package io.github.ulbrich.amqhora

/**
 * The field encryption of a container (README 2.11), reached through [Container.encryption]: the passwords and keys
 * that unlock it, locking and unlocking, sealing and rekeying. It holds no state of its own; the data key belongs to
 * the container's connection.
 */
public class Encryption internal constructor(private val container: Container) {
    /**
     * Adds a password that unlocks the container and returns the ID of its wrapping. The first password or key
     * creates the data key and unlocks the container; every later one needs it unlocked (`LOCKED`). A password has 1
     * to 1,024 bytes (`INVALID_KEY`); [label], at most 1 KiB (`INVALID_TEXT`), says what it is; empty means none.
     */
    @JvmOverloads
    public fun addPassword(password: String, label: String = ""): Id = addSecret(Secret.password(password), label)

    /** [addPassword] for a 256-bit key from the app, e.g. one kept in the system's keychain; else `INVALID_KEY`. */
    @JvmOverloads
    public fun addKey(key: ByteArray, label: String = ""): Id = addSecret(Secret.raw(key), label)

    /**
     * Wrapping the key takes long with a password (Argon2id), so it runs before the write transaction when it can:
     * the checks run first in a read transaction, in the order of the write transaction, and only if they pass are
     * the new data key (for the first password or key) drawn and the key wrapped, so that the random source sees the
     * same draws in the same order as when everything ran in the write transaction. That transaction checks again
     * and reports the first failure; the wrapping does not depend on the file.
     */
    private fun addSecret(secret: Secret?, label: String): Id = withNewDataKey(secret) { s, wid ->
        fun checks(t: Session): Pair<Secret, DataKey?> {
            t.checkNewId(wid)
            val checked = checkSecret(secret, label)
            return checked to t.dataKeyToWrap()
        }
        object : KeyChange {
            var fresh: DataKey? = null
            var early: WrappedKey? = null

            override val newKey: DataKey? get() = fresh

            override fun prepare() {
                val (checked, key) = s.read { checks(it) }
                val k = key ?: s.newDataKey().also { fresh = it }
                early = s.wrapKey(wid, k, checked)
            }

            override fun apply(t: Session, now: Long) {
                val (checked, key) = checks(t)
                val k = key ?: fresh ?: t.newDataKey().also { fresh = it }
                t.insertWrapping(early ?: t.wrapKey(wid, k, checked), label, now)
            }
        }
    }

    /** What [withNewDataKey] runs: [prepare] before the write transaction, [apply] in it. */
    private interface KeyChange {
        /** The new data key, once there is one; it becomes the container's when the transaction commits. */
        val newKey: DataKey?

        /** The checks in a read transaction, then the random draws and the wrapping; a failure here is ignored. */
        fun prepare()

        /** The checks again, then the change. */
        fun apply(t: Session, now: Long)
    }

    /**
     * Takes a new ID and the time, runs [change]'s preparation (whose failure the write transaction reports again),
     * then its change in a write transaction, holding the lock across both and the key change, and returns the ID.
     * Once the transaction commits, a new data key becomes the container's, so no other call sees it before the
     * commit or the old one after it. A new key that is not committed is wiped, and so is [secret] in any case.
     */
    private fun withNewDataKey(secret: Secret?, change: (Session, Id) -> KeyChange): Id = try {
        container.locked { s ->
            val wid = s.ids.nextId()
            val now = s.now()
            val c = change(s, wid)
            var committed = false
            try {
                try {
                    c.prepare()
                } catch (_: AmqhoraException) {
                    // the write transaction checks again and reports it
                }
                s.write { t -> c.apply(t, now) }
                c.newKey?.let {
                    s.key?.wipe()
                    s.key = it
                }
                committed = true
                wid
            } finally {
                if (!committed) c.newKey?.wipe()
            }
        }
    } finally {
        secret?.wipe()
    }

    /**
     * Unlocks the container with a password: `NOT_ENCRYPTED` if it has none, `WRONG_KEY` if the password unlocks
     * nothing, `CORRUPT` if a password's stored parameters are damaged or out of bounds (rule R10).
     */
    public fun unlock(password: String) {
        unlockWith(Secret.Password(utf8OrNull(password) ?: ByteArray(0)))
    }

    /** Unlocks the container with a key added by [addKey]. A key that is not 32 bytes unlocks nothing (`WRONG_KEY`). */
    public fun unlockWithKey(key: ByteArray) {
        val secret = Secret.raw(key)
        if (secret == null) {
            container.view { s ->
                if (!s.encrypted()) throw fail(Code.NOT_ENCRYPTED, "the container has no key")
                throw fail(Code.WRONG_KEY, "the password or key unlocks nothing")
            }
        }
        unlockWith(secret)
    }

    private fun unlockWith(secret: Secret) {
        try {
            container.locked { s ->
                // Argon2id runs after the read transaction, which holds a lock that keeps writers from committing
                val found = findKey(s.read { it.wrappings() }, secret)
                s.key?.wipe()
                s.key = found
            }
        } finally {
            secret.wipe()
        }
    }

    /**
     * Forgets the data key, which is wiped. Sealed names, comments and authors read as `null` until the next unlock;
     * reading sealed content fails with `LOCKED`.
     */
    public fun lock() {
        container.locked { s ->
            s.key?.wipe()
            s.key = null
        }
    }

    /** Whether this connection holds the data key. */
    public val isUnlocked: Boolean get() = container.locked { it.key != null }

    /**
     * Removes one password or key; it needs the container unlocked (`LOCKED`). The last one stays (`LAST_KEY`):
     * removing it would make everything sealed unreadable. Whoever had the data key keeps access to existing copies.
     */
    public fun removeKey(id: Id): Unit = container.change { s, _ ->
        val count = s.long("SELECT count(*) FROM encryption_keys")
        if (!s.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id)) {
            throw fail(Code.NOT_FOUND, "no key $id")
        }
        s.key()
        if (count == 1L) throw fail(Code.LAST_KEY, "the last password or key cannot be removed")
        s.execute("DELETE FROM encryption_keys WHERE id = ?", id)
    }

    /** The passwords and keys that unlock the container, by ID. */
    public fun keys(): List<KeyInfo> = container.view { it.keyInfos() }

    /**
     * Seals what is plain in a node and everything below it, also in the trash: names (never the root's), the content,
     * comment and author of every version, and previews. Sealing the root seals the whole container. It needs the
     * container unlocked (`NOT_ENCRYPTED`, `LOCKED`); a signed version cannot be sealed (`SIGNED`). Content is checked
     * against its hash first (`CORRUPT`). Plain content no version needs any more is deleted at once; `secure_delete`
     * overwrites it. Every node with something sealed counts a change; no time changes.
     */
    public fun seal(id: Id): Unit = container.change { s, _ -> s.sealSubtree(id) }

    /**
     * Replaces the data key with a new one, wrapped only with [password], and returns the ID of the new wrapping:
     * every other password and key is removed, since it wraps the old data key. Everything sealed is sealed again, so
     * whoever had the old data key cannot read what is sealed from now on. The checks are those of [addPassword];
     * then it needs the container unlocked (`NOT_ENCRYPTED`, `LOCKED`), and a signed sealed version cannot be sealed
     * again (`SIGNED`). Damaged sealed content is `CORRUPT`.
     */
    @JvmOverloads
    public fun rekeyWithPassword(password: String, label: String = ""): Id = rekey(Secret.password(password), label)

    /** [rekeyWithPassword] with a 256-bit key from the app. */
    @JvmOverloads
    public fun rekeyWithKey(key: ByteArray, label: String = ""): Id = rekey(Secret.raw(key), label)

    /**
     * As [addSecret]: the new data key is drawn and wrapped before the write transaction if the checks pass, so the
     * random source gives the data key, its ID, the salt and the wrapping's nonce, then the nonces of re-sealing.
     */
    private fun rekey(secret: Secret?, label: String): Id = withNewDataKey(secret) { s, wid ->
        fun checks(t: Session): Pair<Secret, DataKey> {
            t.checkNewId(wid)
            val checked = checkSecret(secret, label)
            val old = t.requireKey()
            t.checkNoSignedSealed()
            return checked to old
        }
        object : KeyChange {
            var fresh: DataKey? = null
            var early: WrappedKey? = null

            override val newKey: DataKey? get() = fresh

            override fun prepare() {
                val (checked, _) = s.read { checks(it) }
                val k = s.newDataKey().also { fresh = it }
                early = s.wrapKey(wid, k, checked)
            }

            override fun apply(t: Session, now: Long) {
                val (checked, old) = checks(t)
                val new = fresh ?: t.newDataKey().also { fresh = it }
                val w = early ?: t.wrapKey(wid, new, checked)
                t.rekeyBody(old, new, w, label, now)
            }
        }
    }
}
