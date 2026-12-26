//
//  FLLogC.c
//  ForgeLogKitC
//
//  Created by MagicianQuinn on 2025/12/30.
//

#if !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "FLLogC.h"
#if defined(__APPLE__)
#include <os/log.h>
typedef os_log_t fl_log_sink_t;
typedef os_log_type_t fl_log_type_t;
#define FL_LOG_SINK_DEFAULT OS_LOG_DEFAULT
#define FL_LOG_TYPE_DEFAULT OS_LOG_TYPE_DEFAULT
#define FL_LOG_TYPE_INFO    OS_LOG_TYPE_INFO
#define FL_LOG_TYPE_DEBUG   OS_LOG_TYPE_DEBUG
#define FL_LOG_TYPE_ERROR   OS_LOG_TYPE_ERROR
#define FL_LOG_TYPE_FAULT   OS_LOG_TYPE_FAULT
#else
#include <errno.h>
#include <unistd.h>
typedef const void *fl_log_sink_t;
typedef unsigned char fl_log_type_t;
#define FL_LOG_SINK_DEFAULT ((fl_log_sink_t)0)
#define FL_LOG_TYPE_DEFAULT ((fl_log_type_t)0x00)
#define FL_LOG_TYPE_INFO    ((fl_log_type_t)0x01)
#define FL_LOG_TYPE_DEBUG   ((fl_log_type_t)0x02)
#define FL_LOG_TYPE_ERROR   ((fl_log_type_t)0x10)
#define FL_LOG_TYPE_FAULT   ((fl_log_type_t)0x11)
#endif
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#define FL_INTERNAL __attribute__((visibility("hidden")))
#define FL_LOG_FIELD_MAX_BYTES 64
#define FL_LOG_FIELDS_MAX_BUF 384

/* ================= internal ================= */

struct FLLogCHandle {
    fl_log_sink_t log;
    const char *category;   /* owned copy */
    size_t activeCalls;
    int isDestroying;
    struct FLLogCHandle *next;
};

typedef struct {
    FLLogCHandle handle;
    fl_log_sink_t log;
    const char *category;
} FLLogCHandleBorrow;

static const char FLBuiltInDefaultSubsystem[] = "com.forgelogkit.default";
static pthread_mutex_t FLDefaultSubsystemLock = PTHREAD_MUTEX_INITIALIZER;
static char *FLConfiguredDefaultSubsystem;
static pthread_mutex_t FLHandleRegistryLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t FLHandleRegistryCondition = PTHREAD_COND_INITIALIZER;
static FLLogCHandle FLRegisteredHandles;

/* A synchronization failure would make the active-call count unrecoverable.
 * Fail fast instead of allowing teardown to hang or reclaim live memory. */
static void FLLockHandleRegistry(void) {
    if (pthread_mutex_lock(&FLHandleRegistryLock) != 0) abort();
}

static void FLUnlockHandleRegistry(void) {
    if (pthread_mutex_unlock(&FLHandleRegistryLock) != 0) abort();
}

static void FLSignalHandleRegistry(void) {
    if (pthread_cond_broadcast(&FLHandleRegistryCondition) != 0) abort();
}

static void FLWaitForHandleRegistryChange(void) {
    if (pthread_cond_wait(
        &FLHandleRegistryCondition,
        &FLHandleRegistryLock
    ) != 0) abort();
}

static const char *FLDefaultSubsystemLocked(void) {
    return FLConfiguredDefaultSubsystem
        ? FLConfiguredDefaultSubsystem
        : FLBuiltInDefaultSubsystem;
}

static char *FLCopyDefaultSubsystem(void) {
    if (pthread_mutex_lock(&FLDefaultSubsystemLock) != 0) return NULL;
    char *copy = strdup(FLDefaultSubsystemLocked());
    pthread_mutex_unlock(&FLDefaultSubsystemLock);
    return copy;
}

