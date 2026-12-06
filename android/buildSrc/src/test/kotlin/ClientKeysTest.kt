import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ClientKeysTest {
    private fun jwt(claims: String): String {
        val enc = Base64.getUrlEncoder().withoutPadding()
        return enc.encodeToString("""{"alg":"HS256"}""".toByteArray()) + "." + enc.encodeToString(claims.toByteArray()) + ".sig"
    }

    @Test fun clientKeysPass() {
        assertEquals("sb_publishable_abc", ClientKeys.check("SUPABASE_ANON_KEY", "sb_publishable_abc"))
        val anon = jwt("""{"iss":"supabase","role":"anon"}""")
        assertEquals(anon, ClientKeys.check("SUPABASE_ANON_KEY", anon))
        assertEquals("pk.eyJ1", ClientKeys.check("MAPBOX_ACCESS_TOKEN", "pk.eyJ1"))
        assertEquals("https://x.supabase.co", ClientKeys.check("SUPABASE_URL", "https://x.supabase.co"))
        assertEquals("", ClientKeys.check("SUPABASE_URL", ""))
        assertEquals("a bare host is made https", "https://x.supabase.co", ClientKeys.check("SUPABASE_URL", "x.supabase.co"))
        assertEquals("", ClientKeys.check("MAPS_API_KEY", ""))
    }

    @Test fun serverCredentialsStopTheBuild() {
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("SUPABASE_ANON_KEY", "sb_secret_abc") }
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("SUPABASE_ANON_KEY", jwt("""{"role":"service_role"}""")) }
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("SUPABASE_ANON_KEY", jwt("""{"iss":"supabase", "role" : "service_role"}""")) }
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("MAPBOX_ACCESS_TOKEN", "sk.eyJ1") }
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("SUPABASE_URL", "http://x.supabase.co") }
        assertThrows(IllegalArgumentException::class.java) { ClientKeys.check("SUPABASE_URL", "ftp://x.supabase.co") }
    }
}
