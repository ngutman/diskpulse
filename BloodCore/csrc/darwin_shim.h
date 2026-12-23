#ifndef DISKPULSE_DARWIN_SHIM_H
#define DISKPULSE_DARWIN_SHIM_H

#include <stdint.h>
#include <stddef.h>

typedef struct {
    int32_t status;
    int32_t dataless_files;
    int64_t files;
    int64_t allocated_bytes;
    int64_t logical_bytes;
} dp_darwin_shallow_stats_t;

typedef struct {
    int32_t status;
    int32_t dev;
    uint64_t ino;
    uint32_t nlink;
    uint32_t flags;
    int64_t allocated_bytes;
    int64_t logical_bytes;
    int64_t mtime_sec;
    int64_t mtime_nsec;
    int32_t is_dir;
    int32_t is_reg;
    int32_t is_dataless;
    int32_t _pad;
} dp_darwin_stat_t;

typedef struct {
    uint32_t name_offset;
    uint32_t name_len;
    int32_t obj_type;      // 1 = VREG, 2 = VDIR, 5 = VLNK, other
    int32_t dev;
    uint64_t ino;
    uint32_t nlink;
    uint32_t flags;
    int64_t allocated_bytes;
    int64_t logical_bytes;
    int64_t mtime_sec;
} dp_darwin_bulk_entry_t;

int32_t dp_darwin_stat_dir_shallow(const char *path, dp_darwin_shallow_stats_t *out_stats);
int32_t dp_darwin_lstat(const char *path, dp_darwin_stat_t *out_stat);
int32_t dp_darwin_open_dir(const char *path, int32_t expected_dev, int32_t *out_dev, uint64_t *out_ino, int32_t *out_errno);
int32_t dp_darwin_open_dir_at(int32_t parent_fd, const char *name, int32_t expected_dev, int32_t *out_dev, uint64_t *out_ino, int32_t *out_errno);
void dp_darwin_close_fd(int32_t fd);
int32_t dp_darwin_set_iopol_throttle(int32_t enable);

// Worker-local C-allocated bulk reader buffer (zero Blood-side buffer init/zeroing)
uint64_t dp_darwin_worker_buf_create(void);
void dp_darwin_worker_buf_destroy(uint64_t handle);
int32_t dp_darwin_worker_readdir(uint64_t handle, int32_t fd, int32_t *out_errno);
void dp_darwin_worker_get_entry(uint64_t handle, int32_t idx, dp_darwin_bulk_entry_t *out_entry);
int32_t dp_darwin_worker_copy_name(uint64_t handle, int32_t idx, uint8_t *dst, size_t dst_len);

int32_t dp_darwin_active_cpus(void);
int32_t dp_darwin_nofile_limit(void);
uint64_t dp_darwin_alloc_copy(const uint8_t *src, size_t len);
void dp_darwin_free_addr(uint64_t addr);

typedef struct {
    double wall_sec;
    double user_sec;
    double sys_sec;
    double peak_mib;
} dp_darwin_rusage_t;

void dp_darwin_get_timing(dp_darwin_rusage_t *out);

#endif