static const char *_level_string(FLLogLevel level) {
    switch (level) {
        case FL_LOG_LEVEL_DEBUG: return "DEBUG";
        case FL_LOG_LEVEL_INFO:  return "INFO";
        case FL_LOG_LEVEL_WARN:  return "WARN";
        case FL_LOG_LEVEL_ERROR: return "ERROR";
        case FL_LOG_LEVEL_FAULT: return "FAULT";
        default:                 return "UNKNOWN";
    }
}

static fl_log_type_t _type_for_level(FLLogLevel level) {
    switch (level) {
        case FL_LOG_LEVEL_DEBUG: return FL_LOG_TYPE_DEBUG;
        case FL_LOG_LEVEL_INFO:  return FL_LOG_TYPE_INFO;
        case FL_LOG_LEVEL_WARN:  return FL_LOG_TYPE_DEFAULT;
        case FL_LOG_LEVEL_ERROR: return FL_LOG_TYPE_ERROR;
        case FL_LOG_LEVEL_FAULT: return FL_LOG_TYPE_FAULT;
        default:                 return FL_LOG_TYPE_DEFAULT;
    }
}

static int FLBorrowHandle(
    FLLogCHandle h,
    FLLogCHandleBorrow *borrow
) {
    if (!borrow) return 0;

    borrow->handle = NULL;
    borrow->log = FL_LOG_SINK_DEFAULT;
    borrow->category = "unknown";
    if (!h) return 1;

    FLLockHandleRegistry();

    /* Compare the opaque value against live entries before dereferencing it. */
    FLLogCHandle current = FLRegisteredHandles;
    while (current && current != h) current = current->next;

    int didBorrow = 0;
    if (current && !current->isDestroying &&
        current->activeCalls < SIZE_MAX) {
        current->activeCalls += 1;
        borrow->handle = current;
        borrow->log = current->log ? current->log : FL_LOG_SINK_DEFAULT;
        borrow->category = current->category ? current->category : "unknown";
        didBorrow = 1;
    }

    FLUnlockHandleRegistry();
    return didBorrow;
}

static void FLReturnHandle(FLLogCHandleBorrow *borrow) {
    if (!borrow || !borrow->handle) return;

    FLLogCHandle h = borrow->handle;
    FLLockHandleRegistry();

    if (h->activeCalls > 0) h->activeCalls -= 1;
    if (h->isDestroying && h->activeCalls == 0) {
        FLSignalHandleRegistry();
    }

    FLUnlockHandleRegistry();
    borrow->handle = NULL;
}

static inline int _is_public(FLLogPrivacy privacy) {
    return privacy == FL_LOG_PRIVACY_PUBLIC;
}

static int FLIsFieldByte(unsigned char byte) {
    return
        (byte >= 'A' && byte <= 'Z') ||
        (byte >= 'a' && byte <= 'z') ||
        (byte >= '0' && byte <= '9') ||
        byte == '.' || byte == '_' || byte == ':' || byte == '-';
}

static int FLIsValidField(const char *value) {
    if (!value) return 0;

    size_t length = strnlen(value, FL_LOG_FIELD_MAX_BYTES + 1);
    if (length == 0 || length > FL_LOG_FIELD_MAX_BYTES) return 0;
    for (size_t index = 0; index < length; index++) {
        if (!FLIsFieldByte((unsigned char)value[index])) return 0;
    }
    return 1;
}

static int FLAppendField(
    char *buffer,
    size_t capacity,
    size_t *length,
    const char *name,
    const char *value
) {
    if (!buffer || !length || !name || !value || *length >= capacity) return 0;

    int written = snprintf(
        buffer + *length,
        capacity - *length,
        "[%s=%s]",
        name,
        value
    );
    if (written < 0 || (size_t)written >= capacity - *length) return 0;
    *length += (size_t)written;
    return 1;
}

