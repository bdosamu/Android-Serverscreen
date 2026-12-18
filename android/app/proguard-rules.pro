# Keep entry points
-keep class com.serverscreen.MainActivity { *; }
-keep class com.serverscreen.ConsoleService { *; }
-keep class com.serverscreen.BootReceiver { *; }
-keep class com.serverscreen.SettingsActivity { *; }

# Keep custom View
-keep class com.serverscreen.ConsoleView { *; }

# Keep Kotlin stdlib (already optimized by R8)
-dontwarn kotlin.**

# Keep native methods
-keepclasseswithmembernames class * {
    native <methods>;
}