#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DATA_DIR "/data/adb/s25u_fastcharge"
#define CONFIG_PATH DATA_DIR "/config"
#define APPS_PATH DATA_DIR "/bypass_apps.list"
#define STATE_PATH DATA_DIR "/state"
#define PID_PATH DATA_DIR "/daemon.pid"
#define LOG_PATH DATA_DIR "/daemon.log"
#define TH_FLAG_PATH DATA_DIR "/thermal_overridden"
#define BOOT_ID_PATH DATA_DIR "/boot_id"

#define BAT_DIR "/sys/class/power_supply/battery"

#define MAX_BYPASS_APPS 64
#define MAX_PKG_LEN 128
#define TEMP_INVALID (-9999)

/* Bypass modes */
#define BYPASS_OFF    0
#define BYPASS_ALWAYS 1
#define BYPASS_APP    2

/* Hard safety ceilings in 0.1 C - never bypassable via config */
#define HARD_MAX_BATT_TEMP 465
#define HARD_MAX_USB_TEMP  480
#define HARD_MAX_CHG_TEMP  620
#define HARD_MAX_DCHG_TEMP 620
#define HARD_RECOV_USB     440
#define HARD_RECOV_CHG     560
#define HARD_RECOV_DCHG    560

typedef struct {
    int enabled;
    int handover_temp;
    int recovery_hyst;
    int prevent_sys_throttle;
    int bypass_mode;
    int bypass_min_soc;
    int spoof_lcd_off;
    int skip_swelling_42c;
    int poll_charging;
} config_t;

static config_t g_cfg;
static char g_bypass_apps[MAX_BYPASS_APPS][MAX_PKG_LEN];
static int g_bypass_app_count = 0;

static int g_handover_active = 0;
static int g_thermal_overridden = 0;
static int g_last_scr = -1;
static int g_boost_ticks = 0;
static int g_lrp_test_supported = -1; /* -1=unprobed, 1=batt_temp_test works, 0=fallback to lrp */
static char g_last_mode[32] = "";
static char g_last_reason[256] = "";
static char g_matched_app[MAX_PKG_LEN] = "";

static int clamp_int(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static void fmt_temp(int t10, char *buf, size_t sz) {
    int neg = t10 < 0;
    int a = neg ? -t10 : t10;
    snprintf(buf, sz, "%s%d.%d", neg ? "-" : "", a / 10, a % 10);
}

static void log_msg(const char *fmt, ...) {
    mkdir(DATA_DIR, 0700);
    struct stat st;
    if (stat(LOG_PATH, &st) == 0 && st.st_size > 16384) {
        int fd = open(LOG_PATH, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            off_t off = st.st_size - 8192;
            if (off < 0) off = 0;
            lseek(fd, off, SEEK_SET);
            char tmpbuf[8192];
            ssize_t n = read(fd, tmpbuf, sizeof(tmpbuf));
            close(fd);
            if (n > 0) {
                char *nl = memchr(tmpbuf, '\n', (size_t)n);
                char *start = nl ? nl + 1 : tmpbuf;
                ssize_t keep = (tmpbuf + n) - start;
                int wfd = open(LOG_PATH ".tmp", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
                if (wfd >= 0) {
                    if (keep > 0) (void)write(wfd, start, (size_t)keep);
                    close(wfd);
                    rename(LOG_PATH ".tmp", LOG_PATH);
                }
            }
        }
    }

    int fd = open(LOG_PATH, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd < 0) return;

    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);

    char line[512];
    int p = snprintf(line, sizeof(line), "%02d-%02d %02d:%02d:%02d ",
                     tm_now.tm_mon + 1, tm_now.tm_mday,
                     tm_now.tm_hour, tm_now.tm_min, tm_now.tm_sec);
    if (p < 0) p = 0;
    va_list ap;
    va_start(ap, fmt);
    int r = vsnprintf(line + p, sizeof(line) - (size_t)p - 2, fmt, ap);
    va_end(ap);
    if (r < 0) r = 0;
    size_t len = (size_t)p + (size_t)r;
    if (len > sizeof(line) - 2) len = sizeof(line) - 2;
    line[len++] = '\n';
    (void)write(fd, line, len);
    close(fd);
}

static bool read_str(const char *path, char *buf, size_t sz) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t n = read(fd, buf, sz - 1);
    close(fd);
    if (n < 0) return false;
    buf[n] = '\0';
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ')) {
        buf[--n] = '\0';
    }
    return true;
}

static int read_int(const char *path, int def_val) {
    char buf[64];
    if (!read_str(path, buf, sizeof(buf)) || buf[0] == '\0') return def_val;
    char *end = NULL;
    long v = strtol(buf, &end, 10);
    if (end == buf) return def_val;
    return (int)v;
}

