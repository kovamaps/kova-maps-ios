package com.kovamaps.android.data.gemini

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

class GeminiNotConfigured : Exception("Gemini is not configured (GEMINI_API_KEY).")

/**
 * Thin client for the Gemini API's `generateContent` with function calling. Plain REST rather
 * than an SDK: the request is small, the response is two JSON shapes, and it keeps the key in
 * one place the Android package headers already cover.
 */
class GeminiClient(private val http: Http, private val apiKey: String, val model: String = DEFAULT_MODEL) {
    val isConfigured: Boolean get() = apiKey.isNotBlank()

    /** One declared tool the model may call. [parameters] is a JSON-schema object. */
    data class Tool(val name: String, val description: String, val parameters: JsonObject)

    sealed interface Part {
        data class Text(val text: String) : Part
        data class FunctionCall(val name: String, val args: JsonObject) : Part
        data class FunctionResponse(val name: String, val response: JsonObject) : Part
    }

    data class Content(val role: String, val parts: List<Part>)

    data class Reply(val parts: List<Part>, val finishReason: String?) {
        val text: String get() = parts.filterIsInstance<Part.Text>().joinToString("\n") { it.text }.trim()
        val functionCalls: List<Part.FunctionCall> get() = parts.filterIsInstance<Part.FunctionCall>()
    }

    suspend fun generate(systemInstruction: String, contents: List<Content>, tools: List<Tool>): Reply {
        if (!isConfigured) throw GeminiNotConfigured()
        val body = buildJsonObject {
            put("system_instruction", buildJsonObject { put("parts", buildJsonArray { add(buildJsonObject { put("text", systemInstruction) }) }) })
            put("contents", buildJsonArray { contents.forEach { add(encode(it)) } })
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
        val text = http.postJson(
            "https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent",
            body.toString(),
            mapOf("x-goog-api-key" to apiKey),
        )
        return parseReply(http.json.parseToJsonElement(text).jsonObject)
    }

    private fun encode(content: Content): JsonObject = buildJsonObject {
        put("role", content.role)
        put("parts", buildJsonArray {
            content.parts.forEach { part ->
                add(when (part) {
                    is Part.Text -> buildJsonObject { put("text", part.text) }
                    is Part.FunctionCall -> buildJsonObject {
                        put("functionCall", buildJsonObject { put("name", part.name); put("args", part.args) })
                    }
                    is Part.FunctionResponse -> buildJsonObject {
                        put("functionResponse", buildJsonObject { put("name", part.name); put("response", part.response) })
                    }
                })
            }
        })
    }

    companion object {
        const val DEFAULT_MODEL = "gemini-2.5-flash"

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
                        )
                    }
                    obj.containsKey("text") -> Part.Text(obj["text"]!!.jsonPrimitive.content)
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

        fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.content
        fun JsonObject.num(key: String): Double? = (this[key] as? JsonPrimitive)?.content?.toDoubleOrNull()
        @Suppress("unused")
        private fun JsonElement.noop() = Unit
    }
}
