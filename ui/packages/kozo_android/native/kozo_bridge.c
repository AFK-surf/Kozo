// Kozo's app calls on Android: the program's hostapi::app_said / app_tell (Invar's UTF-8 app-call slots,
// packages/host/native/app_calls_api.h) handed to the Java side, surf.afk.kozo.Bridge.said / tell, as byte arrays
// of UTF-8 (no modified UTF-8 in between). Called on the program's thread, which Java started: never blocks there,
// as the Java side answers from memory and hands work to its own threads.
#include <jni.h>
#include <stddef.h>
#include <stdlib.h>

typedef void (*invar_utf8_sink_fn)(void *ctx, const char *utf8, size_t len);
typedef void (*invar_app_said_utf8_fn)(const char *name, size_t name_len, invar_utf8_sink_fn reply, void *reply_ctx);
typedef void (*invar_app_tell_utf8_fn)(const char *name, size_t name_len, const char *arg, size_t arg_len);
void invar_host_app_calls_utf8(invar_app_said_utf8_fn said, invar_app_tell_utf8_fn tell);
JavaVM *invar_android_vm(void);

static jclass bridge;
static jmethodID m_said, m_tell;

static JNIEnv *env_of(void) {
  JavaVM *vm = invar_android_vm();
  JNIEnv *env = NULL;
  if (!vm) return NULL;
  if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK) return env;
  if ((*vm)->AttachCurrentThread(vm, &env, NULL) == JNI_OK) return env;
  return NULL;
}

static jbyteArray bytes_of(JNIEnv *env, const char *s, size_t n) {
  jbyteArray a = (*env)->NewByteArray(env, (jsize)n);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return NULL;
  }
  if (a && n) {
    (*env)->SetByteArrayRegion(env, a, 0, (jsize)n, (const jbyte *)s);
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
      (*env)->DeleteLocalRef(env, a);
      return NULL;
    }
  }
  return a;
}

static void said(const char *name, size_t name_len, invar_utf8_sink_fn reply, void *reply_ctx) {
  JNIEnv *env = env_of();
  if (!env || !bridge) return;
  jbyteArray n = bytes_of(env, name, name_len);
  jbyteArray r = n ? (jbyteArray)(*env)->CallStaticObjectMethod(env, bridge, m_said, n) : NULL;
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    if (r) { (*env)->DeleteLocalRef(env, r); r = NULL; }
  }
  if (r) {
    jsize len = (*env)->GetArrayLength(env, r);
    if (len > 0) {
      jbyte *b = (*env)->GetByteArrayElements(env, r, NULL);
      if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
      if (b) {
        if (reply) reply(reply_ctx, (const char *)b, (size_t)len);
        (*env)->ReleaseByteArrayElements(env, r, b, JNI_ABORT);
      }
    }
    (*env)->DeleteLocalRef(env, r);
  }
  if (n) (*env)->DeleteLocalRef(env, n);
}

static void tell(const char *name, size_t name_len, const char *arg, size_t arg_len) {
  JNIEnv *env = env_of();
  if (!env || !bridge) return;
  jbyteArray n = bytes_of(env, name, name_len);
  jbyteArray a = n ? bytes_of(env, arg, arg_len) : NULL;
  if (n && a) (*env)->CallStaticVoidMethod(env, bridge, m_tell, n, a);
  if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
  if (a) (*env)->DeleteLocalRef(env, a);
  if (n) (*env)->DeleteLocalRef(env, n);
}

JNIEXPORT void JNICALL Java_surf_afk_kozo_Bridge_nativeInstall(JNIEnv *env, jclass cls) {
  if (bridge) return;
  m_said = (*env)->GetStaticMethodID(env, cls, "said", "([B)[B");
  m_tell = (*env)->GetStaticMethodID(env, cls, "tell", "([B[B)V");
  if (!m_said || !m_tell) {
    (*env)->ExceptionClear(env);
    return;
  }
  bridge = (jclass)(*env)->NewGlobalRef(env, cls);
  invar_host_app_calls_utf8(said, tell);
}
