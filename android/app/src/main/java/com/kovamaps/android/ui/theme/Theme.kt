package com.kovamaps.android.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

val KovaBlue = Color(0xFF0A84FF)
val KovaBlueDark = Color(0xFF3F9BFF)
val KovaGreen = Color(0xFF30D158)
val KovaOrange = Color(0xFFFF9F0A)
val KovaRed = Color(0xFFFF453A)
val KovaYellow = Color(0xFFFFD60A)
val KovaInk = Color(0xFF0B1220)
val KovaSurfaceDark = Color(0xFF151C2B)

/** Traffic colours on the route line, same hues the iPhone app uses. */
val TrafficSlow = Color(0xFFFF9F0A)
val TrafficJam = Color(0xFFFF453A)
val RouteAlternate = Color(0xFF8E8E93)
val WalkDot = Color(0xFF5AC8FA)

private val Light: ColorScheme = lightColorScheme(
    primary = KovaBlue,
    onPrimary = Color.White,
    primaryContainer = Color(0xFFDCEBFF),
    onPrimaryContainer = Color(0xFF00305F),
    secondary = Color(0xFF5A6B85),
    secondaryContainer = Color(0xFFE2E8F2),
    onSecondaryContainer = Color(0xFF1B2638),
    surface = Color.White,
    surfaceVariant = Color(0xFFF2F4F8),
    onSurface = Color(0xFF14181F),
    onSurfaceVariant = Color(0xFF5B6472),
    background = Color(0xFFF7F8FA),
    error = KovaRed,
    outline = Color(0xFFD5DAE2),
)

private val Dark: ColorScheme = darkColorScheme(
    primary = KovaBlueDark,
    onPrimary = Color.White,
    primaryContainer = Color(0xFF0E3A6B),
    onPrimaryContainer = Color(0xFFD6E7FF),
    secondary = Color(0xFFA9B6CA),
    secondaryContainer = Color(0xFF26324A),
    onSecondaryContainer = Color(0xFFE2E8F2),
    surface = KovaSurfaceDark,
    surfaceVariant = Color(0xFF1F2838),
    onSurface = Color(0xFFEFF2F7),
    onSurfaceVariant = Color(0xFFAAB3C2),
    background = KovaInk,
    error = KovaRed,
    outline = Color(0xFF344159),
)

@Composable
fun KovaTheme(darkTheme: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = if (darkTheme) Dark else Light, content = content)
}
