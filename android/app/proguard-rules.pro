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