static int FLFormatFields(
    char *buffer,
    size_t capacity,
    const FLLogCFields *fields
) {
    if (!buffer || capacity == 0 || !fields ||
        !FLIsValidField(fields->component)) return 0;
    if ((fields->phase && !FLIsValidField(fields->phase)) ||
        (fields->errorCode && !FLIsValidField(fields->errorCode)) ||
        (fields->correlationID && !FLIsValidField(fields->correlationID))) {
        return 0;
    }

    size_t length = 0;
    if (!FLAppendField(
        buffer,
        capacity,
        &length,
        "component",
        fields->component
    )) return 0;
    if (fields->phase && !FLAppendField(
        buffer,
        capacity,
        &length,
        "phase",
        fields->phase
    )) return 0;
    if (fields->errorCode && !FLAppendField(
        buffer,
        capacity,
        &length,
        "error_code",
        fields->errorCode
    )) return 0;
    if (fields->correlationID && !FLAppendField(
        buffer,
        capacity,
        &length,
        "correlation_id",
        fields->correlationID
    )) return 0;

    if (length + 1 >= capacity) return 0;
    buffer[length] = ' ';
    buffer[length + 1] = '\0';
    return 1;
}

static size_t FLFormatStructuredMessage(
    char *buffer,
    size_t capacity,
    const char *category,
    FLLogLevel level,
    const FLLogCFields *fields,
    const char *message
) {
    if (!message || !fields) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }

    char formattedFields[FL_LOG_FIELDS_MAX_BUF] = "";
    if (!FLFormatFields(
        formattedFields,
        sizeof(formattedFields),
        fields
    )) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }

    size_t redactedCapacity = FLLogCRedactMessage(message, NULL, 0);
    if (redactedCapacity == 0) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }

    int prefixLength = snprintf(
        NULL,
        0,
        "[%s] [%s] %s",
        category ? category : "unknown",
        _level_string(level),
        formattedFields
    );
    if (prefixLength < 0 ||
        redactedCapacity > SIZE_MAX - (size_t)prefixLength) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }
    size_t requiredCapacity = (size_t)prefixLength + redactedCapacity;
    if (!buffer || capacity == 0) return requiredCapacity;

    char stackRedacted[FL_LOG_MAX_BUF];
    char *redacted = stackRedacted;
    if (redactedCapacity > sizeof(stackRedacted)) {
        redacted = malloc(redactedCapacity);
        if (!redacted) {
            buffer[0] = '\0';
            return 0;
        }
    }

    size_t returnedCapacity = FLLogCRedactMessage(
        message,
        redacted,
        redactedCapacity > sizeof(stackRedacted)
            ? redactedCapacity
            : sizeof(stackRedacted)
    );
    if (returnedCapacity != redactedCapacity) {
        if (redacted != stackRedacted) free(redacted);
        buffer[0] = '\0';
        return 0;
    }

    int written = snprintf(
        buffer,
        capacity,
        "[%s] [%s] %s%s",
        category ? category : "unknown",
        _level_string(level),
        formattedFields,
        redacted
    );
    if (written < 0 || (size_t)written + 1 != requiredCapacity) {
        if (redacted != stackRedacted) free(redacted);
        buffer[0] = '\0';
        return 0;
    }
    if (redacted != stackRedacted) free(redacted);
    buffer[capacity - 1] = '\0';
    return requiredCapacity;
}

/* These hidden functions are shared by production emission and the C test
 * support target. They intentionally do not appear in the public header. */

FL_INTERNAL unsigned char FLLogCInternalTypeForLevel(FLLogLevel level) {
    return (unsigned char)_type_for_level(level);
}

FL_INTERNAL int FLLogCInternalIsPublic(FLLogPrivacy privacy) {
    return _is_public(privacy);
}

FL_INTERNAL int FLLogCInternalWithHandleBorrow(
    FLLogCHandle h,
    void (*body)(void *),
    void *context
) {
    if (!body) return 0;

    FLLogCHandleBorrow borrow;
    if (!FLBorrowHandle(h, &borrow)) return 0;
    body(context);
    FLReturnHandle(&borrow);
    return 1;
}