static bool write_str(const char *path, const char *val) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return false;
    size_t len = strlen(val);
    ssize_t n = write(fd, val, len);
    close(fd);
    return n == (ssize_t)len;
}

static bool write_int(const char *path, int val) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%d\n", val);
    return write_str(path, buf);
}

static void load_bypass_apps(void) {
    g_bypass_app_count = 0;
    FILE *fp = fopen(APPS_PATH, "re");
    if (!fp) return;

    char line[256];
    while (g_bypass_app_count < MAX_BYPASS_APPS && fgets(line, sizeof(line), fp)) {
        char *s = line;
        while (*s == ' ' || *s == '\t') s++;
        if (*s == '#' || *s == '\n' || *s == '\r' || *s == '\0') continue;
        size_t len = strlen(s);
        while (len > 0 && (s[len - 1] == '\n' || s[len - 1] == '\r' ||
                           s[len - 1] == ' ' || s[len - 1] == '\t')) {
            s[--len] = '\0';
        }
        if (len == 0 || len >= MAX_PKG_LEN) continue;
        /* Avoid duplicates */
        int dup = 0;
        for (int i = 0; i < g_bypass_app_count; i++) {
            if (strcmp(g_bypass_apps[i], s) == 0) {
                dup = 1;
                break;
            }
        }
        if (!dup) {
            memcpy(g_bypass_apps[g_bypass_app_count], s, len + 1);
            g_bypass_app_count++;
        }
    }
    fclose(fp);
}

static void load_config(void) {
    g_cfg.enabled = 1;
    g_cfg.handover_temp = 450;
    g_cfg.recovery_hyst = 20;
    g_cfg.prevent_sys_throttle = 1;
    g_cfg.bypass_mode = BYPASS_OFF;
    g_cfg.bypass_min_soc = 20;
    g_cfg.spoof_lcd_off = 1;
    g_cfg.skip_swelling_42c = 1;
    g_cfg.poll_charging = 2;

    int saw_bypass_mode = 0;
    int legacy_bypass_enable = 0;

    FILE *fp = fopen(CONFIG_PATH, "re");
    if (fp) {
        char line[256];
        while (fgets(line, sizeof(line), fp)) {
            if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
            char *eq = strchr(line, '=');
            if (!eq) continue;
            *eq = '\0';
            char *k = line;
            char *v = eq + 1;
            while (*v == '\'' || *v == '"' || *v == ' ') v++;
            size_t vl = strlen(v);
            while (vl > 0 && (v[vl - 1] == '\n' || v[vl - 1] == '\r' ||
                              v[vl - 1] == '\'' || v[vl - 1] == '"' || v[vl - 1] == ' ')) {
                v[--vl] = '\0';
            }
            int iv = atoi(v);
            if (strcmp(k, "ENABLED") == 0) g_cfg.enabled = (iv == 1);
            else if (strcmp(k, "HANDOVER_TEMP") == 0) g_cfg.handover_temp = clamp_int(iv, 380, 460);
            else if (strcmp(k, "RECOVERY_HYST") == 0) g_cfg.recovery_hyst = clamp_int(iv, 10, 40);
            else if (strcmp(k, "PREVENT_SYS_THROTTLE") == 0) g_cfg.prevent_sys_throttle = (iv == 1);
            else if (strcmp(k, "BYPASS_MODE") == 0) {
                g_cfg.bypass_mode = clamp_int(iv, BYPASS_OFF, BYPASS_APP);
                saw_bypass_mode = 1;
            } else if (strcmp(k, "BYPASS_ENABLE") == 0) legacy_bypass_enable = (iv == 1);
            else if (strcmp(k, "BYPASS_MIN_SOC") == 0) g_cfg.bypass_min_soc = clamp_int(iv, 15, 80);
            else if (strcmp(k, "SPOOF_LCD_OFF") == 0) g_cfg.spoof_lcd_off = (iv == 1);
            else if (strcmp(k, "SKIP_SWELLING_42C") == 0) g_cfg.skip_swelling_42c = (iv == 1);
            else if (strcmp(k, "POLL_CHARGING") == 0) g_cfg.poll_charging = clamp_int(iv, 1, 10);
        }
        fclose(fp);
    }

    if (!saw_bypass_mode && legacy_bypass_enable) {
        g_cfg.bypass_mode = BYPASS_ALWAYS;
    }

    load_bypass_apps();
}

