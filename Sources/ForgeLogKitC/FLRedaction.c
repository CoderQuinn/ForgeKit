#if !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "FLLogC.h"

#include <ctype.h>
#include <stdint.h>
#include <string.h>

#ifndef FL_LOG_MAX_INPUT_BYTES
#define FL_LOG_MAX_INPUT_BYTES 65536
#endif

typedef struct {
    char *buffer;
    size_t capacity;
    size_t count;
    int overflowed;
} FLRedactionWriter;

typedef enum {
    FL_REDACT_TOKEN_VALUE,
    FL_REDACT_LINE_VALUE,
} FLSensitiveValueKind;

typedef struct {
    const char *name;
    size_t length;
    FLSensitiveValueKind valueKind;
} FLSensitiveField;

#define FL_FIELD(name, kind) { name, sizeof(name) - 1, kind }

static const FLSensitiveField FLSensitiveFields[] = {
    FL_FIELD("proxy-authorization", FL_REDACT_LINE_VALUE),
    FL_FIELD("refresh_token", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("access_token", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("authorization", FL_REDACT_LINE_VALUE),
    FL_FIELD("set-cookie", FL_REDACT_LINE_VALUE),
    FL_FIELD("private_key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("private-key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("privatekey", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("preshared_key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("preshared-key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("presharedkey", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("header_protection_key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("header-protection-key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("headerprotectionkey", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("proxy_url", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("x-api-key", FL_REDACT_LINE_VALUE),
    FL_FIELD("password", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("api_key", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("passwd", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("apikey", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("cookie", FL_REDACT_LINE_VALUE),
    FL_FIELD("secret", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("token", FL_REDACT_TOKEN_VALUE),
    FL_FIELD("pwd", FL_REDACT_TOKEN_VALUE),
};

static const char FLRedactedValue[] = "<redacted>";
static const char FLRedactedPrivateKey[] = "<redacted-private-key>";

static int FLIsNameCharacter(char character) {
    unsigned char value = (unsigned char)character;
    return isalnum(value) || character == '_' || character == '-';
}

static int FLIsValueDelimiter(char character) {
    unsigned char value = (unsigned char)character;
    return isspace(value) || character == ',' || character == ';' ||
        character == '&' || character == ']' || character == '}';
}

static int FLEqualsIgnoringCase(
    const char *input,
    size_t inputLength,
    size_t index,
    const char *expected,
    size_t expectedLength
) {
    if (expectedLength > inputLength - index) return 0;

    for (size_t offset = 0; offset < expectedLength; offset++) {
        unsigned char actual = (unsigned char)input[index + offset];
        unsigned char wanted = (unsigned char)expected[offset];
        if (tolower(actual) != tolower(wanted)) return 0;
    }
    return 1;
}

static void FLAppend(
    FLRedactionWriter *writer,
    const char *bytes,
    size_t length
) {
    if (writer->overflowed) return;
    if (length > SIZE_MAX - writer->count) {
        writer->overflowed = 1;
        return;
    }

    if (writer->buffer && writer->capacity > 0 &&
        writer->count < writer->capacity - 1) {
        size_t writable = writer->capacity - 1 - writer->count;
        if (writable > length) writable = length;
        for (size_t offset = 0; offset < writable; offset++) {
            writer->buffer[writer->count + offset] = bytes[offset];
        }
    }
    writer->count += length;
}

typedef struct {
    size_t start;
    size_t lastAt;
} FLUserinfoRange;

static size_t FLFieldValueEnd(
    const char *input, size_t inputLength, size_t cursor, char quote,
    FLSensitiveValueKind kind
) {
    if (quote) {
        int escaped = 0;
        while (cursor < inputLength) {
            char character = input[cursor];
            if (!escaped && character == quote) break;
            escaped = !escaped && character == '\\';
            if (character != '\\') escaped = 0;
            cursor++;
        }
    } else if (kind == FL_REDACT_LINE_VALUE) {
        while (cursor < inputLength && input[cursor] != '\r' &&
               input[cursor] != '\n') cursor++;
    } else {
        while (cursor < inputLength && !FLIsValueDelimiter(input[cursor])) {
            cursor++;
        }
    }
    return cursor;
}

static const FLSensitiveField *FLMatchSensitiveField(
    const char *input,
    size_t inputLength,
    size_t index,
    size_t *replacementStart,
    size_t *replacementEnd,
    char *valueQuote
) {
    if (index > 0 && FLIsNameCharacter(input[index - 1])) return NULL;

    for (size_t fieldIndex = 0;
         fieldIndex < sizeof(FLSensitiveFields) / sizeof(FLSensitiveFields[0]);
         fieldIndex++) {
        const FLSensitiveField *field = &FLSensitiveFields[fieldIndex];
        if (!FLEqualsIgnoringCase(
            input,
            inputLength,
            index,
            field->name,
            field->length
        )) continue;

        size_t cursor = index + field->length;
        if (cursor < inputLength && FLIsNameCharacter(input[cursor])) continue;
        int isQuotedJSONKey = index > 0 && input[index - 1] == '"' &&
            cursor < inputLength && input[cursor] == '"';
        if (cursor < inputLength &&
            (input[cursor] == '\'' || input[cursor] == '"')) cursor++;
        int crossedKeyLine = 0;
        while (cursor < inputLength && isspace((unsigned char)input[cursor])) {
            if (input[cursor] == '\r' || input[cursor] == '\n') {
                if (!isQuotedJSONKey) break;
                crossedKeyLine = 1;
            }
            cursor++;
        }
        if (cursor >= inputLength ||
            (input[cursor] != '=' && input[cursor] != ':')) continue;
        char delimiter = input[cursor];
        if (crossedKeyLine && delimiter != ':') continue;

        cursor++;
        while (cursor < inputLength && isspace((unsigned char)input[cursor]) &&
               ((isQuotedJSONKey && delimiter == ':') ||
                (input[cursor] != '\r' && input[cursor] != '\n'))) cursor++;

        char quote = 0;
        if (cursor < inputLength &&
            (input[cursor] == '\'' || input[cursor] == '"')) {
            quote = input[cursor];
            cursor++;
        }
        *replacementStart = cursor;

        *valueQuote = quote;
        cursor = FLFieldValueEnd(input, inputLength, cursor, quote, field->valueKind);
        *replacementEnd = cursor;
        return field;
    }
    return NULL;
}

static const FLSensitiveField *FLMatchSensitiveFieldAt(
    const char *input,
    size_t length,
    size_t cursor,
    size_t *valueStart,
    size_t *valueEnd,
    char *valueQuote
) {
    if (cursor >= length) return NULL;
    char ch = input[cursor];
    if (ch == '\'' || ch == '"') {
        size_t before = cursor;
        while (before > 0 && isblank((unsigned char)input[before - 1])) before--;
        if (before > 0 && (input[before - 1] == '=' || input[before - 1] == ':')) {
            return NULL;
        }
        size_t key = cursor + 1;
        if (key >= length || !FLIsNameCharacter(input[key])) return NULL;
        const FLSensitiveField *field = FLMatchSensitiveField(
            input, length, key, valueStart, valueEnd, valueQuote
        );
        if (!field || key + field->length >= length ||
            input[key + field->length] != ch) {
            return NULL;
        }
        return field;
    }
    return FLMatchSensitiveField(
        input, length, cursor, valueStart, valueEnd, valueQuote
    );
}

static int FLContainsWhitespace(const char *input, size_t start, size_t end) {
    for (size_t i = start; i < end; i++) {
        if (isspace((unsigned char)input[i])) return 1;
    }
    return 0;
}

static size_t FLURLQuotedEnd(
    const char *input, size_t length, size_t cursor, char quote
) {
    int escaped = 0;
    while (cursor < length) {
        char character = input[cursor];
        if (isspace((unsigned char)character)) break;
        if (!escaped && character == quote) break;
        escaped = !escaped && character == '\\';
        if (character != '\\') escaped = 0;
        cursor++;
    }
    return cursor;
}

static int FLMatchCredentialURL(
    const char *input,
    size_t inputLength,
    size_t index,
    size_t *replacementStart,
    size_t *replacementEnd
) {
    if (!isalpha((unsigned char)input[index]) ||
        (index > 0 && FLIsNameCharacter(input[index - 1]))) return 0;

    size_t cursor = index + 1;
    while (cursor < inputLength) {
        unsigned char value = (unsigned char)input[cursor];
        if (!(isalnum(value) || input[cursor] == '+' || input[cursor] == '-' ||
              input[cursor] == '.')) break;
        cursor++;
    }
    if (cursor + 3 > inputLength || input[cursor] != ':' ||
        input[cursor + 1] != '/' || input[cursor + 2] != '/') return 0;

    size_t authorityStart = cursor + 3;
    size_t lastAt = authorityStart;
    cursor = authorityStart;
    while (cursor < inputLength) {
        char character = input[cursor];
        if (character == '@') lastAt = cursor;
        // RFC 3986 §3.2.1 permits every sub-delim, including ',', ';' and
        // ')'. Stop at an authority boundary or enclosing log syntax instead.
        if (isspace((unsigned char)character) || character == '/' ||
            character == '?' || character == '#' || character == '[' ||
            character == ']' || character == '"' || character == '<' ||
            character == '>' || character == '{' || character == '}') break;
        cursor++;
    }
    if (lastAt == authorityStart) return 0;
    *replacementStart = authorityStart;
    *replacementEnd = lastAt;
    return 1;
}

static size_t FLClampTokenEnd(
    const char *input, size_t length, size_t start, size_t tokenEnd
) {
    for (size_t cursor = start; cursor < tokenEnd; cursor++) {
        if (input[cursor] != '\'' && input[cursor] != '"' &&
            cursor > 0 && FLIsNameCharacter(input[cursor - 1])) continue;
        size_t valueStart, valueEnd;
        char valueQuote;
        if (!FLMatchSensitiveFieldAt(
            input, length, cursor, &valueStart, &valueEnd, &valueQuote
        )) continue;
        size_t actualEnd = valueQuote && valueEnd < length ? valueEnd + 1 : valueEnd;
        if (actualEnd > tokenEnd) return cursor;
        cursor = actualEnd > cursor ? actualEnd - 1 : cursor;
    }
    return tokenEnd;
}

// A log field may look like part of userinfo. Mask the ambiguous prefix
// and let the outer scanner consume the entire field, including any bytes
// after '@'. Only split if the field actually spans the final '@'.
static size_t FLAdjacentFieldBoundary(
    const char *input, size_t length, FLUserinfoRange range, size_t *coveredEnd
) {
    size_t chainStart = range.lastAt;
    size_t minNext = range.lastAt;
    size_t maxNext = range.lastAt;
    *coveredEnd = range.lastAt;

    size_t startValue, startEnd;
    char startQuote;
    const FLSensitiveField *startField = FLMatchSensitiveFieldAt(
        input, length, range.start, &startValue, &startEnd, &startQuote
    );
    if (startField && startValue <= range.lastAt) {
        if (!startQuote && startField->valueKind == FL_REDACT_TOKEN_VALUE &&
            range.lastAt < startEnd) {
            startEnd = FLClampTokenEnd(input, length, range.lastAt + 1, startEnd);
        }
        if (range.lastAt < startEnd) {
            *coveredEnd = startQuote && startEnd < length ? startEnd + 1 : startEnd;
            return range.start;
        }
    }

    for (size_t i = range.start; i < range.lastAt; i++) {
        if (FLIsNameCharacter(input[i])) continue;
        size_t key = i + 1;
        if (key >= range.lastAt) continue;
        size_t valueStart, valueEnd;
        char quote;
        const FLSensitiveField *field = FLMatchSensitiveFieldAt(
            input, length, key, &valueStart, &valueEnd, &quote
        );
        if (!field || valueStart > range.lastAt) continue;
        if (!quote && field->valueKind == FL_REDACT_TOKEN_VALUE &&
            range.lastAt < valueEnd) {
            valueEnd = FLClampTokenEnd(input, length, range.lastAt + 1, valueEnd);
        }
        if (i < minNext || i > maxNext) {
            chainStart = i > range.start && input[i - 1] == ')' ? i - 1 : i;
        }
        if (range.lastAt < valueEnd) {
            *coveredEnd = valueEnd;
            if (quote && valueEnd < length) (*coveredEnd)++;
            return chainStart;
        }
        // Preserve adjacent keys only if no unmasked bytes separate values.
        minNext = valueEnd;
        maxNext = quote && valueEnd < length ? valueEnd + 1 : valueEnd;
        i = minNext - 1;
    }
    return range.lastAt;
}

static int FLCanSplitSingleQuotedURL(
    const char *input,
    size_t length,
    FLUserinfoRange range,
    size_t end,
    size_t stop,
    int brokeAtField
) {
    size_t cursor = end + 1;
    if (cursor >= length || !FLIsValueDelimiter(input[cursor])) return 0;

    int inURLTail = 0;
    for (size_t i = range.lastAt + 1; i < stop; i++) {
        if (input[i] == '/' || input[i] == '?' || input[i] == '#') {
            inURLTail = 1;
            break;
        }
    }

    int seenCoveredAt = 0;
    int hasColon = 0;
    size_t lastCoveredAt = range.start;
    for (size_t i = range.start; i < end; i++) {
        if (input[i] == '@') {
            seenCoveredAt = 1;
            lastCoveredAt = i;
        } else if (input[i] == ':' && !seenCoveredAt) {
            hasColon = 1;
        }
    }
    int hasInvalidHostColon = 0;
    if (seenCoveredAt) {
        for (size_t i = lastCoveredAt + 1; i < end; i++) {
            if (input[i] != ':') continue;
            if (i == lastCoveredAt + 1 || i + 1 >= end) {
                hasInvalidHostColon = 1;
                break;
            }
            for (size_t j = i + 1; j < end; j++) {
                if (!isdigit((unsigned char)input[j])) {
                    hasInvalidHostColon = 1;
                    break;
                }
            }
            break;
        }
    }
    int hasOpenPassword = (hasColon && !seenCoveredAt) || hasInvalidHostColon;
    if (hasOpenPassword && (brokeAtField || inURLTail)) return 0;

    size_t limit = stop > range.lastAt ? stop : range.lastAt + 1;
    size_t afterQuotedField = 0;
    for (size_t i = cursor; i < limit; i++) {
        if (input[i] == '@') return 0;

        int atBoundary = i == cursor || i == afterQuotedField ||
            FLIsValueDelimiter(input[i - 1]);
        if (atBoundary || !FLIsNameCharacter(input[i - 1])) {
            size_t valueStart, valueEnd;
            char quote;
            if (FLMatchSensitiveFieldAt(
                input, length, i, &valueStart, &valueEnd, &quote
            ) && valueStart <= limit) {
                size_t actualEnd = quote && valueEnd < length ? valueEnd + 1 : valueEnd;
                int hasAt = 0;
                for (size_t j = valueStart; j < actualEnd && j <= range.lastAt; j++) {
                    if (input[j] == '@') {
                        hasAt = 1;
                        break;
                    }
                }
                if (actualEnd <= range.lastAt) {
                    for (size_t j = i; j < actualEnd; j++) {
                        if (input[j] == ':') {
                            hasOpenPassword = 1;
                            break;
                        }
                    }
                }
                if (!atBoundary) {
                    if (hasAt || hasOpenPassword ||
                        (i < stop && seenCoveredAt &&
                         (brokeAtField || inURLTail))) {
                        return 0;
                    }
                } else {
                    if (hasOpenPassword && (brokeAtField || inURLTail)) {
                        return 0;
                    }
                    if (hasAt) seenCoveredAt = 1;
                    if (quote) afterQuotedField = actualEnd;
                    if (actualEnd >= limit) return seenCoveredAt;
                }
                i = actualEnd > i ? actualEnd - 1 : i;
                continue;
            }
        }

        if (i < range.lastAt && input[i] == ':') {
            hasOpenPassword = 1;
        }
        if (FLIsValueDelimiter(input[i])) continue;
        if (hasOpenPassword ||
            (i < stop && seenCoveredAt && (brokeAtField || inURLTail))) {
            return 0;
        }
    }
    return seenCoveredAt;
}

static int FLClosesSingleQuotedURL(
    const char *input,
    size_t length,
    size_t cursor,
    int hasPendingLineField
) {
    if (cursor + 1 == length) return 1;
    char next = input[cursor + 1];
    if (!FLIsValueDelimiter(next)) return 0;
    if (!hasPendingLineField) return 1;
    if (next == ';' || next == '&' || isblank((unsigned char)next)) return 0;
    if (next == ',' && cursor + 2 < length &&
        isspace((unsigned char)input[cursor + 2])) {
        return 0;
    }
    return 1;
}

static void FLScanURLTailSpan(
    const char *input,
    size_t start,
    size_t end,
    int *enteredURLTail,
    int *inQueryOrFragment
) {
    for (size_t i = start; i < end; i++) {
        char ch = input[i];
        if (ch == '/' || ch == '?' || ch == '#') {
            *enteredURLTail = 1;
            if (ch == '?' || ch == '#') *inQueryOrFragment = 1;
        } else if (*inQueryOrFragment && (ch == ';' || ch == ',')) {
            *inQueryOrFragment = 0;
        }
    }
}

// An apostrophe in userinfo may also close a log field. Try the latter
// interpretation through the adjacent assignments, including ordinary keys.
// Quotes belonging to those keys and values cannot close the outer URL, and
// URL syntax never crosses whitespace or swallows a matched full-line field.
// A remaining apostrophe after '@' instead belongs to the enclosing field.
static size_t FLSingleQuotedURLEnd(
    const char *input, size_t length, FLUserinfoRange range, size_t end
) {
    size_t lastAt = range.lastAt;
    size_t cursor = end + 1;
    size_t afterQuotedField = 0;
    int enteredURLTail = 0;
    int leftURL = 0;
    int inBracketHost = 0;
    int inQueryOrFragment = 0;
    int brokeAtField = 0;
    int hasPendingLineField = 0;
    size_t pendingLineFieldStop = 0;

    while (cursor < length) {
        char ch = input[cursor];
        if (isspace((unsigned char)ch)) break;
        if (ch == '\\' && cursor + 1 < length) {
            if (isspace((unsigned char)input[cursor + 1])) {
                cursor++;
                break;
            }
            cursor += 2;
            continue;
        }
        if (cursor > lastAt) {
            int closedBracketHost = 0;
            if (!enteredURLTail && !leftURL) {
                if (cursor == lastAt + 1 && ch == '[') {
                    inBracketHost = 1;
                } else if (inBracketHost && ch == ']') {
                    inBracketHost = 0;
                    closedBracketHost = 1;
                }
            }
            if (!leftURL && (ch == '/' || ch == '?' || ch == '#')) {
                enteredURLTail = 1;
                if (ch == '?' || ch == '#') inQueryOrFragment = 1;
            } else if (!enteredURLTail && !leftURL && !inBracketHost &&
                       !closedBracketHost &&
                       (cursor == afterQuotedField || FLIsValueDelimiter(ch))) {
                leftURL = 1;
            } else if (inQueryOrFragment && (ch == ';' || ch == ',')) {
                inQueryOrFragment = 0;
            }
        }

        int atFieldBoundary = cursor == end + 1 || cursor == afterQuotedField ||
            FLIsValueDelimiter(input[cursor - 1]);
        size_t valueStart, valueEnd;
        char valueQuote;
        const FLSensitiveField *field = FLMatchSensitiveFieldAt(
            input, length, cursor, &valueStart, &valueEnd, &valueQuote
        );
        if (field) {
            size_t fieldStop = cursor > end + 1 &&
                FLIsValueDelimiter(input[cursor - 1]) ? cursor - 1 : cursor;
            if (field->valueKind == FL_REDACT_LINE_VALUE && !valueQuote &&
                atFieldBoundary && !inQueryOrFragment) {
                cursor = fieldStop;
                brokeAtField = 1;
                break;
            }
            if (valueQuote) {
                size_t actualEnd = valueEnd < length ? valueEnd + 1 : valueEnd;
                if (FLContainsWhitespace(input, cursor, actualEnd)) {
                    cursor = fieldStop;
                    brokeAtField = 1;
                    break;
                }
                if (valueEnd == length) return length;
                if (!leftURL && actualEnd > lastAt) {
                    size_t scanStart = cursor > lastAt ? cursor : lastAt + 1;
                    FLScanURLTailSpan(
                        input,
                        scanStart,
                        valueEnd,
                        &enteredURLTail,
                        &inQueryOrFragment
                    );
                }
                inQueryOrFragment = 0;
                afterQuotedField = actualEnd;
                cursor = actualEnd;
                continue;
            }
            if (FLContainsWhitespace(input, cursor, valueStart)) {
                cursor = fieldStop;
                brokeAtField = 1;
                break;
            }
            if (field->valueKind == FL_REDACT_LINE_VALUE &&
                !hasPendingLineField) {
                hasPendingLineField = 1;
                pendingLineFieldStop = fieldStop;
            }
            cursor = valueStart;
            continue;
        }

        if (ch != '\'' && ch != '"') {
            cursor++;
            continue;
        }

        // Bare flags, empty fields and arbitrary separators don't end the
        // search. Classify each quote locally instead of requiring a chain
        // of assignments up to the final '@'.
        size_t before = cursor;
        while (before > end + 1 && isblank((unsigned char)input[before - 1])) before--;
        int value = input[before - 1] == '=' || input[before - 1] == ':';
        if (value || ch == '"' || !FLIsNameCharacter(input[cursor - 1])) {
            size_t close = FLURLQuotedEnd(input, length, cursor + 1, ch);
            if (close < length && isspace((unsigned char)input[close])) {
                if (!value && ch == '\'' && cursor > lastAt &&
                    FLClosesSingleQuotedURL(
                        input, length, cursor, hasPendingLineField
                    )) {
                    return cursor;
                }
                cursor = close;
                break;
            }
            if (close == length && (value || ch == '"')) return length;
            size_t after = close < length ? close + 1 : length;
            while (after < length && isblank((unsigned char)input[after])) after++;
            int key = after < length && (input[after] == '=' || input[after] == ':');
            int paired = close < length &&
                (close + 1 == length || FLIsValueDelimiter(input[close + 1]));
            if (value || ch == '"' || key || paired) {
                size_t nextCursor = close < length ? close + 1 : length;
                if (!leftURL && close > lastAt) {
                    size_t scanStart = cursor > lastAt ? cursor + 1 : lastAt + 1;
                    FLScanURLTailSpan(
                        input,
                        scanStart,
                        close,
                        &enteredURLTail,
                        &inQueryOrFragment
                    );
                }
                if (value && ch == '\'') inQueryOrFragment = 0;
                if (close < length) afterQuotedField = nextCursor;
                cursor = nextCursor;
                continue;
            }
        }
        if (cursor > lastAt && ch == '\'') {
            if (FLClosesSingleQuotedURL(
                input, length, cursor, hasPendingLineField
            )) {
                return cursor;
            }
            if (hasPendingLineField && cursor + 1 < length &&
                FLIsValueDelimiter(input[cursor + 1])) {
                cursor = pendingLineFieldStop;
                brokeAtField = 1;
                break;
            }
        }
        cursor++;
    }
    if (hasPendingLineField && (brokeAtField || cursor < length)) {
        cursor = pendingLineFieldStop;
        brokeAtField = 1;
    }
    return FLCanSplitSingleQuotedURL(
        input, length, range, end, cursor, brokeAtField
    ) ? end : cursor;
}

// Field syntax establishes a minimum extent. URL parsing may extend it but
// must never expose bytes already covered by the enclosing field.
static size_t FLExtendFieldForURL(
    const char *input,
    size_t length,
    size_t index,
    size_t start,
    size_t end,
    char quote,
    FLSensitiveValueKind kind
) {
    if (start == length || end == length || quote == '"' ||
        (!quote && kind == FL_REDACT_LINE_VALUE)) {
        return end;
    }
    FLUserinfoRange range;
    size_t urlStart = input[start] == '/' ? index : start;
    if (!FLMatchCredentialURL(input, length, urlStart, &range.start, &range.lastAt)) {
        return quote ? end : FLClampTokenEnd(input, length, start + 1, end);
    }

    if (quote) {
        if (end > range.lastAt) return end;
        return FLSingleQuotedURLEnd(input, length, range, end);
    }

    size_t tokenEnd = FLFieldValueEnd(input, length, range.lastAt, 0, FL_REDACT_TOKEN_VALUE);
    size_t coveredEnd;
    size_t boundary = FLAdjacentFieldBoundary(input, length, range, &coveredEnd);
    size_t clampStart = boundary < range.lastAt ? coveredEnd : range.lastAt + 1;
    tokenEnd = FLClampTokenEnd(input, length, clampStart, tokenEnd);
    if (boundary >= end && boundary < range.lastAt &&
        FLIsValueDelimiter(input[boundary]) && coveredEnd >= tokenEnd) {
        return boundary;
    }
    if (coveredEnd > tokenEnd) tokenEnd = coveredEnd;
    return tokenEnd;
}

static const char *FLFindBytes(
    const char *input,
    size_t inputLength,
    const char *expected,
    size_t expectedLength
) {
    if (expectedLength > inputLength) return NULL;
    size_t finalIndex = inputLength - expectedLength;
    for (size_t index = 0; index <= finalIndex; index++) {
        if (memcmp(input + index, expected, expectedLength) == 0) {
            return input + index;
        }
    }
    return NULL;
}

static int FLMatchPrivateKey(
    const char *input,
    size_t inputLength,
    size_t index,
    size_t *replacementEnd
) {
    static const char beginMarker[] = "-----BEGIN ";
    static const char privateKeyMarker[] = "PRIVATE KEY-----";
    static const char endMarker[] = "-----END ";

    if (!FLEqualsIgnoringCase(
        input,
        inputLength,
        index,
        beginMarker,
        sizeof(beginMarker) - 1
    )) return 0;

    size_t lineEnd = index;
    while (lineEnd < inputLength && input[lineEnd] != '\r' &&
           input[lineEnd] != '\n') lineEnd++;
    if (!FLFindBytes(
        input + index,
        lineEnd - index,
        privateKeyMarker,
        sizeof(privateKeyMarker) - 1
    )) return 0;

    const char *end = FLFindBytes(
        input + lineEnd,
        inputLength - lineEnd,
        endMarker,
        sizeof(endMarker) - 1
    );
    if (!end) {
        *replacementEnd = inputLength;
        return 1;
    }

    size_t endOffset = (size_t)(end - input);
    const char *endLabel = FLFindBytes(
        input + endOffset,
        inputLength - endOffset,
        privateKeyMarker,
        sizeof(privateKeyMarker) - 1
    );
    *replacementEnd = endLabel
        ? (size_t)(endLabel - input) + sizeof(privateKeyMarker) - 1
        : inputLength;
    return 1;
}

size_t FLLogCRedactMessage(
    const char *message,
    char *buffer,
    size_t capacity
) {
    if (!message) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }

    size_t inputLength = strnlen(message, FL_LOG_MAX_INPUT_BYTES);
    if (inputLength == FL_LOG_MAX_INPUT_BYTES) {
        if (buffer && capacity > 0) buffer[0] = '\0';
        return 0;
    }
    FLRedactionWriter writer = { buffer, capacity, 0, 0 };
    size_t copyStart = 0;
    size_t index = 0;

    while (index < inputLength) {
        size_t replacementStart = 0;
        size_t replacementEnd = 0;
        char quote;
        const char *replacement = FLRedactedValue;
        size_t replacementLength = sizeof(FLRedactedValue) - 1;

        const FLSensitiveField *field;
        if (FLMatchPrivateKey(message, inputLength, index, &replacementEnd)) {
            replacementStart = index;
            replacement = FLRedactedPrivateKey;
            replacementLength = sizeof(FLRedactedPrivateKey) - 1;
        } else if ((field = FLMatchSensitiveField(
            message, inputLength, index, &replacementStart, &replacementEnd, &quote
        )) != NULL) {
            replacementEnd = FLExtendFieldForURL(
                message,
                inputLength,
                index,
                replacementStart,
                replacementEnd,
                quote,
                field->valueKind
            );
        } else {
            FLUserinfoRange userinfo;
            if (!FLMatchCredentialURL(
                message, inputLength, index, &userinfo.start, &userinfo.lastAt
            )) {
                index++;
                continue;
            }
            replacementStart = userinfo.start;
            size_t coveredEnd;
            replacementEnd = FLAdjacentFieldBoundary(
                message, inputLength, userinfo, &coveredEnd
            );
            if (replacementEnd == replacementStart) {
                replacementEnd = coveredEnd;
            }
        }

        FLAppend(&writer, message + copyStart, replacementStart - copyStart);
        FLAppend(&writer, replacement, replacementLength);
        index = replacementEnd;
        copyStart = replacementEnd;
    }

    FLAppend(&writer, message + copyStart, inputLength - copyStart);
    if (buffer && capacity > 0) {
        size_t terminator = writer.count < capacity ? writer.count : capacity - 1;
        buffer[terminator] = '\0';
    }
    if (writer.overflowed || writer.count == SIZE_MAX) return 0;
    return writer.count + 1;
}