FL_INTERNAL int FLLogCInternalFormatMessage(
    char *buf,
    unsigned long size,
    const char *category,
    FLLogLevel level,
    const char *msg
) {
    if (!buf || size == 0 || !msg) return 0;

    char redacted[FL_LOG_MAX_BUF];
    if (FLLogCRedactMessage(msg, redacted, sizeof(redacted)) == 0) return 0;

    int n = snprintf(
        buf,
        size,
        "[%s] [%s] %s",
        category ? category : "unknown",
        _level_string(level),
        redacted
    );

    buf[size - 1] = '\0';
    return n >= 0;
}

FL_INTERNAL int FLLogCInternalVFormatMessage(
    char *buf,
    unsigned long size,
    const char *category,
    FLLogLevel level,
    const char *fmt,
    va_list ap
) {
    if (!buf || size == 0 || !fmt) return 0;

    char message[FL_LOG_MAX_BUF];

    va_list ap_copy;
    va_copy(ap_copy, ap);
    int message_length = vsnprintf(
        message,
        sizeof(message),
        fmt,
        ap_copy
    );
    va_end(ap_copy);

    if (message_length < 0 || message_length >= (int)sizeof(message)) return 0;

    char redacted[FL_LOG_MAX_BUF];
    if (FLLogCRedactMessage(message, redacted, sizeof(redacted)) == 0) return 0;

    int n = snprintf(
        buf,
        size,
        "[%s] [%s] %s",
        category ? category : "unknown",
        _level_string(level),
        redacted
    );

    buf[size - 1] = '\0';
    return n >= 0 && n < (int)size;
}

/* ================= lifecycle ================= */

int FLLogCSetDefaultSubsystem(const char *subsystem) {
    if (!subsystem) return 0;

    char *copy = strdup(subsystem);
    if (!copy) return 0;
    if (pthread_mutex_lock(&FLDefaultSubsystemLock) != 0) {
        free(copy);
        return 0;
    }

    char *previous = FLConfiguredDefaultSubsystem;
    FLConfiguredDefaultSubsystem = copy;
    pthread_mutex_unlock(&FLDefaultSubsystemLock);
    free(previous);
    return 1;
}

size_t FLLogCFormatStructuredMessage(
    const char *category,
    FLLogLevel level,
    const FLLogCFields *fields,
    const char *message,
    char *buffer,
    size_t capacity
) {
    return FLFormatStructuredMessage(
        buffer,
        capacity,
        category,
        level,
        fields,
        message
    );
}

size_t FLLogCGetDefaultSubsystem(char *buffer, size_t capacity) {
    if (pthread_mutex_lock(&FLDefaultSubsystemLock) != 0) return 0;

    const char *subsystem = FLDefaultSubsystemLocked();
    int writtenLength = buffer && capacity > 0
        ? snprintf(buffer, capacity, "%s", subsystem)
        : snprintf(NULL, 0, "%s", subsystem);

    pthread_mutex_unlock(&FLDefaultSubsystemLock);
    return writtenLength < 0 ? 0 : (size_t)writtenLength + 1;
}

FLLogCHandle FLLogCCreate(const char *subsystem, const char *category) {
    char *defaultSubsystem = subsystem ? NULL : FLCopyDefaultSubsystem();
    if (!subsystem && !defaultSubsystem) return NULL;

    const char *sub = subsystem ? subsystem : defaultSubsystem;
    const char *cat = category  ? category  : "Default";

    FLLogCHandle h = (FLLogCHandle)calloc(1, sizeof(*h));
    if (!h) {
        free(defaultSubsystem);
        return NULL;
    }

#if defined(__APPLE__)
    h->log = os_log_create(sub, cat);
#else
    (void)sub;
    /* Keep the category inside one bounded prefix, just like a field. */
    if (!FLIsValidField(cat)) cat = "unknown";
    h->log = FL_LOG_SINK_DEFAULT;
#endif
    free(defaultSubsystem);
    h->category = strdup(cat); /* own it */
    if (!h->category) {
        free(h);
        return NULL;
    }

    FLLockHandleRegistry();
    h->next = FLRegisteredHandles;
    FLRegisteredHandles = h;
    FLUnlockHandleRegistry();

    return h;
}

