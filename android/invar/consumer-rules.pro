# Invar's host is called from its C (JNI: android_host.c finds classes, methods and fields by name) and by reflection:
# none of it renamed or removed.
-keep class dev.invar.** { *; }
-keep class com.jcraft.jzlib.** { *; }
-dontwarn dev.invar.**
