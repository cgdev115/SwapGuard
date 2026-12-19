#include "Probe.h"
#include <libproc.h>
#include <sys/sysctl.h>
#include <sys/resource.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <dirent.h>
#include <string.h>
#include <stdlib.h>
#include <mach/mach.h>
#include <unistd.h>
#include <errno.h>

int sg_pids(int32_t *buffer, int capacity) {
    return proc_listallpids(buffer, capacity * sizeof(int32_t));
}

bool sg_process(int32_t pid, SGProcess *out) {
    struct proc_taskallinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, sizeof info) != sizeof info) return false;
    struct proc_bsdinfo b = info.pbsd;
    out->pid = pid;
    out->parent = b.pbi_ppid;
    out->uid = b.pbi_uid;
    out->started = b.pbi_start_tvsec * 1000000ULL + b.pbi_start_tvusec;
    out->resident = info.ptinfo.pti_resident_size;
    strlcpy(out->name, b.pbi_name[0] ? b.pbi_name : b.pbi_comm, sizeof out->name);
    struct rusage_info_v2 usage = {0};
    out->footprint = proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0
        ? usage.ri_phys_footprint : UINT64_MAX;
    return true;
}

int sg_path(int32_t pid, char *buffer, int capacity) {
    return proc_pidpath(pid, buffer, capacity);
}

int sg_args(int32_t pid, char *buffer, int capacity) {
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = capacity;
    return sysctl(mib, 3, buffer, &size, NULL, 0) == 0 ? (int)size : 0;
}

// APFS mounts VM separately on current Macs. Prefer the populated directory,
// never count a compatibility link twice.
static bool swapfiles(const char *path, SGSystem *s) {
    DIR *dir = opendir(path);
    if (!dir) return false;
    struct dirent *entry;
    int64_t count = 0, bytes = 0;
    bool sizes = true;
    for (;;) {
        errno = 0;
        entry = readdir(dir);
        if (!entry) break;
        if (strncmp(entry->d_name, "swapfile", 8)) continue;
        struct stat st;
        if (fstatat(dirfd(dir), entry->d_name, &st, 0) == 0) bytes += st.st_size;
        else sizes = false;
        ++count;
    }
    bool ok = errno == 0;
    closedir(dir);
    if (ok) {
        s->files = count;
        s->fileSize = sizes ? bytes : -1;
    }
    return ok && count > 0;
}

SGSystem sg_system(void) {
    SGSystem s = {0};
    s.files = s.fileSize = s.total = s.used = s.available = s.diskFree = s.diskTotal = -1;
    s.active = s.wired = s.compressed = s.stored = s.free = s.purgeable = -1;
    struct xsw_usage swap;
    size_t size = sizeof swap;
    if (!sysctlbyname("vm.swapusage", &swap, &size, NULL, 0)) {
        s.total = swap.xsu_total;
        s.used = swap.xsu_used;
        s.available = swap.xsu_avail;
    }
    if (!swapfiles("/System/Volumes/VM", &s)) swapfiles("/private/var/vm", &s);
    if (!s.files && s.total > 0) s.files = s.fileSize = -1;
    size = sizeof s.pressure;
    sysctlbyname("kern.memorystatus_vm_pressure_level", &s.pressure, &size, NULL, 0);
    struct timeval boot = {0};
    size = sizeof boot;
    if (!sysctlbyname("kern.boottime", &boot, &size, NULL, 0)) s.boot = boot.tv_sec;
    getloadavg(s.loads, 3);
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
        int64_t page = vm_kernel_page_size;
        s.active = vm.active_count * page;
        s.wired = vm.wire_count * page;
        s.compressed = vm.compressor_page_count * page;
        s.stored = vm.total_uncompressed_pages_in_compressor * page;
        s.free = vm.free_count * page;
        s.purgeable = vm.purgeable_count * page;
    }
    mach_port_deallocate(mach_task_self(), host);
    struct statfs fs;
    if (!statfs("/System/Volumes/Data", &fs)) {
        s.diskFree = fs.f_bavail * (int64_t)fs.f_bsize;
        s.diskTotal = fs.f_blocks * (int64_t)fs.f_bsize;
    }
    return s;
}

uint64_t sg_peak_footprint(void) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage)) return 0;
    return usage.ri_lifetime_max_phys_footprint;
}