void FLLogCDestroy(FLLogCHandle h) {
    if (!h) return;

    FLLockHandleRegistry();

    FLLogCHandle *slot = &FLRegisteredHandles;
    while (*slot && *slot != h) slot = &(*slot)->next;
    if (!*slot) {
        FLUnlockHandleRegistry();
        return;
    }

    *slot = h->next;
    h->next = NULL;
    h->isDestroying = 1;
    while (h->activeCalls > 0) {
        FLWaitForHandleRegistryChange();
    }

    FLUnlockHandleRegistry();
    free((void *)h->category);
    free(h);
}

/* ================= core emit ================= */

#if !defined(__APPLE__)
/* The redacted stack buffer may end mid-scalar. Compact it in place, keeping
 * one byte for LF and replacing terminal controls and line breaks with spaces. */
static size_t FLPrepareStderrLine(char *message) {
    const unsigned char *src = (const unsigned char *)message;
    size_t used = 0;
    size_t remaining = strlen(message);
    while (remaining) {
        unsigned char c = *src;
        if ((c >= 0x80 && c < 0xC2) || c > 0xF4) break;
        size_t width = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        if (width > remaining) break;
        for (size_t i = 1; i < width; i++) {
            if ((src[i] & 0xC0) != 0x80) return used;
        }
        /* Reject overlong encodings, surrogates and values above U+10FFFF. */
        if ((c == 0xE0 && src[1] < 0xA0) || (c == 0xED && src[1] >= 0xA0) ||
            (c == 0xF0 && src[1] < 0x90) || (c == 0xF4 && src[1] >= 0x90)) break;
        if (c < 0x20 || c == 0x7F || (c == 0xC2 && src[1] <= 0x9F) ||
            (c == 0xE2 && src[1] == 0x80 && (src[2] == 0xA8 || src[2] == 0xA9))) {
            message[used++] = ' ';
        } else {
            memmove(message + used, src, width);
            used += width;
        }
        src += width;
        remaining -= width;
    }
    return used;
}
#endif

