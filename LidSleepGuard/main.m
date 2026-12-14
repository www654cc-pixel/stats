//
//  main.m
//  LidSleepGuard
//
//  Single-writer event-driven watchdog daemon for Stats lid-sleep prevention.
//  Uses native IOKit + kqueue + GCD/CFRunLoop with zero shell/perl/ps polling
//  in production, while remaining compatible with FakeCLISandbox tests when
//  custom STATS_PMSET_BIN / STATS_IOREG_BIN paths are configured.
//

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

typedef enum {
    PowerStateAC = 0,
    PowerStateBattery = 1,
    PowerStateUnknown = 2,
} PowerState;

typedef enum {
    SleepDisabledYes = 0,
    SleepDisabledNo = 1,
    SleepDisabledUnknown = 2,
} SleepDisabledState;

// Configuration
static const char *g_sudo_bin = "/usr/bin/sudo";
static const char *g_pmset_bin = "/usr/bin/pmset";
static const char *g_ioreg_bin = "/usr/sbin/ioreg";
static char g_lock_dir[PATH_MAX] = {0};
static const char *g_ipc_dir = "";
static const char *g_cmd_fifo = "";
static const char *g_rsp_fifo = "";
static pid_t g_parent_pid = 0;
static char g_parent_token[64] = {0};

static double g_check_interval_sec = 2.0;
static double g_lease_seconds = 120.0;
static double g_retry_interval = 1.0;
static double g_max_retry_interval = 10.0;
static double g_cmd_timeout = 3.0;
static double g_probe_timeout = 2.0;
static double g_sleep_timeout = 5.0;
static double g_lock_wait = 1.5;
static bool g_native_iokit_mode = true;

// IPC & synchronization state (confined to main thread after setup)
static int g_rsp_fd = STDOUT_FILENO;
static int g_cmd_fd = STDIN_FILENO;
static int g_sig_pipe[2] = {-1, -1};
static bool g_lock_acquired = false;

static bool g_armed = false;
static bool g_inflight_write = false;
static volatile sig_atomic_t g_abort_active_write = 0;
static volatile sig_atomic_t g_signal_pending = 0;
static bool g_restore_needed = false;
static bool g_parent_eof = false;
static bool g_pending_sleep = false;
static bool g_sleep_triggered = false;
static int g_ext_display = 0;
static int g_non_ac_streak = 0;
static double g_deadline = 0.0;
static double g_backoff = 1.0;
static char g_last_restore_err[64] = "RESTORE_VERIFY";
static int g_last_sleep_err_rc = 0;

static NSMutableData *g_cmd_buffer = nil;
static dispatch_source_t g_sig_source = nil;
static dispatch_source_t g_parent_proc_source = nil;
static dispatch_source_t g_lease_timer = nil;
static dispatch_source_t g_cli_poll_timer = nil;
static dispatch_source_t g_retry_timer = nil;
static CFRunLoopSourceRef g_iops_source = NULL;
static CFRunLoopSourceRef g_keepalive_source = NULL;

// Forward declarations
static void schedule_timers_and_sources(void);
static void start_retry_timer(void);
static void stop_retry_timer(void);
static void trigger_exit(int code);
static bool attempt_single_restore(void);
static void evaluate_armed_power_state(void);

static double monotonic_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static void write_line(int fd, const char *line) {
    if (fd < 0 || !line) return;
    size_t len = strlen(line);
    write_all(fd, line, len);
    write_all(fd, "\n", 1);
}

static void remove_tree(const char *path) {
    if (!path || path[0] == '\0') return;
    @autoreleasepool {
        NSString *nsPath = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
        [NSFileManager.defaultManager removeItemAtPath:nsPath error:nil];
    }
}

static bool read_file_trimmed(const char *path, char *out, size_t out_sz) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    ssize_t n = read(fd, out, out_sz - 1);
    close(fd);
    if (n <= 0) {
        out[0] = '\0';
        return false;
    }
    out[n] = '\0';
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r' || out[n - 1] == ' ' || out[n - 1] == '\t')) {
        out[--n] = '\0';
    }
    return n > 0;
}

static bool write_file_string(const char *path, const char *val) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return false;
    size_t len = strlen(val);
    write_all(fd, val, len);
    write_all(fd, "\n", 1);
    close(fd);
    return true;
}

static bool proc_start_token(pid_t pid, char *out, size_t out_sz) {
    if (pid <= 0) return false;
    struct kinfo_proc kp;
    size_t len = sizeof(kp);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    memset(&kp, 0, sizeof(kp));
    if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len == 0) {
        out[0] = '\0';
        return false;
    }
    snprintf(out, out_sz, "%ld.%06d", (long)kp.kp_proc.p_starttime.tv_sec, (int)kp.kp_proc.p_starttime.tv_usec);
    return true;
}

static bool is_lock_holder_alive(pid_t old_pid) {
    if (old_pid <= 0) return false;
    if (kill(old_pid, 0) != 0 && errno == ESRCH) return false;

    char token_path[PATH_MAX];
    snprintf(token_path, sizeof(token_path), "%s/token", g_lock_dir);
    char saved_token[128] = {0};
    if (read_file_trimmed(token_path, saved_token, sizeof(saved_token))) {
        char cur_token[64] = {0};
        if (!proc_start_token(old_pid, cur_token, sizeof(cur_token))) {
            return false;
        }
        if (strcmp(cur_token, saved_token) != 0) {
            return false;
        }
    }
    return true;
}

