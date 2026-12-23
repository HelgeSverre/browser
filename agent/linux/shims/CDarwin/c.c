#define _GNU_SOURCE
#include <pthread.h>
#include "CDarwin.h"
static void stack(void **base, size_t *size) {
    pthread_attr_t a; pthread_getattr_np(pthread_self(), &a);
    pthread_attr_getstack(&a, base, size); pthread_attr_destroy(&a);
}
unsigned long shim_stack_top(void) { void *b; size_t s; stack(&b, &s); return (unsigned long)b + s; }
unsigned long shim_stack_size(void) { void *b; size_t s; stack(&b, &s); return s; }
