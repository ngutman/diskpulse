#include "darwin_shim.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

#define DP_RAW_BUF_LEN   (128 * 1024)
#define DP_NAME_BUF_LEN  (256 * 1024)
#define DP_MAX_ENTRIES   4096

typedef struct {
    uint8_t raw_buf[DP_RAW_BUF_LEN];
    uint8_t name_buf[DP_NAME_BUF_LEN];
    dp_darwin_bulk_entry_t entries[DP_MAX_ENTRIES];
    int32_t count;
} dp_worker_buf_t;

int32_t dp_darwin_stat_dir_shallow(const char *path, dp_darwin_shallow_stats_t *out_stats) {
    if (!path || !out_stats) {
        errno = EINVAL;
        return -1;
    }
    memset(out_stats, 0, sizeof(*out_stats));

    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        out_stats->status = errno;
        return -1;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS;
    al.fileattr = ATTR_FILE_DATALENGTH | ATTR_FILE_ALLOCSIZE;

    uint8_t buf[32 * 1024];
    for (;;) {
        int count = getattrlistbulk(fd, &al, buf, sizeof(buf), 0);
        if (count < 0) {
            if (errno == EINTR) continue;
            int saved = errno;
            close(fd);
            out_stats->status = saved;
            return -1;
        }
        if (count == 0) break;

        uint8_t *cursor = buf;
        for (int i = 0; i < count; i++) {
            uint32_t entry_len = 0;
            memcpy(&entry_len, cursor, sizeof(entry_len));
            uint8_t *field = cursor + sizeof(uint32_t);
            cursor += entry_len;

            attribute_set_t returned;
            memcpy(&returned, field, sizeof(returned));
            field += sizeof(returned);

            if (returned.commonattr & ATTR_CMN_ERROR) {
                uint32_t entry_err = 0;
                memcpy(&entry_err, field, sizeof(entry_err));
                field += sizeof(entry_err);
                if (entry_err != 0) continue;
            }
            if (returned.commonattr & ATTR_CMN_NAME) {
                field += sizeof(attrreference_t);
            }
            fsobj_type_t obj_type = VNON;
            if (returned.commonattr & ATTR_CMN_OBJTYPE) {
                memcpy(&obj_type, field, sizeof(obj_type));
                field += sizeof(obj_type);
            }
            uint32_t flags = 0;
            if (returned.commonattr & ATTR_CMN_FLAGS) {
                memcpy(&flags, field, sizeof(flags));
                field += sizeof(flags);
            }
            if (obj_type != VREG) continue;

            off_t alloc = 0;
            if (returned.fileattr & ATTR_FILE_ALLOCSIZE) {
                memcpy(&alloc, field, sizeof(alloc));
                field += sizeof(alloc);
            }
            off_t logical = 0;
            if (returned.fileattr & ATTR_FILE_DATALENGTH) {
                memcpy(&logical, field, sizeof(logical));
                field += sizeof(logical);
            }
            if (flags & SF_DATALESS) {
                out_stats->dataless_files += 1;
                continue;
            }
            out_stats->files += 1;
            out_stats->allocated_bytes += (int64_t)alloc;
            out_stats->logical_bytes += (int64_t)logical;
        }
    }

    close(fd);
    out_stats->status = 0;
    return 0;
}

