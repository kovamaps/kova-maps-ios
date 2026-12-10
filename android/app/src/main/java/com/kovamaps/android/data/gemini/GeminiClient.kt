package com.kovamaps.android.data.gemini

import com.kovamaps.android.data.net.GoogleProxy
import com.kovamaps.android.data.net.Http
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

class GeminiNotConfigured : Exception("Kova Assistant is not configured in this build (SUPABASE_URL / SUPABASE_ANON_KEY)."), com.kovamaps.android.data.net.ShownToPerson

/** Why the assistant could not answer, in Kova's words or the proxy's. */
class AssistantUnavailable(message: String, cause: Throwable? = null) : Exception(message, cause), com.kovamaps.android.data.net.ShownToPerson

/**
 * Thin client for Gemini's `generateContent` with function calling, through Kova's Google proxy
 * (`POST /gemini`, signed-in users only; see [GoogleProxy]). The app holds no Gemini key. Plain
 * JSON rather than an SDK: the request is small and the response is two shapes.
 */
class GeminiClient(private val http: Http, private val proxy: GoogleProxy, val models: List<String> = DEFAULT_MODELS) {
    val isConfigured: Boolean get() = proxy.isConfigured

    /** One declared tool the model may call. [parameters] is a JSON-schema object. */
    data class Tool(val name: String, val description: String, val parameters: JsonObject)

    sealed interface Part {
        data class Text(val text: String, val thoughtSignature: String? = null) : Part
        data class FunctionCall(val name: String, val args: JsonObject, val thoughtSignature: String? = null) : Part
        data class FunctionResponse(val name: String, val response: JsonObject) : Part
    }

    data class Content(val role: String, val parts: List<Part>)

    data class Reply(val parts: List<Part>, val finishReason: String?) {
        val text: String get() = parts.filterIsInstance<Part.Text>().joinToString("\n") { it.text }.trim()
        val functionCalls: List<Part.FunctionCall> get() = parts.filterIsInstance<Part.FunctionCall>()
    }

    suspend fun generate(systemInstruction: String, contents: List<Content>, tools: List<Tool>): Reply {
        if (!isConfigured) throw GeminiNotConfigured()
        fun body(model: String) = buildJsonObject {
            put("model", model)
            put("system_instruction", buildJsonObject { put("parts", buildJsonArray { add(buildJsonObject { put("text", systemInstruction) }) }) })
            put("contents", buildJsonArray { window(contents).forEach { add(encode(it)) } })
            if (tools.isNotEmpty()) {
                put("tools", buildJsonArray {
                    add(buildJsonObject {
                        put("functionDeclarations", buildJsonArray {
                            tools.forEach { t ->
                                add(buildJsonObject {
                                    put("name", t.name)
                                    put("description", t.description)
                                    put("parameters", t.parameters)
                                })
                            }
                        })
                    })
                })
            }
            put("generationConfig", buildJsonObject {
                put("temperature", 0.4)
                put("maxOutputTokens", 1024)
            })
        }
        // The free tier sheds load by hanging, answering 503/429, or returning an empty 404.
        // Each of those is transient, so walk the model list with a short backoff before failing.
        var last: Exception? = null
        for ((index, model) in models.withIndex()) {
            repeat(2) { attempt ->
                try {
                    val text = proxy.post("gemini", body(model), timeoutMs = 60_000)
                    return parseReply(http.json.parseToJsonElement(text).jsonObject)
                } catch (e: com.kovamaps.android.data.net.HttpException) {
                    last = e
                    // Signed out, or a daily budget spent: no other model will answer either.
                    if (e is com.kovamaps.android.data.net.GoogleProxyException && e.isFinalForToday) {
                        throw AssistantUnavailable(if (e.signInRequired) "Sign in to use Kova Assistant." else e.message, e)
                    }
                    val transient = e.code == 429 || e.code >= 500 || (e.code == 404 && e.body.isBlank())
                    if (!transient) throw AssistantUnavailable(errorMessage(e))
                } catch (e: java.io.IOException) {
                    last = e
                }
                kotlinx.coroutines.delay(400L * (attempt + 1) * (index + 1))
            }
        }
        throw AssistantUnavailable("Gemini is busy right now. Try again in a moment.", last)
    }

    /** Gemini's own error message when the proxy passed one through, else the proxy's. */
    private fun errorMessage(e: com.kovamaps.android.data.net.HttpException): String =
        runCatching { http.json.parseToJsonElement(e.body).jsonObject["error"]!!.jsonObject["message"]!!.jsonPrimitive.content }
            .getOrElse { (e as? com.kovamaps.android.data.net.GoogleProxyException)?.message ?: "Gemini request failed (${e.code})" }

