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
 * - The whole favorites list, the recents and saving need the message to ask for them.
 * - Directions and navigation are never granted by words: they route from the device's exact
 *   position, so they run only from the app's own card ("Get directions from your current
 *   location to X?") when the person taps Start ([confirmed]). A message that merely mentions a
 *   bus or a drive grants nothing.
 * - Nothing here decides whether a search may know where the person is: that is the visible
 *   "Use my location" switch in the composer ([KovaAssistant.useLocation]), never their words.
 * - A negated message grants no private reads or actions. Punctuation cannot reset negation.
 * - One favorite may be looked up by its name (for "take me home") only when the person's own
 *   message says that name. That reads the one place, not the list.
 * - Typed words never confirm anything: a bare "yes" grants nothing. An action refused for want of
 *   the person's say-so is offered by the app itself, as a button naming the action and the place
 *   ([KovaAssistant.confirmations]); tapping it runs exactly that one call ([confirmed]), once.
 */
data class ToolGrants(
    val favoritesList: Boolean = false,
    val recents: Boolean = false,
    val save: Boolean = false,
    /** The person's message, lowercased: what a named favorite must appear in. */
    private val said: String = "",
    /** The one call a tapped confirmation allows ([confirmed]); null for a typed message. */
    val offer: Offer? = null,
    /**
     * The message said not to: it grants nothing. A refused route in its turn still gets its card
     * (only a tap on Start runs it, and "avoid tolls" reads as a negation too), but a refused save
     * is not offered.
     */
    val negated: Boolean = false,
) {
    /** One tool call to one destination: what a tapped confirmation allows, and nothing else. */
    data class Offer(val tool: String, val target: String)

    fun allows(tool: String, args: JsonObject): Boolean {
        if (tool == "search_places" || tool == "get_place_details") return true
        if (offer != null) return tool == offer.tool && target(args) == offer.target
        return when (tool) {
            // Only ever from the tapped card ([offer], above): they send the exact position.
            "get_directions", "start_navigation" -> false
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
        /** The actions that route from the device's exact position: only ever run from a tapped card. */
        val ROUTED = setOf("get_directions", "start_navigation")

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
        fun of(message: String): ToolGrants {
            val m = normalize(message)
            if (NEGATION.containsMatchIn(m)) return ToolGrants(negated = true)
            if (AFFIRM.matches(m)) return ToolGrants()
            return ToolGrants(
                favoritesList = FAVORITES_LIST.matches(m),
                recents = RECENTS_LIST.matches(m) || RECENT_SEARCHES.matches(m),
                save = SAVE.containsMatchIn(m),
                said = m,
            )
        }
    }
}