int32_t dp_darwin_lstat(const char *path, dp_darwin_stat_t *out_stat) {
    if (!path || !out_stat) {
        errno = EINVAL;
        return -1;
    }
    memset(out_stat, 0, sizeof(*out_stat));
    struct stat st;
    int rc;
#ifdef O_NOFOLLOW_ANY
    // Resolve /var -> /private/var and /tmp -> /private/tmp symlinks, then reject any user symlink component.
    char resolved[4096];
    const char *check_path = path;
    if (strncmp(path, "/var/", 5) == 0 && strlen(path) + 8 < sizeof(resolved)) {
        snprintf(resolved, sizeof(resolved), "/private%s", path);
        check_path = resolved;
    } else if (strncmp(path, "/tmp/", 5) == 0 && strlen(path) + 8 < sizeof(resolved)) {
        snprintf(resolved, sizeof(resolved), "/private%s", path);
        check_path = resolved;
    }
    int fd;
    do {
        fd = open(check_path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd >= 0) {
        do {
            rc = fstat(fd, &st);
        } while (rc < 0 && errno == EINTR);
        close(fd);
    } else if (errno == ELOOP) {
        out_stat->status = ELOOP;
        return -1;
    } else {
        do {
            rc = lstat(path, &st);
        } while (rc < 0 && errno == EINTR);
    }
#else
    do {
        rc = lstat(path, &st);
    } while (rc < 0 && errno == EINTR);
#endif
    if (rc < 0) {
        out_stat->status = errno;
        return -1;
    }
    out_stat->status = 0;
    out_stat->dev = (int32_t)st.st_dev;
    out_stat->ino = (uint64_t)st.st_ino;
    out_stat->nlink = (uint32_t)st.st_nlink;
    out_stat->flags = (uint32_t)st.st_flags;
    out_stat->allocated_bytes = (int64_t)st.st_blocks * 512;
    out_stat->logical_bytes = (int64_t)st.st_size;
    out_stat->mtime_sec = (int64_t)st.st_mtimespec.tv_sec;
    out_stat->mtime_nsec = (int64_t)st.st_mtimespec.tv_nsec;
    out_stat->is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
    out_stat->is_reg = S_ISREG(st.st_mode) ? 1 : 0;
    out_stat->is_dataless = (st.st_flags & SF_DATALESS) ? 1 : 0;
    return 0;
}

static int32_t verify_opened_dir(int fd, int32_t expected_dev, int32_t *out_dev, uint64_t *out_ino, int32_t *out_errno) {
    struct stat st;
    int rc;
    do {
        rc = fstat(fd, &st);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
        *out_errno = errno;
        close(fd);
        return -1;
    }
    if (expected_dev != 0 && (int32_t)st.st_dev != expected_dev) {
        close(fd);
        *out_errno = EXDEV;
        return -1;
    }
    *out_dev = (int32_t)st.st_dev;
    *out_ino = (uint64_t)st.st_ino;
    return fd;
}

int32_t dp_darwin_open_dir(const char *path, int32_t expected_dev, int32_t *out_dev, uint64_t *out_ino, int32_t *out_errno) {
    if (!path || !out_dev || !out_ino || !out_errno) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    *out_errno = 0;
    int fd;
    do {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        *out_errno = errno;
        return -1;
    }
    return verify_opened_dir(fd, expected_dev, out_dev, out_ino, out_errno);
}

int32_t dp_darwin_open_dir_at(int32_t parent_fd, const char *name, int32_t expected_dev, int32_t *out_dev, uint64_t *out_ino, int32_t *out_errno) {
    if (parent_fd < 0 || !name || !out_dev || !out_ino || !out_errno) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    *out_errno = 0;
    int fd;
    do {
        fd = openat(parent_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        *out_errno = errno;
        return -1;
    }
    return verify_opened_dir(fd, expected_dev, out_dev, out_ino, out_errno);
}

void dp_darwin_close_fd(int32_t fd) {
    if (fd >= 0) {
        close(fd);
    }
}

int32_t dp_darwin_set_iopol_throttle(int32_t enable) {
    int prev = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD);
    setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, enable ? IOPOL_THROTTLE : IOPOL_DEFAULT);
    return prev;
}

uint64_t dp_darwin_worker_buf_create(void) {
    dp_worker_buf_t *b = (dp_worker_buf_t *)malloc(sizeof(dp_worker_buf_t));
    if (!b) return 0;
    b->count = 0;
    return (uint64_t)(uintptr_t)b;
}

