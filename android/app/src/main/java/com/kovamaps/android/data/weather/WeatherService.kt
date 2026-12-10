package com.kovamaps.android.data.weather

import com.kovamaps.android.data.model.LatLng
import com.kovamaps.android.data.net.Http
import kotlinx.serialization.Serializable
import java.util.Locale

/** Open-Meteo: free, keyless, and the same fallback iOS uses when WeatherKit is unavailable. */
class WeatherService(private val http: Http) {
    data class Current(val temperature: Int, val unit: String, val code: Int) {
        val symbol: String
            get() = when (code) {
                0 -> "☀️"
                1, 2 -> "🌤️"
                3 -> "☁️"
                45, 48 -> "🌫️"
                in 51..57, in 61..67, in 80..82 -> "🌧️"
                in 71..77, 85, 86 -> "🌨️"
                in 95..99 -> "⛈️"
                else -> "🌡️"
            }
        val label: String get() = "$temperature°"
    }

    suspend fun current(at: LatLng): Current {
        val fahrenheit = Locale.getDefault().country in setOf("US", "BS", "BZ", "KY", "PW")
        val url = "https://api.open-meteo.com/v1/forecast?latitude=${at.latitude}&longitude=${at.longitude}" +
            "&current=temperature_2m,weather_code" + (if (fahrenheit) "&temperature_unit=fahrenheit" else "")
        val response = http.json.decodeFromString<Response>(http.get(url))
        return Current(
            temperature = Math.round(response.current.temperature_2m).toInt(),
            unit = if (fahrenheit) "°F" else "°C",
            code = response.current.weather_code,
        )
    }

    @Serializable private data class Response(val current: CurrentJson)

    @Suppress("PropertyName")
    @Serializable private data class CurrentJson(val temperature_2m: Double, val weather_code: Int)
}