static void write_state(const char *mode, const char *reason, const char *matched_app) {
    const char *app_str = matched_app ? matched_app : "";
    if (strcmp(g_last_mode, mode) == 0 &&
        strcmp(g_last_reason, reason) == 0 &&
        strcmp(g_matched_app, app_str) == 0) {
        return;
    }

    snprintf(g_last_mode, sizeof(g_last_mode), "%s", mode);
    snprintf(g_last_reason, sizeof(g_last_reason), "%s", reason);
    snprintf(g_matched_app, sizeof(g_matched_app), "%s", app_str);

    mkdir(DATA_DIR, 0700);
    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);

    char tmp[128];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", STATE_PATH, (int)getpid());
    FILE *fp = fopen(tmp, "we");
    if (!fp) return;
    fprintf(fp, "MODE='%s'\n", mode);
    fprintf(fp, "REASON='");
    for (const char *p = reason; *p; p++) {
        if (*p == '\'') fputs("'\\''", fp);
        else fputc(*p, fp);
    }
    fprintf(fp, "'\nMATCHED_APP='");
    for (const char *p = app_str; *p; p++) {
        if (*p == '\'') fputs("'\\''", fp);
        else fputc(*p, fp);
    }
    fprintf(fp, "'\nUPDATED='%02d:%02d:%02d'\n",
            tm_now.tm_hour, tm_now.tm_min, tm_now.tm_sec);
    fclose(fp);
    rename(tmp, STATE_PATH);
}

static int read_valid_temp(const char *path) {
    int t = read_int(path, TEMP_INVALID);
    /* Samsung disconnected/uninitialized thermistors report -200 or 32767 */
    if (t <= -100 || t >= 1500) return TEMP_INVALID;
    return t;
}

static int read_real_batt_temp(void) {
    int t = read_int(BAT_DIR "/batt_temp_raw", TEMP_INVALID);
    if (t > -300 && t < 1200) return t;
    t = read_int(BAT_DIR "/batt_temp", TEMP_INVALID);
    if (t > -300 && t < 1200) return t;
    t = read_int(BAT_DIR "/temp", TEMP_INVALID);
    if (t > -300 && t < 1200) return t;
    return 250;
}

static int read_real_skin_temp(void) {
    int best = read_real_batt_temp();
    DIR *dir = opendir("/sys/class/sec");
    if (!dir) return best;

    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        const char *name = ent->d_name;
        if (strncmp(name, "sec-", 4) != 0) continue;
        size_t len = strlen(name);
        if (len <= 11 || strcmp(name + len - 11, "-thermistor") != 0) continue;
        /* Exclude SoC die hotspot (ap) which spikes far above chassis skin temperature */
        if (strcmp(name, "sec-ap-thermistor") == 0) continue;

        char path[512];
        snprintf(path, sizeof(path), "/sys/class/sec/%s/temperature", name);
        int v = read_valid_temp(path);
        if (v != TEMP_INVALID && v > best && v < 950) {
            best = v;
        }
    }
    closedir(dir);
    return best;
}

