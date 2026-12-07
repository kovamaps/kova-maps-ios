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
 * - One favorite may be looked up by its name (for "take me home") only when the person's own
 *   message says that name. That reads the one place, not the list.
 * - A bare "yes" grants exactly one thing: the action the app itself refused in the previous turn
 *   ([Offer]: that tool, to that destination), once. Never everything the previous message allowed.
 */
data class ToolGrants(
    val favoritesList: Boolean = false,
    val recents: Boolean = false,
    val save: Boolean = false,
    val directions: Boolean = false,
    val navigate: Boolean = false,
    /** The person's message, lowercased: what a named favorite must appear in. */
    private val said: String = "",
    /** The one action a bare "yes" accepted, if that is what this message was. */
    val offer: Offer? = null,
) {
    /** An action refused for want of the person's say-so, remembered by the app for one "yes". */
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
        val n = name.trim().lowercase()
        if (n.length < 3) return false
        return Regex("""(^|\W)${Regex.escape(n)}(\W|$)""").containsMatchIn(said) || (offer != null && offer.target == "name:$n")
    }

    companion object {
        /** Billed tool calls (searches, details, routes) one turn may make. */
        const val MAX_BILLED_CALLS = 4
        val BILLED = setOf("search_places", "get_place_details", "get_directions", "start_navigation", "save_favorite")
        /** The actions a "yes" can accept once the app has refused them. */
        val OFFERABLE = setOf("get_directions", "start_navigation", "save_favorite")

        private val FAVORITES_LIST = Regex("""\b(favou?rites|saved places|my places|my list|bookmarks)\b""")
        private val RECENTS = Regex("""\b(recents?|recently|history|searched|looked up|last time|earlier)\b""")
        private val SAVE = Regex("""\b(save|favou?rite|bookmark|remember)\b|\badd\b.*\bto (my )?(favou?rites|list|saved)\b""")
        private val NAVIGATE = Regex("""\b(take me|navigate|navigation|let'?s go|start (the |a )?(route|drive|trip|navigation)|drive me|head(ing)? (to|there|home)|go (to|there|home)|get me (to|there|home))\b""")
        private val DIRECTIONS = Regex("""\b(directions?|route|how (long|far)|get (to|there|home)|drive|driving|walk|walking|bike|biking|cycl(e|ing)|transit|train|subway|bus|eta|arrive|arrival|distance|far|minutes?|commute)\b""")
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

        /** The grants for [message]; [pending] is the one action a bare "yes" may accept, if any. */
        fun of(message: String, pending: Offer? = null): ToolGrants {
            val m = message.lowercase().trim()
            if (AFFIRM.matches(m)) return ToolGrants(offer = pending)
            return ToolGrants(
                favoritesList = FAVORITES_LIST.containsMatchIn(m),
                recents = RECENTS.containsMatchIn(m),
                save = SAVE.containsMatchIn(m),
                directions = DIRECTIONS.containsMatchIn(m),
                navigate = NAVIGATE.containsMatchIn(m),
                said = m,
            )
        }
    }
}
