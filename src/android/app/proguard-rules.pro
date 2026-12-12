# Tink references errorprone annotations that aren't shipped at runtime
-dontwarn com.google.errorprone.annotations.**

# [T-android-vad-jni-keep / GH#250] RealTimeCutVAD's C++ layer calls back into
# VADWrapper BY NAME through JNI (GetMethodID "onVoiceStart" / "onVoiceEnd" /
# "onVoiceDidContinue"). Those three are PRIVATE Java methods with no Java-side
# caller, so R8 sees them as dead and renames them — verified in the shipped
# 1.12 release dex, where they had become b()V / c()V / d()V and the `callback`
# field was removed outright. The native lookup then fails with
#
#   java.lang.NoSuchMethodError: no non-static method
#   "Lio/codeconcept/realtimecutvadlibrary/VADWrapper;.onVoiceStart()V"
#
# thrown from processAudio (a native method), which is exactly the reported
# crash: every release user who tapped the mic got "Voice detection failed"
# before any STT provider was even contacted.
#
# proguard-android-optimize.txt keeps `native` method DECLARATIONS and @Keep,
# but nothing protects an ordinary Java method that only native code invokes.
#
# Kept whole rather than member-scoped: the library is five classes, so the
# size cost is negligible, whereas a narrow rule that missed a member the
# native side also touches (the `vadInstance` handle, for one) would degrade
# into a subtler runtime failure.
#
# NOTE FOR VERIFICATION: debug builds don't minify, so this bug is invisible
# there. Any change here must be checked against an assembleRelease APK.
-keep class io.codeconcept.realtimecutvadlibrary.** { *; }

# [FEAT-261120-03] The CPU guard (diagnostics/CpuGuardRules) reads stack
# frames at run time and tells them apart by class name: coroutine and
# standard-library frames are plumbing, the logger's frames are logging, the
# I/O libraries' frames are data being read or written. R8 renames all of
# these (kotlinx.coroutines.DispatchedTask became i5.I), and the guard then
# takes the coroutine machinery for the app's own code: a worker that runs
# one task after another looks "stuck in one function" and real I/O is not
# recognised. Names only - these classes are still shrunk and optimised.
-keepnames class kotlinx.coroutines.**
-keepnames class kotlin.**
-keepnames class com.openminis.app.logging.**
-keepnames class okio.**
-keepnames class okhttp3.**
-keepnames class androidx.room.**
-keepnames class androidx.sqlite.**
