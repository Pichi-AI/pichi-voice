#ifndef PICHI_RUSSIAN_MORPHOLOGY_H
#define PICHI_RUSSIAN_MORPHOLOGY_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
// Returns 1 for a complete paradigm, 0 for an unknown word, or a negative error.
// A negative result never represents a usable partial paradigm. Output is a
// sequence of UTF-8, NUL-terminated words; written includes all terminators.
int pichi_russian_word_forms(const char *word, size_t word_length,
                            char *output, size_t capacity,
                            size_t *written, size_t *form_count);
// Takes a word in small letters. Returns 1 when the dictionary lists it in any form,
// 2 when it lists it with capital letters only (a name or an abbreviation), 0 when it
// does not list it, or a negative error. A lookup only: no paradigm is built.
int pichi_russian_word_known(const char *word, size_t word_length);
// Takes the beginning of a word in small letters. Returns 1 when the dictionary lists a word that goes on
// after it, 0 when none does, or a negative error.
int pichi_russian_word_begins(const char *beginning, size_t beginning_length);
#ifdef __cplusplus
}
#endif
#endif
