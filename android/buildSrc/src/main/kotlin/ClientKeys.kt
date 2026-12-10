import java.util.Base64

/**
 * Values that go into the APK (BuildConfig, the manifest) can be read by anyone who has it, so
 * only client-safe ones may. A server credential put in local.properties by mistake stops the
 * build instead of shipping.
 */
object ClientKeys {
    private val serviceRole = Regex(""""role"\s*:\s*"service_role"""")

    /** A bare host gets `https://`; any other scheme (plain http above all) stops the build. */
    private fun supabaseUrl(value: String): String {
        if (value.isEmpty()) return value
        if (!value.contains("://")) return "https://$value"
        require(value.startsWith("https://")) { "SUPABASE_URL must be https://" }
        return value
    }

    /** [value] when it is safe to ship as [name]; throws [IllegalArgumentException] otherwise. */
    fun check(name: String, value: String): String {
        require(!value.startsWith("sb_secret_")) { "$name is a Supabase secret key; the app takes the publishable (anon) key" }
        require(!value.startsWith("sk.")) { "$name is a Mapbox secret token; the app takes a public (pk.) token" }
        // A legacy Supabase key is a JWT: refuse the service_role one.
        val payload = value.split('.').takeIf { it.size == 3 }?.get(1)
        val claims = payload?.let { runCatching { String(Base64.getUrlDecoder().decode(it.trimEnd('='))) }.getOrNull() }
        require(claims == null || !serviceRole.containsMatchIn(claims)) { "$name is a Supabase service_role key; the app takes the anon key" }
        if (name == "SUPABASE_URL") return supabaseUrl(value)
        return value
    }
}