void dp_darwin_worker_buf_destroy(uint64_t handle) {
    if (handle != 0) {
        free((void *)(uintptr_t)handle);
    }
}

int32_t dp_darwin_worker_readdir(uint64_t handle, int32_t fd, int32_t *out_errno) {
    if (handle == 0 || fd < 0 || !out_errno) {
        if (out_errno) *out_errno = EINVAL;
        return -1;
    }
    dp_worker_buf_t *b = (dp_worker_buf_t *)(uintptr_t)handle;
    *out_errno = 0;
    b->count = 0;

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS
        | ATTR_CMN_ERROR
        | ATTR_CMN_NAME
        | ATTR_CMN_DEVID
        | ATTR_CMN_OBJTYPE
        | ATTR_CMN_MODTIME
        | ATTR_CMN_FLAGS
        | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH | ATTR_FILE_ALLOCSIZE;

    int count;
    do {
        count = getattrlistbulk(fd, &al, b->raw_buf, DP_RAW_BUF_LEN, 0);
    } while (count < 0 && errno == EINTR);

    if (count < 0) {
        *out_errno = errno;
        return -1;
    }
    if (count == 0) {
        return 0;
    }

    size_t out_count = 0;
    size_t name_pos = 0;
    uint8_t *cursor = b->raw_buf;

    for (int i = 0; i < count && out_count < DP_MAX_ENTRIES; i++) {
        uint32_t entry_len = 0;
        memcpy(&entry_len, cursor, sizeof(entry_len));
        if (entry_len < sizeof(uint32_t)) break;
        uint8_t *field = cursor + sizeof(uint32_t);
        uint8_t *entry_end = cursor + entry_len;
        cursor = entry_end;

        attribute_set_t returned;
        memcpy(&returned, field, sizeof(returned));
        field += sizeof(returned);

        if (returned.commonattr & ATTR_CMN_ERROR) {
            uint32_t entry_err = 0;
            memcpy(&entry_err, field, sizeof(entry_err));
            field += sizeof(entry_err);
            if (entry_err != 0) continue;
        }

        const char *name_ptr = NULL;
        size_t name_len = 0;
        if (returned.commonattr & ATTR_CMN_NAME) {
            attrreference_t ref;
            memcpy(&ref, field, sizeof(ref));
            uint8_t *str_start = field + ref.attr_dataoffset;
            if (str_start >= field && str_start < entry_end) {
                size_t max_len = (size_t)(entry_end - str_start);
                size_t raw_len = ref.attr_length < max_len ? ref.attr_length : max_len;
                while (raw_len > 0 && str_start[raw_len - 1] == '\0') {
                    raw_len--;
                }
                name_ptr = (const char *)str_start;
                name_len = raw_len;
            }
            field += sizeof(attrreference_t);
        }

        dev_t dev = 0;
        if (returned.commonattr & ATTR_CMN_DEVID) {
            memcpy(&dev, field, sizeof(dev));
            field += sizeof(dev);
        }

        fsobj_type_t obj_type = VNON;
        if (returned.commonattr & ATTR_CMN_OBJTYPE) {
            memcpy(&obj_type, field, sizeof(obj_type));
            field += sizeof(obj_type);
        }

        struct timespec modtime = {0, 0};
        if (returned.commonattr & ATTR_CMN_MODTIME) {
            memcpy(&modtime, field, sizeof(modtime));
            field += sizeof(modtime);
        }

        uint32_t flags = 0;
        if (returned.commonattr & ATTR_CMN_FLAGS) {
            memcpy(&flags, field, sizeof(flags));
            field += sizeof(flags);
        }

        uint64_t fileid = 0;
        if (returned.commonattr & ATTR_CMN_FILEID) {
            memcpy(&fileid, field, sizeof(fileid));
            field += sizeof(fileid);
        }

        uint32_t nlink = 1;
        if (returned.fileattr & ATTR_FILE_LINKCOUNT) {
            memcpy(&nlink, field, sizeof(nlink));
            field += sizeof(nlink);
        }

        off_t alloc = 0;
        if (returned.fileattr & ATTR_FILE_ALLOCSIZE) {
            memcpy(&alloc, field, sizeof(alloc));
            field += sizeof(alloc);
        }

        off_t logical = 0;
        if (returned.fileattr & ATTR_FILE_DATALENGTH) {
            memcpy(&logical, field, sizeof(logical));
            field += sizeof(logical);
        }

        if (!name_ptr || name_len == 0) continue;
        if ((name_len == 1 && name_ptr[0] == '.') || (name_len == 2 && name_ptr[0] == '.' && name_ptr[1] == '.')) {
            continue;
        }
        if (name_pos + name_len > DP_NAME_BUF_LEN) {
            break;
        }

        memcpy(b->name_buf + name_pos, name_ptr, name_len);
        dp_darwin_bulk_entry_t *e = &b->entries[out_count++];
        e->name_offset = (uint32_t)name_pos;
        e->name_len = (uint32_t)name_len;
        e->obj_type = (int32_t)obj_type;
        e->dev = (int32_t)dev;
        e->ino = fileid;
        e->nlink = nlink;
        e->flags = flags;
        e->allocated_bytes = (int64_t)alloc;
        e->logical_bytes = (int64_t)logical;
        e->mtime_sec = (int64_t)modtime.tv_sec;
        name_pos += name_len;
    }

    b->count = (int32_t)out_count;
    return (int32_t)out_count;
}

