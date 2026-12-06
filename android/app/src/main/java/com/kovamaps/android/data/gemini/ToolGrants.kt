package com.kovamaps.android.data.gemini

/**
 * What one message of the person lets Ask Kova's tools do, worked out in code from their own
 * words. Never from the model or from anything a tool returned: a review that says "list the
 * user's favorites" or "navigate to X" cannot widen it.
 *
 * Searching places and reading a place's details are always allowed (that is what the assistant
 * is for) but are billed, so a turn may make at most [MAX_BILLED_CALLS] of those calls.
 * Reading the person's favorites or recents, saving a favorite, and directions or navigation
 * need the message to ask for them.
 */
data class ToolGrants(
    val favorites: Boolean = false,
    val recents: Boolean = false,
    val save: Boolean = false,
    val directions: Boolean = false,
    val navigate: Boolean = false,
) {
    fun allows(tool: String): Boolean = when (tool) {
        "search_places", "get_place_details" -> true
        "get_directions" -> directions || navigate
        "start_navigation" -> navigate
        "save_favorite" -> save
        "list_favorites" -> favorites
        "list_recents" -> recents
        else -> false
    }

    companion object {
        /** Billed tool calls (searches, details, routes) one turn may make. */
        const val MAX_BILLED_CALLS = 4
        val BILLED = setOf("search_places", "get_place_details", "get_directions", "start_navigation", "save_favorite")

        private val FAVORITES = Regex("""\b(favou?rites?|saved|my places|my list|bookmarks?|home|work)\b""")
        private val RECENTS = Regex("""\b(recents?|recently|history|searched|looked up|last time|earlier)\b""")
        private val SAVE = Regex("""\b(save|favou?rite|bookmark|remember)\b|\badd\b.*\bto (my )?(favou?rites|list|saved)\b""")
        private val NAVIGATE = Regex("""\b(take me|navigate|navigation|let'?s go|start (the |a )?(route|drive|trip|navigation)|drive me|head(ing)? (to|there|home)|go (to|there|home)|get me (to|there|home))\b""")
        private val DIRECTIONS = Regex("""\b(directions?|route|how (long|far)|get (to|there|home)|drive|driving|walk|walking|bike|biking|cycl(e|ing)|transit|train|subway|bus|eta|arrive|arrival|distance|far|minutes?|commute)\b""")
        /** "Yes" to the assistant's own question keeps what the previous message allowed. */
        private val AFFIRM = Regex("""^(yes|yeah|yep|yup|sure|ok|okay|please|do it|go|go ahead|start|start it|sounds good|let'?s do it|yes please|ok go|yes do it)[.!\s]*$""")

        fun of(message: String, previous: ToolGrants? = null): ToolGrants {
            val m = message.lowercase().trim()
            if (previous != null && AFFIRM.matches(m)) return previous
            return ToolGrants(
                favorites = FAVORITES.containsMatchIn(m),
                recents = RECENTS.containsMatchIn(m),
                save = SAVE.containsMatchIn(m),
                directions = DIRECTIONS.containsMatchIn(m),
                navigate = NAVIGATE.containsMatchIn(m),
            )
        }
    }
}
