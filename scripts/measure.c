// Samples a process tree (plus Apple's on-device speech XPC service) with libproc.
//
// Tracked: the target, all descendants seen at any sample (kept even if reparented),
// and every localspeechrecognition process that either starts during the run or whose
// responsible process is in the tree.
//
// CPU and wake-ups of children that exit between two samples (or live shorter than the
// interval) are recovered from the parent's reaped-children counters.
#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>

// libSystem SPI: the app on whose behalf a process (e.g. an XPC service) runs.
extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);

#define MAX_TRACKED 1024
#define MAX_PIDS 8192

typedef struct {
    pid_t pid, ppid;
    uint64_t start_us;
    char name[64];
    bool speech, alive;
    struct rusage_info_v4 base, last;
    uint64_t peak;
    int threads, max_threads;
} Proc;

static Proc procs[MAX_TRACKED];
static int nprocs;
static pid_t pids[MAX_PIDS];
static struct proc_bsdinfo infos[MAX_PIDS];
static volatile sig_atomic_t stop;

static void on_signal(int sig) { (void)sig; stop = 1; }

static uint64_t now_us(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint64_t)tv.tv_sec * 1000000u + tv.tv_usec;
}

static int snapshot(void) {
    int n = proc_listallpids(pids, sizeof pids);
    int out = 0;
    for (int i = 0; i < n; i++) {
        struct proc_bsdinfo b;
        if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &b, sizeof b) == (int)sizeof b)
            infos[out++] = b;
    }
    return out;
}

static uint64_t start_of(const struct proc_bsdinfo *b) {
    return b->pbi_start_tvsec * 1000000u + b->pbi_start_tvusec;
}

static Proc *find(pid_t pid, uint64_t start_us) {
    for (int i = 0; i < nprocs; i++)
        if (procs[i].pid == pid && procs[i].start_us == start_us) return &procs[i];
    return NULL;
}

static Proc *alive_by_pid(pid_t pid) {
    for (int i = 0; i < nprocs; i++)
        if (procs[i].alive && procs[i].pid == pid) return &procs[i];
    return NULL;
}

static void add(const struct proc_bsdinfo *b, bool speech, uint64_t window_start) {
    if (nprocs == MAX_TRACKED) return;
    Proc p = {0};
    p.pid = b->pbi_pid;
    p.ppid = b->pbi_ppid;
    p.start_us = start_of(b);
    p.speech = speech;
    p.alive = true;
    proc_name(p.pid, p.name, sizeof p.name);
    if (!p.name[0]) strlcpy(p.name, b->pbi_comm, sizeof p.name);
    struct rusage_info_v4 r;
    if (proc_pid_rusage(p.pid, RUSAGE_INFO_V4, (rusage_info_t *)&r) != 0) return;
    // A process born inside the window counts from zero.
    if (p.start_us < window_start) p.base = r;
    p.last = r;
    procs[nprocs++] = p;
}

static bool is_speech(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    return proc_pidpath(pid, path, sizeof path) > 0 && strstr(path, "/localspeechrecognition.xpc/");
}

static void discover(int n, uint64_t window_start) {
    bool grew = true;
    while (grew) {
        grew = false;
        for (int i = 0; i < n; i++) {
            struct proc_bsdinfo *b = &infos[i];
            if ((pid_t)b->pbi_pid == getpid() || !alive_by_pid(b->pbi_ppid)) continue;
            if (find(b->pbi_pid, start_of(b))) continue;
            int before = nprocs;
            add(b, false, window_start);
            grew |= nprocs > before;
        }
    }
    for (int i = 0; i < n; i++) {
        struct proc_bsdinfo *b = &infos[i];
        if (strncmp(b->pbi_comm, "localspeechreco", 15) != 0) continue;
        if (find(b->pbi_pid, start_of(b)) || !is_speech(b->pbi_pid)) continue;
        pid_t owner = responsibility_get_pid_responsible_for_pid(b->pbi_pid);
        if (start_of(b) >= window_start || alive_by_pid(owner)) add(b, true, window_start);
    }
}

static void sample(void) {
    for (int i = 0; i < nprocs; i++) {
        Proc *p = &procs[i];
        if (!p->alive) continue;
        struct proc_bsdinfo b;
        struct rusage_info_v4 r;
        if (proc_pidinfo(p->pid, PROC_PIDTBSDINFO, 0, &b, sizeof b) != (int)sizeof b ||
            start_of(&b) != p->start_us ||
            proc_pid_rusage(p->pid, RUSAGE_INFO_V4, (rusage_info_t *)&r) != 0) {
            p->alive = false;
            p->threads = 0;
            continue;
        }
        p->last = r;
        if (r.ri_phys_footprint > p->peak) p->peak = r.ri_phys_footprint;
        struct proc_taskinfo t;
        if (proc_pidinfo(p->pid, PROC_PIDTASKINFO, 0, &t, sizeof t) == (int)sizeof t) {
            p->threads = t.pti_threadnum;
            if (p->threads > p->max_threads) p->max_threads = p->threads;
        }
    }
}

