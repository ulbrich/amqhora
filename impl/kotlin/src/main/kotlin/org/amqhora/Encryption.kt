package org.amqhora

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
     * Wrapping the key takes long with a password (Argon2id), so it runs without the lock, between two passes:
     * [newWrapping] checks in a read transaction and draws the new data key (for the first password or key) and the
     * salt, derives the key-encryption key without the lock, then checks again and stores the wrapping in one write
     * transaction. The random source sees the data key, its ID, the salt and the wrapping's nonce, in this order.
     */
    private fun addSecret(secret: Secret?, label: String): Id = newWrapping(
        secret,
        check = { t, wid -> t.checkAddKey(wid, secret, label).let { (checked, key) -> checked to (key == null) } },
        // the data key to wrap: the container's, else the new one; the first may have come from another call meanwhile
        checkDrawn = { t, wid, _ -> t.checkAddKey(wid, secret, label).second },
        apply = { t, key, wrap, fresh, now ->
            val k = key ?: fresh ?: throw InternalException("no data key to wrap")
            t.insertWrapping(wrap(k), label, now)
            if (key == null) fresh else null
        },
    )

    /** Runs just before a new wrapping's Argon2id, without the lock; for tests. */
    @Volatile
    @JvmSynthetic
    internal var beforeDerive: (() -> Unit)? = null

    /**
     * The two passes of a new wrapping ([addSecret], [rekey]). Under the lock: a new ID and the time, [check] in a read
     * transaction (the checked secret, and whether a new data key is needed), then the new data key and the salt, then
     * [checkDrawn] in a read transaction, the checks that need the new data key. Without the lock: Argon2id. Under the
     * lock again, in a write transaction: [checkDrawn] again, which gives the plan, and [apply], which wraps a data key
     * with the function it gets (drawing the nonce), writes, and returns the new data key if it is to become the
     * container's, which happens once the transaction commits. A new key that is not installed is wiped, and so are
     * [secret] and the key-encryption key in any case; [discard] runs on every plan [checkDrawn] gave once it is used
     * or not needed, also on failure.
     *
     * The key-encryption key depends only on the secret and the salt drawn in the first pass, neither of which another
     * connection can change, and the data key to wrap is read again in the write transaction: so it derives once and
     * never again, and never holds the lock for a derivation. An interrupted thread stops before and after Argon2id
     * with [InterruptedOperationException], having changed nothing.
     */
    private fun <P> newWrapping(
        secret: Secret?,
        check: (Session, Id) -> Pair<Secret, Boolean>,
        checkDrawn: (Session, Id, DataKey?) -> P,
        apply: (Session, P, (DataKey) -> WrappedKey, DataKey?, Long) -> DataKey?,
        discard: (P) -> Unit = {},
    ): Id {
        var fresh: DataKey? = null
        var installed = false
        var kek: ByteArray? = null
        try {
            var wid = Id.ROOT
            var now = 0L
            val plan =
                container.locked { s ->
                    wid = s.ids.nextId()
                    now = s.now()
                    val (checked, needsKey) = s.read { check(it, wid) }
                    if (needsKey) fresh = s.newDataKey()
                    KekPlan.draw(s, checked).also { s.read { t -> discard(checkDrawn(t, wid, fresh)) } }
                }
            beforeDerive?.invoke()
            checkInterrupted()
            val derived = plan.derive().also { kek = it }
            checkInterrupted()
            container.locked { s ->
                val install =
                    s.write { t ->
                        val p = checkDrawn(t, wid, fresh)
                        try {
                            apply(t, p, { key -> t.wrapWith(wid, key, plan, derived) }, fresh, now)
                        } finally {
                            discard(p)
                        }
                    }
                if (install != null) {
                    s.key?.wipe()
                    s.key = install
                    installed = true
                }
            }
            return wid
        } finally {
            kek?.fill(0)
            if (!installed) fresh?.wipe()
            secret?.wipe()
        }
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

    /** Runs between the two passes of an unlock, without the lock; for tests that change the container meanwhile. */
    @Volatile
    @JvmSynthetic
    internal var afterDerive: (() -> Unit)? = null

    /**
     * Reads the wrappings in a read transaction and runs Argon2id without the lock (stopping with
     * [InterruptedOperationException] between wrappings if the thread is interrupted). Then, under the lock, it installs
     * the key found if the wrapping that opened is still stored as it was; another password added or removed meanwhile
     * does not matter. Else it tries once more without the lock, and the third time derives holding the lock, in one
     * read transaction where nothing can change: it can hold the lock for one derivation when keys change concurrently.
     */
    private fun unlockWith(secret: Secret) {
        try {
            repeat(LOCK_FREE_TRIES) {
                val all = container.locked { s -> s.read { it.wrappings() } }
                val (found, from) = findKey(all, secret)
                val installed =
                    try {
                        afterDerive?.invoke()
                        container.locked { s ->
                            val same = s.read { it.wrappingUnchanged(from) }
                            if (same) {
                                s.key?.wipe()
                                s.key = found
                            }
                            same
                        }
                    } catch (e: Throwable) {
                        found.wipe()
                        throw e
                    }
                if (installed) return
                found.wipe()
            }
            container.locked { s ->
                val found = s.read { t -> findKey(t.wrappings(), secret).first }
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

    /**
     * Whether this connection holds the data key. A key that another connection replaced meanwhile ([rekeyWithPassword])
     * is forgotten here, so that this gives `false`. If that check cannot read the file (another connection holds it
     * locked), it answers from the key this connection holds, as Go and Rust do.
     */
    public val isUnlocked: Boolean
        get() =
            container.locked { s ->
                if (s.key != null) {
                    try {
                        s.read { }
                    } catch (_: java.sql.SQLException) {
                        // the key stays as it is
                    }
                }
                s.key != null
            }

    /**
     * Removes one password or key; it needs the container unlocked (`LOCKED`). The last one stays (`LAST_KEY`):
     * removing it would make everything sealed unreadable. Whoever had the data key keeps access to existing copies.
     */
    public fun removeKey(id: Id): Unit = container.change { s, _ ->
        s.checkRemoveKey(id)
        s.applyRemoveKey(id)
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
    public fun seal(id: Id): Unit = container.change { s, _ -> s.applySeal(s.checkSeal(id)) }

    /**
     * Replaces the data key with a new one, wrapped only with [password], and returns the ID of the new wrapping:
     * every other password and key is removed, since it wraps the old data key. Everything sealed is sealed again,
     * also the values of [sealValue] in the tables of any app, so whoever had the old data key cannot read what is
     * sealed from now on. The checks are those of [addPassword]; then it needs the container unlocked (`NOT_ENCRYPTED`, `LOCKED`), and a signed sealed version cannot be sealed
     * again (`SIGNED`). Damaged sealed content is `CORRUPT`.
     */
    @JvmOverloads
    public fun rekeyWithPassword(password: String, label: String = ""): Id = rekey(Secret.password(password), label)

    /** [rekeyWithPassword] with a 256-bit key from the app. */
    @JvmOverloads
    public fun rekeyWithKey(key: ByteArray, label: String = ""): Id = rekey(Secret.raw(key), label)

    /**
     * Seals [plain] for one place in the app's own table and returns what to store there. Neither the password nor the
     * data key leaves the library. The value opens only for the same [table], [column] and [row] (the row's primary
     * key, in the key's order: [Long], [Int], [String] or [ByteArray]), so nobody can move it to another row unnoticed;
     * after changing a key or renaming a table or column, seal the value again.
     *
     * The table must exist, be `STRICT` and have a primary key of `INTEGER`, `TEXT` or `BLOB` columns; the column must
     * be `BLOB` or `ANY` and outside the key ([InvalidArgumentException]). Then a rekey, by any program, finds the value
     * and seals it again. Store it as it is: a rekey does not find one inside other data, such as JSON.
     *
     * Seal and store inside one write transaction of the app's connection (`BEGIN IMMEDIATE`). Otherwise a rekey may
     * come between the two, and nothing opens the value any more.
     *
     * `INVALID_TABLE` for a name that is no extension table's, then `NOT_ENCRYPTED` or `LOCKED`.
     */
    public fun sealValue(table: String, column: String, row: List<Any>, plain: ByteArray): ByteArray {
        checkValueTable(table)
        return container.view { s ->
            val key = s.requireKey()
            val parts = keyParts(row)
            s.checkValuePlace(table, column, parts)
            s.sealFor(key, valueContext(table, column, parts), plain)
        }
    }

    /**
     * Opens a value that [sealValue] sealed for this place: `INVALID_TABLE`, `NOT_ENCRYPTED`, `LOCKED`, and `CORRUPT` if
     * it is damaged, from another place or sealed with another data key.
     */
    public fun openValue(table: String, column: String, row: List<Any>, sealed: ByteArray): ByteArray {
        checkValueTable(table)
        return container.view { s ->
            val key = s.requireKey()
            openWith(key.seal, key.id, valueContext(table, column, keyParts(row)), sealed)
                ?: throw fail(Code.CORRUPT, "a sealed value does not open")
        }
    }

    /**
     * As [addSecret], in two passes: the random source gives the data key, its ID, the salt and the wrapping's nonce,
     * then the nonces of re-sealing.
     */
    private fun rekey(secret: Secret?, label: String): Id = newWrapping(
        secret,
        check = { t, wid -> t.checkRekey(wid, secret, label).first to true },
        // damaged sealed values come out before Argon2id runs, and again before anything is written
        checkDrawn = { t, wid, fresh ->
            val old = t.checkRekey(wid, secret, label).second
            t.checkReseal(old, fresh ?: throw InternalException("no new data key")) // CORRUPT, UNSUPPORTED_VERSION
        },
        apply = { t, reseal, wrap, fresh, now ->
            val new = fresh ?: throw InternalException("no new data key")
            val wrapped = wrap(new)
            t.applyReseal(reseal, t.requireKey(), new) // the old key is held until the commit
            t.execute("DELETE FROM encryption_keys")
            t.insertWrapping(wrapped, label, now)
            new
        },
        // the opened names, texts and images, sealed again or not needed
        discard = { it.wipe() },
    )
}

/** The checks of `add_password` and `add_key`, in the order of SPECIFICATION 3.3; the data key to wrap, if any. */
private fun Session.checkAddKey(wid: Id, secret: Secret?, label: String): Pair<Secret, DataKey?> {
    checkNewId(wid) // ID_TAKEN, HARD_DELETED
    val checked = checkSecret(secret, label) // INVALID_KEY, INVALID_TEXT
    return checked to dataKeyToWrap() // LOCKED
}

/** The checks of `rekey`, in the order of SPECIFICATION 3.3; the data key it replaces. */
private fun Session.checkRekey(wid: Id, secret: Secret?, label: String): Pair<Secret, DataKey> {
    checkNewId(wid) // ID_TAKEN, HARD_DELETED
    val checked = checkSecret(secret, label) // INVALID_KEY, INVALID_TEXT
    val old = requireKey() // NOT_ENCRYPTED, LOCKED
    checkNoSignedSealed() // SIGNED
    return checked to old
}

/** The checks of `remove_key`, in the order of SPECIFICATION 3.3. */
private fun Session.checkRemoveKey(id: Id) {
    val count = long("SELECT count(*) FROM encryption_keys")
    ensure(flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id), Code.NOT_FOUND) { "no key $id" }
    key() // LOCKED
    ensure(count != 1L, Code.LAST_KEY) { "the last password or key cannot be removed" }
}

private fun Session.applyRemoveKey(id: Id) {
    execute("DELETE FROM encryption_keys WHERE id = ?", id)
}

/**
 * How often [Encryption.unlock] derives without the container's lock when the wrapping it opened changes meanwhile;
 * the next time derives holding it.
 */
private const val LOCK_FREE_TRIES = 2

/** Whether the wrapping [w] is still stored as it was read: its ID, data key ID and wrapped key. */
private fun Session.wrappingUnchanged(w: Wrapping): Boolean = flag(
    "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ? AND key_id = ? AND wrapped_key = ?)",
    w.id,
    w.keyId,
    w.wrapped,
)