    companion object {
        val DEFAULT_MODELS = listOf("gemini-3.8-flash", "gemini-3.5-flash", "gemini-3.1-flash-lite")

        /** The proxy takes 1-40 contents and 128 KB in all (system text and tools included). */
        const val MAX_CONTENTS = 30
        const val MAX_CONTENT_BYTES = 80 * 1024

        /**
         * The newest part of a conversation that the proxy will take: at most [maxContents]
         * entries and [maxBytes] encoded, starting at a person's own words, so a function call
         * is never sent without the turn that asked for it or its answer. The newest turn is
         * always kept whole.
         */
        fun window(contents: List<Content>, maxContents: Int = MAX_CONTENTS, maxBytes: Int = MAX_CONTENT_BYTES): List<Content> {
            fun isTurnStart(c: Content) = c.role == "user" && c.parts.isNotEmpty() && c.parts.all { it is Part.Text }
            var start = contents.indices.lastOrNull { isTurnStart(contents[it]) } ?: return contents
            var bytes = contents.subList(start, contents.size).sumOf { encode(it).toString().toByteArray().size }
            var i = start - 1
            while (i >= 0) {
                bytes += encode(contents[i]).toString().toByteArray().size
                if (bytes > maxBytes || contents.size - i > maxContents) break
                if (isTurnStart(contents[i])) start = i
                i--
            }
            return contents.subList(start, contents.size)
        }

    private fun encode(content: Content): JsonObject = buildJsonObject {
        put("role", content.role)
        put("parts", buildJsonArray {
            content.parts.forEach { part ->
                add(when (part) {
                    is Part.Text -> buildJsonObject {
                        put("text", part.text)
                        part.thoughtSignature?.let { put("thoughtSignature", it) }
                    }
                    is Part.FunctionCall -> buildJsonObject {
                        put("functionCall", buildJsonObject { put("name", part.name); put("args", part.args) })
                        // Gemini 3+ requires the signature it attached to a call to come back with it.
                        part.thoughtSignature?.let { put("thoughtSignature", it) }
                    }
                    is Part.FunctionResponse -> buildJsonObject {
                        put("functionResponse", buildJsonObject { put("name", part.name); put("response", part.response) })
                    }
                })
            }
        })
    }

        fun parseReply(root: JsonObject): Reply {
            root["error"]?.jsonObject?.let { error ->
                throw IllegalStateException(error["message"]?.jsonPrimitive?.content ?: "Gemini error")
            }
            val candidate = root["candidates"]?.jsonArray?.firstOrNull()?.jsonObject
                ?: return Reply(emptyList(), root["promptFeedback"]?.jsonObject?.get("blockReason")?.jsonPrimitive?.content)
            val parts = candidate["content"]?.jsonObject?.get("parts")?.jsonArray.orEmpty().mapNotNull { element ->
                val obj = element.jsonObject
                when {
                    obj.containsKey("functionCall") -> {
                        val call = obj["functionCall"]!!.jsonObject
                        Part.FunctionCall(
                            name = call["name"]?.jsonPrimitive?.content ?: return@mapNotNull null,
                            args = call["args"]?.jsonObject ?: JsonObject(emptyMap()),
                            thoughtSignature = obj["thoughtSignature"]?.jsonPrimitive?.content,
                        )
                    }
                    obj["thought"]?.jsonPrimitive?.content == "true" -> null
                    obj.containsKey("text") -> Part.Text(obj["text"]!!.jsonPrimitive.content, obj["thoughtSignature"]?.jsonPrimitive?.content)
                    else -> null
                }
            }
            return Reply(parts, candidate["finishReason"]?.jsonPrimitive?.content)
        }

        fun schema(vararg properties: Pair<String, JsonObject>, required: List<String> = emptyList()): JsonObject = buildJsonObject {
            put("type", "OBJECT")
            put("properties", buildJsonObject { properties.forEach { (k, v) -> put(k, v) } })
            if (required.isNotEmpty()) put("required", JsonArray(required.map { JsonPrimitive(it) }))
        }

        fun string(description: String, enum: List<String>? = null): JsonObject = buildJsonObject {
            put("type", "STRING"); put("description", description)
            enum?.let { put("enum", JsonArray(it.map { v -> JsonPrimitive(v) })) }
        }

        fun number(description: String): JsonObject = buildJsonObject { put("type", "NUMBER"); put("description", description) }
        fun boolean(description: String): JsonObject = buildJsonObject { put("type", "BOOLEAN"); put("description", description) }

        fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.content
        fun JsonObject.num(key: String): Double? = (this[key] as? JsonPrimitive)?.content?.toDoubleOrNull()
        /** True only for a JSON true (or "true"); anything else, missing included, is false. */
        fun JsonObject.flag(key: String): Boolean = (this[key] as? JsonPrimitive)?.content?.equals("true", ignoreCase = true) == true
        @Suppress("unused")
        private fun JsonElement.noop() = Unit
    }
}