// Own use during the window, plus what exited-and-reaped children did that sampling missed.
#define TOTAL(r, own_a, child_a) ((r).own_a + (r).child_a)
#define CPU_TOTAL(r) ((r).ri_user_time + (r).ri_system_time + (r).ri_child_user_time + (r).ri_child_system_time)

static void usage_of(const Proc *p, double *cpu, double *idle, double *intr) {
    const struct rusage_info_v4 *a = &p->base, *z = &p->last;
    double c = (double)(z->ri_user_time + z->ri_system_time) - (double)(a->ri_user_time + a->ri_system_time);
    double w = (double)z->ri_pkg_idle_wkups - (double)a->ri_pkg_idle_wkups;
    double k = (double)z->ri_interrupt_wkups - (double)a->ri_interrupt_wkups;
    double lc = (double)(z->ri_child_user_time + z->ri_child_system_time)
              - (double)(a->ri_child_user_time + a->ri_child_system_time);
    double lw = (double)z->ri_child_pkg_idle_wkups - (double)a->ri_child_pkg_idle_wkups;
    double lk = (double)z->ri_child_interrupt_wkups - (double)a->ri_child_interrupt_wkups;
    for (int i = 0; i < nprocs; i++) {
        const Proc *q = &procs[i];
        if (q == p || q->alive || q->speech || q->ppid != p->pid || q->start_us < p->start_us) continue;
        lc -= (double)CPU_TOTAL(q->last);
        lw -= (double)TOTAL(q->last, ri_pkg_idle_wkups, ri_child_pkg_idle_wkups);
        lk -= (double)TOTAL(q->last, ri_interrupt_wkups, ri_child_interrupt_wkups);
    }
    *cpu = c + (lc > 0 ? lc : 0);
    *idle = w + (lw > 0 ? lw : 0);
    *intr = k + (lk > 0 ? lk : 0);
}

// The target is a pid, a process name, or the name of an .app bundle.
static pid_t resolve(const char *arg) {
    char *end;
    long v = strtol(arg, &end, 10);
    if (*arg && !*end) return (pid_t)v;

    char bundle[512];
    snprintf(bundle, sizeof bundle, "/%s%s/Contents/MacOS/", arg, strstr(arg, ".app") ? "" : ".app");
    int n = snapshot(), count = 0;
    pid_t found[64];
    for (int i = 0; i < n && count < 64; i++) {
        pid_t pid = infos[i].pbi_pid;
        char name[64] = "", path[PROC_PIDPATHINFO_MAXSIZE] = "";
        proc_name(pid, name, sizeof name);
        proc_pidpath(pid, path, sizeof path);
        if (pid != getpid() && (strcmp(name, arg) == 0 || strstr(path, bundle))) found[count++] = pid;
    }
    // Drop matches that are children of another match.
    pid_t root = 0;
    int roots = 0;
    for (int i = 0; i < count; i++) {
        struct proc_bsdinfo b;
        if (proc_pidinfo(found[i], PROC_PIDTBSDINFO, 0, &b, sizeof b) != (int)sizeof b) continue;
        bool child = false;
        for (int j = 0; j < count; j++) child |= found[j] == (pid_t)b.pbi_ppid;
        if (!child) { root = found[i]; roots++; }
    }
    if (roots == 1) return root;
    if (roots == 0) fprintf(stderr, "error: no running process named '%s'\n", arg);
    else {
        fprintf(stderr, "error: several processes match '%s'; pass a pid:", arg);
        for (int i = 0; i < count; i++) fprintf(stderr, " %d", found[i]);
        fprintf(stderr, "\n");
    }
    exit(1);
}

