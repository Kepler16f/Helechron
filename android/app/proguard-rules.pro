# Helechron release R8 / ProGuard keep rules

# App native entry points, widgets, player, and MethodChannel handlers
-keep class top.celechron.celechron.** { *; }

# Flutter engine and plugin reflection
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }

# Media3 / ExoPlayer & HLS
-keep class androidx.media3.** { *; }

# ZXing barcode rendering
-keep class com.google.zxing.** { *; }

# Gson serialization (used by device_calendar)
-keep class com.google.gson.** { *; }
-keep class com.builttoroam.devicecalendar.** { *; }
-keepattributes Signature
-keepattributes *Annotation*

# AndroidX WorkManager
-keep class androidx.work.** { *; }
-keep class * extends androidx.work.Worker
-keep class * extends androidx.work.ListenableWorker

# Kotlin metadata & coroutines
-keep class kotlin.Metadata { *; }
-keep class kotlinx.coroutines.** { *; }

# Optional compile-only annotations & unused engine references
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**
-dontwarn org.codehaus.mojo.animal_sniffer.**
-dontwarn io.flutter.embedding.engine.deferredcomponents.**
-dontwarn com.google.android.play.core.**
-dontwarn org.slf4j.**
