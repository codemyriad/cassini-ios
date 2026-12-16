#pragma once
#include <stddef.h>
#include <stdint.h>
typedef struct ZirmetoVAD ZirmetoVAD;
ZirmetoVAD *zirmeto_vad_create(const char *model, char *error, size_t capacity);
int zirmeto_vad_probability(ZirmetoVAD *, const float *, float *, char *, size_t);
// Serialized Silero recurrent state followed by its 64-sample input context.
#define ZIRMETO_VAD_STATE_FLOATS 320
void zirmeto_vad_save(const ZirmetoVAD *, float state[ZIRMETO_VAD_STATE_FLOATS]);
void zirmeto_vad_restore(ZirmetoVAD *, const float state[ZIRMETO_VAD_STATE_FLOATS]);
void zirmeto_vad_reset(ZirmetoVAD *);
void zirmeto_vad_destroy(ZirmetoVAD *);
void zirmeto_whistle_fir(const float *, const float *, int64_t, int64_t, int64_t, float *, size_t);
