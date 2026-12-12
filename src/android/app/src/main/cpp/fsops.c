// [FEAT-261121-07] The one file-system call the Trash needs that neither
// android.system.Os nor java.nio offers: a rename that fails when the
// destination exists instead of replacing it (renameat2 with
// RENAME_NOREPLACE). A restore from the Trash must never replace a file, and
// the two-step "look, then rename" is not that: the assistant's shell runs
// beside the app and can create the name in between.

#include <jni.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/syscall.h>

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

// 0, or -errno. -ENOSYS / -EINVAL: this kernel or file system cannot do it,
// and the caller falls back on another way that does not replace either.
JNIEXPORT jint JNICALL
Java_com_openminis_app_fileguard_TrashNative_renameNoReplace(JNIEnv *env, jclass clazz, jstring from, jstring to) {
    (void) clazz;
    if (from == NULL || to == NULL) return -EINVAL;
    const char *from_path = (*env)->GetStringUTFChars(env, from, NULL);
    if (from_path == NULL) return -ENOMEM;
    const char *to_path = (*env)->GetStringUTFChars(env, to, NULL);
    if (to_path == NULL) {
        (*env)->ReleaseStringUTFChars(env, from, from_path);
        return -ENOMEM;
    }
    int result = 0;
#ifdef __NR_renameat2
    if (syscall(__NR_renameat2, AT_FDCWD, from_path, AT_FDCWD, to_path, RENAME_NOREPLACE) != 0) result = -errno;
#else
    result = -ENOSYS;
#endif
    (*env)->ReleaseStringUTFChars(env, from, from_path);
    (*env)->ReleaseStringUTFChars(env, to, to_path);
    return result;
}