static bool acquire_lock(void) {
    double wait_limit = monotonic_now() + g_lock_wait;
    char pid_path[PATH_MAX];
    char token_path[PATH_MAX];
    snprintf(pid_path, sizeof(pid_path), "%s/pid", g_lock_dir);
    snprintf(token_path, sizeof(token_path), "%s/token", g_lock_dir);

    while (true) {
        if (mkdir(g_lock_dir, 0700) == 0) {
            char pid_buf[32];
            snprintf(pid_buf, sizeof(pid_buf), "%d", (int)getpid());
            write_file_string(pid_path, pid_buf);
            char tok_buf[64] = {0};
            if (proc_start_token(getpid(), tok_buf, sizeof(tok_buf))) {
                write_file_string(token_path, tok_buf);
            }
            g_lock_acquired = true;
            return true;
        }

        char old_pid_str[32] = {0};
        pid_t old_pid = 0;
        if (read_file_trimmed(pid_path, old_pid_str, sizeof(old_pid_str))) {
            old_pid = (pid_t)strtol(old_pid_str, NULL, 10);
        }
        if (old_pid > 0 && !is_lock_holder_alive(old_pid)) {
            remove_tree(g_lock_dir);
            continue;
        }

        if (monotonic_now() >= wait_limit) {
            if (old_pid <= 0) {
                remove_tree(g_lock_dir);
                if (mkdir(g_lock_dir, 0700) == 0) {
                    char pid_buf[32];
                    snprintf(pid_buf, sizeof(pid_buf), "%d", (int)getpid());
                    write_file_string(pid_path, pid_buf);
                    char tok_buf[64] = {0};
                    if (proc_start_token(getpid(), tok_buf, sizeof(tok_buf))) {
                        write_file_string(token_path, tok_buf);
                    }
                    g_lock_acquired = true;
                    return true;
                }
            }
            return false;
        }
        usleep(50000);
    }
}

static void cleanup_resources(void) {
    if (g_lock_acquired) {
        char pid_path[PATH_MAX];
        snprintf(pid_path, sizeof(pid_path), "%s/pid", g_lock_dir);
        char holder[32] = {0};
        if (read_file_trimmed(pid_path, holder, sizeof(holder))) {
            if ((pid_t)strtol(holder, NULL, 10) == getpid()) {
                remove_tree(g_lock_dir);
            }
        }
        g_lock_acquired = false;
    }
    if (g_ipc_dir && g_ipc_dir[0] != '\0') {
        remove_tree(g_ipc_dir);
    }
}

static bool is_parent_alive(void) {
    if (g_parent_pid <= 0) return true;
    if (kill(g_parent_pid, 0) != 0 && errno == ESRCH) return false;
    if (g_parent_token[0] != '\0') {
        char cur[64] = {0};
        if (!proc_start_token(g_parent_pid, cur, sizeof(cur))) return false;
        if (strcmp(cur, g_parent_token) != 0) return false;
    }
    return true;
}

static void signal_handler(int signo) {
    (void)signo;
    g_signal_pending = 1;
    if (g_inflight_write) {
        g_abort_active_write = 1;
    }
    if (g_sig_pipe[1] >= 0) {
        uint8_t byte = 1;
        ssize_t unused = write(g_sig_pipe[1], &byte, 1);
        (void)unused;
    }
}

static void terminate_process_group(pid_t pgid) {
    if (pgid <= 0) return;
    kill(-pgid, SIGTERM);
    kill(pgid, SIGTERM);

    double term_limit = monotonic_now() + 0.15;
    int status = 0;
    while (monotonic_now() < term_limit) {
        pid_t r = waitpid(pgid, &status, WNOHANG);
        if (r == pgid || (r < 0 && errno == ECHILD)) {
            if (kill(-pgid, 0) != 0 && errno == ESRCH) {
                return;
            }
        }
        usleep(10000);
    }

    kill(-pgid, SIGKILL);
    kill(pgid, SIGKILL);
    waitpid(pgid, &status, 0);

    double reap_limit = monotonic_now() + 3.0;
    while (kill(-pgid, 0) == 0 && monotonic_now() < reap_limit) {
        kill(-pgid, SIGKILL);
        usleep(20000);
    }
}