static int is_screen_on(void) {
    /* Scan all active backlights (max_brightness > 0); handles Qualcomm panel0-backlight,
     * Exynos panel, and Fold/Flip dual-panel while skipping dummy panel(max=0). */
    DIR *dir = opendir("/sys/class/backlight");
    if (dir) {
        int found_bl = 0;
        struct dirent *ent;
        while ((ent = readdir(dir)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            char pmax[512], pcur[512];
            snprintf(pmax, sizeof(pmax), "/sys/class/backlight/%s/max_brightness", ent->d_name);
            int max_b = read_int(pmax, 0);
            if (max_b <= 0) continue;
            found_bl = 1;
            snprintf(pcur, sizeof(pcur), "/sys/class/backlight/%s/brightness", ent->d_name);
            if (read_int(pcur, 0) > 0) {
                closedir(dir);
                return 1;
            }
        }
        closedir(dir);
        if (found_bl) return 0;
    }

    DIR *drm = opendir("/sys/class/drm");
    if (drm) {
        int found_drm = 0;
        struct dirent *ent;
        while ((ent = readdir(drm)) != NULL) {
            if (strstr(ent->d_name, "DSI") == NULL) continue;
            char path[512], dpms[32];
            snprintf(path, sizeof(path), "/sys/class/drm/%s/dpms", ent->d_name);
            if (read_str(path, dpms, sizeof(dpms))) {
                found_drm = 1;
                if (strcmp(dpms, "On") == 0) {
                    closedir(drm);
                    return 1;
                }
            }
        }
        closedir(drm);
        if (found_drm) return 0;
    }

    return 1;
}

static int is_plugged(void) {
    char buf[64];
    if (read_str(BAT_DIR "/chg_type", buf, sizeof(buf))) {
        if (buf[0] != '\0' && strcmp(buf, "NONE") != 0 && strcmp(buf, "Unknown") != 0) {
            return 1;
        }
    }
    if (read_str(BAT_DIR "/status", buf, sizeof(buf))) {
        if (strcmp(buf, "Charging") == 0) return 1;
    }
    if (read_int(BAT_DIR "/online", 1) > 1) return 1;
    if (read_int("/sys/class/power_supply/ac/online", 0) == 1) return 1;
    if (read_int("/sys/class/power_supply/usb/online", 0) == 1) return 1;
    if (read_int("/sys/class/power_supply/wireless/online", 0) == 1) return 1;
    return 0;
}

/*
 * Ultra-low-overhead foreground app match (ZERO forks, ZERO dumpsys, ~0.08ms).
 * ONLY called when plugged in, screen is ON, and BYPASS_MODE == BYPASS_APP with apps configured.
 * Inspects /dev/cpuset/top-app/cgroup.procs (~5 PIDs) and checks oom_score_adj == 0.
 */
static bool check_top_app_bypass_match(char *out_pkg, size_t out_sz) {
    out_pkg[0] = '\0';
    if (g_bypass_app_count <= 0) return false;

    static const char *const cgroup_paths[] = {
        "/dev/cpuset/top-app/cgroup.procs",
        "/dev/cpuset/top-app/tasks",
        "/sys/fs/cgroup/top-app/cgroup.procs",
    };
    int fd = -1;
    for (size_t i = 0; i < sizeof(cgroup_paths) / sizeof(cgroup_paths[0]); i++) {
        fd = open(cgroup_paths[i], O_RDONLY | O_CLOEXEC);
        if (fd >= 0) break;
    }
    if (fd < 0) return false;

    char pbuf[2048];
    ssize_t n = read(fd, pbuf, sizeof(pbuf) - 1);
    close(fd);
    if (n <= 0) return false;
    pbuf[n] = '\0';

    char *p = pbuf;
    while (*p) {
        while (*p == '\n' || *p == ' ' || *p == '\r' || *p == '\t') p++;
        if (!*p) break;
        char *end = NULL;
        long pid = strtol(p, &end, 10);
        if (end == p) break;
        p = end;
        if (pid <= 1) continue;

        char path[64];
        snprintf(path, sizeof(path), "/proc/%ld/oom_score_adj", pid);
        /* Android FOREGROUND_APP_ADJ is strictly 0; filters out system_server(-900), IME(200), etc. */
        if (read_int(path, -1000) != 0) continue;

        snprintf(path, sizeof(path), "/proc/%ld/cmdline", pid);
        int cfd = open(path, O_RDONLY | O_CLOEXEC);
        if (cfd < 0) continue;
        char cmd[MAX_PKG_LEN];
        ssize_t cn = read(cfd, cmd, sizeof(cmd) - 1);
        close(cfd);
        if (cn <= 0) continue;
        cmd[cn] = '\0';

        /* Strip optional :subprocess suffix */
        char *colon = strchr(cmd, ':');
        if (colon) *colon = '\0';

        for (int i = 0; i < g_bypass_app_count; i++) {
            if (strcmp(cmd, g_bypass_apps[i]) == 0) {
                snprintf(out_pkg, out_sz, "%s", cmd);
                return true;
            }
        }
    }
    return false;
}

static int get_lrp_test(void) {
    char buf[128];
    if (!read_str(BAT_DIR "/batt_temp_test", buf, sizeof(buf))) return 0;
    char *last = strrchr(buf, ' ');
    return atoi(last ? last + 1 : buf);
}

static void lock_lrp_boost(void) {
    if (g_lrp_test_supported != 0 && access(BAT_DIR "/batt_temp_test", R_OK | W_OK) == 0) {
        if (get_lrp_test() != 300) {
            (void)write_str(BAT_DIR "/batt_temp_test", "r 300\n");
            if (g_lrp_test_supported < 0) {
                g_lrp_test_supported = (get_lrp_test() == 300) ? 1 : 0;
            }
        } else if (g_lrp_test_supported < 0) {
            g_lrp_test_supported = 1;
        }
        if (g_lrp_test_supported == 1) return;
    } else if (g_lrp_test_supported < 0) {
        g_lrp_test_supported = 0;
    }

    /* Fallback for older Samsung sec_battery models without batt_temp_test 'r' command */
    if (access(BAT_DIR "/lrp", W_OK) == 0 && read_int(BAT_DIR "/lrp", 300) > 310) {
        (void)write_int(BAT_DIR "/lrp", 300);
    }
}

static void unlock_lrp_stock(int seed_skin) {
    if (g_lrp_test_supported != 0 && access(BAT_DIR "/batt_temp_test", R_OK | W_OK) == 0) {
        if (get_lrp_test() != 0) {
            (void)write_str(BAT_DIR "/batt_temp_test", "r 0\n");
        }
    }
    if (seed_skin && access(BAT_DIR "/lrp", W_OK) == 0) {
        int skin = read_real_skin_temp();
        (void)write_int(BAT_DIR "/lrp", skin);
    }
}

static void run_cmd_thermal(const char *arg1, const char *arg2) {
    pid_t pid = fork();
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, 0);
            dup2(devnull, 1);
            dup2(devnull, 2);
            if (devnull > 2) close(devnull);
        }
        char *argv[5];
        argv[0] = "/system/bin/cmd";
        argv[1] = "thermalservice";
        argv[2] = (char *)arg1;
        argv[3] = (char *)arg2;
        argv[4] = NULL;
        execv("/system/bin/cmd", argv);
        _exit(127);
    } else if (pid > 0) {
        int st = 0;
        (void)waitpid(pid, &st, 0);
    }
}

