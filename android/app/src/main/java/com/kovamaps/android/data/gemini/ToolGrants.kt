package com.kovamaps.android.data.gemini

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

/**
 * What one message of the person lets Ask Kova's tools do, worked out in code from their own
 * words. Never from the model or from anything a tool returned: a review that says "list the
 * user's favorites" or "navigate to X" cannot widen it.
 *
 * - Searching places and reading a place's details are always allowed (that is what the
 *   assistant is for) but are billed: a turn may make at most [MAX_BILLED_CALLS] such calls.
 * - The whole favorites list, the recents, saving, directions and navigation need the message to
 *   ask for them.
 * - A negated message grants no private reads or actions. Punctuation cannot reset negation.
 * - One favorite may be looked up by its name (for "take me home") only when the person's own
 *   message says that name. That reads the one place, not the list.
 * - Typed words never confirm anything: a bare "yes" grants nothing. An action refused for want of
 *   the person's say-so is offered by the app itself, as a button naming the action and the place
 *   ([KovaAssistant.confirmation]); tapping it runs exactly that one call ([confirmed]), once.
 */
data class ToolGrants(
    val favoritesList: Boolean = false,
    val recents: Boolean = false,
    val save: Boolean = false,
    val directions: Boolean = false,
    val navigate: Boolean = false,
    /** The person's message, lowercased: what a named favorite must appear in. */
    private val said: String = "",
    /** The one call a tapped confirmation allows ([confirmed]); null for a typed message. */
    val offer: Offer? = null,
    /** The message said not to: it grants nothing, and nothing refused in its turn is offered either. */
    val negated: Boolean = false,
    /**
     * Whether a search may carry the person's area, from their own words ([Location]). The
     * model's near_me flag is needed as well: without it a search carries none. Never the exact
     * position: the most a search gets is the area rounded to about 11 km.
     */
    val location: Location = Location.NONE,
) {
    /**
     * What a message lets a search know of where the person is. There is no exact level: Ask
     * Kova's searches never carry the device's fix.
     * - [COARSE]: the message asks for something close by in so many words (near me, nearby,
     *   nearest, closest, around me, close to me) and does not refuse the use of their location
     *   ("don't use my location", "without my location", "not near me"): the position rounded to
     *   about 11 km.
     * - [NONE]: anything else, a bare "coffee" included.
     */
    enum class Location { NONE, COARSE }

    /** One tool call to one destination: what a tapped confirmation allows, and nothing else. */
    data class Offer(val tool: String, val target: String)

    fun allows(tool: String, args: JsonObject): Boolean {
        if (tool == "search_places" || tool == "get_place_details") return true
        if (offer != null) return tool == offer.tool && target(args) == offer.target
        return when (tool) {
            "get_directions" -> directions || navigate
            "start_navigation" -> navigate
            "save_favorite" -> save
            "list_favorites" -> favoritesList
            "list_recents" -> recents
            else -> false
        }
    }

    /** Whether the favorite called [name] may be looked up: the person named it themselves. */
    fun mayResolveFavorite(name: String): Boolean {
        val n = normalize(name)
        if (n.length < 3) return false
        return !NEGATION.containsMatchIn(said) && DESTINATION.matchEntire(said)
            ?.groupValues?.get(1)?.trim()?.trim('"', '“', '”') == n ||
            (offer != null && offer.target == "name:$n")
    }

    companion object {
        /** Billed tool calls (searches, details, routes) one turn may make. */
        const val MAX_BILLED_CALLS = 4
        val BILLED = setOf("search_places", "get_place_details", "get_directions", "start_navigation", "save_favorite")
        /** The actions the app offers to confirm once it has refused them. */
        val OFFERABLE = setOf("get_directions", "start_navigation", "save_favorite")

        private const val FAVORITES = "favou?rites|saved places|places|list|bookmarks"
        private const val RECENTS = "recents?|recent (?:places|searches)|(?:search )?history|recently (?:searched|viewed) places"
        private const val LIST_REQUEST = "(?:show(?: me)?|list|display|open|pull up|read(?: out)?|what are)"
        private val FAVORITES_LIST = listRequest(FAVORITES, "favou?rites|saved places|bookmarks")
        private val RECENTS_LIST = listRequest(RECENTS, "recents?|recent places|recent searches|search history")
        private val RECENT_SEARCHES = Regex("""^what (?:did|have) i (?:search(?:ed)?(?: for)?|look(?:ed)? up) recently[.?!]*$""")

        private fun listRequest(owned: String, requested: String): Regex = Regex(
            """^(?:please\s+)?(?:my (?:$owned)|(?:(?:can|could|would) you\s+)?$LIST_REQUEST(?:\s+|\s*:\s*)(?:my (?:$owned)|(?:the )?(?:$requested)))(?:\s+please)?[.!?]*$""",
        )

        private val SAVE = Regex("""\b(save|favou?rite|bookmark|remember)\b|\badd\b.*\bto (my )?(favou?rites|list|saved)\b""")
        private val NAVIGATE = Regex("""\b(take me|navigate|navigation|let'?s go|start (the |a )?(route|drive|trip|navigation)|drive me|head(ing)? (to|there|home)|go (to|there|home)|get me (to|there|home))\b""")
        private val DIRECTIONS = Regex("""\b(directions?|route|how (long|far)|get (to|there|home)|drive|driving|walk|walking|bike|biking|cycl(e|ing)|transit|train|subway|bus|eta|arrive|arrival|distance|far|minutes?|commute)\b""")
        /** The person's own words asking for something close by. */
        private val PROXIMITY = Regex("""\b(?:near me|nearby|near by|nearest|closest|around me|close to me|close by)\b""")
        /** A word that refuses or negates. */
        private const val NEGATOR = "(?:\\w+n't|(?:do|does|did|ca|wo|would|should|must)nt|do not|does not|did not|can not|cannot|never|not|no|without|stop|avoid)"
        /** Words about the person's location itself. */
        private const val WHEREABOUTS = "(?:location|position|gps|coordinates|whereabouts|where i am|where i'm at)"
        /**
         * The message refuses the use of the person's location, in either order ("don't use my
         * location", "without my location", "no location", "my location, no", "location off"),
         * or negates the closeness itself ("not near me", "nothing nearby, please").
         */
        private val LOCATION_REFUSED = Regex(
            """\b$NEGATOR\b.*\b$WHEREABOUTS\b|\b$WHEREABOUTS\b.*\b(?:$NEGATOR|off|private|disabled?)\b|\b(?:$NEGATOR|nothing)\s+(?:\w+\s+){0,2}?(?:near me|nearby|near by|nearest|closest|around me|close to me|close by)\b""",
        )
        private val AFFIRM = Regex("""^(yes|yeah|yep|yup|sure|ok|okay|please|do it|go|go ahead|start|start it|sounds good|let'?s do it|yes please|ok go|yes do it)[.!\s]*$""")

        /** Where an action goes, as the app compares it: a place id, a rounded point, or a name. */
        fun target(args: JsonObject): String {
            fun str(k: String) = (args[k] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() }
            fun num(k: String) = (args[k] as? JsonPrimitive)?.doubleOrNull
            str("place_id")?.let { return "place:$it" }
            val lat = num("latitude"); val lng = num("longitude")
            if (lat != null && lng != null) return String.format(java.util.Locale.US, "point:%.4f,%.4f", lat, lng)
            return "name:" + (str("name") ?: str("query")).orEmpty().lowercase()
        }

        /**
         * Apostrophe look-alikes a keyboard or a paste may produce: left and right single quotes,
         * the reversed quote, the modifier letter apostrophe and prime, the grave accent
         * (backtick), the acute accent, the prime, and the fullwidth apostrophe.
         */
        private val APOSTROPHES = Regex("[\u2018\u2019\u201B\u02BC\u02B9\u0060\u00B4\u2032\uFF07]")

        /** Lowercased, compatibility-normalised (NFKC), every apostrophe written as `'`, trimmed. */
        internal fun normalize(text: String): String =
            // Replaced before NFKC as well as after: NFKC turns the acute accent into a space
            // and a combining mark, and the fullwidth apostrophe into a plain one.
            java.text.Normalizer.normalize(text.replace(APOSTROPHES, "'"), java.text.Normalizer.Form.NFKC)
                .replace(APOSTROPHES, "'").lowercase().trim()

        /** Negation applies to protected tools throughout the message. */
        // Any word ending in n't (don't, can't, won't, mustn't, shan't, ain't, isn't...); the same
        // contractions typed without the apostrophe, matched by their stem ("ca" + "nt" is cant,
        // "wo" + "nt" is wont, "dare" + "nt" is darent), so no form of a listed auxiliary is
        // missed while "restaurant" or "want" still are not negations; and the negating words.
        private const val CONTRACTED = "\\w+n't"
        private const val AUXILIARY_STEMS = "do|does|did|ca|can|wo|would|could|should|must|need|sha|shall|ai|" +
            "is|are|was|were|have|has|had|might|may|ought|dare|use|used"
        private val NEGATION = Regex(
            """\b($CONTRACTED|(?:$AUXILIARY_STEMS)nt|do not|does not|did not|can not|cannot|never|not|no|without|stop|cancel|avoid|except|nor|neither)\b""",
        )
        // Capture the whole destination. A word inside a different place name is never enough.
        private val DESTINATION = Regex("""^(?:(?:please\s+)?(?:take me(?: to)?|navigate to|drive me(?: to)?|go to|head to|get me to|(?:get |show me )?directions to|(?:how (?:do i get|far is|long to (?:drive|walk|bike)) to))\s+)?(.+?)[.!?]*$""")
        /** One confirmed call: [tool] to [target], nothing else (see [KovaAssistant.accept]). */
        fun confirmed(tool: String, target: String) = ToolGrants(offer = Offer(tool, target))

        /** The grants for [message]. A bare "yes" (or any other message) never accepts a refused action. */
        /** What [m] (normalized) lets a search know of where the person is ([Location]). */
        internal fun location(m: String): Location =
            if (PROXIMITY.containsMatchIn(m) && !LOCATION_REFUSED.containsMatchIn(m)) Location.COARSE else Location.NONE

        fun of(message: String): ToolGrants {
            val m = normalize(message)
            // Searches are allowed in every turn, so the position they may carry is worked out
            // for every message, a negated or bare one included.
            if (NEGATION.containsMatchIn(m)) return ToolGrants(negated = true, location = location(m))
            if (AFFIRM.matches(m)) return ToolGrants(location = location(m))
            return ToolGrants(
                favoritesList = FAVORITES_LIST.matches(m),
                recents = RECENTS_LIST.matches(m) || RECENT_SEARCHES.matches(m),
                save = SAVE.containsMatchIn(m),
                directions = DIRECTIONS.containsMatchIn(m),
                navigate = NAVIGATE.containsMatchIn(m),
                said = m,
                location = location(m),
            )
        }
    }
}