int main(int argc, char **argv) {
    const char *target = NULL, *csv = NULL;
    double seconds = 10;
    int interval_ms = 200, positional = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--csv") && i + 1 < argc) csv = argv[++i];
        else if (!strcmp(argv[i], "--interval") && i + 1 < argc) interval_ms = atoi(argv[++i]);
        else if (argv[i][0] == '-') goto usage;
        else if (positional == 0) { target = argv[i]; positional++; }
        else if (positional == 1) { seconds = atof(argv[i]); positional++; }
        else goto usage;
    }
    if (!target || seconds <= 0 || interval_ms < 10) goto usage;

    pid_t root = resolve(target);
    struct proc_bsdinfo b;
    if (proc_pidinfo(root, PROC_PIDTBSDINFO, 0, &b, sizeof b) != (int)sizeof b) {
        fprintf(stderr, "error: cannot read process %d\n", root);
        return 1;
    }
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    uint64_t window_start = now_us();
    uint64_t t0 = mach_absolute_time();
    add(&b, false, window_start);
    discover(snapshot(), window_start);
    sample();

    uint64_t peak_total = 0;
    int max_children = 0;
    double elapsed = 0;
    for (;;) {
        uint64_t total = 0;
        int children = 0;
        for (int i = 0; i < nprocs; i++) {
            if (!procs[i].alive) continue;
            total += procs[i].last.ri_phys_footprint;
            if (i > 0 && !procs[i].speech) children++;
        }
        if (total > peak_total) peak_total = total;
        if (children > max_children) max_children = children;
        if (stop || elapsed >= seconds) break;
        double left = seconds - elapsed, step = interval_ms / 1000.0;
        usleep((useconds_t)((left < step ? left : step) * 1e6));
        sample();  // first, so exits are seen before pids are matched again
        discover(snapshot(), window_start);
        sample();
        elapsed = (double)(mach_absolute_time() - t0) * tb.numer / tb.denom / 1e9;
    }

    FILE *out = NULL;
    if (csv) {
        out = fopen(csv, "a");
        if (!out) { perror(csv); return 1; }
        fseek(out, 0, SEEK_END);
        if (ftell(out) == 0)
            fprintf(out, "epoch,seconds,pid,name,alive,footprint_mb,peak_mb,lifetime_peak_mb,cpu_pct,"
                         "threads,max_threads,idle_wakeups_s,interrupt_wakeups_s,children,max_children\n");
    }

    const double MB = 1024.0 * 1024.0;
    double sum_now = 0, sum_cpu = 0, sum_idle = 0, sum_intr = 0;
    int sum_threads = 0, children = 0, total_children = 0;
    printf("%.1f s, sampled every %d ms\n", elapsed, interval_ms);
    printf("%7s %-24s %9s %9s %9s %7s %7s %9s %9s\n",
           "PID", "PROCESS", "MEM MB", "PEAK MB", "LIFE MB", "CPU %", "THREADS", "IDLE W/s", "INTR W/s");
    for (int i = 0; i < nprocs; i++) {
        Proc *p = &procs[i];
        double cpu, idle, intr;
        usage_of(p, &cpu, &idle, &intr);
        double pct = cpu * tb.numer / tb.denom / 1e9 / elapsed * 100;
        double mem = p->alive ? p->last.ri_phys_footprint / MB : 0;
        double life = p->last.ri_lifetime_max_phys_footprint / MB;
        char label[80];
        snprintf(label, sizeof label, "%.*s%s%s", p->speech ? 17 : 20, p->name, p->speech ? " [xpc]" : "", p->alive ? "" : " (x)");
        printf("%7d %-24.24s %9.1f %9.1f %9.1f %7.2f %7d %9.1f %9.1f\n", p->pid, label, mem, p->peak / MB,
               life, pct, p->threads, idle / elapsed, intr / elapsed);
        if (out)
            fprintf(out, "%llu,%.2f,%d,\"%s\",%d,%.2f,%.2f,%.2f,%.3f,%d,%d,%.2f,%.2f,,\n",
                    window_start / 1000000, elapsed, p->pid, p->name, p->alive, mem, p->peak / MB, life,
                    pct, p->threads, p->max_threads, idle / elapsed, intr / elapsed);
        sum_now += mem;
        sum_cpu += pct;
        sum_idle += idle / elapsed;
        sum_intr += intr / elapsed;
        sum_threads += p->threads;
        if (i > 0 && !p->speech) {
            total_children++;
            if (p->alive) children++;
        }
    }
    printf("%7s %-24s %9.1f %9.1f %9s %7.2f %7d %9.1f %9.1f\n",
           "", "TOTAL", sum_now, peak_total / MB, "", sum_cpu, sum_threads, sum_idle, sum_intr);
    printf("child processes: %d now, %d at once (max), %d seen. (x) = exited.\n",
           children, max_children, total_children);
    if (out) {
        fprintf(out, "%llu,%.2f,,TOTAL,,%.2f,%.2f,,%.3f,%d,,%.2f,%.2f,%d,%d\n", window_start / 1000000,
                elapsed, sum_now, peak_total / MB, sum_cpu, sum_threads, sum_idle, sum_intr, children,
                max_children);
        fclose(out);
    }
    struct rusage self;
    getrusage(RUSAGE_SELF, &self);
    double own = self.ru_utime.tv_sec + self.ru_stime.tv_sec + (self.ru_utime.tv_usec + self.ru_stime.tv_usec) / 1e6;
    printf("measuring cost: %.2f %% of one core\n", own / elapsed * 100);
    return 0;

usage:
    fprintf(stderr, "usage: measure.sh <pid|app name> [seconds] [--csv file] [--interval ms]\n");
    return 2;
}
