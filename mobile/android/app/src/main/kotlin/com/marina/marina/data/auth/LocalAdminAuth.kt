package com.marina.marina.data.auth

/**
 * Local (offline) administrator credential rule for the login screen.
 *
 * The app is local-first: Room is the source of truth and the Cloudflare
 * Worker is a sync backend. Authenticating the built-in administrator
 * must therefore never depend on network availability — the check below
 * runs before any remote call so the fixed local administrator account
 * always unlocks the app, even in airplane mode or when the Worker is
 * unreachable.
 *
 * Any other username/password combination still goes through the remote
 * `/api/auth/login` flow unchanged.
 */
object LocalAdminAuth {

    const val ADMIN_USERNAME = "admin"

    /**
     * PBKDF2-HMAC-SHA256 hash of the built-in administrator password —
     * the exact stored value of the Dart fixed `admin` account
     * (`auth_local_store.dart`), so both apps accept the same local
     * credential and neither ships it in plain text. Verified through
     * [PasswordHasher], whose stored format is identical across apps.
     */
    const val ADMIN_PASSWORD_HASH =
        "pbkdf2_sha256\$100000\$b1M/nOTsNvDaYSDcqvXqbg==\$ToNC4MMLGeMcuEbJZKgB/xib/U1eOOmJm/nrxLw1MJo="

    /**
     * Token persisted after a successful local admin login so that
     * [com.marina.marina.data.auth.AuthRepositoryImpl.restoreSession]
     * can rebuild the session across process restarts. It is deliberately
     * namespaced (`local:`) to be distinguishable from Worker JWTs.
     */
    const val LOCAL_ADMIN_TOKEN = "local:admin-session"

    /**
     * True when the supplied credentials are exactly the built-in
     * administrator pair. The username is trimmed defensively (the login
     * use-case already trims it); the password must match exactly.
     */
    fun matches(username: String, password: String): Boolean =
        matches(username, password, ADMIN_PASSWORD_HASH)

    /** Seam for tests: same rule against a supplied stored hash. */
    internal fun matches(
        username: String,
        password: String,
        storedPasswordHash: String
    ): Boolean =
        username.trim() == ADMIN_USERNAME &&
            PasswordHasher.verify(password, storedPasswordHash)

    /** True for tokens minted by [LOCAL_ADMIN_TOKEN] (vs. Worker JWTs). */
    fun isLocalAdminToken(token: String?): Boolean =
        token == LOCAL_ADMIN_TOKEN
}
