# kotlinx.serialization
-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt
-keepclassmembers class kotlinx.serialization.json.** { *** Companion; }
-keepclasseswithmembers class kotlinx.serialization.json.** { kotlinx.serialization.KSerializer serializer(...); }
-keep,includedescriptorclasses class com.kovamaps.android.**$$serializer { *; }
-keepclassmembers class com.kovamaps.android.** { *** Companion; }
-keepclasseswithmembers class com.kovamaps.android.** { kotlinx.serialization.KSerializer serializer(...); }
# OkHttp / Ktor
-dontwarn okhttp3.**
-dontwarn org.slf4j.**
-dontwarn io.ktor.**

# Release builds drop verbose, debug and info logging (R8 removes the calls and their argument
# building). Warnings and errors stay, so crashes and real failures still reach logcat.
-assumenosideeffects class android.util.Log {
    public static int v(...);
    public static int d(...);
    public static int i(...);
}