static void FLEmitPrepared(
    fl_log_sink_t log,
    FLLogLevel level,
    FLLogPrivacy privacy,
    char *message
) {
#if defined(__APPLE__)
    if (FLLogCInternalIsPublic(privacy)) {
        os_log_with_type(
            log,
            (os_log_type_t)FLLogCInternalTypeForLevel(level),
            "%{public}s",
            message
        );
    } else {
        os_log_with_type(
            log,
            (os_log_type_t)FLLogCInternalTypeForLevel(level),
            "%{private}s",
            message
        );
    }
#else
    (void)log;
    if (!_is_public(privacy)) {
        /* Never copy any caller-provided part of a private or unknown record. */
        int n = snprintf(message, FL_LOG_MAX_BUF, "[%s] <private>", _level_string(level));
        if (n < 0) return;
    }
    size_t length = FLPrepareStderrLine(message);
    message[length++] = '\n';
    /* Avoid a stdio lock during a handle borrow. Retry only the unwritten tail. */
    while (length > 0) {
        ssize_t n = write(STDERR_FILENO, message, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        message += n;
        length -= (size_t)n;
    }
#endif
}

static void _emit(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const char *msg
) {
    FLLogCHandleBorrow borrow;
    if (!FLBorrowHandle(h, &borrow)) return;

    char buf[FL_LOG_MAX_BUF];
    if (FLLogCInternalFormatMessage(
        buf,
        sizeof(buf),
        borrow.category,
        level,
        msg
    )) {
        FLEmitPrepared(borrow.log, level, privacy, buf);
    }

    FLReturnHandle(&borrow);
}

static void _emit_structured(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const FLLogCFields *fields,
    const char *msg
) {
    FLLogCHandleBorrow borrow;
    if (!FLBorrowHandle(h, &borrow)) return;

    char buf[FL_LOG_MAX_BUF];
    if (FLLogCFormatStructuredMessage(
        borrow.category,
        level,
        fields,
        msg,
        buf,
        sizeof(buf)
    ) != 0) {
        FLEmitPrepared(borrow.log, level, privacy, buf);
    }

    FLReturnHandle(&borrow);
}

/* ================= basic APIs ================= */

void FLLogCInfoH(FLLogCHandle h, const char *msg) {
    _emit(h, FL_LOG_LEVEL_INFO, FL_LOG_PRIVACY_PUBLIC, msg);
}

void FLLogCDebugH(FLLogCHandle h, const char *msg) {
    _emit(h, FL_LOG_LEVEL_DEBUG, FL_LOG_PRIVACY_PUBLIC, msg);
}

void FLLogCWarnH(FLLogCHandle h, const char *msg) {
    _emit(h, FL_LOG_LEVEL_WARN, FL_LOG_PRIVACY_PUBLIC, msg);
}

void FLLogCErrorH(FLLogCHandle h, const char *msg) {
    _emit(h, FL_LOG_LEVEL_ERROR, FL_LOG_PRIVACY_PUBLIC, msg);
}

void FLLogCFaultH(FLLogCHandle h, const char *msg) {
    _emit(h, FL_LOG_LEVEL_FAULT, FL_LOG_PRIVACY_PUBLIC, msg);
}

int FLLogCIsEnabledH(FLLogCHandle h, FLLogLevel level) {
    FLLogCHandleBorrow borrow;
    if (!FLBorrowHandle(h, &borrow)) return 0;
#if defined(__APPLE__)
    int isEnabled = os_log_type_enabled(borrow.log, _type_for_level(level));
#else
    (void)level;
    int isEnabled = 1;
#endif
    FLReturnHandle(&borrow);
    return isEnabled;
}

void FLLogCLogH(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const char *msg
) {
    _emit(h, level, privacy, msg);
}

void FLLogCLogStructuredH(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const FLLogCFields *fields,
    const char *msg
) {
    _emit_structured(h, level, privacy, fields, msg);
}

/* ================= printf APIs ================= */

void FLLogCVLogfH(
    FLLogCHandle h,
    FLLogLevel level,
    const char *fmt,
    va_list ap
) {
    FLLogCVLogfPrivacyH(
        h,
        level,
        FL_LOG_PRIVACY_PUBLIC,
        fmt,
        ap
    );
}

void FLLogCVLogfPrivacyH(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const char *fmt,
    va_list ap
) {
    FLLogCHandleBorrow borrow;
    if (!FLBorrowHandle(h, &borrow)) return;

    char buf[FL_LOG_MAX_BUF];
    if (FLLogCInternalVFormatMessage(
        buf,
        sizeof(buf),
        borrow.category,
        level,
        fmt,
        ap
    )) {
        FLEmitPrepared(borrow.log, level, privacy, buf);
    }

    FLReturnHandle(&borrow);
}

void FLLogCLogfH(
    FLLogCHandle h,
    FLLogLevel level,
    const char *fmt,
    ...
) {
    if (!fmt) return;

    va_list ap;
    va_start(ap, fmt);
    FLLogCVLogfH(h, level, fmt, ap);
    va_end(ap);
}

void FLLogCLogfPrivacyH(
    FLLogCHandle h,
    FLLogLevel level,
    FLLogPrivacy privacy,
    const char *fmt,
    ...
) {
    if (!fmt) return;

    va_list ap;
    va_start(ap, fmt);
    FLLogCVLogfPrivacyH(h, level, privacy, fmt, ap);
    va_end(ap);
}
