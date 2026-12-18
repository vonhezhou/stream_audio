#pragma once
// 仅供共享的 stream_audio_ogg.c 使用。锁和条件变量随 sa_ogg 一起释放。
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>

typedef SRWLOCK pthread_mutex_t;
typedef struct {
  CONDITION_VARIABLE native;
  int waiting;
} pthread_cond_t;
typedef struct {
  HANDLE handle;
  void *(*run)(void *);
  void *context;
} pthread_t;

#define pthread_mutex_init(m, attr) (InitializeSRWLock(m), 0)
#define pthread_mutex_destroy(m) ((void)0)
#define pthread_mutex_lock AcquireSRWLockExclusive
#define pthread_mutex_unlock ReleaseSRWLockExclusive
#define pthread_cond_init(c, attr) (InitializeConditionVariable(&(c)->native), 0)
#define pthread_cond_destroy(c) ((void)0)
// 发出唤醒和工作线程重新取得锁之间，不能将它误判为仍在等待输入。
static void pthread_cond_broadcast(pthread_cond_t *c) {
  c->waiting = 0;
  WakeAllConditionVariable(&c->native);
}

// 仅解码线程等待；waiting 与 ring 和输出槽受同一把锁保护。
static void pthread_cond_wait(pthread_cond_t *c, pthread_mutex_t *m) {
  c->waiting = 1;
  SleepConditionVariableSRW(&c->native, m, INFINITE, 0);
  c->waiting = 0;
}

static unsigned __stdcall sa_run(void *context) {
  pthread_t *thread = context;
  thread->run(thread->context);
  return 0;
}

static int pthread_create(pthread_t *thread, void *attr,
                          void *(*run)(void *), void *context) {
  (void)attr;
  thread->run = run;
  thread->context = context;
  thread->handle = (HANDLE)_beginthreadex(NULL, 0, sa_run, thread, 0, NULL);
  return thread->handle == NULL;
}

static void pthread_join(pthread_t thread, void **result) {
  (void)result;
  WaitForSingleObject(thread.handle, INFINITE);
  CloseHandle(thread.handle);
}