static void set_thermal_override(int enable) {
    if (enable && !g_thermal_overridden) {
        run_cmd_thermal("override-status", "0");
        g_thermal_overridden = 1;
        (void)write_str(TH_FLAG_PATH, "1\n");
        log_msg("ThermalService: override-status 0 (保留真实温度，防框架降频)");
    } else if (!enable && g_thermal_overridden) {
        run_cmd_thermal("reset", NULL);
        g_thermal_overridden = 0;
        (void)write_str(TH_FLAG_PATH, "0\n");
        log_msg("ThermalService: reset (已交还原厂框架温控)");
    }
}

static void restore_stock(const char *reason, int keep_bypass) {
    int skin = read_real_skin_temp();
    if (g_lrp_test_supported != 0 && access(BAT_DIR "/batt_temp_test", R_OK | W_OK) == 0) {
        if (get_lrp_test() != 0) {
            (void)write_str(BAT_DIR "/batt_temp_test", "r 0\n");
        }
    }
    if (access(BAT_DIR "/lrp", W_OK) == 0) {
        (void)write_int(BAT_DIR "/lrp", skin);
    }

    if (access(BAT_DIR "/batt_swelling_control", W_OK) == 0 &&
        read_int(BAT_DIR "/batt_swelling_control", 0) != 0) {
        (void)write_int(BAT_DIR "/batt_swelling_control", 0);
    }

    int scr = is_screen_on();
    if (access(BAT_DIR "/lcd", W_OK) == 0) {
        (void)write_int(BAT_DIR "/lcd", scr);
    }

    set_thermal_override(0);

    if (!keep_bypass && access(BAT_DIR "/pass_through", W_OK) == 0) {
        if (read_int(BAT_DIR "/pass_through", 0) != 0) {
            (void)write_int(BAT_DIR "/pass_through", 0);
        }
    }

    char sbuf[16];
    fmt_temp(skin, sbuf, sizeof(sbuf));
    log_msg("RESTORE_STOCK: reason=%s skin=%sC lcd=%d keep_bypass=%d",
            reason, sbuf, scr, keep_bypass);
}

