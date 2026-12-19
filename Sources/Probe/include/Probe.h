#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct {
    int32_t pid, parent;
    uint32_t uid;
    uint64_t started, resident, footprint;
    char name[64];
} SGProcess;
int sg_pids(int32_t *buffer, int capacity);
bool sg_process(int32_t pid, SGProcess *out);
int sg_path(int32_t pid, char *buffer, int capacity);
int sg_args(int32_t pid, char *buffer, int capacity);
typedef struct {
    int64_t total, used, available, active, wired, compressed, stored, free, purgeable;
    int64_t diskFree, diskTotal, boot, files, fileSize;
    int pressure;
    double loads[3];
} SGSystem;
SGSystem sg_system(void);
uint64_t sg_peak_footprint(void);
