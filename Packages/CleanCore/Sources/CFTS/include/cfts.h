#ifndef CFTS_H
#define CFTS_H

#include <stdint.h>
#include <fts.h>
#include <sys/stat.h>

// Swift can't call the fts() family directly because FTSENT contains a
// recursive pointer layout (fts_cycle, fts_parent) that doesn't import
// cleanly. This shim re-exposes the same calls under names Swift can see
// as plain opaque-pointer APIs, with no behavior change.

static inline FTS *cfts_open(char * const *pathArgv, int options) {
    return fts_open(pathArgv, options, NULL);
}

static inline FTSENT *cfts_read(FTS *ftsp) {
    return fts_read(ftsp);
}

static inline int cfts_close(FTS *ftsp) {
    return fts_close(ftsp);
}

static inline const char *cfts_entry_path(const FTSENT *ent) {
    return ent->fts_path;
}

static inline short cfts_entry_info(const FTSENT *ent) {
    return ent->fts_info;
}

// Allocated size (st_blocks * 512 — the `du` convention), not the logical
// st_size: a 100-byte file occupies one filesystem block, a sparse or
// dataless file occupies none. Null-safe: no stat data reads as 0.
static inline off_t cfts_entry_size(const FTSENT *ent) {
    return ent->fts_statp ? (off_t)ent->fts_statp->st_blocks * 512 : 0;
}

static inline time_t cfts_entry_atime(const FTSENT *ent) {
    return ent->fts_statp ? ent->fts_statp->st_atime : 0;
}

static inline time_t cfts_entry_mtime(const FTSENT *ent) {
    return ent->fts_statp ? ent->fts_statp->st_mtime : 0;
}

static inline uint64_t cfts_entry_dev(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_dev : 0;
}

static inline uint64_t cfts_entry_ino(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_ino : 0;
}

static inline uint32_t cfts_entry_nlink(const FTSENT *ent) {
    return ent->fts_statp ? (uint32_t)ent->fts_statp->st_nlink : 0;
}

static inline uint64_t cfts_entry_blocks(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_blocks : 0;
}

static inline uint32_t cfts_entry_flags(const FTSENT *ent) {
    return ent->fts_statp ? (uint32_t)ent->fts_statp->st_flags : 0;
}

static inline int64_t cfts_entry_mtime_ns(const FTSENT *ent) {
    if (!ent->fts_statp) return 0;
    return (int64_t)ent->fts_statp->st_mtimespec.tv_sec * 1000000000
         + (int64_t)ent->fts_statp->st_mtimespec.tv_nsec;
}

#endif /* CFTS_H */