/* Returns 1 if currently plugged & active (needs charging timer), 0 if idle/disabled (infinite sleep) */
static int evaluate_once(void) {
    if (!g_cfg.enabled) {
        if (strcmp(g_last_mode, "DISABLED") != 0) {
            restore_stock("disabled", 0);
            g_handover_active = 0;
            write_state("DISABLED", "模块已暂停（原厂温控接管）", "");
        }
        return 0;
    }

    if (!is_plugged()) {
        if (strcmp(g_last_mode, "IDLE") != 0) {
            restore_stock("unplugged", 0);
            g_handover_active = 0;
            write_state("IDLE", "未插电深度休眠（0% CPU · 原厂状态）", "");
        }
        return 0;
    }

    int t_bat = read_real_batt_temp();
    int t_usb = read_valid_temp(BAT_DIR "/usb_temp");
    int t_chg = read_valid_temp(BAT_DIR "/chg_temp");
    int t_dchg = read_valid_temp(BAT_DIR "/dchg_temp");
    int soc = read_int(BAT_DIR "/capacity", 50);
    int cur_scr = is_screen_on();
    int recov = g_cfg.handover_temp - g_cfg.recovery_hyst;

    char b_str[16], h_str[16], r_str[16], tmp_str[16];
    fmt_temp(t_bat, b_str, sizeof(b_str));
    fmt_temp(g_cfg.handover_temp, h_str, sizeof(h_str));
    fmt_temp(recov, r_str, sizeof(r_str));

    char hard_reason[160] = "";
    if (t_bat >= HARD_MAX_BATT_TEMP) {
        fmt_temp(HARD_MAX_BATT_TEMP, tmp_str, sizeof(tmp_str));
        snprintf(hard_reason, sizeof(hard_reason), "硬熔断: 电池 %s°C ≥ %s°C", b_str, tmp_str);
    } else if (t_usb != TEMP_INVALID && t_usb >= HARD_MAX_USB_TEMP) {
        fmt_temp(t_usb, tmp_str, sizeof(tmp_str));
        snprintf(hard_reason, sizeof(hard_reason), "硬熔断: USB口 %s°C ≥ 48.0°C", tmp_str);
    } else if (t_dchg != TEMP_INVALID && t_dchg >= HARD_MAX_DCHG_TEMP) {
        fmt_temp(t_dchg, tmp_str, sizeof(tmp_str));
        snprintf(hard_reason, sizeof(hard_reason), "硬熔断: 直充IC %s°C ≥ 62.0°C", tmp_str);
    } else if (t_chg != TEMP_INVALID && t_chg >= HARD_MAX_CHG_TEMP) {
        fmt_temp(t_chg, tmp_str, sizeof(tmp_str));
        snprintf(hard_reason, sizeof(hard_reason), "硬熔断: 主充IC %s°C ≥ 62.0°C", tmp_str);
    }

    char reason[256] = "";
    if (hard_reason[0] != '\0') {
        g_handover_active = 1;
        snprintf(reason, sizeof(reason), "%s", hard_reason);
    } else if (t_bat >= g_cfg.handover_temp) {
        g_handover_active = 1;
        snprintf(reason, sizeof(reason), "电池 %s°C ≥ 阈值 %s°C，已交还原厂温控", b_str, h_str);
    } else if (g_handover_active) {
        int usb_ok = (t_usb == TEMP_INVALID || t_usb <= HARD_RECOV_USB);
        int chg_ok = (t_chg == TEMP_INVALID || t_chg <= HARD_RECOV_CHG);
        int dchg_ok = (t_dchg == TEMP_INVALID || t_dchg <= HARD_RECOV_DCHG);
        if (t_bat <= recov && usb_ok && chg_ok && dchg_ok) {
            g_handover_active = 0;
            log_msg("RECOVERY: bat=%sC (<=%sC)，自动恢复满血放行", b_str, r_str);
        } else {
            snprintf(reason, sizeof(reason),
                     "原厂接管降温中（电池 %s°C → 降至 %s°C 自动恢复）", b_str, r_str);
        }
    }

    /* Evaluate Bypass eligibility: OFF / ALWAYS / APP (only when screen ON & app in top-app) */
    int has_pt = (access(BAT_DIR "/pass_through", W_OK) == 0);
    int bypass_wanted = 0;
    char matched_pkg[MAX_PKG_LEN] = "";
    if (has_pt) {
        if (g_cfg.bypass_mode == BYPASS_ALWAYS) {
            bypass_wanted = 1;
        } else if (g_cfg.bypass_mode == BYPASS_APP && cur_scr && g_bypass_app_count > 0) {
            if (check_top_app_bypass_match(matched_pkg, sizeof(matched_pkg))) {
                bypass_wanted = 1;
            }
        }
    }

    int bypass_ready = (bypass_wanted && soc >= g_cfg.bypass_min_soc && hard_reason[0] == '\0') ? 1 : 0;

    if (g_handover_active) {
        if (strcmp(g_last_mode, "HANDOVER_STOCK") != 0) {
            restore_stock(reason, bypass_ready);
        } else {
            unlock_lrp_stock(0);
            if (access(BAT_DIR "/batt_swelling_control", W_OK) == 0 &&
                read_int(BAT_DIR "/batt_swelling_control", 0) != 0) {
                (void)write_int(BAT_DIR "/batt_swelling_control", 0);
            }
            set_thermal_override(0);
        }
        if (has_pt) {
            int want_pt = bypass_ready ? 1 : 0;
            int cur_pt = read_int(BAT_DIR "/pass_through", 0);
            if (want_pt && cur_pt == 0) {
                (void)write_int(BAT_DIR "/pass_through", 1);
            } else if (!want_pt && cur_pt != 0) {
                (void)write_int(BAT_DIR "/pass_through", 0);
            }
        }
        write_state("HANDOVER_STOCK", reason, matched_pkg);
    } else if (bypass_ready) {
        if (read_int(BAT_DIR "/pass_through", 0) == 0) {
            (void)write_int(BAT_DIR "/pass_through", 1);
        }
        /* Keep LRP & SIOP unthrottled while below handover temp so PD/PPS rail isn't starved in gaming */
        lock_lrp_boost();
        if (access(BAT_DIR "/siop_level", W_OK) == 0 && read_int(BAT_DIR "/siop_level", 100) < 100) {
            (void)write_int(BAT_DIR "/siop_level", 100);
        }
        if (access(BAT_DIR "/batt_swelling_control", W_OK) == 0 &&
            read_int(BAT_DIR "/batt_swelling_control", 0) != 0) {
            (void)write_int(BAT_DIR "/batt_swelling_control", 0);
        }
        set_thermal_override(g_cfg.prevent_sys_throttle);

        if (matched_pkg[0] != '\0') {
            snprintf(reason, sizeof(reason),
                     "应用触发旁路供电: %s（电量 %d%% ≥ %d%%）",
                     matched_pkg, soc, g_cfg.bypass_min_soc);
        } else {
            snprintf(reason, sizeof(reason),
                     "全局旁路供电中（电量 %d%% ≥ %d%%，需 PD/PPS 充电头）",
                     soc, g_cfg.bypass_min_soc);
        }
        if (strcmp(g_last_mode, "BYPASS") != 0 || strcmp(g_matched_app, matched_pkg) != 0) {
            log_msg("MODE_BYPASS: app=%s soc=%d%% bat=%sC",
                    matched_pkg[0] ? matched_pkg : "ALL", soc, b_str);
        }
        write_state("BYPASS", reason, matched_pkg);
    } else {
        if (has_pt && read_int(BAT_DIR "/pass_through", 0) != 0) {
            (void)write_int(BAT_DIR "/pass_through", 0);
        }

        /* If plugged in, screen OFF, and battery reached full/protection cap (e.g. 80%/90%), enter low-activity standby */
        char st_buf[32] = "";
        read_str(BAT_DIR "/status", st_buf, sizeof(st_buf));
        int full_cap = read_int(BAT_DIR "/batt_full_capacity", 100);
        if (!cur_scr && (strcmp(st_buf, "Full") == 0 ||
                         (strcmp(st_buf, "Not charging") == 0 && soc >= full_cap))) {
            if (strcmp(g_last_mode, "CHARGED_IDLE") != 0) {
                restore_stock("charged_screen_off", 0);
                write_state("CHARGED_IDLE", "已达充电上限且息屏（低功耗待命 · 原厂状态）", "");
            }
            return 2;
        }
        lock_lrp_boost();
        if (access(BAT_DIR "/siop_level", W_OK) == 0 && read_int(BAT_DIR "/siop_level", 100) < 100) {
            (void)write_int(BAT_DIR "/siop_level", 100);
        }
        if (g_cfg.spoof_lcd_off && access(BAT_DIR "/lcd", W_OK) == 0) {
            if (strcmp(g_last_mode, "BOOSTING") != 0 || cur_scr != g_last_scr ||
                (cur_scr && (g_boost_ticks % 3) == 0)) {
                (void)write_int(BAT_DIR "/lcd", 0);
            }
            g_last_scr = cur_scr;
        }
        g_boost_ticks++;

        if (access(BAT_DIR "/batt_swelling_control", W_OK) == 0) {
            int want_swell = (g_cfg.skip_swelling_42c && g_cfg.handover_temp > 420) ? 1 : 0;
            if (read_int(BAT_DIR "/batt_swelling_control", 0) != want_swell) {
                (void)write_int(BAT_DIR "/batt_swelling_control", want_swell);
            }
        }
        set_thermal_override(g_cfg.prevent_sys_throttle);

        if (bypass_wanted && soc < g_cfg.bypass_min_soc) {
            snprintf(reason, sizeof(reason),
                     "电量 %d%% < 旁路下限 %d%%，先满血快充中（电池 %s°C）",
                     soc, g_cfg.bypass_min_soc, b_str);
        } else if (g_cfg.bypass_mode == BYPASS_APP && g_bypass_app_count > 0) {
            snprintf(reason, sizeof(reason),
                     "满血快充中（真实电池 %s°C < %s°C · 按应用旁路待命 %d 个）",
                     b_str, h_str, g_bypass_app_count);
        } else {
            snprintf(reason, sizeof(reason),
                     "满血放行中（真实电池 %s°C < %s°C）", b_str, h_str);
        }
        if (strcmp(g_last_mode, "BOOSTING") != 0) {
            log_msg("MODE_BOOSTING: bat=%sC handover=%sC", b_str, h_str);
        }
        write_state("BOOSTING", reason, "");
    }

    return 1;
}