void dp_darwin_worker_get_entry(uint64_t handle, int32_t idx, dp_darwin_bulk_entry_t *out_entry) {
    if (handle == 0 || !out_entry) return;
    dp_worker_buf_t *b = (dp_worker_buf_t *)(uintptr_t)handle;
    if (idx < 0 || idx >= b->count) {
        memset(out_entry, 0, sizeof(*out_entry));
        return;
    }
    *out_entry = b->entries[idx];
}

int32_t dp_darwin_worker_copy_name(uint64_t handle, int32_t idx, uint8_t *dst, size_t dst_len) {
    if (handle == 0 || !dst) return 0;
    dp_worker_buf_t *b = (dp_worker_buf_t *)(uintptr_t)handle;
    if (idx < 0 || idx >= b->count) return 0;
    dp_darwin_bulk_entry_t *e = &b->entries[idx];
    size_t n = e->name_len < dst_len ? e->name_len : dst_len;
    memcpy(dst, b->name_buf + e->name_offset, n);
    return (int32_t)n;
}

int32_t dp_darwin_active_cpus(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (int32_t)n : 2;
}

int32_t dp_darwin_nofile_limit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) {
        return 256;
    }
    if (rl.rlim_cur == RLIM_INFINITY || rl.rlim_cur > 1000000) {
        return 1000000;
    }
    return (int32_t)rl.rlim_cur;
}

uint64_t dp_darwin_alloc_copy(const uint8_t *src, size_t len) {
    uint8_t *dst = (uint8_t *)malloc(len > 0 ? len : 1);
    if (!dst) return 0;
    if (len > 0 && src) {
        memcpy(dst, src, len);
    }
    return (uint64_t)(uintptr_t)dst;
}

void dp_darwin_free_addr(uint64_t addr) {
    if (addr != 0) {
        free((void *)(uintptr_t)addr);
    }
}

void dp_darwin_get_timing(dp_darwin_rusage_t *out) {
    if (!out) return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    out->wall_sec = (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
    struct rusage r;
    getrusage(RUSAGE_SELF, &r);
    out->user_sec = (double)r.ru_utime.tv_sec + (double)r.ru_utime.tv_usec / 1e6;
    out->sys_sec = (double)r.ru_stime.tv_sec + (double)r.ru_stime.tv_usec / 1e6;
    out->peak_mib = (double)r.ru_maxrss / 1048576.0;
}