static int run_bounded(double timeout_sec, char *const argv[], NSString **out_text) {
    int out_pipe[2] = {-1, -1};
    if (pipe(out_pipe) != 0) {
        if (out_text) *out_text = @"";
        return -1;
    }
    fcntl(out_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(out_pipe[1], F_SETFD, FD_CLOEXEC);
    int flags = fcntl(out_pipe[0], F_GETFL, 0);
    if (flags >= 0) fcntl(out_pipe[0], F_SETFL, flags | O_NONBLOCK);

    int devnull = open("/dev/null", O_RDONLY);
    if (devnull >= 0) fcntl(devnull, F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (devnull >= 0) {
        posix_spawn_file_actions_adddup2(&actions, devnull, STDIN_FILENO);
    }
    posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, out_pipe[0]);
    posix_spawn_file_actions_addclose(&actions, out_pipe[1]);
    if (devnull >= 0) posix_spawn_file_actions_addclose(&actions, devnull);
    if (g_rsp_fd > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, g_rsp_fd);
    if (g_cmd_fd > STDERR_FILENO) posix_spawn_file_actions_addclose(&actions, g_cmd_fd);
    if (g_sig_pipe[0] >= 0) posix_spawn_file_actions_addclose(&actions, g_sig_pipe[0]);
    if (g_sig_pipe[1] >= 0) posix_spawn_file_actions_addclose(&actions, g_sig_pipe[1]);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    short sp_flags = POSIX_SPAWN_SETPGROUP;
    posix_spawnattr_setflags(&attr, sp_flags);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = -1;
    int spawn_rc = posix_spawn(&pid, argv[0], &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (devnull >= 0) close(devnull);
    close(out_pipe[1]);

    if (spawn_rc != 0 || pid <= 0) {
        close(out_pipe[0]);
        if (out_text) *out_text = @"";
        return 127;
    }

    int kq = kqueue();
    if (kq >= 0) {
        struct kevent changes[3];
        int nchanges = 0;
        EV_SET(&changes[nchanges++], (uintptr_t)pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
        EV_SET(&changes[nchanges++], (uintptr_t)out_pipe[0], EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
        if (g_inflight_write && g_sig_pipe[0] >= 0) {
            EV_SET(&changes[nchanges++], (uintptr_t)g_sig_pipe[0], EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
        }
        kevent(kq, changes, nchanges, NULL, 0, NULL);
    }

    NSMutableData *buf = [NSMutableData data];
    double limit = monotonic_now() + timeout_sec;
    bool exited = false;
    int exit_rc = 0;

    while (!exited) {
        if (g_abort_active_write) {
            terminate_process_group(pid);
            if (kq >= 0) close(kq);
            close(out_pipe[0]);
            g_abort_active_write = 0;
            if (out_text) *out_text = @"";
            return 130;
        }

        double rem = limit - monotonic_now();
        if (rem <= 0.0) {
            terminate_process_group(pid);
            if (kq >= 0) close(kq);
            close(out_pipe[0]);
            if (out_text) *out_text = @"";
            return 124;
        }

        // Drain pipe
        uint8_t tmp[4096];
        while (true) {
            ssize_t r = read(out_pipe[0], tmp, sizeof(tmp));
            if (r > 0) {
                [buf appendBytes:tmp length:(NSUInteger)r];
            } else {
                break;
            }
        }

        int status = 0;
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            exited = true;
            exit_rc = WIFEXITED(status) ? WEXITSTATUS(status) : (WIFSIGNALED(status) ? (128 + WTERMSIG(status)) : 1);
            break;
        } else if (w < 0 && errno == ECHILD) {
            exited = true;
            exit_rc = 0;
            break;
        }

        if (kq >= 0) {
            struct timespec ts;
            ts.tv_sec = (time_t)rem;
            ts.tv_nsec = (long)((rem - (double)ts.tv_sec) * 1e9);
            struct kevent events[4];
            int nev = kevent(kq, NULL, 0, events, 4, &ts);
            if (nev > 0) {
                for (int i = 0; i < nev; i++) {
                    if (events[i].filter == EVFILT_PROC && (events[i].fflags & NOTE_EXIT)) {
                        int st = 0;
                        pid_t wr = waitpid(pid, &st, 0);
                        if (wr == pid) {
                            exit_rc = WIFEXITED(st) ? WEXITSTATUS(st) : (WIFSIGNALED(st) ? (128 + WTERMSIG(st)) : 1);
                            exited = true;
                        } else if (wr < 0 && errno == ECHILD) {
                            exited = true;
                        }
                    }
                }
            }
        } else {
            usleep(20000);
        }
    }

    if (kq >= 0) close(kq);

    // Final drain after exit
    uint8_t tmp[4096];
    while (true) {
        ssize_t r = read(out_pipe[0], tmp, sizeof(tmp));
        if (r > 0) {
            [buf appendBytes:tmp length:(NSUInteger)r];
        } else {
            break;
        }
    }
    close(out_pipe[0]);

    if (kill(-pid, 0) == 0) {
        terminate_process_group(pid);
    }
    g_abort_active_write = 0;

    if (out_text) {
        NSString *s = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
        *out_text = s ?: @"";
    }
    return exit_rc;
}

static bool read_root_domain_bool(CFStringRef key, bool *out_val) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (service == IO_OBJECT_NULL) return false;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (!prop) return false;
    bool ok = false;
    if (CFGetTypeID(prop) == CFBooleanGetTypeID()) {
        *out_val = CFBooleanGetValue((CFBooleanRef)prop);
        ok = true;
    } else if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
        int v = 0;
        if (CFNumberGetValue((CFNumberRef)prop, kCFNumberIntType, &v)) {
            *out_val = (v != 0);
            ok = true;
        }
    }
    CFRelease(prop);
    return ok;
}

static PowerState probe_power_state(void) {
    if (g_native_iokit_mode) {
        @autoreleasepool {
            CFTypeRef snapshot = IOPSCopyPowerSourcesInfo();
            if (!snapshot) return PowerStateUnknown;
            CFStringRef providing = IOPSGetProvidingPowerSourceType(snapshot);
            if (providing) {
                PowerState result = PowerStateUnknown;
                if (CFStringCompare(providing, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo) {
                    result = PowerStateAC;
                } else if (CFStringCompare(providing, CFSTR(kIOPSBatteryPowerValue), 0) == kCFCompareEqualTo) {
                    result = PowerStateBattery;
                }
                CFRelease(snapshot);
                return result;
            }
            CFArrayRef sources = IOPSCopyPowerSourcesList(snapshot);
            PowerState result = PowerStateUnknown;
            if (sources) {
                CFIndex count = CFArrayGetCount(sources);
                for (CFIndex i = 0; i < count; i++) {
                    CFTypeRef ps = CFArrayGetValueAtIndex(sources, i);
                    CFDictionaryRef desc = IOPSGetPowerSourceDescription(snapshot, ps);
                    if (!desc) continue;
                    CFStringRef state = CFDictionaryGetValue(desc, CFSTR(kIOPSPowerSourceStateKey));
                    if (!state) continue;
                    if (CFStringCompare(state, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo) {
                        result = PowerStateAC;
                        break;
                    } else if (CFStringCompare(state, CFSTR(kIOPSBatteryPowerValue), 0) == kCFCompareEqualTo) {
                        result = PowerStateBattery;
                    }
                }
                CFRelease(sources);
            }
            CFRelease(snapshot);
            return result;
        }
    }

    @autoreleasepool {
        char *const argv[] = {(char *)g_pmset_bin, (char *)"-g", (char *)"batt", NULL};
        NSString *out = nil;
        int rc = run_bounded(g_probe_timeout, argv, &out);
        if (rc != 0) return PowerStateUnknown;
        NSString *firstLine = [[out componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] firstObject] ?: @"";
        if ([firstLine containsString:@"AC Power"]) return PowerStateAC;
        if ([firstLine containsString:@"Battery Power"]) return PowerStateBattery;
        return PowerStateUnknown;
    }
}

static SleepDisabledState probe_sleep_disabled_state(void) {
    if (g_native_iokit_mode) {
        bool val = false;
        if (read_root_domain_bool(CFSTR("SleepDisabled"), &val)) {
            return val ? SleepDisabledYes : SleepDisabledNo;
        }
        return SleepDisabledUnknown;
    }

    @autoreleasepool {
        char *const ioreg_argv[] = {(char *)g_ioreg_bin, (char *)"-r", (char *)"-k", (char *)"SleepDisabled", (char *)"-d", (char *)"1", NULL};
        NSString *out = nil;
        if (run_bounded(g_probe_timeout, ioreg_argv, &out) == 0) {
            if ([out containsString:@"\"SleepDisabled\" = No"]) return SleepDisabledNo;
            if ([out containsString:@"\"SleepDisabled\" = Yes"]) return SleepDisabledYes;
        }

        char *const pmset_argv[] = {(char *)g_pmset_bin, (char *)"-g", NULL};
        if (run_bounded(g_probe_timeout, pmset_argv, &out) == 0) {
            for (NSString *line in [out componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                if ([line containsString:@"SleepDisabled"]) {
                    NSArray *parts = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                                      componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    NSString *last = [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]].lastObject;
                    if ([last isEqualToString:@"0"]) return SleepDisabledNo;
                    if ([last isEqualToString:@"1"]) return SleepDisabledYes;
                }
            }
        }
        return SleepDisabledUnknown;
    }
}

static bool is_lid_closed(void) {
    if (g_native_iokit_mode) {
        bool closed = false;
        if (read_root_domain_bool(CFSTR("AppleClamshellState"), &closed)) {
            return closed;
        }
        return false;
    }

    @autoreleasepool {
        char *const argv[] = {(char *)g_ioreg_bin, (char *)"-r", (char *)"-k", (char *)"AppleClamshellState", (char *)"-d", (char *)"1", NULL};
        NSString *out = nil;
        if (run_bounded(g_probe_timeout, argv, &out) != 0) return false;
        return [out containsString:@"\"AppleClamshellState\" = Yes"];
    }
}

static void classify_pmset_error(int rc, NSString *output, char *out_buf, size_t out_sz) {
    NSString *lower = (output ?: @"").lowercaseString;
    if ([lower containsString:@"password"] ||
        [lower containsString:@"not allowed"] ||
        [lower containsString:@"sudoers"] ||
        [lower containsString:@"terminal is required"]) {
        snprintf(out_buf, out_sz, "AUTH");
    } else {
        snprintf(out_buf, out_sz, "CMD %d", rc);
    }
}

static bool attempt_single_restore(void) {
    g_inflight_write = false;
    g_abort_active_write = 0;

    @autoreleasepool {
        char *const argv[] = {(char *)g_sudo_bin, (char *)"-n", (char *)g_pmset_bin, (char *)"-a", (char *)"disablesleep", (char *)"0", NULL};
        NSString *out = nil;
        int rc = run_bounded(g_cmd_timeout, argv, &out);
        SleepDisabledState sd = probe_sleep_disabled_state();
        if (sd == SleepDisabledNo) {
            g_armed = false;
            g_restore_needed = false;
            g_backoff = g_retry_interval;
            g_last_restore_err[0] = '\0';

            if (g_pending_sleep && !g_sleep_triggered) {
                PowerState pwr = probe_power_state();
                if (pwr == PowerStateBattery && is_lid_closed() && g_ext_display == 0) {
                    g_sleep_triggered = true;
                    g_pending_sleep = false;
                    g_last_sleep_err_rc = 0;
                    char *const sleep_argv[] = {(char *)g_pmset_bin, (char *)"sleepnow", NULL};
                    NSString *sleep_out = nil;
                    int sleep_rc = run_bounded(g_sleep_timeout, sleep_argv, &sleep_out);
                    if (sleep_rc != 0) {
                        g_last_sleep_err_rc = sleep_rc;
                    }
                } else {
                    g_pending_sleep = false;
                }
            } else {
                g_pending_sleep = false;
            }
            schedule_timers_and_sources();
            return true;
        }

        g_armed = true;
        g_restore_needed = true;
        if (rc != 0) {
            char cls[48] = {0};
            classify_pmset_error(rc, out, cls, sizeof(cls));
            if (strcmp(cls, "AUTH") == 0) {
                snprintf(g_last_restore_err, sizeof(g_last_restore_err), "RESTORE_AUTH");
            } else {
                snprintf(g_last_restore_err, sizeof(g_last_restore_err), "RESTORE_%s", cls);
            }
        } else {
            snprintf(g_last_restore_err, sizeof(g_last_restore_err), "RESTORE_VERIFY");
        }
        schedule_timers_and_sources();
        return false;
    }
}

static void send_reply(const char *seq, const char *payload) {
    if (g_parent_eof) return;
    char buf[256];
    if (seq && seq[0] != '\0') {
        snprintf(buf, sizeof(buf), "RSP %s %s", seq, payload);
    } else {
        snprintf(buf, sizeof(buf), "%s", payload);
    }
    write_line(g_rsp_fd, buf);
}

static void trigger_exit(int code) {
    signal(SIGTERM, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    cleanup_resources();
    exit(code);
}

static void handle_line(NSString *raw) {
    NSString *seq = @"";
    NSString *line = raw;
    if ([raw hasPrefix:@"REQ "]) {
        NSString *withoutReq = [raw substringFromIndex:4];
        NSRange space = [withoutReq rangeOfString:@" "];
        if (space.location != NSNotFound) {
            seq = [withoutReq substringToIndex:space.location];
            line = [withoutReq substringFromIndex:space.location + 1];
        }
    }
    const char *seqCStr = seq.UTF8String;

    if ([line isEqualToString:@"STOP"]) {
        if (!g_armed && !g_restore_needed && !g_inflight_write) {
            send_reply(seqCStr, "OK STOPPED");
            trigger_exit(0);
        }
        if (attempt_single_restore()) {
            send_reply(seqCStr, "OK STOPPED");
            trigger_exit(0);
        }
        send_reply(seqCStr, "ERR BUSY_ARMED");
        return;
    }

    if ([line hasPrefix:@"ENABLE "]) {
        int reqExt = [[line substringFromIndex:7] intValue];
        if (g_restore_needed) {
            send_reply(seqCStr, "ERR RESTORE_PENDING");
            return;
        }
        if (probe_power_state() != PowerStateAC) {
            send_reply(seqCStr, "ERR NOT_AC");
            return;
        }

        g_inflight_write = true;
        g_abort_active_write = 0;
        char *const argv[] = {(char *)g_sudo_bin, (char *)"-n", (char *)g_pmset_bin, (char *)"-a", (char *)"disablesleep", (char *)"1", NULL};
        NSString *out = nil;
        int rc = run_bounded(g_cmd_timeout, argv, &out);

        if (g_signal_pending) {
            g_signal_pending = 0;
            g_parent_eof = true;
            g_restore_needed = true;
            g_pending_sleep = true;
        }

        if (g_restore_needed || rc == 130) {
            g_inflight_write = false;
            g_restore_needed = true;
            g_pending_sleep = true;
            if (attempt_single_restore()) {
                send_reply(seqCStr, "ERR CMD 130");
                if (g_parent_eof) trigger_exit(0);
                return;
            }
            send_reply(seqCStr, "ERR CMD 130");
            return;
        }

        if (rc != 0) {
            g_inflight_write = false;
            SleepDisabledState sd_after_err = probe_sleep_disabled_state();
            if (sd_after_err == SleepDisabledNo) {
                g_armed = false;
                char cls[48] = {0};
                classify_pmset_error(rc, out, cls, sizeof(cls));
                char reply[64];
                snprintf(reply, sizeof(reply), "ERR %s", cls);
                send_reply(seqCStr, reply);
                return;
            }
            g_pending_sleep = false;
            if (attempt_single_restore()) {
                char cls[48] = {0};
                classify_pmset_error(rc, out, cls, sizeof(cls));
                char reply[64];
                snprintf(reply, sizeof(reply), "ERR %s", cls);
                send_reply(seqCStr, reply);
            } else {
                send_reply(seqCStr, "ERR DIRTY_ENABLE");
            }
            return;
        }

        SleepDisabledState sd = probe_sleep_disabled_state();
        PowerState pwr_after = probe_power_state();
        if (g_signal_pending) {
            g_signal_pending = 0;
            g_parent_eof = true;
            g_restore_needed = true;
            g_pending_sleep = true;
        }
        if (g_restore_needed) {
            g_inflight_write = false;
            g_pending_sleep = true;
            if (attempt_single_restore()) {
                send_reply(seqCStr, "ERR CMD 130");
                if (g_parent_eof) trigger_exit(0);
                return;
            }
            send_reply(seqCStr, "ERR CMD 130");
            return;
        }

        if (sd != SleepDisabledYes || pwr_after != PowerStateAC) {
            g_inflight_write = false;
            g_pending_sleep = (pwr_after == PowerStateBattery);
            attempt_single_restore();
            send_reply(seqCStr, (pwr_after != PowerStateAC) ? "ERR NOT_AC" : "ERR VERIFY");
            return;
        }

        g_armed = true;
        g_inflight_write = false;
        g_restore_needed = false;
        g_pending_sleep = false;
        g_sleep_triggered = false;
        g_last_sleep_err_rc = 0;
        g_ext_display = reqExt;
        g_non_ac_streak = 0;
        g_backoff = g_retry_interval;
        g_deadline = monotonic_now() + g_lease_seconds;
        schedule_timers_and_sources();
        send_reply(seqCStr, "OK ENABLED");
        return;
    }

    if ([line hasPrefix:@"ADOPT "]) {
        int reqExt = [[line substringFromIndex:6] intValue];
        if (g_restore_needed) {
            send_reply(seqCStr, "ERR RESTORE_PENDING");
            return;
        }
        if (probe_power_state() != PowerStateAC) {
            send_reply(seqCStr, "ERR NOT_AC");
            return;
        }
        if (probe_sleep_disabled_state() != SleepDisabledYes) {
            send_reply(seqCStr, "ERR VERIFY");
            return;
        }
        g_armed = true;
        g_inflight_write = false;
        g_restore_needed = false;
        g_pending_sleep = false;
        g_sleep_triggered = false;
        g_last_sleep_err_rc = 0;
        g_ext_display = reqExt;
        g_non_ac_streak = 0;
        g_backoff = g_retry_interval;
        g_deadline = monotonic_now() + g_lease_seconds;
        schedule_timers_and_sources();
        send_reply(seqCStr, "OK ADOPTED");
        return;
    }

    if ([line hasPrefix:@"BEAT "]) {
        int reqExt = [[line substringFromIndex:5] intValue];
        g_ext_display = reqExt;
        if (g_restore_needed) {
            send_reply(seqCStr, "ERR RESTORE_PENDING");
            return;
        }
        if (!g_armed) {
            send_reply(seqCStr, "ERR NOT_ARMED");
            return;
        }
        PowerState pwr = probe_power_state();
        if (pwr == PowerStateBattery) {
            g_pending_sleep = true;
            if (attempt_single_restore()) {
                if (g_last_sleep_err_rc != 0) {
                    char reply[64];
                    snprintf(reply, sizeof(reply), "ERR SLEEPNOW %d", g_last_sleep_err_rc);
                    send_reply(seqCStr, reply);
                } else {
                    send_reply(seqCStr, "ERR NOT_AC");
                }
            } else {
                char reply[80];
                snprintf(reply, sizeof(reply), "ERR %s", g_last_restore_err);
                send_reply(seqCStr, reply);
            }
            return;
        } else if (pwr != PowerStateAC) {
            g_non_ac_streak++;
            if (g_non_ac_streak >= 2) {
                g_pending_sleep = false;
                if (attempt_single_restore()) {
                    send_reply(seqCStr, "ERR NOT_AC");
                } else {
                    char reply[80];
                    snprintf(reply, sizeof(reply), "ERR %s", g_last_restore_err);
                    send_reply(seqCStr, reply);
                }
                return;
            }
            send_reply(seqCStr, "ERR VERIFY");
            return;
        }
        g_non_ac_streak = 0;
        SleepDisabledState sd = probe_sleep_disabled_state();
        if (sd == SleepDisabledYes) {
            g_deadline = monotonic_now() + g_lease_seconds;
            schedule_timers_and_sources();
            send_reply(seqCStr, "OK BEAT");
        } else if (sd == SleepDisabledNo) {
            g_armed = false;
            schedule_timers_and_sources();
            send_reply(seqCStr, "ERR KERNEL_RESET");
        } else {
            send_reply(seqCStr, "ERR VERIFY");
        }
        return;
    }

    if ([line hasPrefix:@"DISABLE "]) {
        NSString *rest = [line substringFromIndex:8];
        NSArray *parts = [rest componentsSeparatedByString:@" "];
        int reqSleep = parts.count >= 1 ? [parts[0] intValue] : 0;
        int reqExt = parts.count >= 2 ? [parts[1] intValue] : 0;
        g_ext_display = reqExt;
        if (reqSleep == 1) {
            g_pending_sleep = true;
        }
        if (attempt_single_restore()) {
            if (g_last_sleep_err_rc != 0) {
                char reply[64];
                snprintf(reply, sizeof(reply), "ERR SLEEPNOW %d", g_last_sleep_err_rc);
                send_reply(seqCStr, reply);
            } else {
                send_reply(seqCStr, "OK DISABLED");
            }
        } else {
            char reply[80];
            snprintf(reply, sizeof(reply), "ERR %s", g_last_restore_err);
            send_reply(seqCStr, reply);
        }
        return;
    }
}

static bool g_parent_exit_handled = false;

static void handle_parent_exit(void) {
    if (g_parent_exit_handled) return;
    g_parent_exit_handled = true;
    g_parent_eof = true;
    if (g_armed || g_inflight_write) {
        g_restore_needed = true;
        g_pending_sleep = true;
        if (attempt_single_restore()) {
            trigger_exit(0);
        }
        start_retry_timer();
    } else if (!g_restore_needed) {
        trigger_exit(0);
    }
}

static void handle_signal_event(void) {
    if (!g_signal_pending) return;
    g_signal_pending = 0;
    if (!g_armed && !g_restore_needed && !g_inflight_write) {
        trigger_exit(0);
    }
    handle_parent_exit();
}

static void evaluate_armed_power_state(void) {
    if (!g_armed || g_restore_needed) return;
    if (monotonic_now() >= g_deadline) {
        g_restore_needed = true;
        g_pending_sleep = true;
        if (!attempt_single_restore()) {
            start_retry_timer();
        }
        return;
    }
    PowerState pwr = probe_power_state();
    if (pwr == PowerStateBattery) {
        g_restore_needed = true;
        g_pending_sleep = true;
        if (!attempt_single_restore()) {
            start_retry_timer();
        }
    } else if (pwr == PowerStateAC) {
        g_non_ac_streak = 0;
    } else {
        g_non_ac_streak++;
        if (g_non_ac_streak >= 2) {
            g_restore_needed = true;
            g_pending_sleep = false;
            if (!attempt_single_restore()) {
                start_retry_timer();
            }
        }
    }
}

static void iops_power_callback(void *context) {
    (void)context;
    evaluate_armed_power_state();
}

static void start_retry_timer(void) {
    if (g_retry_timer) {
        dispatch_source_cancel(g_retry_timer);
        g_retry_timer = nil;
    }
    double delay = g_backoff < 0.05 ? 0.05 : g_backoff;
    g_retry_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(g_retry_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.05 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(g_retry_timer, ^{
        if (!g_restore_needed) {
            stop_retry_timer();
            return;
        }
        if (attempt_single_restore()) {
            if (g_parent_eof || !is_parent_alive()) {
                trigger_exit(0);
            }
        } else {
            double next = g_backoff * 2.0;
            g_backoff = (next > g_max_retry_interval) ? g_max_retry_interval : next;
            start_retry_timer();
        }
    });
    dispatch_resume(g_retry_timer);
}

static void stop_retry_timer(void) {
    if (g_retry_timer) {
        dispatch_source_cancel(g_retry_timer);
        g_retry_timer = nil;
    }
}

static void schedule_timers_and_sources(void) {
    if (g_lease_timer) {
        dispatch_source_cancel(g_lease_timer);
        g_lease_timer = nil;
    }
    if (g_cli_poll_timer) {
        dispatch_source_cancel(g_cli_poll_timer);
        g_cli_poll_timer = nil;
    }

    if (g_armed && !g_restore_needed) {
        double rem = g_deadline - monotonic_now();
        if (rem < 0.05) rem = 0.05;
        g_lease_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(g_lease_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(rem * NSEC_PER_SEC)),
                                  DISPATCH_TIME_FOREVER,
                                  (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(g_lease_timer, ^{
            evaluate_armed_power_state();
        });
        dispatch_resume(g_lease_timer);

        // Only poll in CLI-mocked test mode; production relies on IOPSNotificationRunLoopSource.
        if (!g_native_iokit_mode) {
            double interval = g_check_interval_sec < 0.02 ? 0.02 : g_check_interval_sec;
            uint64_t ns = (uint64_t)(interval * NSEC_PER_SEC);
            g_cli_poll_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(g_cli_poll_timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)ns),
                                      ns,
                                      (uint64_t)(0.05 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(g_cli_poll_timer, ^{
                evaluate_armed_power_state();
            });
            dispatch_resume(g_cli_poll_timer);
        }
    }

    if (g_restore_needed) {
        start_retry_timer();
    } else {
        stop_retry_timer();
    }
}

static const char *env_or_default(const char *name, const char *fallback) {
    const char *v = getenv(name);
    return (v && v[0] != '\0') ? v : fallback;
}

static double env_double(const char *name, double fallback) {
    const char *v = getenv(name);
    if (!v || v[0] == '\0') return fallback;
    char *end = NULL;
    double parsed = strtod(v, &end);
    return (end != v && parsed > 0) ? parsed : fallback;
}

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        signal(SIGHUP, SIG_IGN);
        signal(SIGPIPE, SIG_IGN);

        g_sudo_bin = env_or_default("STATS_SUDO_BIN", "/usr/bin/sudo");
        g_pmset_bin = env_or_default("STATS_PMSET_BIN", "/usr/bin/pmset");
        g_ioreg_bin = env_or_default("STATS_IOREG_BIN", "/usr/sbin/ioreg");
        g_ipc_dir = env_or_default("STATS_IPC_DIR", "");
        g_cmd_fifo = env_or_default("STATS_CMD_FIFO", "");
        g_rsp_fifo = env_or_default("STATS_RSP_FIFO", "");

        const char *lock_env = getenv("STATS_WATCHDOG_LOCK_DIR");
        if (lock_env && lock_env[0] != '\0') {
            snprintf(g_lock_dir, sizeof(g_lock_dir), "%s", lock_env);
        } else {
            snprintf(g_lock_dir, sizeof(g_lock_dir), "/tmp/stats-lid-sleep-writer.%u.lock", (unsigned)getuid());
        }

        const char *ppid_env = getenv("STATS_PARENT_PID");
        if (ppid_env && ppid_env[0] != '\0') {
            g_parent_pid = (pid_t)strtol(ppid_env, NULL, 10);
        }

        long check_cs = strtol(env_or_default("STATS_WATCHDOG_CHECK_CS", "200"), NULL, 10);
        g_check_interval_sec = (check_cs > 0 ? (double)check_cs : 200.0) / 100.0;
        g_lease_seconds = env_double("STATS_WATCHDOG_LEASE_SECONDS", 120.0);
        g_retry_interval = env_double("STATS_WATCHDOG_RETRY_INTERVAL", 1.0);
        g_max_retry_interval = env_double("STATS_WATCHDOG_MAX_RETRY_INTERVAL", 10.0);
        if (g_max_retry_interval < g_retry_interval) g_max_retry_interval = g_retry_interval;
        g_backoff = g_retry_interval;
        g_cmd_timeout = env_double("STATS_WATCHDOG_CMD_TIMEOUT", 3.0);
        g_probe_timeout = env_double("STATS_WATCHDOG_PROBE_TIMEOUT", 2.0);
        g_sleep_timeout = env_double("STATS_WATCHDOG_SLEEP_TIMEOUT", 5.0);
        g_lock_wait = env_double("STATS_WATCHDOG_LOCK_WAIT", 1.5);

        g_native_iokit_mode = (strcmp(g_pmset_bin, "/usr/bin/pmset") == 0 &&
                               strcmp(g_ioreg_bin, "/usr/sbin/ioreg") == 0 &&
                               getenv("STATS_WATCHDOG_FORCE_CLI") == NULL);

        if (g_rsp_fifo[0] != '\0') {
            g_rsp_fd = open(g_rsp_fifo, O_WRONLY);
            if (g_rsp_fd < 0) return 1;
        } else {
            g_rsp_fd = STDOUT_FILENO;
        }

        if (!acquire_lock()) {
            write_line(g_rsp_fd, "ERR LOCK_BUSY");
            cleanup_resources();
            return 1;
        }

        if (g_parent_pid > 0) {
            proc_start_token(g_parent_pid, g_parent_token, sizeof(g_parent_token));
        }

        write_line(g_rsp_fd, "LOCK_OK");

        if (g_cmd_fifo[0] != '\0') {
            g_cmd_fd = open(g_cmd_fifo, O_RDONLY);
            if (g_cmd_fd < 0) {
                cleanup_resources();
                return 1;
            }
        } else {
            g_cmd_fd = STDIN_FILENO;
        }
        fcntl(g_cmd_fd, F_SETFD, FD_CLOEXEC);

        if (pipe(g_sig_pipe) == 0) {
            fcntl(g_sig_pipe[0], F_SETFD, FD_CLOEXEC);
            fcntl(g_sig_pipe[1], F_SETFD, FD_CLOEXEC);
            int f0 = fcntl(g_sig_pipe[0], F_GETFL, 0);
            if (f0 >= 0) fcntl(g_sig_pipe[0], F_SETFL, f0 | O_NONBLOCK);
            int f1 = fcntl(g_sig_pipe[1], F_GETFL, 0);
            if (f1 >= 0) fcntl(g_sig_pipe[1], F_SETFL, f1 | O_NONBLOCK);
        }

        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = signal_handler;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);

        char ready_buf[64];
        snprintf(ready_buf, sizeof(ready_buf), "READY %d", (int)getpid());
        write_line(g_rsp_fd, ready_buf);

        g_cmd_buffer = [NSMutableData data];

        // Use a dedicated blocking read thread for g_cmd_fd because macOS XNU fifofs
        // does not reliably wake kqueue/DISPATCH_SOURCE_TYPE_READ when the FIFO writer closes.
        int cmdReadFD = g_cmd_fd;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            uint8_t chunk[1024];
            while (true) {
                ssize_t n = read(cmdReadFD, chunk, sizeof(chunk));
                if (n > 0) {
                    NSData *chunkData = [NSData dataWithBytes:chunk length:(NSUInteger)n];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [g_cmd_buffer appendData:chunkData];
                        while (true) {
                            const uint8_t *bytes = (const uint8_t *)g_cmd_buffer.bytes;
                            NSUInteger len = g_cmd_buffer.length;
                            const uint8_t *nl = memchr(bytes, '\n', len);
                            if (!nl) break;
                            NSUInteger lineLen = (NSUInteger)(nl - bytes);
                            NSString *line = [[NSString alloc] initWithBytes:bytes length:lineLen encoding:NSUTF8StringEncoding];
                            [g_cmd_buffer replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
                            if (line) {
                                NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                                if (trimmed.length > 0) {
                                    handle_line(trimmed);
                                }
                            }
                            if (g_signal_pending) {
                                handle_signal_event();
                            }
                        }
                    });
                } else if (n == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        handle_parent_exit();
                    });
                    break;
                } else {
                    if (errno == EINTR) continue;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        handle_parent_exit();
                    });
                    break;
                }
            }
        });

        if (g_sig_pipe[0] >= 0) {
            g_sig_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)g_sig_pipe[0], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(g_sig_source, ^{
                uint8_t drain[64];
                while (read(g_sig_pipe[0], drain, sizeof(drain)) > 0) {}
                handle_signal_event();
            });
            dispatch_resume(g_sig_source);
        }

        if (g_parent_pid > 0) {
            if (!is_parent_alive()) {
                handle_parent_exit();
            } else {
                g_parent_proc_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)g_parent_pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
                dispatch_source_set_event_handler(g_parent_proc_source, ^{
                    handle_parent_exit();
                });
                dispatch_resume(g_parent_proc_source);
            }
        }

        if (g_native_iokit_mode) {
            g_iops_source = IOPSNotificationCreateRunLoopSource(iops_power_callback, NULL);
            if (g_iops_source) {
                CFRunLoopAddSource(CFRunLoopGetMain(), g_iops_source, kCFRunLoopCommonModes);
            }
        }
        // Keep CFRunLoopRun() parked even when no IOPS source is registered (e.g., CLI-mocked test mode).
        CFRunLoopSourceContext keepaliveCtx = {0};
        g_keepalive_source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &keepaliveCtx);
        if (g_keepalive_source) {
            CFRunLoopAddSource(CFRunLoopGetMain(), g_keepalive_source, kCFRunLoopCommonModes);
        }

        CFRunLoopRun();
        cleanup_resources();
    }
    return 0;
}