static int open_uevent_socket(void) {
    int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_KOBJECT_UEVENT);
    if (fd < 0) return -1;
    int rcvbuf = 65536;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    struct sockaddr_nl addr;
    memset(&addr, 0, sizeof(addr));
    addr.nl_family = AF_NETLINK;
    addr.nl_pid = (uint32_t)getpid();
    addr.nl_groups = 1;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int drain_power_supply_uevents(int fd) {
    char buf[4096];
    int saw_ps = 0;
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof(buf) - 1, MSG_DONTWAIT);
        if (n <= 0) break;
        if (!saw_ps && memmem(buf, (size_t)n, "SUBSYSTEM=power_supply", 22) != NULL) {
            saw_ps = 1;
        }
    }
    return saw_ps;
}

int main(void) {
    mkdir(DATA_DIR, 0700);
    {
        FILE *pf = fopen(PID_PATH, "we");
        if (pf) {
            fprintf(pf, "%d\n", (int)getpid());
            fclose(pf);
        }
    }

    /* Reset stale thermal_overridden flag if phone rebooted since last run */
    {
        char cur_boot[64] = "";
        char saved_boot[64] = "";
        read_str("/proc/sys/kernel/random/boot_id", cur_boot, sizeof(cur_boot));
        read_str(BOOT_ID_PATH, saved_boot, sizeof(saved_boot));
        if (cur_boot[0] != '\0' && strcmp(cur_boot, saved_boot) != 0) {
            g_thermal_overridden = 0;
            (void)write_str(TH_FLAG_PATH, "0\n");
            int bfd = open(BOOT_ID_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
            if (bfd >= 0) {
                (void)write(bfd, cur_boot, strlen(cur_boot));
                (void)write(bfd, "\n", 1);
                close(bfd);
            }
        } else {
            g_thermal_overridden = read_int(TH_FLAG_PATH, 0) == 1 ? 1 : 0;
        }
    }

    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGTERM);
    sigaddset(&mask, SIGINT);
    sigaddset(&mask, SIGHUP);
    sigaddset(&mask, SIGUSR1);
    sigprocmask(SIG_BLOCK, &mask, NULL);

    int sfd = signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC);
    int ufd = open_uevent_socket();

    load_config();
    {
        char hbuf[16], ybuf[16];
        fmt_temp(g_cfg.handover_temp, hbuf, sizeof(hbuf));
        fmt_temp(g_cfg.recovery_hyst, ybuf, sizeof(ybuf));
        log_msg("DAEMON_START(v1.4.0-C): pid=%d uevent=%s handover=%sC hyst=%sC bypass_mode=%d apps=%d",
                (int)getpid(), ufd >= 0 ? "ok" : "fallback", hbuf, ybuf,
                g_cfg.bypass_mode, g_bypass_app_count);
    }

    int active = evaluate_once();
    long long last_eval_ms = now_ms();

    for (;;) {
        struct pollfd fds[2];
        int nfds = 0;
        fds[nfds].fd = sfd;
        fds[nfds].events = POLLIN;
        nfds++;

        int watch_uevent = (g_cfg.enabled && ufd >= 0);
        if (watch_uevent) {
            fds[nfds].fd = ufd;
            fds[nfds].events = POLLIN;
            nfds++;
        }

        int timeout_ms = -1; /* Infinite zero-CPU kernel sleep when unplugged or disabled */
        if (active == 1) {
            timeout_ms = g_cfg.poll_charging * 1000;
        } else if (active == 2) {
            timeout_ms = 10000; /* Plugged at full/90% cap with screen off */
        } else if (g_cfg.enabled && ufd < 0) {
            timeout_ms = 15000;
        }

        int ret = poll(fds, (nfds_t)nfds, timeout_ms);
        if (ret < 0) {
            if (errno == EINTR) continue;
            usleep(200000);
            continue;
        }

        int need_eval = 0;

        if (ret == 0) {
            need_eval = 1;
        } else {
            if (fds[0].revents & POLLIN) {
                struct signalfd_siginfo si;
                while (read(sfd, &si, sizeof(si)) == (ssize_t)sizeof(si)) {
                    if (si.ssi_signo == SIGTERM || si.ssi_signo == SIGINT || si.ssi_signo == SIGHUP) {
                        restore_stock("daemon_exit", 0);
                        write_state("STOPPED", "守护进程已退出（已交还原厂）", "");
                        unlink(PID_PATH);
                        if (ufd >= 0) close(ufd);
                        if (sfd >= 0) close(sfd);
                        return 0;
                    } else if (si.ssi_signo == SIGUSR1) {
                        int old_handover = g_cfg.handover_temp;
                        load_config();
                        if (g_handover_active && g_cfg.handover_temp > old_handover) {
                            g_handover_active = 0;
                        }
                        char hbuf[16];
                        fmt_temp(g_cfg.handover_temp, hbuf, sizeof(hbuf));
                        log_msg("CONFIG_RELOAD: enabled=%d handover=%sC bypass_mode=%d apps=%d",
                                g_cfg.enabled, hbuf, g_cfg.bypass_mode, g_bypass_app_count);
                        need_eval = 1;
                    }
                }
            }
            if (watch_uevent && (fds[1].revents & POLLIN)) {
                if (drain_power_supply_uevents(ufd)) {
                    long long cur = now_ms();
                    if (!active || (cur - last_eval_ms) >= 400) {
                        need_eval = 1;
                    }
                }
            }
        }

        if (need_eval) {
            active = evaluate_once();
            last_eval_ms = now_ms();
        }
    }
}
